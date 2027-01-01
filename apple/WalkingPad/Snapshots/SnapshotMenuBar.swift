#if SNAPSHOT_HARNESS
  import PadKit
  import SwiftUI

  extension SnapshotRunner {
    /// The menu bar title as it draws for each choice of values, on a bar-coloured strip.
    func drawMenuBar(dark: Bool) async -> Int {
      struct Choice {
        let name: String
        let scenario: String
        let values: MenuBarValues
      }
      let choices = [
        Choice(name: "walking-all", scenario: "active", values: .all),
        Choice(name: "walking-steps", scenario: "active", values: .steps),
        Choice(name: "walking-none", scenario: "active", values: []),
        Choice(name: "idle-all", scenario: "standby", values: .all),
        Choice(name: "stop-failed", scenario: "stop-unconfirmed", values: .all),
      ]
      var failures = 0
      for choice in choices {
        guard let scenario = Self.scenarios.first(where: { $0.name == choice.scenario }) else {
          return 1
        }
        let store = await popoverStore(scenario)
        failures += await draw(
          AnyView(MenuBarStrip(store: store, values: choice.values)),
          name: "menubar-\(choice.name)",
          width: 560, height: 28, isPopover: true, dark: dark)
      }
      return failures
    }

  }

  /// The menu bar title, side by side with the neighbours a menu bar has, so the width reads.
  struct MenuBarStrip: View {
    let store: PadStore
    let values: MenuBarValues

    var body: some View {
      HStack(spacing: 4) {
        Spacer()
        MenuBarTitle(store: store, values: values)
        Image(systemName: "wifi").padding(.leading, 10).accessibilityHidden(true)
        Image(systemName: "battery.75percent").accessibilityHidden(true)
        Text("Sun 22 Nov 14:05").padding(.leading, 6)
      }
      .font(.system(size: 13))
      .padding(.horizontal, 10)
      .frame(width: 560, height: 28)
      .background(.bar)
    }
  }

#endif
