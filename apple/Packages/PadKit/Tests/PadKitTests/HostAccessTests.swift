import Foundation
import Synchronization
import Testing

@testable import PadKit

/// A Keychain that refuses the first `failures` reads.
private final class ScriptedTokens: TokenStore, Sendable {
  private struct State {
    var failures: Int
    var stored: String?
    var reads = 0
    var refusesSave = false
  }

  private struct Refused: LocalizedError {
    var errorDescription: String? { "denied" }
  }

  private let state: Mutex<State>

  init(failures: Int, stored: String? = "secret") {
    state = Mutex(State(failures: failures, stored: stored))
  }

  var reads: Int { state.withLock { $0.reads } }
  var stored: String? { state.withLock { $0.stored } }

  func read() throws -> String? {
    try state.withLock { state in
      state.reads += 1
      if state.failures > 0 {
        state.failures -= 1
        throw Refused()
      }
      return state.stored
    }
  }

  func refuseSave() { state.withLock { $0.refusesSave = true } }

  func save(_ token: String) throws {
    try state.withLock { state in
      if state.refusesSave { throw Refused() }
      state.stored = token
    }
  }
  func delete() throws { state.withLock { $0.stored = nil } }
}

/// The `Authorization` header of every request, in order; `/status` answers 401 without one.
private final class TokenHost: HTTPTransport, Sendable {
  private let headers = Mutex<[String?]>([])

  var sent: [String?] { headers.withLock { $0 } }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let header = request.value(forHTTPHeaderField: "Authorization")
    headers.withLock { $0.append(header) }
    let url = try #require(request.url)
    let data = header == nil ? Data("{}".utf8) : try Fixtures.data("status-standby")
    let response = try #require(
      HTTPURLResponse(
        url: url, statusCode: header == nil ? 401 : 200, httpVersion: nil, headerFields: nil))
    return (data, response)
  }
}

@MainActor @Suite struct HostAccessTests {
  private let host = TokenHost()
  private let store = PadStore(client: nil)
  private let unreadable = "The stored token could not be read: denied"

  private func access(_ tokens: ScriptedTokens) throws -> HostAccess {
    let access = HostAccess(store: store, tokens: tokens, transport: host)
    access.connect(to: URL(string: "http://127.0.0.1:7706"))
    return access
  }

  @Test func theFirst401ReadsAgainAndTheNextRequestCarriesTheToken() async throws {
    let access = try access(ScriptedTokens(failures: 1))
    #expect(access.readError == unreadable)

    await store.refresh()
    await store.refresh()

    #expect(host.sent == [nil, "Bearer secret"])
    #expect(store.phase == .standby)
    #expect(access.token == "secret")
    #expect(access.readError == nil)
    #expect(!access.hasTokenChanges)
  }

  @Test func repeated401AnswersReadNothingMore() async throws {
    let tokens = ScriptedTokens(failures: .max)
    let access = try access(tokens)
    defer { withExtendedLifetime(access) {} }

    for _ in 0..<3 { await store.refresh() }

    // Once at launch, once when the answer first turned into a 401.
    #expect(tokens.reads == 2)
    #expect(store.phase == .tokenUnreadable(unreadable))
    #expect(store.phase.advice == unreadable)
  }

  @Test func openingThePopoverReadsAgain() async throws {
    let tokens = ScriptedTokens(failures: 2)
    let access = try access(tokens)
    defer { withExtendedLifetime(access) {} }
    await store.refresh()

    store.setPopoverOpen(true)
    await store.refresh()

    #expect(tokens.reads == 3)
    #expect(store.phase == .standby)
  }

  @Test func aTokenReadOnConnectReachesTheStoreThoughTheSaveFails() async throws {
    let tokens = ScriptedTokens(failures: 1)
    let access = try access(tokens)
    tokens.refuseSave()

    store.retryToken()
    #expect(throws: (any Error).self) { try access.saveToken() }
    await store.refresh()

    #expect(host.sent == ["Bearer secret"])
  }

  @Test func aTypedTokenIsKeptWhenTheStoredOneReads() throws {
    let access = try access(ScriptedTokens(failures: 1))
    access.token = "typed"

    store.retryToken()

    #expect(access.token == "typed")
    #expect(access.hasTokenChanges)
  }

  @Test func anUnreadableTokenIsNeverDeleted() throws {
    let tokens = ScriptedTokens(failures: .max)
    let access = try access(tokens)

    store.retryToken()
    try access.saveToken()

    #expect(tokens.stored == "secret")
  }

  @Test func aTokenTheUserDeletesIsDeleted() throws {
    let tokens = ScriptedTokens(failures: 1)
    let access = try access(tokens)
    store.retryToken()

    access.token = ""
    try access.saveToken()

    #expect(tokens.stored == nil)
    #expect(access.savedToken == "")
  }
}
