import Foundation
import Observation

/// The app's one source of truth about the host: polls `GET /status` (`PollingPolicy`), maps
/// every answer to a `PadPhase` and sends the belt commands. The views and the hotkeys only read
/// it and call its methods.
@MainActor
@Observable
public final class PadStore {
  /// Waits for a duration; `Task.sleep` in the app, a recorder in tests.
  public typealias Sleeper = @Sendable (Duration) async throws -> Void

  public private(set) var phase: PadPhase
  /// The last `/status` answer that differs in more than `observedAt`; nil while the host does not
  /// answer.
  public private(set) var status: Status?
  /// The command in flight. `/start` blocks about five seconds while the belt ramps.
  public private(set) var command: PadCommand?
  /// Why the last command failed; cleared by the next one. An unconfirmed stop is also cleared by
  /// an answer that shows the belt stopping or standing.
  public private(set) var commandError: String?
  /// The start or stop that failed while the popover was closed, for the menu bar item; cleared
  /// when the popover opens or a command succeeds.
  public private(set) var unseenFailure: PadCommand?
  /// Kept while the pad or the host is gone or the belt's state is unknown; nil for a new host.
  public private(set) var lastReading: BeltReading?
  /// When `lastReading` was last confirmed. Not observed, like `answeredAt`: a time that moves with
  /// every answer would redraw its readers every second.
  @ObservationIgnored public private(set) var lastSeenAt: Date?
  /// When the host last answered `/status`.
  @ObservationIgnored private var answeredAt: Date?
  /// The host could not confirm the last stop, so the belt may still move.
  private(set) var stopUnconfirmed = false
  /// The speed last asked for, shown until the belt reports it.
  public private(set) var speedTarget: Double?
  /// The speed `start()` asks for when it is given none.
  public var startSpeed: Double
  public private(set) var isPopoverOpen = false
  /// Nothing is polled while the display is dark.
  public private(set) var displayIsDark = false

  /// The host the store polls; nil while none is set. The History window reads through it too.
  public private(set) var client: PadClient?
  /// Why the stored token is unreadable, so a 401 names that instead of a refusal.
  @ObservationIgnored var tokenReadError: String?
  /// Reads an unreadable token again; the client that carries it, or nil. Set by `HostAccess`.
  @ObservationIgnored var tokenRetry: (() -> PadClient?)?
  @ObservationIgnored private let sleep: Sleeper
  @ObservationIgnored private let now: @Sendable () -> Date
  @ObservationIgnored private var nap: Task<Void, Never>?
  /// A wake that came while a poll was in flight, so there was no wait to cut short yet.
  @ObservationIgnored private var wakeRequested = false
  @ObservationIgnored private var speedTargetSetAt: Date?
  /// Bumped by `configure`, so an answer from the replaced host is dropped.
  @ObservationIgnored private var generation = 0
  /// The request of the command in flight, so that a stop can cancel it.
  @ObservationIgnored private var pending: Task<Void, any Error>?
  /// Bumped per command and by `configure`; only the newest command's return counts.
  @ObservationIgnored private var commandSerial = 0
  /// The `commandSerial` of the newest start or stop.
  @ObservationIgnored private var startStopSerial = 0
  @ObservationIgnored private var isToggling = false

  /// How long a requested speed is shown when the belt does not report it.
  static let speedTargetHold: TimeInterval = 5
  /// How old an answer may be for a start or a speed change to act on it.
  static let staleAfter: TimeInterval = 15

  public init(
    client: PadClient?, startSpeed: Double = SpeedRange.defaultStartSpeed,
    sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.client = client
    self.startSpeed = startSpeed
    self.sleep = sleep
    self.now = now
    phase = client == nil ? .unconfigured : .connecting
  }

  // MARK: - Polling

  /// The wait before the next poll; nil while there is no host.
  public var pollInterval: Duration? {
    PollingPolicy.interval(
      phase: phase, sessionOpen: status?.currentSession != nil, popoverOpen: isPopoverOpen,
      displayIsDark: displayIsDark)
  }

  /// Polls until the calling task is cancelled. A change that wants an earlier answer (a new host,
  /// the popover opening, the display lighting up) cuts the current wait short. While the display
  /// is dark it asks nothing.
  public func run() async {
    while !Task.isCancelled {
      wakeRequested = false
      if !displayIsDark { await refresh() }
      if wakeRequested { continue }
      await pause(pollInterval ?? .seconds(3600))
    }
  }

  /// Asks `/status` once.
  public func refresh() async {
    _ = await read()
  }

