import Foundation
import Testing

@testable import PadKit

/// When an update may restart the app.
@MainActor
@Suite struct PadStoreRelaunchTests {
  let host = ScriptedHost()

  private func store() throws -> PadStore {
    let base = try #require(URL(string: "http://127.0.0.1:7706"))
    return PadStore(client: PadClient(baseURL: base, transport: host))
  }

  @Test func aStandingBeltAllowsIt() async throws {
    let store = try store()
    host.answer(.fixture("status-standby"))
    #expect(await store.canRelaunch())
  }

  @Test func aBeltStartedSinceTheLastPollRefusesIt() async throws {
    let store = try store()
    host.answer(.fixture("status-standby"))
    await store.refresh()
    host.answer(.fixture("status-active"))
    #expect(await !store.canRelaunch())
  }

  @Test func aDarkDisplayRefusesItWithoutAsking() async throws {
    let store = try store()
    host.answer(.fixture("status-standby"))
    store.setDisplayDark(true)
    #expect(await !store.canRelaunch())
    #expect(host.statusReads == 0)
  }

  @Test func noHostRefusesIt() async {
    let store = PadStore(client: nil)
    #expect(await !store.canRelaunch())
  }
}
