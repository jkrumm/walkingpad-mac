import Foundation
import Testing

@testable import PadKit

@Suite struct PadPhaseTests {
  @Test(arguments: [
    ("status-standby", PadPhase.standby),
    ("status-stopped", .standby),
    ("status-unknown", .beltUnknown),
    ("status-no-frame", .beltUnknown),
    ("status-current-session", .standby),
    ("status-starting", .starting),
    ("status-active", .active),
    ("status-stopping", .stopping),
    ("status-disconnected", .padDisconnected(adapterError: nil)),
    ("status-adapter-off", .padDisconnected(adapterError: "Bluetooth is powered off")),
    ("status-not-recording", .active),
  ])
  func everyFixtureStatusMapsToOnePhase(name: String, phase: PadPhase) throws {
    let status = try Fixtures.decode(Status.self, name)
    #expect(PadPhase(status: status) == phase)
  }

  @Test func connectedWithoutAFrameYetHasAnUnknownBelt() throws {
    let status = try Fixtures.decode(Status.self, "status-disconnected")
    let connected = Status(
      connected: true, adapterError: nil, recordingError: nil, beltState: nil, mode: nil,
      speedKmh: nil, observedAt: nil,
      currentSession: nil, today: status.today, device: status.device)
    #expect(PadPhase(status: connected) == .beltUnknown)
  }

  @Test func theAdapterReasonIsTheAdvice() {
    #expect(
      PadPhase.padDisconnected(adapterError: "Bluetooth is powered off").advice
        == "The host cannot use Bluetooth: Bluetooth is powered off.")
    #expect(
      PadPhase.padDisconnected(adapterError: nil).advice?.hasSuffix("Switch the pad on.") == true)
  }

  @Test func a401IsUnauthorized() {
    let error = PadError.http(status: 401, message: "missing or bad bearer token")
    #expect(PadPhase(error: error) == .unauthorized)
  }

  @Test(arguments: [
    (
      PadError.http(status: 503, message: "ble controller not connected") as any Error,
      "HTTP 503: ble controller not connected"
    ),
    (PadError.http(status: 502, message: nil), "HTTP 502"),
    (URLError(.timedOut), "Timed out"),
    (URLError(.cannotConnectToHost), "Connection refused"),
    (URLError(.cannotFindHost), "Host not found"),
  ])
  func otherFailuresAreAnUnreachableHost(error: any Error, reason: String) {
    #expect(PadPhase(error: error) == .hostUnreachable(reason))
  }

  @Test func aMissingHostPointsToSettings() {
    #expect(
      PadPhase.describe(PadError.notConfigured) == "No host is set. Enter its URL in Settings")
  }

  @Test func cancellationIsNotAFailure() {
    #expect(PadPhase.isCancellation(CancellationError()))
    #expect(PadPhase.isCancellation(URLError(.cancelled)))
    #expect(!PadPhase.isCancellation(URLError(.timedOut)))
  }

  @Test func onlyTheBeltStatesMove() {
    let moving = [PadPhase.starting, .active, .stopping]
    let still: [PadPhase] = [
      .unconfigured, .connecting, .hostUnreachable("x"), .unauthorized,
      .padDisconnected(adapterError: nil),
      .standby, .beltUnknown,
    ]
    let movingCount = moving.filter { $0.isMoving }.count
    let stillCount = still.filter { $0.isMoving }.count
    #expect(movingCount == moving.count)
    #expect(stillCount == 0)
  }
}

@Suite struct PollingPolicyTests {
  @Test(arguments: [
    (PadPhase.unconfigured, false, false, Duration?.none),
    (.connecting, false, false, PollingPolicy.slow),
    (.hostUnreachable("x"), false, false, PollingPolicy.slow),
    (.unauthorized, false, false, PollingPolicy.slow),
    (.padDisconnected(adapterError: nil), false, false, PollingPolicy.slow),
    (.beltUnknown, false, false, PollingPolicy.fast),
    (.standby, false, false, PollingPolicy.slow),
    (.standby, true, false, PollingPolicy.fast),
    (.standby, false, true, PollingPolicy.fast),
    (.hostUnreachable("x"), false, true, PollingPolicy.fast),
    (.starting, false, false, PollingPolicy.fast),
    (.active, false, false, PollingPolicy.fast),
    (.stopping, false, false, PollingPolicy.fast),
    (.unconfigured, false, true, Duration?.none),
  ])
  func interval(phase: PadPhase, sessionOpen: Bool, popoverOpen: Bool, expected: Duration?) {
    #expect(
      PollingPolicy.interval(phase: phase, sessionOpen: sessionOpen, popoverOpen: popoverOpen)
        == expected)
  }

  @Test func fastIsOneSecondAndSlowTen() {
    #expect(PollingPolicy.fast == .seconds(1))
    #expect(PollingPolicy.slow == .seconds(10))
  }
}
