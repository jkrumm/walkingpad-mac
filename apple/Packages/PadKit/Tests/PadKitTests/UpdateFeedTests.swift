import Foundation
import Testing

@testable import PadKit

struct UpdateFeedTests {
  @Test func feedSitsOnTheHostWithItsToken() throws {
    let host = try #require(URL(string: "https://host.example.com:8443/"))
    let feed = try #require(UpdateFeed(host: host, token: "abc"))
    #expect(feed.url.absoluteString == "https://host.example.com:8443/app/appcast.xml")
    #expect(feed.headers == ["Authorization": "Bearer abc"])
  }

  @Test func noFeedWithoutHostOrToken() {
    #expect(UpdateFeed(host: nil, token: "abc") == nil)
    #expect(UpdateFeed(host: URL(string: "https://host.example.com"), token: "") == nil)
  }
}
