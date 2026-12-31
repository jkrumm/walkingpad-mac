import Foundation
import Observation

/// Where the host's bearer token is kept.
public protocol TokenStore {
  func read() throws -> String?
  func save(_ token: String) throws
  func delete() throws
}

/// The host's URL and token as the store uses them, and the token field Settings edits. The
/// Keychain can refuse a read (a rebuilt binary it does not trust yet), so an unreadable token is
/// read again: when the host first answers 401, when the popover or Settings opens and on Connect.
/// Never by polling, and an unreadable token is never deleted.
@MainActor
@Observable
public final class HostAccess {
  /// The token field; empty while the stored token is unreadable and nothing was typed.
  public var token = ""
  /// Why the stored token could not be read; nil once it is known.
  public private(set) var readError: String?
  /// The token the store sends.
  public private(set) var savedToken = ""

  @ObservationIgnored private let store: PadStore
  @ObservationIgnored private let tokens: any TokenStore
  @ObservationIgnored private let transport: any HTTPTransport
  @ObservationIgnored private var url: URL?

  public init(
    store: PadStore, tokens: any TokenStore, transport: any HTTPTransport = URLSession.shared
  ) {
    self.store = store
    self.tokens = tokens
    self.transport = transport
    do {
      savedToken = try tokens.read() ?? ""
      token = savedToken
    } catch {
      note(error)
    }
    store.tokenRetry = { [weak self] in self?.reread() }
  }

  /// The token field differs from what the store sends.
  public var hasTokenChanges: Bool { token != savedToken }

  /// The update feed of the saved host; nil without a host or a readable token.
  public var updateFeed: UpdateFeed? { UpdateFeed(host: url, token: savedToken) }

  /// Points the store at the host, or leaves it unconfigured.
  public func connect(to url: URL?) {
    self.url = url
    store.configure(client)
  }

  /// Reads an unreadable token again; the client that carries it when the read works.
  func reread() -> PadClient? {
    guard readError != nil else { return nil }
    do {
      let stored = try tokens.read() ?? ""
      savedToken = stored
      if token.isEmpty { token = stored }
      forgetError()
      return client
    } catch {
      note(error)
      return nil
    }
  }

  /// Stores the token field; an empty one deletes, unless the stored token is unknown.
  public func saveToken() throws {
    if !token.isEmpty {
      try tokens.save(token)
      forgetError()
    } else if readError == nil {
      try tokens.delete()
    }
    savedToken = token
  }

  private var client: PadClient? {
    url.map { PadClient(baseURL: $0, token: savedToken, transport: transport) }
  }

  private func note(_ error: any Error) {
    readError = "The stored token could not be read: \(error.localizedDescription)"
    store.tokenReadError = readError
  }

  private func forgetError() {
    readError = nil
    store.tokenReadError = nil
  }
}
