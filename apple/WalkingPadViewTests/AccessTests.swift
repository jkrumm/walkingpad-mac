import AppKit
import BasaltUITesting
import PadKit
import SwiftUI
import Testing

/// Every control a person can act on has a name for VoiceOver and an identifier for an agent, and
/// History keeps its place. The states are the snapshot harness's, drawn in real windows.
@Suite(.serialized) @MainActor struct AccessTests {
  private let runner = SnapshotRunner(output: URL(filePath: NSTemporaryDirectory()))

  @Test func popover() async throws {
    for scenario in SnapshotRunner.scenarios {
      let store = await runner.popoverStore(scenario)
      try await expectNamed(
        PopoverView(store: store), width: 320, height: 760, state: scenario.name)
    }
  }

  @Test func settings() async throws {
    let model = try #require(await runner.settingsModel())
    try await expectNamed(
      SettingsView(model: model, checksHotkeys: false), width: 460, height: 1100)
  }

  @Test func history() async throws {
    for scenario in runner.historyScenarios() {
      let history = try #require(await runner.historyStore(scenario))
      try await expectNamed(
        HistoryView(model: history), width: 560, height: 720, state: scenario.name)
    }
  }

  @Test func historyDetail() async throws {
    let data = SnapshotHistory()
    let walk = try #require(data.walks.first)
    // With the samples, and with a host that cannot give them.
    for routes in [data.detailRoute(for: walk), ["/sessions/\(walk.uuid)": .unreachable]] {
      let history = try #require(
        await runner.historyStore(runner.historyScenarios()[0], extraRoutes: routes))
      history.selected = history.sessions.first
      try await expectNamed(HistoryView(model: history), width: 560, height: 720)
    }
  }

  @Test func escapeReturnsToTheSameRow() async throws {
    let data = SnapshotHistory()
    let walk = data.walks[40]
    let history = try #require(
      await runner.historyStore(
        runner.historyScenarios()[0], extraRoutes: data.detailRoute(for: walk)))
    let hosted = HostedView(HistoryView(model: history), width: 560, height: 720)
    defer { hosted.close() }
    try await hosted.settle()
    let identifier = "history.walk.\(walk.uuid)"
    let row = try #require(element(identifier, in: hosted))
    scroll(hosted, to: row)
    try await hosted.settle()
    let place = history.listOffset
    #expect(place > 500, "the walk is not far down")
    #expect(isVisible(identifier, in: hosted))

    // A real click: the row is focusable, and one click still opens it.
    try click(try #require(element(identifier, in: hosted)), in: hosted)
    try await wait(in: hosted) { element("history.back", in: hosted) != nil }
    #expect(history.selected?.uuid == walk.uuid)
    #expect(element(identifier, in: hosted) == nil, "the hidden list is still read aloud")

    try key("\u{1b}", code: 53, in: hosted)
    try await wait(in: hosted) { history.selected == nil && hasFocus(identifier, in: hosted) }
    #expect(history.listOffset == place)
    #expect(isVisible(identifier, in: hosted))
    #expect(hasFocus(identifier, in: hosted))

    // Return opens the focused row, Command-[ goes back like Escape.
    try key("\r", code: 36, in: hosted)
    try await wait(in: hosted) { history.selected != nil }
    #expect(history.selected?.uuid == walk.uuid)
    try await wait(in: hosted) { element("history.back", in: hosted) != nil }
    try key("[", code: 33, modifiers: .command, in: hosted)
    try await wait(in: hosted) { history.selected == nil && hasFocus(identifier, in: hosted) }
    #expect(history.selected == nil)

    // The window closed and opened again.
    let reopened = HostedView(HistoryView(model: history), width: 560, height: 720)
    defer { reopened.close() }
    try await wait(in: reopened) { isVisible(identifier, in: reopened) }
    #expect(isVisible(identifier, in: reopened))
  }

  // MARK: - The tree

  private static let actionable: Set<NSAccessibility.Role> = [
    .button, .link, .checkBox, .radioButton, .popUpButton, .menuButton, .slider, .textField,
    .textArea, .comboBox, .incrementor, .disclosureTriangle,
  ]

  private func expectNamed(
    _ view: some View, width: CGFloat, height: CGFloat, state: String = "",
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    let hosted = HostedView(view, width: width, height: height)
    defer { hosted.close() }
    try await hosted.settle()
    let unnamed = try accessibilityFindings(in: hosted).filter { $0.problem == .unnamed }
    #expect(unnamed.isEmpty, "\(state) \(unnamed)", sourceLocation: sourceLocation)
    // The app's own identifiers only: SwiftUI hands an icon button its symbol's name.
    let anonymous = controls(in: hosted)
      .filter { control in
        let identifier = string("accessibilityIdentifier", of: control)
        return !["belt.", "history.", "settings."].contains { identifier.hasPrefix($0) }
      }
      .map {
        "\(string("accessibilityRole", of: $0)) \(string("accessibilityLabel", of: $0)) "
          + string("accessibilityIdentifier", of: $0)
      }
    #expect(
      anonymous.isEmpty, "\(state) no identifier: \(anonymous)", sourceLocation: sourceLocation)
  }

  private func elements(in hosted: HostedView, into controlsOnly: Bool = false) -> [NSObject] {
    var found: [NSObject] = []
    func walk(_ element: NSObject) {
      let role = NSAccessibility.Role(rawValue: string("accessibilityRole", of: element))
      // A scroll bar's parts are the system's.
      if role == .scrollBar { return }
      found.append(element)
      if controlsOnly, Self.actionable.contains(role) { return }
      let children = value("accessibilityChildren", of: element) as? [NSObject] ?? []
      children.forEach(walk)
    }
    if let content = hosted.window.contentView { walk(content) }
    return found
  }

  private func controls(in hosted: HostedView) -> [NSObject] {
    elements(in: hosted, into: true).filter {
      Self.actionable.contains(
        NSAccessibility.Role(rawValue: string("accessibilityRole", of: $0)))
    }
  }

  private func element(_ identifier: String, in hosted: HostedView) -> NSObject? {
    elements(in: hosted).first { string("accessibilityIdentifier", of: $0) == identifier }
  }

  private func value(_ key: String, of element: NSObject) -> Any? {
    element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) : nil
  }

  private func string(_ key: String, of element: NSObject) -> String {
    value(key, of: element) as? String ?? ""
  }

  private func frame(of element: NSObject) -> NSRect {
    (value("accessibilityFrame", of: element) as? NSValue)?.rectValue ?? .zero
  }

  private func hasFocus(_ identifier: String, in hosted: HostedView) -> Bool {
    guard let element = element(identifier, in: hosted) else { return false }
    return value("isAccessibilityFocused", of: element) as? Bool ?? false
  }

  // MARK: - The window

  private func scrollView(in view: NSView?) -> NSScrollView? {
    guard let view else { return nil }
    if let scroll = view as? NSScrollView { return scroll }
    return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
  }

  /// Puts the element in the middle of the list.
  private func scroll(_ hosted: HostedView, to element: NSObject) {
    guard let scroll = scrollView(in: hosted.window.contentView),
      let document = scroll.documentView
    else { return }
    let middle = document.convert(
      hosted.window.convertPoint(fromScreen: frame(of: element).origin), from: nil)
    scroll.contentView.scroll(to: NSPoint(x: 0, y: middle.y - scroll.contentView.bounds.height / 2))
    scroll.reflectScrolledClipView(scroll.contentView)
  }

  /// Wholly inside the window.
  private func isVisible(_ identifier: String, in hosted: HostedView) -> Bool {
    guard let element = element(identifier, in: hosted) else { return false }
    return hosted.window.frame.contains(frame(of: element))
  }

  private func click(_ element: NSObject, in hosted: HostedView) throws {
    let rect = frame(of: element)
    let point = hosted.window.convertPoint(fromScreen: NSPoint(x: rect.midX, y: rect.midY))
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try #require(
        NSEvent.mouseEvent(
          with: type, location: point, modifierFlags: [], timestamp: 0,
          windowNumber: hosted.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
          pressure: type == .leftMouseDown ? 1 : 0))
      hosted.window.sendEvent(event)
    }
  }

  /// A key as the window gets it: first as a shortcut, then for the focused view.
  private func key(
    _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [],
    in hosted: HostedView
  ) throws {
    let event = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
        windowNumber: hosted.window.windowNumber, context: nil, characters: characters,
        charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    if !hosted.window.performKeyEquivalent(with: event) { hosted.window.sendEvent(event) }
  }

  /// Until `done`, at most three seconds.
  private func wait(in hosted: HostedView, until done: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(3)
    repeat {
      try await hosted.settle(for: .milliseconds(50))
    } while !done() && clock.now < deadline
  }
}
