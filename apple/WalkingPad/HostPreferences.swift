import BasaltApp
import Foundation
import PadKit

/// The host URL and the default start speed, in UserDefaults. `-hostURL <url>` on the command line
/// overrides the stored URL for one run (UserDefaults' argument domain).
struct HostPreferences {
  private enum Key {
    static let hostURL = "hostURL"
    static let startSpeed = "startSpeed"
    static let menuBarValues = "menuBarValues"
  }

  let defaults: UserDefaults

  var hostURL: String {
    get { defaults.string(forKey: Key.hostURL) ?? "" }
    nonmutating set { defaults.set(newValue, forKey: Key.hostURL) }
  }

  var startSpeed: Double {
    get {
      let stored = defaults.double(forKey: Key.startSpeed)
      return stored == 0 ? SpeedRange.defaultStartSpeed : SpeedRange.clamp(stored)
    }
    nonmutating set { defaults.set(newValue, forKey: Key.startSpeed) }
  }

  /// What the menu bar title shows; every value until the user turns one off. An empty choice is
  /// stored as 0 and stays empty.
  var menuBarValues: MenuBarValues {
    get { (defaults.object(forKey: Key.menuBarValues) as? Int).map(MenuBarValues.init) ?? .all }
    nonmutating set { defaults.set(newValue.rawValue, forKey: Key.menuBarValues) }
  }
}

/// The token as a generic password in the login Keychain.
struct KeychainTokenStore: TokenStore {
  /// Where installed apps have the token: changing either name loses it.
  static let service = "com.jkrumm.walkingpad.client"
  static let account = "host-token"

  private let item = KeychainItem(service: service, account: account)

  func read() throws -> String? { try item.read() }
  func save(_ token: String) throws { try item.save(token) }
  func delete() throws { try item.delete() }
}
