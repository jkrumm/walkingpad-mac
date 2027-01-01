import Foundation

/// The numbers the menu bar title can show. The user picks any of them in Settings.
public struct MenuBarValues: OptionSet, Hashable, Sendable {
  public let rawValue: Int

  public init(rawValue: Int) {
    self.rawValue = rawValue
  }

  public static let speed = MenuBarValues(rawValue: 1)
  public static let time = MenuBarValues(rawValue: 2)
  public static let distance = MenuBarValues(rawValue: 4)
  public static let steps = MenuBarValues(rawValue: 8)

  public static let all: MenuBarValues = [.speed, .time, .distance, .steps]
}
