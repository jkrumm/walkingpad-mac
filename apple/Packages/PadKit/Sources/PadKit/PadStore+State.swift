import Foundation

/// A belt command the popover or a hotkey sent. One runs at a time; only a stop replaces it.
public enum PadCommand: Equatable, Sendable {
  case start, stop, speed
}

/// The belt as the last answer that knew its state showed it.
public struct BeltReading: Equatable, Sendable {
  public let phase: PadPhase
  public let speedKmh: Double
}

// What the views read off the store's state: the shown speed, the warnings and which controls work.
extension PadStore {

  /// The speed to show: the one asked for until the belt reports it, else the belt's.
  public var displayedSpeed: Double {
    if let speedTarget { return speedTarget }
    return status?.speedKmh ?? 0
  }

  /// What the popover says while the host cannot write the walk; nil while it can. An idle host
  /// writes nothing, so once the belt stands the failure is the last walk's.
  public var recordingWarning: String? {
    guard let reason = status?.recordingError else { return nil }
    let lead =
      phase.isMoving || lostWhileMoving
      ? "This walk is not being recorded" : "The last walk was not fully recorded"
    return "\(lead): \(reason)."
  }

  /// The belt was moving when the pad or the host dropped out, or its state became unknown.
  public var lostWhileMoving: Bool {
    !phase.hasPad && lastReading?.phase.isMoving == true
  }

  public var canStart: Bool { !canStop && phase == .standby }
  /// Whenever the belt may move: it starts or walks, a command is in flight, a stop was not
  /// confirmed, or it was moving when the pad or the host dropped out.
  public var canStop: Bool {
    client != nil
      && (command != nil || stopUnconfirmed || phase == .starting || phase == .active
        || lostWhileMoving)
  }
  /// Speed changes queue behind each other, so a held hotkey ends at the last speed asked for.
  public var canChangeSpeed: Bool {
    phase == .active && (command == nil || command == .speed)
  }
}
