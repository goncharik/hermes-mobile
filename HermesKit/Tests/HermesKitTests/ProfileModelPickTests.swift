import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// r71: a model pick in a non-default profile's chat failed with "Couldn’t change model:
/// not_found" on a session-authority host, because `session.mutate` went out without `profile`
/// and the host answered from its launch profile. The fake host here routes like Hermes
/// (`gateway/session_controls.py`): the profile owns the session, any other one has no row for it.
@MainActor
struct ProfileModelPickTests {
  private let conn = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "t")

  enum Host: CaseIterable, Sendable { case normal, authority }

  struct Call: Equatable, Sendable {
    let method: String
    let params: JSONValue
  }

  /// A host launched as `default` whose sessions all belong to `owner`.
  nonisolated static func reply(
    _ host: Host, owner: String?, _ method: String, _ params: JSONValue
  ) throws -> JSONValue {
    if params["session_id"] != nil, params["profile"]?.stringValue ?? "default" != owner ?? "default" {
      throw GatewayError.server(host == .authority ? "not_found" : "session not found")
    }
    switch method {
    case "session.create":
      return .object(["session_id": .string("live"), "stored_session_id": .string("stored")])
    case "session.resume":
      return .object([
        "session_id": .string("live"), "stored_session_id": .string("stored"), "messages": .array([]),
        "running": .bool(false), "revision": .number(1), "execution_generation": .number(1),
      ])
    case "session.mutate":
      return .object([
        "session_id": .string("live"), "operation": .string("model"),
        "revision": .number(2), "execution_generation": .number(1),
      ])
    case "model.options":
      return .object([
        "providers": .array([.object([
          "name": .string("Anthropic"), "slug": .string("anthropic"),
          "models": .array([.string("old"), .string("new")]), "authenticated": .bool(true),
        ])]),
        "model": .string("old"), "provider": .string("anthropic"),
      ])
    case "config.set" where host == .authority && params["key"]?.stringValue == "model":
      throw GatewayError.server("use_session_mutation_model")
    default:
      return .object([:])
    }
  }

  private func makeStore(
    _ initial: ChatFeature.State, host: Host, owner: String?, calls: LockIsolated<[Call]>
  ) -> TestStoreOf<ChatFeature> {
    let store = TestStore(initialState: initial) { ChatFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.chatSnapshot = .inMemory()
      $0.hermesGateway.send = { @Sendable method, params in
        calls.withValue { $0.append(Call(method: method, params: params)) }
        return try Self.reply(host, owner: owner, method, params)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func settle(_ store: TestStoreOf<ChatFeature>) async {
    await store.finish()
    await store.skipReceivedActions(strict: false)
  }

  private func pickModelAndEffort(_ store: TestStoreOf<ChatFeature>) async {
    await store.send(.modelChipTapped)
    await store.send(.modelPicker(.presented(.task)))
    await settle(store)
    await store.send(.modelPicker(.presented(.modelRowTapped(model: "new", providerSlug: "anthropic"))))
    await settle(store)
    await store.send(.modelPicker(.presented(.effortRowTapped("high"))))
    await settle(store)
  }

  private func writes(_ calls: [Call]) -> [Call] {
    calls.filter { $0.method == "session.mutate" || $0.method == "config.set" }
  }

  @Test(arguments: Host.allCases, ["work", "default", nil])
  func existingChatChangesModelAndEffort(host: Host, profile: String?) async {
    let calls = LockIsolated<[Call]>([])
    var state = ChatFeature.State(connection: conn, profileName: profile)
    state.status = .ready
    state.liveSessionID = "live"
    state.storedSessionID = "stored"
    state.model = "old"
    state.isSessionAuthority = host == .authority
    let store = makeStore(state, host: host, owner: profile, calls: calls)

    await pickModelAndEffort(store)

    #expect(store.state.errorBanner == nil)
    #expect(store.state.model == "new")
    #expect(store.state.reasoningEffort == "high")
    let writes = writes(calls.value)
    #expect(writes.map(\.method) == [host == .authority ? "session.mutate" : "config.set", "config.set"])
    #expect(writes.allSatisfy { $0.params["profile"]?.stringValue == profile })
  }

  @Test(arguments: Host.allCases, ["work", "default", nil])
  func newChatAppliesThePicksOnItsFirstSend(host: Host, profile: String?) async {
    let calls = LockIsolated<[Call]>([])
    var state = ChatFeature.State(connection: conn, profileName: profile)
    state.isSessionAuthority = host == .authority
    let store = makeStore(state, host: host, owner: profile, calls: calls)
    await store.send(.gatewayEvent(.ready))
    await settle(store)
    await store.send(.binding(.set(\.composerText, "hello")))
    await pickModelAndEffort(store)
    #expect(writes(calls.value).isEmpty)
    await store.send(.modelPicker(.dismiss))

    await store.send(.composerSubmitted)
    await settle(store)

    #expect(store.state.errorBanner == nil)
    #expect(store.state.model == "new")
    #expect(store.state.reasoningEffort == "high")
    let writes = writes(calls.value)
    #expect(writes.map(\.method) == [host == .authority ? "session.mutate" : "config.set", "config.set"])
    #expect(writes.allSatisfy { $0.params["profile"]?.stringValue == profile })
    #expect(calls.value.last?.method == "prompt.submit")
  }
}
