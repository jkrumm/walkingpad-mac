import Foundation
import Testing

@testable import PadKit

/// Stop whenever the belt may move, and a failed start or stop that is seen.
@MainActor
@Suite struct PadStoreStopTests {
  let host = ScriptedHost()
  let base = URL(string: "http://127.0.0.1:7706")

  private func store() throws -> PadStore {
    PadStore(client: PadClient(baseURL: try #require(base), transport: host))
  }

  /// Lets the store's tasks run until `done` holds.
  private func settle(_ done: () -> Bool) async {
    for _ in 0..<10_000 where !done() { await Task.yield() }
  }

  private nonisolated static let lost = ScriptedHost.Answer.transport(.cannotConnectToHost)
  private nonisolated static let unconfirmed = ScriptedHost.Answer.failure(
    status: 504, body: #"{"error":"stop not confirmed, use the pad's remote"}"#)

  @Test func aStopDuringAStartIsSentAndTheStartsLateReturnChangesNothing() async throws {
    let store = try store()
    await store.refresh()
    host.holdWrites()
    host.answerWrites(.failure(status: 409, body: #"{"error":"cancelled by a stop"}"#))
    let start = Task { await store.start() }
    await settle { host.heldWrites == 1 }

    host.answerWrites(.fixture("ok"))
    let stop = Task { await store.stop() }
    await settle { host.heldWrites == 2 }
    #expect(host.writes == ["/start", "/stop"])

    host.releaseFirstWrite()
    await start.value
    #expect(store.command == .stop)
    #expect(store.commandError == nil && store.unseenFailure == nil)

    host.release()
    await stop.value
    #expect(store.command == nil && store.commandError == nil)
  }

  @Test func aStopDropsTheQueuedSpeed() async throws {
    let store = try store()
    host.answer(.fixture("status-active"))
    await store.refresh()
    host.holdWrites()
    let first = Task { await store.changeSpeed(by: 1) }
    await settle { host.heldWrites == 1 }
    await store.changeSpeed(by: 1)
    let stop = Task { await store.stop() }
    await settle { host.heldWrites == 2 }
    #expect(store.speedTarget == nil)
    host.release()
    await first.value
    await stop.value
    #expect(host.writes == ["/speed", "/stop"])
  }

  @Test func toggleStopsABeltThatStartedSinceTheLastPoll() async throws {
    let store = try store()
    await store.refresh()
    host.answer(.fixture("status-active"))
    await store.toggle()
    #expect(host.writes == ["/stop"])
  }

  @Test(arguments: [lost, .fixture("status-unknown"), .fixture("status-disconnected")])
  func toggleSendsNothingWhenTheBeltCannotBeRead(answer: ScriptedHost.Answer) async throws {
    let store = try store()
    await store.refresh()
    host.answer(answer)
    await store.toggle()
    #expect(host.writes.isEmpty)
    #expect(store.unseenFailure == .start && store.commandError != nil)
    let title = MenuBarContent(
      phase: store.phase, status: store.status, speed: 0, failure: store.unseenFailure)
    #expect(title.text == "Start failed")
  }

  @Test func toggleStopsAMovingBeltWithoutReadingFirst() async throws {
    let store = try store()
    host.answer(.fixture("status-active"))
    await store.refresh()
    host.answer(Self.lost)
    await store.toggle()
    #expect(host.writes == ["/stop"])
  }

  @Test(arguments: [
    unconfirmed, .failure(status: 503, body: #"{"error":"ble controller not connected"}"#),
  ])
  func aFailedStopWarnsInTheMenuBar(answer: ScriptedHost.Answer) async throws {
    let store = try store()
    host.answer(.fixture("status-active"))
    await store.refresh()
    host.answerWrites(answer)
    await store.stop()
    let title = MenuBarContent(
      phase: store.phase, status: store.status, speed: 4.5, failure: store.unseenFailure)
    #expect(title.symbol == "exclamationmark.triangle.fill" && title.text == "Stop failed")
    store.setPopoverOpen(true)
    #expect(store.unseenFailure == nil && store.commandError != nil)
  }

  @Test func aSuccessfulCommandClearsTheWarning() async throws {
    let store = try store()
    host.answer(.fixture("status-active"))
    await store.refresh()
    host.answerWrites(Self.unconfirmed)
    await store.stop()
    host.answerWrites(.fixture("ok"))
    await store.stop()
    #expect(store.unseenFailure == nil && store.commandError == nil)
  }

  @Test(arguments: ["status-stopping", "status-stopped"])
  func anUnconfirmedStopIsSaidUntilTheBeltIsSeenStopping(seen: String) async throws {
    let store = try store()
    host.answer(.fixture("status-active"))
    await store.refresh()
    host.answerWrites(Self.unconfirmed)
    await store.stop()
    let text = "Stop not confirmed. Use the pad's remote."
    #expect(store.commandError == text && store.canStop, "outlives the refresh after the command")
    host.answer(.fixture(seen))
    await store.refresh()
    #expect(store.commandError == nil)
  }

  @Test(arguments: [lost, .fixture("status-disconnected")])
  func stopStaysWhenTheConnectionDropsDuringAWalk(answer: ScriptedHost.Answer) async throws {
    let store = try store()
    host.answer(.fixture("status-active"))
    await store.refresh()
    host.answer(answer)
    await store.refresh()
    #expect(store.canStop && !store.canStart && !store.canChangeSpeed)
    #expect(store.lostWhileMoving && store.lastReading?.speedKmh == 4.5)
    await store.stop()
    #expect(host.writes == ["/stop"])
  }

  @Test func theRecordingWarningSpeaksOfTheLastWalkOnceTheBeltStands() async throws {
    let store = try store()
    host.answer(.fixture("status-not-recording"))
    await store.refresh()
    #expect(store.recordingWarning == "This walk is not being recorded: the disk is full.")

    let standing = try #require(
      String(data: Fixtures.data("status-not-recording"), encoding: .utf8)
    )
    .replacingOccurrences(of: #""belt_state": "active""#, with: #""belt_state": "stopped""#)
    host.answer(.failure(status: 200, body: standing))
    await store.refresh()
    #expect(store.recordingWarning == "The last walk was not fully recorded: the disk is full.")
  }

  @Test(arguments: ["status-unknown", "status-no-frame"])
  func anUnknownBeltStateIsItsOwnPhaseWithStopWhileItMayMove(fixture: String) async throws {
    let store = try store()
    host.answer(.fixture(fixture))
    await store.refresh()
    #expect(store.phase == .beltUnknown && !store.canStart)

    host.answer(.fixture("status-active"))
    await store.refresh()
    host.answer(.fixture(fixture))
    await store.refresh()
    #expect(store.phase == .beltUnknown && store.canStop && !store.canStart)
    #expect(!store.canChangeSpeed && store.lastReading?.speedKmh == 4.5)

    host.answer(.fixture("status-standby"))
    await store.refresh()
    host.answer(.fixture(fixture))
    await store.refresh()
    #expect(store.phase == .beltUnknown && !store.canStart && !store.canStop)
    let title = MenuBarContent(phase: store.phase, status: store.status, speed: 0)
    #expect(title.symbol == "antenna.radiowaves.left.and.right.slash" && title.text == nil)

    store.configure(PadClient(baseURL: try #require(base), transport: host))
    await store.refresh()
    #expect(store.phase == .beltUnknown && store.lastReading == nil)
  }
}
