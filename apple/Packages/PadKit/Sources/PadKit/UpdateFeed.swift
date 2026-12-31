import Foundation

/// Where the app finds its own updates: the host it already talks to, with the same token. The
/// files are the host's `/app/` routes.
public struct UpdateFeed: Equatable, Sendable {
  public let url: URL
  public let headers: [String: String]

  public init?(host: URL?, token: String) {
    guard let host, !token.isEmpty else { return nil }
    url = host.appending(path: "app/appcast.xml")
    headers = ["Authorization": "Bearer \(token)"]
  }
}
