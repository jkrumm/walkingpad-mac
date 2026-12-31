/// How often the store asks `GET /status`: every second while the belt moves, a session is open or
/// the popover shows or the
/// belt's state is unknown, every ten seconds otherwise, and not at all without a host or while
/// the display is dark: nobody reads the answer then, and the host records the walk alone.
public enum PollingPolicy {
  public static let fast: Duration = .seconds(1)
  public static let slow: Duration = .seconds(10)

  /// nil: nothing to poll until the host is configured or the display is lit again.
  public static func interval(
    phase: PadPhase, sessionOpen: Bool, popoverOpen: Bool, displayIsDark: Bool = false
  ) -> Duration? {
    if phase == .unconfigured || displayIsDark { return nil }
    let urgent = phase.isMoving || phase == .beltUnknown || sessionOpen || popoverOpen
    return urgent ? fast : slow
  }
}
