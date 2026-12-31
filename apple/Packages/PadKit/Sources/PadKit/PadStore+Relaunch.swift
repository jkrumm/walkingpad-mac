import Foundation

extension PadStore {

  /// An update restarts the app, which takes the Stop hotkey away for a moment: only when a
  /// `/status` asked now shows the belt cannot be moving. Never behind a dark display, where the
  /// shown state is old and the restarted app would ask nothing until it lights up.
  public func canRelaunch() async -> Bool {
    guard !displayIsDark, client != nil else { return false }
    let (fresh, overtaken) = await freshRead()
    guard !overtaken, case .success = fresh else { return false }
    return !displayIsDark && !canStop && phase != .beltUnknown
  }
}
