import Foundation
import Synchronization
import Testing

@testable import PadKit

/// A host that answers by path from the golden files and records every request.
final class HistoryHost: HTTPTransport, Sendable {
  private struct State {
    var routes: [String: String] = [:]
    var failure: URLError.Code?
    var requests: [String] = []
    var holdFirstPage = false
    var holds: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  init(_ routes: [String: String]) { state.withLock { $0.routes = routes } }

  var requests: [String] { state.withLock { $0.requests } }
  func fail(_ code: URLError.Code) { state.withLock { $0.failure = code } }
  var held: Int { state.withLock { $0.holds.count } }

  /// The first page of `/sessions`, the one a reload asks for, waits until `release()`.
  func holdFirstPage() { state.withLock { $0.holdFirstPage = true } }

  func release() {
    let holds = state.withLock { state in
      state.holdFirstPage = false
      defer { state.holds = [] }
      return state.holds
    }
    for hold in holds { hold.resume() }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let path = url.path(percentEncoded: false)
    let firstPage = path == "/sessions" && url.query()?.contains("before=") != true
    let (failure, fixture, hold) = state.withLock { state in
      state.requests.append(path + (url.query().map { "?" + $0 } ?? ""))
      return (state.failure, state.routes[path], state.holdFirstPage && firstPage)
    }
    if hold {
      await withCheckedContinuation { continuation in
        state.withLock { $0.holds.append(continuation) }
      }
    }
    if let failure { throw URLError(failure) }
    let name = try #require(fixture, "no route for \(path)")
    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
    return (try Fixtures.data(name), response)
  }
}

/// A host with `count` closed walks, newest first, that honours `limit` and `before`.
final class PagedHost: HTTPTransport, Sendable {
  private let count: Int
  private let asked = Mutex<[Int]>([])

  init(count: Int) { self.count = count }

  /// The `limit` of every `/sessions` request.
  var limits: [Int] { asked.withLock { $0 } }

  private func started(_ index: Int) -> Date {
    HistoryClock.now.addingTimeInterval(Double(-3600 * (index + 1)))
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
    switch url.path(percentEncoded: false) {
    case "/sessions": return (Data(page(url).utf8), response)
    case "/summary/days": return (try Fixtures.data("summary-days"), response)
    default: return (try Fixtures.data("summary-all"), response)
    }
  }

  private func page(_ url: URL) -> String {
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let limit = query.first { $0.name == "limit" }?.value.flatMap { Int($0) } ?? 50
    asked.withLock { $0.append(limit) }
    let before = query.first { $0.name == "before" }?.value
    let items = (0..<count)
      .filter { index in before.map { WireCoding.formatDate(started(index)) < $0 } ?? true }
      .prefix(limit)
      .map { index in
        let start = WireCoding.formatDate(started(index))
        return """
          {"uuid":"walk-\(index)","started_at":"\(start)","ended_at":"\(start)","duration_s":600,\
          "distance_m":1000,"steps":1500,"avg_speed_kmh":4,"max_speed_kmh":5,"kcal":50,\
          "pause_count":0,"synced_at":null}
          """
      }
    return #"{"sessions":[\#(items.joined(separator: ","))]}"#
  }
}

enum HistoryClock {
  static let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
    return calendar
  }()
  /// 2026-05-19 12:00 UTC.
  static let now = Date(timeIntervalSince1970: 1_779_192_000)
}

@Suite @MainActor struct HistoryStoreTests {
  static let base = URL(string: "http://127.0.0.1:7706")!
  static let utc = HistoryClock.utc
  static let now = HistoryClock.now

  static let populated = [
    "/sessions": "sessions", "/summary": "summary-all", "/summary/days": "summary-days",
  ]
  static let empty = [
    "/sessions": "sessions-empty", "/summary": "summary-all", "/summary/days": "summary-days-empty",
  ]

