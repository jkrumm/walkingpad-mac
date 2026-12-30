import Foundation

/// Why a walk action did nothing or failed, as the sentence Siri and Shortcuts say.
public struct WalkActionError: Error, Equatable, Sendable, CustomLocalizedStringResourceConvertible
{
  public let message: String

  public var localizedStringResource: LocalizedStringResource { "\(message)" }

  static let alreadyMoving = Self(message: "The belt is already moving.")
  static let notWalking = Self(message: "The belt is not walking.")
  static let busy = Self(message: "Another command is still running.")
  static let superseded = Self(message: "A newer command replaced this one.")
  static let stopUnconfirmed = Self(message: "Stop not confirmed. Use the pad's remote.")
  static let noAnswer = Self(message: "The host does not answer.")
  static let speedOutOfRange = Self(
    message: "The speed must be between \(SpeedRange.minimum) and \(SpeedRange.maximum) km/h.")
}

/// Today's walk so far, with the sentence that says it.
public struct TodayWalk: Equatable, Sendable {
  public let totals: WalkTotals
  public let sentence: String
}

/// The belt commands for a caller that sees no popover (Shortcuts, Spotlight, Siri): each goes
/// through the `PadStore` and returns a sentence or throws a `WalkActionError`. `start`, `setSpeed`
/// and `today` act on a fresh `/status` only; `stop` reads nothing first.
@MainActor
public final class WalkActions {
  private let store: PadStore
  private let locale: Locale

  public init(store: PadStore, locale: Locale = .current) {
    self.store = store
    self.locale = locale
  }

  /// The speed a start asks for: the one given, else the start speed. Out of range is refused,
  /// not clamped: a misheard 45 must not become 6.
  public func startSpeed(for kmh: Double?) throws -> Double {
    try checked(kmh ?? store.startSpeed)
  }

  /// "3.0 km/h".
  public func describe(speed kmh: Double) -> String {
    "\(PadFormat.speed(kmh, locale: locale)) km/h"
  }

  public func start(speedKmh: Double? = nil) async throws -> String {
    let speed = try startSpeed(for: speedKmh)
    let (status, overtaken) = try await freshStatus()
    switch PadPhase(status: status) {
    case .standby: break
    case .starting, .active, .stopping: throw WalkActionError.alreadyMoving
    case let other: throw refusal(other)
    }
    guard !overtaken else { throw WalkActionError.superseded }
    try check(await store.sendStart(speed))
    return "Started the belt at \(describe(speed: speed))."
  }

  public func stop() async throws -> String {
    guard let result = await store.sendStop() else { throw refusal(.unconfigured) }
    if case .failure(PadError.http(status: 504, _)) = result {
      throw WalkActionError.stopUnconfirmed
    }
    try check(result)
    return "The belt is stopped."
  }

  public func setSpeed(_ kmh: Double) async throws -> String {
    let speed = try checked(kmh)
    let (status, overtaken) = try await freshStatus()
    switch PadPhase(status: status) {
    case .active: break
    case .standby, .starting, .stopping: throw WalkActionError.notWalking
    case let other: throw refusal(other)
    }
    guard !overtaken else { throw WalkActionError.superseded }
    // `sendSpeed` would queue it behind a speed in flight and still send it after the refusal.
    guard store.command == nil else { throw WalkActionError.busy }
    try check(await store.sendSpeed(speed))
    return "Set the belt to \(describe(speed: speed))."
  }

  public func today() async throws -> TodayWalk {
    let totals = WalkTotals(today: try await freshStatus().status)
    let distance = PadFormat.distance(totals.distanceM, locale: locale)
    let time = PadFormat.duration(totals.durationS)
    let steps = PadFormat.steps(totals.steps, locale: locale)
    return TodayWalk(totals: totals, sentence: "Today: \(distance) in \(time), \(steps) steps.")
  }

  private func checked(_ kmh: Double) throws -> Double {
    guard (SpeedRange.minimum...SpeedRange.maximum).contains(kmh) else {
      throw WalkActionError.speedOutOfRange
    }
    return SpeedRange.clamp(kmh)
  }

  private func freshStatus() async throws -> (status: Status, overtaken: Bool) {
    let (result, overtaken) = await store.freshRead()
    switch result {
    case .success(let status): return (status, overtaken)
    case .failure(let error): throw sentence(for: error)
    case nil: throw store.client == nil ? refusal(.unconfigured) : WalkActionError.noAnswer
    }
  }

  /// nil: the store held the command back, because another one runs.
  private func check(_ result: Result<Void, any Error>?) throws {
    switch result {
    case .success: return
    case .failure(let error): throw sentence(for: error)
    case nil: throw WalkActionError.busy
    }
  }

  private func sentence(for error: any Error) -> WalkActionError {
    if PadPhase.isCancellation(error) { return .superseded }
    if case PadError.http(status: 401, _) = error {
      return refusal(store.phase.isRefusal ? store.phase : .unauthorized)
    }
    if error is URLError { return .noAnswer }
    return WalkActionError(message: store.phase.advice ?? PadPhase.describe(error))
  }

  /// A phase that rules a command out: what is wrong and what helps.
  private func refusal(_ phase: PadPhase) -> WalkActionError {
    WalkActionError(message: phase.advice ?? phase.title)
  }
}
