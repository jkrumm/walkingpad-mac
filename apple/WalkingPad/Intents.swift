import AppIntents
import PadKit

/// The four actions Shortcuts, Spotlight and Siri know. They only call `WalkActions`, which the
/// app hands to `AppDependencyManager` at launch, and run without bringing the app forward.
struct StartWalkIntent: AppIntent {
  static let title: LocalizedStringResource = "Start Walk"
  static let description = IntentDescription("Starts the belt after you confirm the speed.")
  static let supportedModes: IntentModes = .background
  static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

  @Parameter(title: "Speed (km/h)") var speed: Double?
  @Dependency private var actions: WalkActions

  static var parameterSummary: some ParameterSummary {
    Summary("Start walking at \(\.$speed) km/h")
  }

  @MainActor
  func perform() async throws -> some IntentResult & ProvidesDialog {
    let kmh = try actions.startSpeed(for: speed)
    // Throws without a yes, so nothing is sent.
    try await requestConfirmation(
      actionName: .start, dialog: "Start the belt at \(actions.describe(speed: kmh))?")
    let sentence = try await actions.start(speedKmh: kmh)
    return .result(dialog: "\(sentence)")
  }
}

/// Never asks and works on a locked Mac.
struct StopWalkIntent: AppIntent {
  static let title: LocalizedStringResource = "Stop Walk"
  static let description = IntentDescription("Stops the belt at once.")
  static let supportedModes: IntentModes = .background
  static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

  @Dependency private var actions: WalkActions

  @MainActor
  func perform() async throws -> some IntentResult & ProvidesDialog {
    let sentence = try await actions.stop()
    return .result(dialog: "\(sentence)")
  }
}

struct SetWalkingSpeedIntent: AppIntent {
  static let title: LocalizedStringResource = "Set Walking Speed"
  static let description = IntentDescription("Changes the speed of the walking belt.")
  static let supportedModes: IntentModes = .background
  static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

  @Parameter(title: "Speed (km/h)") var speed: Double
  @Dependency private var actions: WalkActions

  static var parameterSummary: some ParameterSummary {
    Summary("Set the walking speed to \(\.$speed) km/h")
  }

  @MainActor
  func perform() async throws -> some IntentResult & ProvidesDialog {
    let sentence = try await actions.setSpeed(speed)
    return .result(dialog: "\(sentence)")
  }
}

/// Today's totals as a value a shortcut can pick apart.
struct TodayWalkEntity: TransientAppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Today's Walk"

  @Property(title: "Distance") var distance: Measurement<UnitLength>
  @Property(title: "Time") var time: Measurement<UnitDuration>
  @Property(title: "Steps") var steps: Int

  var sentence = ""
  var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(sentence)") }

  init() {
    distance = Measurement(value: 0, unit: .meters)
    time = Measurement(value: 0, unit: .seconds)
    steps = 0
  }

  init(_ today: TodayWalk) {
    self.init()
    distance = Measurement(value: today.totals.distanceM, unit: .meters)
    time = Measurement(value: Double(today.totals.durationS), unit: .seconds)
    steps = today.totals.steps
    sentence = today.sentence
  }
}

struct GetTodaysWalkIntent: AppIntent {
  static let title: LocalizedStringResource = "Get Today's Walk"
  static let description = IntentDescription("Today's distance, time and steps.")
  static let supportedModes: IntentModes = .background

  @Dependency private var actions: WalkActions

  @MainActor
  func perform() async throws -> some IntentResult & ReturnsValue<TodayWalkEntity> & ProvidesDialog
  {
    let today = try await actions.today()
    return .result(value: TodayWalkEntity(today), dialog: "\(today.sentence)")
  }
}

/// One phrase each, so Spotlight and Siri find the actions without a shortcut being built.
struct WalkShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: StartWalkIntent(), phrases: ["Start a walk with \(.applicationName)"],
      shortTitle: "Start Walk", systemImageName: "figure.walk")
    AppShortcut(
      intent: StopWalkIntent(), phrases: ["Stop the walk with \(.applicationName)"],
      shortTitle: "Stop Walk", systemImageName: "stop.fill")
    AppShortcut(
      intent: SetWalkingSpeedIntent(), phrases: ["Set the \(.applicationName) speed"],
      shortTitle: "Set Walking Speed", systemImageName: "speedometer")
    AppShortcut(
      intent: GetTodaysWalkIntent(), phrases: ["Get today's walk from \(.applicationName)"],
      shortTitle: "Today's Walk", systemImageName: "chart.bar")
  }
}