  /// The answer `/status` gave and the store now shows; nil when there is none.
  private func read() async -> Result<Status, any Error>? {
    guard let client else {
      show(.unconfigured)
      show(nil)
      return nil
    }
    let asked = generation
    do {
      let answer = try await client.status()
      guard asked == generation else { return nil }
      apply(answer)
      return .success(answer)
    } catch {
      guard asked == generation, !PadPhase.isCancellation(error) else { return nil }
      var next = PadPhase(error: error)
      if next == .unauthorized {
        // Only when the answer turns into a 401, not on every poll that repeats it.
        if !phase.isRefusal, retryToken() { return .failure(error) }
        if let tokenReadError { next = .tokenUnreadable(tokenReadError) }
      }
      show(next)
      show(nil)
      return .failure(error)
    }
  }

  /// A new host or token; nil when none is set. Polls it at once.
  public func configure(_ client: PadClient?) {
    self.client = client
    generation += 1
    status = nil
    commandSerial += 1
    pending = nil
    command = nil
    commandError = nil
    unseenFailure = nil
    lastReading = nil
    lastSeenAt = nil
    answeredAt = nil
    stopUnconfirmed = false
    speedTarget = nil
    phase = client == nil ? .unconfigured : .connecting
    wake()
  }

  /// The display went dark or lit up again; lighting up asks at once.
  public func setDisplayDark(_ dark: Bool) {
    guard dark != displayIsDark else { return }
    displayIsDark = dark
    if !dark { wake() }
  }

  /// The popover shows or hides; while it shows, the store polls every second.
  public func setPopoverOpen(_ open: Bool) {
    // A popover on screen proves a lit display, so a missed notice cannot leave the app deaf.
    if open { setDisplayDark(false) }
    guard open != isPopoverOpen else { return }
    isPopoverOpen = open
    guard open else { return }
    unseenFailure = nil
    retryToken()
    wake()
  }

  /// Reads an unreadable token again; true when it now reads, and the next poll carries it. The
  /// client is swapped without `configure`, which would drop a command in flight and let Stop
  /// overtake a speed still on its way.
  @discardableResult
  public func retryToken() -> Bool {
    guard let fresh = tokenRetry?() else { return false }
    client = fresh
    wake()
    return true
  }

  /// Ends the current wait between two polls.
  public func wake() {
    wakeRequested = true
    nap?.cancel()
  }

  private func pause(_ duration: Duration) async {
    let sleep = sleep
    let task = Task<Void, Never> { try? await sleep(duration) }
    nap = task
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  /// Observation reports a write, not a change, so an unchanged value is not written.
  private func show(_ next: PadPhase) {
    if phase != next { phase = next }
  }

  private func show(_ next: Status?) {
    var shown = status
    shown?.observedAt = next?.observedAt
    if shown != next { status = next }
  }

  private func apply(_ answer: Status) {
    answeredAt = now()
    show(answer)
    let read = PadPhase(status: answer)
    show(read)
    switch read {
    case .beltUnknown, .padDisconnected:
      break
    default:
      let reading = BeltReading(phase: read, speedKmh: answer.speedKmh ?? 0)
      if lastReading != reading { lastReading = reading }
      lastSeenAt = answeredAt
      if stopUnconfirmed, read == .stopping || read == .standby {
        stopUnconfirmed = false
        commandError = nil
      }
    }
    guard let target = speedTarget, command != .speed else { return }
    let reported = abs((answer.speedKmh ?? 0) - target) < 0.05
    let expired =
      speedTargetSetAt.map { now().timeIntervalSince($0) > Self.speedTargetHold } ?? true
    if phase != .active || reported || expired { speedTarget = nil }
  }

}

// MARK: - Commands

extension PadStore {

  /// The hotkey: stop a belt that may move, without asking first; else start it only if a fresh
  /// `/status` shows it standing, because the shown state can be seconds old.
  public func toggle() async {
    if canStop { return await stop() }
    guard client != nil, !isToggling else { return }
    isToggling = true
    defer { isToggling = false }
    let (fresh, overtaken) = await freshRead()
    guard !overtaken, let fresh else { return }
    switch fresh {
    case .success(let answer):
      switch PadPhase(status: answer) {
      case .starting, .active, .stopping: await sendStop()
      case .standby: await start()
      case let other: fail(.start, reason: other.title)
      }
    case .failure(let error):
      fail(.start, reason: PadPhase.describe(error))
    }
  }

  /// `/status` as of now, for a caller that must not act on the shown state, which can be seconds
  /// old. `overtaken`: a command was sent while it was reading, and that one outranks the caller's.
  func freshRead() async -> (result: Result<Status, any Error>?, overtaken: Bool) {
    let serial = commandSerial
    var result = await read()
    // The first 401 makes the store read an unreadable token again; ask once more with it.
    if case .failure(let error)? = result, PadPhase(error: error) == .unauthorized, !phase.isRefusal
    {
      result = await read()
    }
    return (result, serial != commandSerial)
  }

