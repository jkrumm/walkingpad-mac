import Foundation
import Observation
import Synchronization
import Testing

@testable import PadKit

/// A clock the test moves.
private final class TestClock: Sendable {
  private let time = Mutex(Date(timeIntervalSince1970: 0))

  var now: Date { time.withLock { $0 } }

  func advance(_ seconds: TimeInterval) { time.withLock { $0 += seconds } }
}

/// The dark display, and what an old answer is still good for.
@MainActor
@Suite struct PadStoreDarkTests {
  let host = ScriptedHost()
  let base = URL(string: "http://127.0.0.1:7706")
  private let clock = TestClock()

  private func store(sleeper: RecordingSleeper = RecordingSleeper(limit: 1)) throws -> PadStore {
    let client = PadClient(baseURL: try #require(base), transport: host)
    return PadStore(
      client: client, sleep: { try await sleeper.sleep($0) }, now: { [clock] in clock.now })
  }

  private func settle(_ done: () -> Bool) async {
    for _ in 0..<10_000 where !done() { await Task.yield() }
  }

  @Test(arguments: ["status-standby", "status-active", "status-current-session"])
  func aDayInTheDarkAsksNothing(fixture: String) async throws {
    let day = 24
    let sleeper = RecordingSleeper(limit: day)
    let store = try store(sleeper: sleeper)
    host.answer(.fixture(fixture))
    await store.refresh()
    store.setDisplayDark(true)
    #expect(store.pollInterval == nil)
    let loop = Task { await store.run() }
    defer { loop.cancel() }
    await settle { sleeper.durations.count == day }
    #expect(sleeper.durations == Array(repeating: .seconds(3600), count: day))
    #expect(host.statusReads == 1)
  }

  @Test func theLightingDisplayAsksOnceAtOnce() async throws {
    let sleeper = RecordingSleeper(limit: 1)
    let store = try store(sleeper: sleeper)
    store.setDisplayDark(true)
    store.setDisplayDark(true)
    let loop = Task { await store.run() }
    defer { loop.cancel() }
    await settle { sleeper.durations.count == 1 }
    #expect(host.statusReads == 0)
    store.setDisplayDark(false)
    await settle { sleeper.durations.count == 2 }
    #expect(host.statusReads == 1)
    #expect(sleeper.durations.last == PollingPolicy.slow)
  }

  @Test func openingThePopoverInTheDarkAsks() async throws {
    let sleeper = RecordingSleeper(limit: 1)
    let store = try store(sleeper: sleeper)
    store.setDisplayDark(true)
    let loop = Task { await store.run() }
    defer { loop.cancel() }
    await settle { sleeper.durations.count == 1 }
    store.setPopoverOpen(true)
    await settle { sleeper.durations.count == 2 }
    #expect(host.statusReads == 1 && !store.displayIsDark)
  }

  /// Walking at 4.5 km/h when last seen, an hour ago.
  private func walkedAnHourAgo() async throws -> PadStore {
    let store = try store()
    host.answer(.fixture("status-active"))
    await store.refresh()
    clock.advance(3600)
    return store
  }

  private func active(speed: String) throws -> ScriptedHost.Answer {
    let json = try #require(String(bytes: Fixtures.data("status-active"), encoding: .utf8))
    return .body(json.replacingOccurrences(of: "4.5", with: speed))
  }

  @Test func slowerStepsFromTheFreshSpeed() async throws {
    let store = try await walkedAnHourAgo()
    host.answer(try active(speed: "2.0"))
    await store.changeSpeed(by: -1)
    #expect(host.writeBodies == [#"{"speed_kmh":1.5}"#])
  }

  @Test func aSetSpeedToABeltStoppedMeanwhileSendsNothing() async throws {
    let store = try await walkedAnHourAgo()
    host.answer(.fixture("status-standby"))
    await store.setSpeed(3)
    #expect(host.writes.isEmpty && store.phase == .standby)
  }

  @Test func aStartActsOnTheFreshAnswer() async throws {
    let store = try await walkedAnHourAgo()
    host.answer(.fixture("status-standby"))
    await store.start()
    #expect(host.writes == ["/start"])
  }

  @Test func aFailedReadSendsNothing() async throws {
    let store = try await walkedAnHourAgo()
    host.answer(.transport(.timedOut))
    await store.changeSpeed(by: -1)
    await store.start()
    #expect(host.writes.isEmpty)
  }

  @Test func aRecentAnswerIsNotReadAgain() async throws {
    let store = try store()
    host.answer(.fixture("status-active"))
    await store.refresh()
    clock.advance(PadStore.staleAfter)
    host.holdWrites()
    let change = Task { await store.changeSpeed(by: -1) }
    await settle { host.heldWrites == 1 }
    #expect(host.statusReads == 1)
    host.release()
    await change.value
  }

  @Test func aStopNeverWaitsForARead() async throws {
    let store = try await walkedAnHourAgo()
    host.holdStatus()
    host.holdWrites()
    let stop = Task { await store.stop() }
    await settle { host.heldWrites == 1 }
    #expect(host.writes == ["/stop"] && host.statusReads == 1)
    host.release()
    await stop.value
  }

  @Test func aStopOvertakesTheReadOfASpeedChange() async throws {
    let store = try await walkedAnHourAgo()
    host.holdStatus()
    let change = Task { await store.changeSpeed(by: -1) }
    await settle { host.heldStatus == 1 }
    host.holdWrites()
    let stop = Task { await store.stop() }
    await settle { host.heldWrites == 1 }
    host.release()
    await change.value
    await stop.value
    #expect(host.writes == ["/stop"])
  }

  @Test func aPressStillReadingWhenTheFirstIsSentAddsItsStep() async throws {
    let store = try await walkedAnHourAgo()
    host.holdStatus()
    let first = Task { await store.changeSpeed(by: -1) }
    await settle { host.heldStatus == 1 }
    let second = Task { await store.changeSpeed(by: -1) }
    await settle { host.heldStatus == 2 }
    host.releaseFirstStatus()
    // The first is sent and its closing read held, behind the second press's read.
    await settle { host.writes.count == 1 && store.command == nil && host.heldStatus == 2 }
    host.releaseFirstStatus()
    await settle { host.writes.count == 2 }
    host.release()
    await first.value
    await second.value
    #expect(host.writeBodies == [#"{"speed_kmh":4}"#, #"{"speed_kmh":3.5}"#])
  }

  /// How often a reader of `status` and `phase` is told of a change over the answers given.
  private func changes(_ store: PadStore, answers: [String]) async -> Int {
    let count = Mutex(0)
    for json in answers {
      withObservationTracking {
        _ = (store.status, store.phase)
      } onChange: {
        count.withLock { $0 += 1 }
      }
      host.answer(.body(json))
      await store.refresh()
    }
    return count.withLock { $0 }
  }

  @Test func onlyMoreThanANewTimeIsAChange() async throws {
    let json = try #require(String(bytes: Fixtures.data("status-active"), encoding: .utf8))
    let later = (10..<20).map {
      json.replacingOccurrences(of: "13:22:11Z", with: "13:22:\($0 + 2)Z")
    }
    let store = try store()
    host.answer(.body(json))
    await store.refresh()
    #expect(await changes(store, answers: later) == 0)
    let walked = json.replacingOccurrences(of: #""steps": 0"#, with: #""steps": 7"#)
    #expect(walked != json)
    #expect(await changes(store, answers: [walked]) == 1)
    #expect(store.status?.today.steps == 7)
  }
}
