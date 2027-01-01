import AppIntents
import BasaltApp
import PadKit
import SwiftUI

/// The menu bar item with its popover, and the History and Settings windows; the app has a Dock icon
/// while one of the two is open (`WindowCoordinator`). A Window scene, not the Settings
/// scene: an accessory app cannot bring the Settings scene forward reliably (ntfy-mac's AGENTS.md).
#if !SNAPSHOT_HARNESS
  @main
#endif
struct WalkingPadApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

  var body: some Scene {
    MenuBarExtra {
      PopoverView(store: delegate.store)
        .environment(\.windows, delegate.windows)
    } label: {
      MenuBarLabel(store: delegate.store, settings: delegate.settings)
        .modifier(WindowOpener(windows: delegate.windows))
    }
    .menuBarExtraStyle(.window)

    Window("WalkingPad History", id: HistoryView.windowID) {
      HistoryView(model: delegate.history)
        .environment(\.windows, delegate.windows)
    }
    .defaultSize(width: 560, height: 700)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)

    Window("WalkingPad Settings", id: SettingsView.windowID) {
      SettingsView(model: delegate.settings)
        .environment(\.windows, delegate.windows)
    }
    .windowResizability(.contentSize)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
  }
}

/// Hands `openWindow`, which only a view has, to the coordinator. On the menu bar label, the one view
/// that is there from the start.
private struct WindowOpener: ViewModifier {
  let windows: WindowCoordinator
  @Environment(\.openWindow) private var openWindow

  func body(content: Content) -> some View {
    content.onAppear { windows.install(openWindow) }
  }
}

/// Builds the store, the settings and the hotkeys once, from the real adapters, and starts polling.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let store: PadStore
  let settings: SettingsModel
  let history: HistoryStore
  let windows = WindowCoordinator()
  private var polling: Task<Void, Never>?
  private var hotkeys: HotkeyListener?
  private var updater: AppUpdater?

  override init() {
    let preferences = HostPreferences(defaults: .standard)
    store = PadStore(client: nil, startSpeed: preferences.startSpeed)
    settings = SettingsModel(
      store: store, preferences: preferences, tokens: KeychainTokenStore(),
      loginItem: SMAppServiceLoginItem())
    history = HistoryStore(client: { [store] in store.client }, defaults: .standard)
    super.init()
    // Both before launch ends: an intent that starts the app runs against the saved host.
    settings.connectSaved()
    let actions = WalkActions(store: store)
    AppDependencyManager.shared.add(dependency: actions)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let store = store
    let workspace = NSWorkspace.shared.notificationCenter
    workspace.addObserver(
      self, selector: #selector(screensDidSleep),
      name: NSWorkspace.screensDidSleepNotification, object: nil)
    workspace.addObserver(
      self, selector: #selector(screensDidWake),
      name: NSWorkspace.screensDidWakeNotification, object: nil)
    // The app starts at login, which can happen behind a dark display: no notice is due then.
    store.setDisplayDark(CGDisplayIsAsleep(CGMainDisplayID()) != 0)
    polling = Task { await store.run() }
    hotkeys = HotkeyListener(store: store)
    updater = AppUpdater(
      feed: { [access = settings.access] in access.updateFeed },
      canRelaunch: { await store.canRelaunch() })
    updater?.start()
  }

  @objc private func screensDidSleep() {
    store.setDisplayDark(true)
  }

  @objc private func screensDidWake() {
    store.setDisplayDark(false)
  }
}