  /// Before a start or a speed change: an answer older than `staleAfter` is read again, so the
  /// command acts on the belt as it is now. False: send nothing, because the read failed or a start
  /// or stop was sent meanwhile. A speed sent meanwhile does not count: a held key's presses add up.
  private func catchUp() async -> Bool {
    let age = answeredAt.map { now().timeIntervalSince($0) }
    if let age, age <= Self.staleAfter { return true }
    guard client != nil else { return true }
    let serial = commandSerial
    let (result, _) = await freshRead()
    guard case .success? = result else { return false }
    return startStopSerial <= serial
  }

  /// Starts the belt at `speedKmh`, or at `startSpeed`.
  public func start(speedKmh: Double? = nil) async {
    guard await catchUp() else { return }
    await sendStart(speedKmh ?? startSpeed)
  }

  /// `start` with the outcome; nil when nothing was sent.
  @discardableResult
  func sendStart(_ kmh: Double) async -> Result<Void, any Error>? {
    guard canStart, let client else { return nil }
    let speed = SpeedRange.clamp(kmh)
    return await perform(.start) { try await client.start(speedKmh: speed) }
  }

  /// Cancels the command in flight and does not wait for it.
  public func stop() async {
    guard canStop else { return }
    await sendStop()
  }

  /// Sends `/stop` whatever the store has seen, for a caller that must not be held back by
  /// `canStop`: it is false in an app just launched. nil without a host.
  @discardableResult
  func sendStop() async -> Result<Void, any Error>? {
    guard let client else { return nil }
    speedTarget = nil
    return await perform(.stop) { try await client.stop() }
  }

  /// One or more 0.5 km/h steps up (positive) or down from the shown speed. Only while walking:
  /// `/speed` on a standing belt would start it.
  public func changeSpeed(by steps: Int) async {
    guard await catchUp(), canChangeSpeed else { return }
    await setSpeed(SpeedRange.stepped(from: displayedSpeed, by: steps))
  }

  /// A speed for the walking belt. While one is being sent, the newest one asked for follows it.
  public func setSpeed(_ kmh: Double) async {
    guard await catchUp() else { return }
    await sendSpeed(kmh)
  }

  /// `setSpeed` with the outcome; nil when nothing was sent, or the speed only queued.
  @discardableResult
  func sendSpeed(_ kmh: Double) async -> Result<Void, any Error>? {
    guard canChangeSpeed, let client else { return nil }
    speedTarget = SpeedRange.clamp(kmh)
    speedTargetSetAt = now()
    guard command == nil else { return nil }
    let asked = generation
    return await perform(.speed) { [self] in
      var sent: Double?
      while asked == generation, let target = speedTarget, target != sent {
        // A speed that queued behind the first goes out only to a belt that still walks: the
        // host starts a stopped belt on `/speed`, and the pad's remote may have stopped it.
        if sent != nil, PadPhase(status: try await client.status()) != .active { break }
        try Task.checkCancellation()
        try await client.setSpeed(target)
        try Task.checkCancellation()
        sent = target
      }
    }
  }

  /// Saves the pad's own start speed (`/pref/start-speed`), used when the belt starts from the
  /// pad's remote. Throws so Settings can say whether it landed.
  public func saveStartSpeedOnPad(_ kmh: Double) async throws {
    guard let client else { throw PadError.notConfigured }
    try await client.setStartSpeed(SpeedRange.clamp(kmh))
  }

  /// Runs one command and returns what its request got, also when a newer one replaced it.
  private func perform(_ kind: PadCommand, _ call: @escaping () async throws -> Void) async
    -> Result<Void, any Error>
  {
    pending?.cancel()
    commandSerial += 1
    let serial = commandSerial
    if kind != .speed { startStopSerial = serial }
    command = kind
    commandError = nil
    stopUnconfirmed = false
    let request = Task { try await call() }
    pending = request
    let result = await request.result
    guard serial == commandSerial else { return result }
    pending = nil
    command = nil
    switch result {
    case .success:
      unseenFailure = nil
    case .failure(let error) where PadPhase.isCancellation(error):
      break
    case .failure(PadError.http(status: 504, _)) where kind == .stop:
      stopUnconfirmed = true
      fail(kind, reason: "Stop not confirmed. Use the pad's remote.")
    case .failure(let error):
      if kind == .speed { speedTarget = nil }
      fail(kind, reason: PadPhase.describe(error))
    }
    await refresh()
    return result
  }

  private func fail(_ kind: PadCommand, reason: String) {
    commandError = reason
    if kind != .speed, !isPopoverOpen { unseenFailure = kind }
  }
}
