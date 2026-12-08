import ComposableArchitecture
import DependenciesMacros
import Foundation
import Network

/// Reads whether the device's general network path is up (#205), so a connection that failed
/// as "not connected" can be told apart from a real outage: on a satisfied path the phone IS
/// online, and the most likely cause is iOS blocking the request (a denied Local Network
/// permission fails as `URLError.notConnectedToInternet`).
///
/// This reads the path status only. It is NOT Local Network detection — no Bonjour browse, no
/// test connection (TN3179) — and it is queried ONLY after an `.offline` failure (`refine`),
/// never on success or on any other failure.
@DependencyClient
public struct NetworkPathClient: Sendable {
  /// `true` when the device's current network path is `.satisfied`.
  public var isSatisfied: @Sendable () async -> Bool = { false }
}

extension NetworkPathClient: DependencyKey {
  /// Unsatisfied, so every existing `.offline` test keeps today's behaviour. Override
  /// `isSatisfied` to exercise the online-but-blocked path. (Spelled out so the
  /// `@DependencyClient` macro's unimplemented closure doesn't leak into the default.)
  public static var testValue: NetworkPathClient {
    NetworkPathClient(isSatisfied: { false })
  }

  /// How long the live read waits for the monitor's first update before answering `false`
  /// (unsatisfied — today's `.offline` behaviour), so a late or missing update never holds a
  /// probe.
  static let liveTimeout: Duration = .seconds(1)

  /// One-shot `NWPathMonitor`: the first path update answers, then the monitor is cancelled;
  /// no update within `liveTimeout` answers `false`. `NWPathMonitor` exists on macOS too, so
  /// this needs no platform guard.
  public static var liveValue: NetworkPathClient {
    NetworkPathClient(isSatisfied: {
      await withCheckedContinuation { continuation in
        let queue = DispatchQueue(label: "me.honcharenko.HermesKit.network-path")
        let monitor = NWPathMonitor()
        let resumed = LockIsolated(false)
        // The update handler and the timeout race, and the handler can fire again before
        // `cancel()` lands; resume exactly once.
        let finish: @Sendable (Bool) -> Void = { satisfied in
          let alreadyResumed = resumed.withValue { flag -> Bool in
            defer { flag = true }
            return flag
          }
          guard !alreadyResumed else { return }
          monitor.cancel()
          monitor.pathUpdateHandler = nil
          continuation.resume(returning: satisfied)
        }
        monitor.pathUpdateHandler = { path in finish(path.status == .satisfied) }
        queue.asyncAfter(deadline: .now() + liveTimeout / .seconds(1)) { finish(false) }
        monitor.start(queue: queue)
      }
    })
  }
}

public extension DependencyValues {
  var networkPath: NetworkPathClient {
    get { self[NetworkPathClient.self] }
    set { self[NetworkPathClient.self] = newValue }
  }
}

public extension NetworkPathClient {
  /// The onboarding probe's failure, refined by the path: only `.offline` queries it.
  func refine(_ failure: ProbeFailure) async -> ProbeFailure {
    guard failure == .offline else { return failure }
    return failure.refined(pathSatisfied: await isSatisfied())
  }

  /// A launch / retry-screen failure, refined by the path: only an `.offline` reason
  /// queries it.
  func refine(_ failure: ConnectionFailure) async -> ConnectionFailure {
    guard failure.reason == .offline else { return failure }
    return failure.refined(pathSatisfied: await isSatisfied())
  }
}
