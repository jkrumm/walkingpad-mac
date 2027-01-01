#if SNAPSHOT_HARNESS
  import AppKit
  import SwiftUI

  /// The entry point of the snapshot build: `WalkingPad --ui-snapshot <dir>` draws the popover in
  /// every state, the Settings window and the History window, light and dark, and exits 0, or 1 when an image failed.
  /// `SNAP_LIVE_URL` adds the popover against a running host (GET /status only).
  @main
  enum SnapshotEntry {
    static func main() {
      let arguments = CommandLine.arguments
      guard let flag = arguments.firstIndex(of: "--ui-snapshot") else {
        WalkingPadApp.main()
        return
      }
      let next = arguments.index(after: flag)
      let output = URL(
        fileURLWithPath: next < arguments.endIndex ? arguments[next] : "apple/.snapshots",
        isDirectory: true)
      MainActor.assumeIsolated {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        Task { @MainActor in
          let failures = await SnapshotRunner(output: output).run()
          exit(failures == 0 ? 0 : 1)
        }
        application.run()
      }
    }
  }
#endif
