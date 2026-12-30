import Foundation
import Testing

@testable import PadKit

/// The belt commands Shortcuts, Spotlight and Siri send.
@MainActor
@Suite struct WalkActionsTests {
  let host = ScriptedHost()
  let base = URL(string: "http://127.0.0.1:7706")

  private func make() throws -> (PadStore, WalkActions) {
    let store = PadStore(client: PadClient(baseURL: try #require(base), transport: host))
    return (store, WalkActions(store: store, locale: Locale(identifier: "en_US")))
  }

  private func refused(_ action: () async throws -> some Sendable) async -> String? {
    do {
      _ = try await action()
      return nil
    } catch {
      return (error as? WalkActionError)?.message
    }
  }

  @Test(arguments: ["status-active", "status-stopping"])
  func startOnAMovingBeltSendsNothing(fixture: String) async throws {
    let (_, actions) = try make()
    host.answer(.fixture(fixture))
    #expect(await refused { try await actions.start() } == "The belt is already moving.")
    #expect(host.writes.isEmpty)
  }

  @Test func startOnAStandingBeltSendsTheStartSpeed() async throws {
    let (_, actions) = try make()
    #expect(try await actions.start() == "Started the belt at 3.0 km/h.")
    #expect(host.writes == ["/start"])
    #expect(host.writeBodies == [#"{"speed_kmh":3}"#])
  }

  @Test func stopReadsNothingFirstInANewStore() async throws {
    let (store, actions) = try make()
    host.holdWrites()
    let stop = Task { try await actions.stop() }
    for _ in 0..<10_000 where host.heldWrites == 0 { await Task.yield() }
    #expect(host.writes == ["/stop"] && host.statusReads == 0 && !store.phase.isMoving)
    host.release()
    #expect(try await stop.value == "The belt is stopped.")
  }

  @Test func stopIsSentAfterAConnectionLostInAWalk() async throws {
    let (store, actions) = try make()
    host.answer(.fixture("status-active"))
    await store.refresh()
    host.answer(.transport(.cannotConnectToHost))
    await store.refresh()
    let reads = host.statusReads
    host.holdWrites()
    let stop = Task { try await actions.stop() }
    for _ in 0..<10_000 where host.heldWrites == 0 { await Task.yield() }
    #expect(host.writes == ["/stop"] && host.statusReads == reads)
    host.release()
    _ = try await stop.value
  }

  @Test func anUnconfirmedStopSaysToUseTheRemote() async throws {
    let (_, actions) = try make()
    host.answerWrites(.failure(status: 504, body: #"{"error":"stop not confirmed"}"#))
    #expect(
      await refused { try await actions.stop() } == "Stop not confirmed. Use the pad's remote.")
  }

  @Test func speedOnAStandingBeltSendsNothing() async throws {
    let (_, actions) = try make()
    #expect(await refused { try await actions.setSpeed(4) } == "The belt is not walking.")
    #expect(host.writes.isEmpty)
  }

  @Test func speedOnAWalkingBeltIsSent() async throws {
    let (_, actions) = try make()
    host.answer(.fixture("status-active"))
    #expect(try await actions.setSpeed(4) == "Set the belt to 4.0 km/h.")
    #expect(host.writes == ["/speed"])
  }

  @Test func speedDuringASpeedInFlightIsRefusedAndNeverSent() async throws {
    let (store, actions) = try make()
    host.answer(.fixture("status-active"))
    await store.refresh()
    host.holdWrites()
    let inFlight = Task { await store.setSpeed(3.5) }
    for _ in 0..<10_000 where host.heldWrites == 0 { await Task.yield() }
    #expect(
      await refused { try await actions.setSpeed(4) } == "Another command is still running.")
    host.release()
    await inFlight.value
    #expect(host.writeBodies == [#"{"speed_kmh":3.5}"#])
  }

  @Test(arguments: [45, 6.1, 0.4, .nan])
  func aSpeedOutsideTheRangeIsRefused(kmh: Double) async throws {
    let (_, actions) = try make()
    host.answer(.fixture("status-active"))
    let message = "The speed must be between 0.5 and 6.0 km/h."
    #expect(await refused { try await actions.setSpeed(kmh) } == message)
    #expect(await refused { try await actions.start(speedKmh: kmh) } == message)
    #expect(host.writes.isEmpty && host.statusReads == 0)
  }

  @Test func anUnreachableHostIsSaidAndGetsNoCommand() async throws {
    let (_, actions) = try make()
    host.answer(.transport(.cannotConnectToHost))
    #expect(await refused { try await actions.start() } == "The host does not answer.")
    #expect(host.writes.isEmpty)
  }

  @Test func todayAddsTheOpenWalk() async throws {
    let (_, actions) = try make()
    host.answer(.fixture("status-current-session"))
    let status = try Fixtures.decode(Status.self, "status-current-session")
    let open = try #require(status.currentSession)
    let today = try await actions.today()
    #expect(today.totals.steps == status.today.steps + open.steps)
    #expect(today.totals.distanceM == status.today.distanceM + open.distanceM)
    #expect(today.sentence.hasPrefix("Today: "))
  }
}