  /// An empty UserDefaults of its own, never the user's.
  private static func emptyDefaults() -> UserDefaults {
    let name = "walkingpad-tests-\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: name) else { fatalError("no suite \(name)") }
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  @Test func anOpenWalkFromTheSecondPageAndBothPagesSurviveAReload() async throws {
    let host = PagedHost(count: 7)
    let client = PadClient(baseURL: Self.base, transport: host)
    let history = HistoryStore(
      client: { client }, defaults: Self.emptyDefaults(), calendar: Self.utc, pageSize: 3,
      now: { HistoryClock.now })
    await history.reload()
    await history.loadMore()
    #expect(history.sessions.count == 6)
    let older = try #require(history.sessions.last)
    history.selected = older
    await history.reload()
    #expect(history.sessions.count == 6)
    #expect(history.sessions.last == older)
    #expect(history.selected == older)
    #expect(history.canLoadMore)
    #expect(host.limits.last == 6)
  }

  @Test func aReloadNeverAsksForMoreThanTheHostGives() async {
    let host = PagedHost(count: 600)
    let client = PadClient(baseURL: Self.base, transport: host)
    let history = HistoryStore(
      client: { client }, defaults: Self.emptyDefaults(), calendar: Self.utc, pageSize: 300,
      now: { HistoryClock.now })
    await history.reload()
    await history.loadMore()
    #expect(history.sessions.count == 600)
    await history.reload()
    #expect(host.limits.last == 500)
    #expect(history.canLoadMore)
  }

  @Test func theRangeIsReadBack() {
    let defaults = Self.emptyDefaults()
    let first = HistoryStore(client: { nil }, defaults: defaults)
    #expect(first.range == .days30)
    first.range = .days90
    #expect(HistoryStore(client: { nil }, defaults: defaults).range == .days90)
    defaults.set(7, forKey: "historyRange")
    #expect(HistoryStore(client: { nil }, defaults: defaults).range == .days30)
  }

  private func store(_ host: HistoryHost, pageSize: Int = 50) -> HistoryStore {
    let client = PadClient(baseURL: Self.base, transport: host)
    return HistoryStore(
      client: { client }, defaults: Self.emptyDefaults(), calendar: Self.utc, pageSize: pageSize,
      now: { HistoryClock.now })
  }

  @Test func reloadLoadsTotalsDaysAndSessions() async {
    let host = HistoryHost(Self.populated)
    let history = store(host)
    await history.reload()
    #expect(history.load == .loaded)
    #expect(history.week != nil && history.month != nil)
    #expect(history.days.count == 4)
    #expect(history.sessions.count == 3)
    #expect(history.range == .days30)
  }

  @Test func reloadAsksForTheLast90DaysEndingToday() async {
    let host = HistoryHost(Self.populated)
    await store(host).reload()
    let requests = host.requests
    #expect(requests.contains("/summary?period=week"))
    #expect(requests.contains("/summary?period=month"))
    #expect(requests.contains("/summary/days?from=2026-02-19&to=2026-05-19"))
    #expect(requests.contains("/sessions?limit=50"))
  }

  @Test func openSessionsAreNotListed() async {
    let host = HistoryHost(Self.populated)
    let history = store(host)
    await history.reload()
    let days = history.groupedSessions
    #expect(days.map(\.sessions.count) == [1, 1])
    #expect(days.flatMap(\.sessions).allSatisfy { $0.endedAt != nil })
  }

  @Test func noSessionsIsALoadedEmptyState() async {
    let host = HistoryHost(Self.empty)
    let history = store(host)
    await history.reload()
    #expect(history.load == .loaded)
    #expect(history.sessions.isEmpty && history.groupedSessions.isEmpty)
    #expect(history.isEmpty(.days30) && history.isEmpty(.days90))
    #expect(!history.canLoadMore)
  }

  @Test func anUnreachableHostFailsWithTheReasonAndClearsTheData() async {
    let host = HistoryHost(Self.populated)
    let history = store(host)
    await history.reload()
    host.fail(.cannotConnectToHost)
    await history.reload()
    #expect(history.load == .failed("Connection refused"))
    #expect(history.sessions.isEmpty && history.days.isEmpty && history.week == nil)
  }

  @Test func noHostIsAFailureThatPointsToSettings() async {
    let history = HistoryStore(
      client: { nil }, defaults: Self.emptyDefaults(), calendar: Self.utc, now: { HistoryClock.now }
    )
    await history.reload()
    guard case .failed(let reason) = history.load else {
      Issue.record("expected a failure")
      return
    }
    #expect(reason.contains("Settings"))
  }

  @Test func barsCoverTheRangeAndFlagEmptyDays() async throws {
    let host = HistoryHost(Self.populated)
    let history = store(host)
    await history.reload()
    let bars = history.bars(.days30)
    #expect(bars.map(\.distanceM) == [0, 942, 2100.5, 0])
    #expect(bars.first?.date == HistoryDates.date("2026-05-16", calendar: Self.utc))
    #expect(!history.isEmpty(.days30))
  }

  @Test func daysAgoCountsFromTheStoreClock() throws {
    let day = try #require(HistoryDates.date("2026-05-17", calendar: Self.utc))
    #expect(store(HistoryHost(Self.populated)).daysAgo(day) == 2)
  }

  @Test func loadMoreAppendsOlderSessionsWithoutDuplicates() async {
    let host = HistoryHost(Self.populated)
    let history = store(host, pageSize: 3)
    await history.reload()
    #expect(history.canLoadMore)
    await history.loadMore()
    // The fixture answers the same three sessions again: nothing new, so paging stops.
    #expect(history.sessions.count == 3)
    #expect(!history.canLoadMore)
    #expect(
      host.requests.contains { $0.hasPrefix("/sessions?limit=3&before=2026-05-17T13:22:11Z") })
  }

