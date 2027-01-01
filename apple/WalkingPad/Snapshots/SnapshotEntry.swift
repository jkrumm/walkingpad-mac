#if SNAPSHOT_HARNESS
  import BasaltUITesting

  /// The entry point of the snapshot build: `WalkingPadSnapshots --ui-snapshot <dir>` draws the popover
  /// in every state, the Settings window and the History window, light and dark, and exits 0, or 1 when
  /// an image failed. `SNAP_LIVE_URL` adds the popover against a running host (GET /status only).
  @main
  enum SnapshotEntry {
    static func main() {
      let isSnapshotRun = SnapshotCommand.run { await SnapshotRunner(output: $0).run() }
      if !isSnapshotRun { WalkingPadApp.main() }
    }
  }
#endif
