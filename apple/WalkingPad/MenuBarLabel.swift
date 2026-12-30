import PadKit
import SwiftUI

/// The menu bar item: a symbol for the state and the values Settings chose, while walking or idle.
/// A MenuBarExtra label draws only Image and Text.
struct MenuBarLabel: View {
  let store: PadStore
  let settings: SettingsModel

  var body: some View {
    MenuBarTitle(store: store, values: settings.menuBarValues)
  }
}

/// What the item draws for a choice of values; the snapshot harness draws it too.
struct MenuBarTitle: View {
  let store: PadStore
  let values: MenuBarValues

  var body: some View {
    let content = MenuBarContent(
      phase: store.phase, status: store.status, speed: store.displayedSpeed, values: values,
      failure: store.unseenFailure)
    Image(systemName: content.symbol)
    if let text = content.text {
      Text(text).monospacedDigit()
    }
  }
}
