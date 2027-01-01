import Testing

/// Waits until `done` holds and fails with what it waited for when the deadline passes.
@MainActor
func waitUntil(
  _ what: String, within: Duration = .seconds(5), sourceLocation: SourceLocation = #_sourceLocation,
  _ done: () -> Bool
) async throws {
  let deadline = ContinuousClock.now + within
  while !done() {
    let late: Comment = "timed out waiting for \(what)"
    try #require(ContinuousClock.now < deadline, late, sourceLocation: sourceLocation)
    try await Task.sleep(for: .milliseconds(1))
  }
}
