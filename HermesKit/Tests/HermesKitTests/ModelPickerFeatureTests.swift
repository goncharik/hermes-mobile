import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// `ModelPickerFeature` (#130) in isolation: the `model.options` load (scope + `explicit_only`,
/// every outcome), the two persisted display toggles, the delegate forwarding of row and effort
/// taps, and self-dismissal. Selection itself is the parent's — see `ChatInteractionTests`.
@MainActor
struct ModelPickerFeatureTests {
  private let payload: JSONValue = .object([
    "providers": .array([.object([
      "name": .string("Anthropic"), "slug": .string("anthropic"),
      "models": .array([.string("claude-opus-4-8"), .string("claude-sonnet-4-6")]),
      "authenticated": .bool(true),
    ])]),
    "model": .string("claude-opus-4-8"),
    "provider": .string("anthropic"),
  ])

  private var decodedOptions: ModelOptions {
    ModelOptions(
      providers: [.init(name: "Anthropic", slug: "anthropic", models: ["claude-opus-4-8", "claude-sonnet-4-6"], authenticated: true)],
      currentModel: "claude-opus-4-8",
      currentProvider: "anthropic"
    )
  }

  // MARK: - Load

  @Test func taskLoadsPrefsAndFetchesConfiguredOnlyOptions() async {
    let sent = LockIsolated<[(method: String, params: JSONValue)]>([])
    let prefs = PreferencesClient.inMemory()
    prefs.saveCollapsedModelProviders(["openrouter"])
    prefs.saveFavoriteModels([FavoriteModel(providerID: "anthropic", model: "claude-sonnet-4-6")])
    let payload = payload
    let store = TestStore(initialState: ModelPickerFeature.State(sessionID: "live")) {
      ModelPickerFeature()
    } withDependencies: {
      $0.preferences = prefs
      $0.hermesGateway.send = { @Sendable method, params in
        sent.withValue { $0.append((method, params)) }
        return payload
      }
    }

    await store.send(.task) {
      $0.collapsedProviders = ["openrouter"]
      $0.favorites = [FavoriteModel(providerID: "anthropic", model: "claude-sonnet-4-6")]
    }
    await store.receive(\.modelOptionsResponse.success) {
      $0.options = self.decodedOptions
    }

    #expect(sent.value.map(\.method) == ["model.options"])
    #expect(sent.value.first?.params == .object([
      "session_id": .string("live"),
      "explicit_only": .bool(true),
    ]))
  }

  /// The sheet's `.task` can fire again on a re-appearance: a loaded list is never refetched.
  @Test func taskAfterALoadIsANoOp() async {
    let store = TestStore(
      initialState: ModelPickerFeature.State(sessionID: "live", options: decodedOptions)
    ) {
      ModelPickerFeature()
    }
    await store.send(.task)
  }

  /// A shown load failure is not discarded by a re-appearance either (no refetch).
  @Test func taskAfterALoadErrorIsANoOp() async {
    let store = TestStore(initialState: ModelPickerFeature.State(sessionID: "live", error: "boom")) {
      ModelPickerFeature()
    }
    #expect(!store.state.isLoading)
    await store.send(.task)
  }

  @Test func malformedResultIsALoadError() async {
    let store = TestStore(initialState: ModelPickerFeature.State(sessionID: "live")) {
      ModelPickerFeature()
    } withDependencies: {
      $0.preferences = .inMemory()
      $0.hermesGateway.send = { @Sendable _, _ in .string("nope") }
    }

    await store.send(.task)
    await store.receive(\.modelOptionsResponse.failure) {
      $0.error = GatewayError.server("Malformed model.options result").message
    }
  }

  @Test func gatewayErrorIsALoadError() async {
    let store = TestStore(initialState: ModelPickerFeature.State(sessionID: "live")) {
      ModelPickerFeature()
    } withDependencies: {
      $0.preferences = .inMemory()
      $0.hermesGateway.send = { @Sendable _, _ in throw GatewayError.server("boom") }
    }

    await store.send(.task)
    await store.receive(\.modelOptionsResponse.failure) {
      $0.error = "boom"
    }
  }

  private struct UnexpectedFailure: Error {}

  @Test func nonGatewayErrorMapsToDisconnected() async {
    let store = TestStore(initialState: ModelPickerFeature.State(sessionID: "live")) {
      ModelPickerFeature()
    } withDependencies: {
      $0.preferences = .inMemory()
      $0.hermesGateway.send = { @Sendable _, _ in throw UnexpectedFailure() }
    }

    await store.send(.task)
    await store.receive(\.modelOptionsResponse.failure) {
      $0.error = GatewayError.disconnected.message
    }
  }

  // MARK: - Before the first send (r11)

  /// A new chat has no session yet: the load goes out with the profile and no `session_id`.
  @Test func sessionlessLoadCarriesOnlyTheProfile() async {
    let sent = LockIsolated<[JSONValue]>([])
    let payload = payload
    let store = TestStore(initialState: ModelPickerFeature.State(sessionID: nil, profile: "work")) {
      ModelPickerFeature()
    } withDependencies: {
      $0.preferences = .inMemory()
      $0.hermesGateway.send = { @Sendable _, params in
        sent.withValue { $0.append(params) }
        return payload
      }
    }

    await store.send(.task)
    await store.receive(\.modelOptionsResponse.success) {
      $0.options = self.decodedOptions
    }
    #expect(sent.value == [.object(["explicit_only": .bool(true), "profile": .string("work")])])
  }

  /// An agent that wants a session for `model.options` asks the parent for one (the sheet stays
  /// loading), then reloads scoped to the id it is handed.
  @Test func refusedSessionlessLoadAsksForASessionThenReloads() async {
    let sent = LockIsolated<[JSONValue]>([])
    let payload = payload
    let store = TestStore(initialState: ModelPickerFeature.State(sessionID: nil)) {
      ModelPickerFeature()
    } withDependencies: {
      $0.preferences = .inMemory()
      $0.hermesGateway.send = { @Sendable _, params in
        sent.withValue { $0.append(params) }
        if params["session_id"] == nil { throw GatewayError.server("invalid_params") }
        return payload
      }
    }

    await store.send(.task)
    await store.receive(\.modelOptionsResponse.failure)
    await store.receive(\.delegate.sessionRequired)
    #expect(store.state.isLoading)

    await store.send(.sessionCreated("live1")) {
      $0.sessionID = "live1"
    }
    await store.receive(\.modelOptionsResponse.success) {
      $0.options = self.decodedOptions
    }
    #expect(sent.value.last == .object(["session_id": .string("live1"), "explicit_only": .bool(true)]))
  }

  /// A scoped load's refusal is a plain load error — only a session-less one asks for a session.
  @Test func scopedLoadRefusalIsALoadError() async {
    let store = TestStore(initialState: ModelPickerFeature.State(sessionID: "live")) {
      ModelPickerFeature()
    } withDependencies: {
      $0.preferences = .inMemory()
      $0.hermesGateway.send = { @Sendable _, _ in throw GatewayError.server("invalid_params") }
    }

    await store.send(.task)
    await store.receive(\.modelOptionsResponse.failure) {
      $0.error = "invalid_params"
    }
  }

  // MARK: - Persisted toggles

  @Test func providerHeaderTogglesCollapseAndPersists() async {
    let prefs = PreferencesClient.inMemory()
    let store = TestStore(
      initialState: ModelPickerFeature.State(sessionID: "live", options: decodedOptions)
    ) {
      ModelPickerFeature()
    } withDependencies: {
      $0.preferences = prefs
    }

    await store.send(.providerHeaderTapped("anthropic")) {
      $0.collapsedProviders = ["anthropic"]
    }
    #expect(prefs.loadCollapsedModelProviders() == ["anthropic"])

    await store.send(.providerHeaderTapped("openrouter")) {
      $0.collapsedProviders = ["anthropic", "openrouter"]
    }
    #expect(prefs.loadCollapsedModelProviders() == ["anthropic", "openrouter"])

    await store.send(.providerHeaderTapped("anthropic")) {
      $0.collapsedProviders = ["openrouter"]
    }
    #expect(prefs.loadCollapsedModelProviders() == ["openrouter"])
  }

  @Test func starAppendsInStarOrderAndUnstarRemovesAndPersists() async {
    let prefs = PreferencesClient.inMemory()
    let sonnet = FavoriteModel(providerID: "anthropic", model: "claude-sonnet-4-6")
    let opus = FavoriteModel(providerID: "anthropic", model: "claude-opus-4-8")
    let routed = FavoriteModel(providerID: "openrouter", model: "claude-opus-4-8")
    let store = TestStore(
      initialState: ModelPickerFeature.State(sessionID: "live", options: decodedOptions)
    ) {
      ModelPickerFeature()
    } withDependencies: {
      $0.preferences = prefs
    }

    await store.send(.starButtonTapped(sonnet)) { $0.favorites = [sonnet] }
    await store.send(.starButtonTapped(opus)) { $0.favorites = [sonnet, opus] }
    // The same model under another provider is a distinct favorite.
    await store.send(.starButtonTapped(routed)) { $0.favorites = [sonnet, opus, routed] }
    #expect(prefs.loadFavoriteModels() == [sonnet, opus, routed])

    await store.send(.starButtonTapped(opus)) { $0.favorites = [sonnet, routed] }
    #expect(prefs.loadFavoriteModels() == [sonnet, routed])
  }

  // MARK: - Delegates + dismissal

  @Test func rowAndEffortTapsAreForwardedToTheParent() async {
    let store = TestStore(
      initialState: ModelPickerFeature.State(sessionID: "live", options: decodedOptions)
    ) {
      ModelPickerFeature()
    }

    await store.send(.modelRowTapped(model: "claude-sonnet-4-6", providerSlug: "anthropic"))
    await store.receive(\.delegate, .modelSelected(model: "claude-sonnet-4-6", provider: "anthropic"))

    await store.send(.modelRowTapped(model: "claude-sonnet-4-6", providerSlug: nil))
    await store.receive(\.delegate, .modelSelected(model: "claude-sonnet-4-6", provider: nil))

    await store.send(.effortRowTapped("high"))
    await store.receive(\.delegate, .reasoningSelected("high"))
  }

  @Test func doneDismisses() async {
    let dismissed = LockIsolated(false)
    let store = TestStore(
      initialState: ModelPickerFeature.State(sessionID: "live", options: decodedOptions)
    ) {
      ModelPickerFeature()
    } withDependencies: {
      $0.dismiss = DismissEffect { dismissed.setValue(true) }
    }

    await store.send(.doneButtonTapped)
    await store.finish()
    #expect(dismissed.value)
  }

  // MARK: - Optimistic provider bookkeeping (driven by ChatFeature)

  @Test func optimisticPickMovesTheProviderAndReturnsTheFirstCapturedValue() {
    var state = ModelPickerFeature.State(sessionID: "live", options: decodedOptions)

    #expect(state.applyOptimisticModelPick(providerSlug: "openrouter") == "anthropic")
    #expect(state.options?.currentProvider == "openrouter")
    // A second pick of the run keeps the SERVER's value as the rollback target.
    #expect(state.applyOptimisticModelPick(providerSlug: nil) == "anthropic")
    #expect(state.options?.currentProvider == nil)

    state.rollBackModelPick(to: "anthropic")
    #expect(state.options?.currentProvider == "anthropic")
    #expect(state.pendingProviderPick == nil)
  }

  /// The rollback target travels with the effect, so a model-carrying `session.info` that
  /// dropped the stash in between can't strand the sheet on the rejected provider.
  @Test func rollbackAfterAConfirmStillRestoresTheCarriedProvider() {
    var state = ModelPickerFeature.State(sessionID: "live", options: decodedOptions)
    let previous = state.applyOptimisticModelPick(providerSlug: "openrouter")
    state.confirmModelPick(provider: nil)
    #expect(state.pendingProviderPick == nil)
    #expect(state.options?.currentProvider == "openrouter")

    state.rollBackModelPick(to: previous)
    #expect(state.options?.currentProvider == "anthropic")
  }

  @Test func confirmTakesTheServersProviderWhenNamed() {
    var state = ModelPickerFeature.State(sessionID: "live", options: decodedOptions)
    _ = state.applyOptimisticModelPick(providerSlug: "openrouter")
    state.confirmModelPick(provider: "openai")
    #expect(state.options?.currentProvider == "openai")
    #expect(state.pendingProviderPick == nil)
  }

  @Test func optimisticPickBeforeALoadIsIgnored() {
    var state = ModelPickerFeature.State(sessionID: "live")
    #expect(state.applyOptimisticModelPick(providerSlug: "openrouter") == nil)
    state.confirmModelPick(provider: "openai")
    state.rollBackModelPick(to: "anthropic")
    #expect(state.options == nil)
    #expect(state.pendingProviderPick == nil)
  }
}
