import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// r11#02: popping a compact new chat while its first send is still in flight keeps the slot
/// alive (`isSending`). When that first send then FAILS — the `session.create`, or a pending
/// model write — nothing runs any more, so the detached slot must go through `teardownSlot`
/// just like a detached turn that ends. A slot still on screen keeps its draft for the retry.
@MainActor
struct FirstSendDetachedTeardownTests {
  private let connection = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok")

  nonisolated static let handle: JSONValue = .object([
    "session_id": .string("live-new"),
    "stored_session_id": .string("20260610_new"),
  ])

  nonisolated static let options: JSONValue = .object([
    "providers": .array([.object([
      "name": .string("Anthropic"), "slug": .string("anthropic"),
      "models": .array([.string("claude-opus-4-8"), .string("claude-sonnet-4-6")]),
      "authenticated": .bool(true),
    ])]),
    "model": .string("claude-opus-4-8"),
    "provider": .string("anthropic"),
  ])

  /// A gateway whose `failing` call waits for `release` and then throws; everything else
  /// answers at once.
  private func makeStore(
    failing: @escaping @Sendable (String, JSONValue) -> Bool,
    release: AsyncStream<Void>
  ) -> TestStoreOf<AppFeature> {
    let release = UncheckedSendable(release)
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    } withDependencies: {
      $0.continuousClock = TestClock()
      $0.chatSnapshot = .inMemory()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.uuid = .incrementing
      $0.hermesProfiles.list = { @Sendable _ in throw RESTError.notFound }
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { $0.yield(GatewayFrame(.ready)) } }
      $0.hermesGateway.send = { @Sendable method, params in
        if failing(method, params) {
          for await _ in release.value { break }
          throw GatewayError.server("boom")
        }
        switch method {
        case "session.create": return Self.handle
        case "model.options": return Self.options
        default: return .object([:])
        }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  /// A new chat on the compact stack, connected, with `hello` typed.
  private func openNewChat(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.home(.delegate(.createSession(initialComposerText: nil))))
    await store.send(.liveChat(.task))
    await store.receive(\.liveChat.gatewayFrame)
    #expect(store.state.liveChat?.status == .ready)
    await store.send(.liveChat(.binding(.set(\.composerText, "hello"))))
  }

