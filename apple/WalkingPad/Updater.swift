import Foundation
import OSLog
import PadKit
import Sparkle

/// Sparkle without a window: it takes each build the host publishes and restarts into it by
/// itself, once the belt cannot be moving. A Debug build never updates itself.
@MainActor
final class AppUpdater: NSObject, SPUUpdaterDelegate {
  private let feed: () -> UpdateFeed?
  private let canRelaunch: @MainActor () async -> Bool
  private var updater: SPUUpdater?
  private var install: Task<Void, Never>?
  private let log = Logger(subsystem: "com.jkrumm.walkingpad.client", category: "update")

  init(feed: @escaping () -> UpdateFeed?, canRelaunch: @escaping @MainActor () async -> Bool) {
    self.feed = feed
    self.canRelaunch = canRelaunch
  }

  /// Waits for a host and a token, which Settings may bring long after launch, then starts.
  func start() {
    #if !DEBUG
      Task {
        while feed() == nil {
          do { try await Task.sleep(for: .seconds(60)) } catch { return }
        }
        startUpdater()
      }
    #endif
  }

  /// Starts the hourly checks and runs one at once.
  private func startUpdater() {
    guard updater == nil, let current = feed() else { return }
    let next = SPUUpdater(
      hostBundle: .main, applicationBundle: .main,
      userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: nil), delegate: self)
    next.httpHeaders = current.headers
    do {
      try next.start()
      updater = next
      next.checkForUpdatesInBackground()
    } catch {
      log.error("updater did not start: \(error.localizedDescription, privacy: .public)")
    }
  }

  func feedURLString(for updater: SPUUpdater) -> String? {
    feed()?.url.absoluteString
  }

  /// The token may have changed since the last check.
  func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
    if let current = feed() { updater.httpHeaders = current.headers }
  }

  /// A menu bar app is never quit, so the install does not wait for that.
  func updater(
    _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
    immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
  ) -> Bool {
    log.info("update \(item.displayVersionString, privacy: .public) is ready")
    install?.cancel()
    install = Task { [canRelaunch] in
      while await !canRelaunch() {
        do { try await Task.sleep(for: .seconds(30)) } catch { return }
      }
      immediateInstallHandler()
    }
    return true
  }
}
