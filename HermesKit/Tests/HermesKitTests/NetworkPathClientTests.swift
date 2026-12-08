import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

struct NetworkPathClientTests {
  // MARK: - refine helpers

  /// The onboarding helper queries the path only for `.offline`.
  @Test func probeRefineQueriesThePathOnlyWhenOffline() async {
    let queries = LockIsolated(0)
    let client = NetworkPathClient(isSatisfied: {
      queries.withValue { $0 += 1 }
      return true
    })
    let refused = await client.refine(ProbeFailure.refused)
    #expect(refused == .refused)
    #expect(queries.value == 0)
    let offline = await client.refine(ProbeFailure.offline)
    #expect(offline == .blockedWhileOnline)
    #expect(queries.value == 1)
    let unsatisfied = await NetworkPathClient.testValue.refine(ProbeFailure.offline)
    #expect(unsatisfied == .offline)
  }

  /// The launch / retry-screen helper queries the path only for an `.offline` reason.
  @Test func connectionRefineQueriesThePathOnlyWhenOffline() async {
    let queries = LockIsolated(0)
    let client = NetworkPathClient(isSatisfied: {
      queries.withValue { $0 += 1 }
      return true
    })
    let unreachable = ConnectionFailure(reason: .unreachable, detail: "GET /api/sessions: URLError -1001 timedOut")
    #expect(await client.refine(unreachable) == unreachable)
    #expect(queries.value == 0)
    let offline = ConnectionFailure(reason: .offline, detail: "GET /api/sessions: URLError -1009")
    #expect(await client.refine(offline).networkPathSatisfied)
    #expect(queries.value == 1)
    #expect(await NetworkPathClient.testValue.refine(offline) == offline)
  }

  // MARK: - Live value

  /// The live one-shot monitor answers (whatever the host's path is) and can be read again:
  /// its continuation resumes exactly once per read — a double resume would crash, a missed
  /// one would hang past the limit.
  @Test(.timeLimit(.minutes(1)))
  func liveClientAnswersEveryRead() async {
    let client = NetworkPathClient.liveValue
    _ = await client.isSatisfied()
    _ = await client.isSatisfied()
  }
}