  private func pop(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.path(.popFrom(id: store.state.path.ids.last!)))
    await store.send(.chatViewDisappeared)
    // Still sending: the pop alone keeps the slot.
    #expect(store.state.liveChat != nil)
    #expect(store.state.isChatDetached)
  }

  @Test func detachedSlotIsTornDownWhenTheFirstSendCreateFails() async {
    let (release, gate) = AsyncStream.makeStream(of: Void.self)
    let store = makeStore(failing: { method, _ in method == "session.create" }, release: release)
    await openNewChat(store)

    await store.send(.liveChat(.composerSubmitted))
    #expect(store.state.liveChat?.isSending == true)
    await pop(store)

    gate.yield()
    await store.receive(\.liveChat.firstSendCreated)
    await store.receive(\.clearLiveChat)
    #expect(store.state.liveChat == nil)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func detachedSlotIsTornDownWhenTheFirstSendModelPickFails() async {
    let (release, gate) = AsyncStream.makeStream(of: Void.self)
    let store = makeStore(
      failing: { method, params in method == "config.set" && params["key"]?.stringValue == "model" },
      release: release
    )
    await openNewChat(store)
    // A model picked before the first send: held until the session exists.
    await store.send(.liveChat(.modelChipTapped))
    await store.send(.liveChat(.modelPicker(.presented(.task))))
    await store.receive(\.liveChat.modelPicker)
    await store.send(.liveChat(.modelPicker(.presented(.modelRowTapped(
      model: "claude-sonnet-4-6", providerSlug: "anthropic"
    )))))
    await store.send(.liveChat(.modelPicker(.dismiss)))

    await store.send(.liveChat(.composerSubmitted))
    await store.receive(\.liveChat.firstSendCreated)
    #expect(store.state.liveChat?.liveSessionID == "live-new")
    #expect(store.state.liveChat?.isSending == true)
    await pop(store)

    gate.yield()
    await store.receive(\.clearLiveChat)
    #expect(store.state.liveChat == nil)
    await store.skipInFlightEffects(strict: false)
  }

  /// A gateway whose `config.set model` waits for `release` and then SUCCEEDS.
  private func makeAcceptingStore(release: AsyncStream<Void>) -> TestStoreOf<AppFeature> {
    let release = UncheckedSendable(release)
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    } withDependencies: {
      $0.continuousClock = TestClock()
      $0.chatSnapshot = .inMemory()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.uuid = .incrementing
      $0.hermesProfiles.list = { @Sendable _ in throw RESTError.notFound }
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { $0.yield(GatewayFrame(.ready)) } }
      $0.hermesGateway.send = { @Sendable method, params in
        if method == "config.set", params["key"]?.stringValue == "model" {
          for await _ in release.value { break }
          return .object([:])
        }
        switch method {
        case "session.create": return Self.handle
        case "model.options": return Self.options
        default: return .object([:])
        }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  /// r11#03: the pending model write is accepted, but the socket dropped while it was in
  /// flight, so the send stops at the final `canSend` step instead of submitting.
  private func runFirstSendThatStopsAfterTheModelPick(
    _ store: TestStoreOf<AppFeature>, gate: AsyncStream<Void>.Continuation, popping: Bool
  ) async {
    await openNewChat(store)
    await store.send(.liveChat(.modelChipTapped))
    await store.send(.liveChat(.modelPicker(.presented(.task))))
    await store.receive(\.liveChat.modelPicker)
    await store.send(.liveChat(.modelPicker(.presented(.modelRowTapped(
      model: "claude-sonnet-4-6", providerSlug: "anthropic"
    )))))
    await store.send(.liveChat(.modelPicker(.dismiss)))

    await store.send(.liveChat(.composerSubmitted))
    await store.receive(\.liveChat.firstSendCreated)
    #expect(store.state.liveChat?.firstSendPhase == .applyingModel)
    if popping { await pop(store) }

    // The socket leaves `.ready` before the accepted write's `.firstSendAdvance` lands.
    await store.send(.liveChat(.gatewayClosed))
    #expect(store.state.liveChat?.status != .ready)
    gate.yield()
    await store.receive(\.liveChat.firstSendAdvance)
    await store.receive(\.liveChat.delegate.firstSendStopped)
  }

  @Test func detachedSlotIsTornDownWhenTheFirstSendStopsAfterAnAcceptedPick() async {
    let (release, gate) = AsyncStream.makeStream(of: Void.self)
    let store = makeAcceptingStore(release: release)
    await runFirstSendThatStopsAfterTheModelPick(store, gate: gate, popping: true)
    await store.receive(\.clearLiveChat)
    #expect(store.state.liveChat == nil)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func slotOnScreenIsKeptWhenTheFirstSendStopsAfterAnAcceptedPick() async {
    let (release, gate) = AsyncStream.makeStream(of: Void.self)
    let store = makeAcceptingStore(release: release)
    await runFirstSendThatStopsAfterTheModelPick(store, gate: gate, popping: false)
    await store.skipInFlightEffects(strict: false)
    await store.skipReceivedActions(strict: false)

    #expect(!store.state.isChatDetached)
    #expect(store.state.liveChat != nil)
    #expect(store.state.liveChat?.composerText == "hello")
    #expect(store.state.liveChat?.liveSessionID == "live-new")
    #expect(store.state.liveChat?.isSending == false)
    #expect(store.state.liveChat?.transcript.isEmpty == true)
    #expect(store.state.liveChat?.errorBanner == "Couldn’t start the chat — the connection dropped. Try again.")
  }

  @Test func slotOnScreenKeepsTheDraftWhenTheFirstSendFails() async {
    let (release, gate) = AsyncStream.makeStream(of: Void.self)
    let store = makeStore(failing: { method, _ in method == "session.create" }, release: release)
    await openNewChat(store)

    await store.send(.liveChat(.composerSubmitted))
    gate.yield()
    await store.receive(\.liveChat.firstSendCreated)
    await store.skipInFlightEffects(strict: false)
    await store.skipReceivedActions(strict: false)

    #expect(!store.state.isChatDetached)
    #expect(store.state.liveChat != nil)
    #expect(store.state.liveChat?.composerText == "hello")
    #expect(store.state.liveChat?.isSending == false)
    #expect(store.state.liveChat?.errorBanner == "boom")
  }
}