  @Test func loadMoreDuringAReloadAsksForNothing() async throws {
    let host = HistoryHost(Self.populated)
    let history = store(host, pageSize: 3)
    await history.reload()
    host.holdFirstPage()
    let reload = Task { await history.reload() }
    try await waitUntil("the reload's held first page") { host.held > 0 }
    await history.loadMore()
    #expect(!host.requests.contains { $0.contains("before=") })
    host.release()
    await reload.value
    #expect(history.sessions.count == 3)
    #expect(history.canLoadMore)
  }

  @Test func aShortPageEndsPaging() async {
    let host = HistoryHost(Self.populated)
    let history = store(host, pageSize: 50)
    await history.reload()
    #expect(!history.canLoadMore)
  }

  @Test func detailReadsOneSession() async throws {
    let host = HistoryHost(["/sessions/0d9e8f7a-6b5c-4d3e-9f21-0a1b2c3d4e5f": "session-detail"])
    let detail = try await store(host).detail(uuid: "0d9e8f7a-6b5c-4d3e-9f21-0a1b2c3d4e5f")
    #expect(detail.session.durationS == 754)
    #expect(detail.samples.count == 8)
  }
}

@Suite struct HistoryDatesTests {
  static let utc = HistoryClock.utc

  @Test(arguments: [
    (30, "2026-04-20", "2026-05-19"),
    (90, "2026-02-19", "2026-05-19"),
    (1, "2026-05-19", "2026-05-19"),
  ])
  func windowEndsToday(days: Int, from: String, to: String) {
    let window = HistoryDates.window(days: days, now: HistoryClock.now, calendar: Self.utc)
    #expect(window.from == from && window.to == to)
  }

  @Test(arguments: [("2026-05-19", 0), ("2026-05-18", 1), ("2026-05-17", 2), ("2026-04-19", 30)])
  func daysAgoCountsCalendarDays(day: String, ago: Int) throws {
    let date = try #require(HistoryDates.date(day, calendar: Self.utc))
    #expect(HistoryDates.daysAgo(date, now: HistoryClock.now, calendar: Self.utc) == ago)
  }

  @Test func datesRoundTrip() throws {
    let date = try #require(HistoryDates.date("2026-05-17", calendar: Self.utc))
    #expect(HistoryDates.string(date, calendar: Self.utc) == "2026-05-17")
    #expect(HistoryDates.date("yesterday", calendar: Self.utc) == nil)
  }

  private func session(_ id: String, start: String, end: String?) throws -> Session {
    let json = """
      {"uuid":"\(id)","started_at":"\(start)","ended_at":\(end.map { "\"\($0)\"" } ?? "null"),\
      "duration_s":600,"distance_m":1000,"steps":1500,"avg_speed_kmh":4,"max_speed_kmh":5,\
      "kcal":50,"pause_count":0,"synced_at":null}
      """
    return try WireCoding.decoder().decode(Session.self, from: Data(json.utf8))
  }

  @Test func aWalkAcrossMidnightStaysOnItsStartDay() throws {
    let night = try session("night", start: "2026-05-17T23:50:00Z", end: "2026-05-18T00:20:00Z")
    let morning = try session("morning", start: "2026-05-18T07:00:00Z", end: "2026-05-18T07:10:00Z")
    // Newest first, as the host lists them.
    let days = SessionGrouping.byDay([morning, night], calendar: Self.utc)
    #expect(days.count == 2)
    #expect(days[0].sessions.map(\.uuid) == ["morning"])
    #expect(days[1].sessions.map(\.uuid) == ["night"])
    #expect(days[1].day == HistoryDates.date("2026-05-17", calendar: Self.utc))
  }

  @Test func daysSumTheirSessions() throws {
    let first = try session("a", start: "2026-05-18T09:00:00Z", end: "2026-05-18T09:10:00Z")
    let second = try session("b", start: "2026-05-18T08:00:00Z", end: "2026-05-18T08:10:00Z")
    let day = try #require(SessionGrouping.byDay([first, second], calendar: Self.utc).first)
    #expect(day.totals == WalkTotals(durationS: 1200, distanceM: 2000, steps: 3000, kcal: 100))
  }

  @Test func downsamplingKeepsTheEndsAndTheBudget() throws {
    let samples = (0..<1000).map { second in
      Sample(
        ts: Date(timeIntervalSince1970: Double(second)), beltState: nil, speedKmh: Double(second),
        distanceM: 0, steps: 0)
    }
    let reduced = SampleSeries.downsample(samples, maxPoints: 100)
    #expect(reduced.count == 100)
    #expect(reduced.first == samples.first && reduced.last == samples.last)
    #expect(SampleSeries.downsample(Array(samples.prefix(50)), maxPoints: 100).count == 50)
  }
}
