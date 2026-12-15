import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// r11: a new plain chat creates its server session on the FIRST SEND, never on open. Opening
/// sends at most the session-less `commands.catalog`; the send runs `session.create`, the
/// `.sessionResult` bookkeeping, the pending model / effort writes (through the normal pick
/// routing, each waiting for the server's accept), then the normal `submitDraft`.
@MainActor
struct FirstSendCreateTests {
  private let conn = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "t")

  struct Call: Equatable, Sendable {
    let method: String
    let params: JSONValue
  }

  nonisolated static let handle: JSONValue = .object([
    "session_id": .string("live1"),
    "stored_session_id": .string("stored1"),
    "message_count": .number(0),
  ])

  nonisolated static let catalog: JSONValue = .object([
    "pairs": .array([.array([.string("/status"), .string("Show session status")])]),
    "canon": .object(["/status": .string("/status")]),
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

  /// The default agent: every method answers; `commands.catalog` returns a catalog.
  nonisolated static func reply(_ method: String, _ params: JSONValue) throws -> JSONValue {
    switch method {
    case "session.create": return handle
    case "commands.catalog": return catalog
    case "model.options": return options
    case "prompt.submit": return .object(["status": .string("streaming")])
    case "slash.exec": return .object(["output": .string("ok")])
    case "session.resume":
      return .object([
        "session_id": .string("live1"), "stored_session_id": .string("stored1"),
        "messages": .array([]), "running": .bool(false),
        "revision": .number(1), "execution_generation": .number(1),
      ])
    case "session.mutate":
      return .object([
        "session_id": .string("live1"), "operation": .string("model"),
        "revision": .number(2), "execution_generation": .number(1),
      ])
    default: return .object([:])
    }
  }

  private func makeStore(
    _ initial: ChatFeature.State,
    calls: LockIsolated<[Call]>,
    reply: @escaping @Sendable (String, JSONValue) throws -> JSONValue = { try Self.reply($0, $1) }
  ) -> TestStoreOf<ChatFeature> {
    let store = TestStore(initialState: initial) { ChatFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.chatSnapshot = .inMemory()
      $0.hermesGateway.send = { @Sendable method, params in
        calls.withValue { $0.append(Call(method: method, params: params)) }
        return try reply(method, params)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  /// A fresh plain chat, connected (`.ready` folded), with `text` in the composer.
  private func openChat(
    _ store: TestStoreOf<ChatFeature>, typing text: String? = nil
  ) async {
    await store.send(.gatewayEvent(.ready))
    await settle(store)
    if let text { await store.send(.binding(.set(\.composerText, text))) }
  }

  private func settle(_ store: TestStoreOf<ChatFeature>) async {
    await store.finish()
    await store.skipReceivedActions(strict: false)
  }

  private func fresh(profile: String? = "work") -> ChatFeature.State {
    ChatFeature.State(connection: conn, profileName: profile)
  }

  // MARK: Open

  /// The bug: `.ready` on a fresh chat ran `session.create`, so an untouched chat became a
  /// session on the agent. Now the only RPC is the session-less catalog.
  @Test func readyOnAFreshChatCreatesNoSession() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls)

    await openChat(store)

    #expect(store.state.status == .ready)
    #expect(store.state.liveSessionID == nil)
    #expect(store.state.showsEmptyHero)
    #expect(!calls.value.map(\.method).contains("session.create"))
    #expect(calls.value.allSatisfy { $0.method == "commands.catalog" })
    #expect(calls.value.allSatisfy { $0.params["session_id"] == nil })
    #expect(calls.value.first?.params == .object(["profile": .string("work")]))
    #expect(store.state.commandCatalog != nil)

    let before = calls.value
    await store.send(.teardown)
    await settle(store)
    #expect(calls.value == before)
  }

  /// No profiles API: the open-time catalog carries no keys at all.
  @Test func openTimeCatalogWithoutAProfileIsEmptyParams() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(profile: nil), calls: calls)
    await openChat(store)
    #expect(calls.value == [Call(method: "commands.catalog", params: .object([:]))])
  }

  /// An agent known to predate slash commands gets nothing at all on open.
  @Test func openSendsNothingWhenSlashCommandsAreUnsupported() async {
    let calls = LockIsolated<[Call]>([])
    var state = fresh()
    state.commandsUnsupported = true
    let store = makeStore(state, calls: calls)
    await openChat(store)
    #expect(calls.value.isEmpty)
    #expect(store.state.status == .ready)
  }

  // MARK: First send

  @Test func firstSendCreatesThenSubmitsOnTheNewID() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls)
    await openChat(store, typing: "hello")
    #expect(store.state.canSend)
    calls.setValue([])

    await store.send(.composerSubmitted) {
      $0.isSending = true
    }
    // The draft is untouched until the submit takes it.
    #expect(store.state.composerText == "hello")
    #expect(store.state.transcript.isEmpty)
    await settle(store)

    #expect(calls.value.map(\.method) == ["session.create", "prompt.submit"])
    #expect(calls.value[safe: 0]?.params == .object(["profile": .string("work")]))
    #expect(calls.value[safe: 1]?.params["session_id"]?.stringValue == "live1")
    #expect(calls.value[safe: 1]?.params["text"]?.stringValue == "hello")
    #expect(store.state.liveSessionID == "live1")
    #expect(store.state.storedSessionID == "stored1")
    #expect(store.state.awaitsFirstPersist)
    #expect(store.state.hasHydrated)
    #expect(store.state.isSending)
    #expect(store.state.composerText.isEmpty)
    guard case let .message(role, text, _) = store.state.transcript.last?.kind else {
      Issue.record("no user row"); return
    }
    #expect(role == .user && text == "hello")
  }

  @Test func failedCreateBannersAndKeepsTheDraft() async {
    let calls = LockIsolated<[Call]>([])
    let attachment = ComposerAttachment(
      id: UUID(), kind: .image, filename: "p.png", mimeType: "image/png", data: Data([1, 2])
    )
    let store = makeStore(fresh(), calls: calls) { method, params in
      if method == "session.create" { throw GatewayError.server("session cap reached") }
      return try Self.reply(method, params)
    }
    await openChat(store, typing: "hello")
    await store.send(.binding(.set(\.attachments, [attachment])))

    await store.send(.composerSubmitted)
    await settle(store)

    #expect(store.state.errorBanner == "session cap reached")
    #expect(!store.state.isSending)
    #expect(store.state.composerText == "hello")
    #expect(store.state.attachments == [attachment])
    #expect(store.state.transcript.isEmpty)
    #expect(store.state.liveSessionID == nil)
    #expect(!calls.value.map(\.method).contains("prompt.submit"))
    // No automatic retry: exactly one create.
    #expect(calls.value.filter { $0.method == "session.create" }.count == 1)
    // A retry is one tap away.
    #expect(store.state.canSend)
  }

  @Test(arguments: [GatewayError.disconnected, .notConnected, .timedOut(method: "session.create")])
  func transportFailedCreateShowsAConnectionBanner(error: GatewayError) async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls) { method, params in
      if method == "session.create" { throw error }
      return try Self.reply(method, params)
    }
    await openChat(store, typing: "hello")
    await store.send(.composerSubmitted)
    await settle(store)
    #expect(store.state.errorBanner == "Couldn’t start the chat — the connection dropped. Try again.")
    #expect(store.state.composerText == "hello")
    #expect(!store.state.isSending)
  }

  @Test func doubleTapSendsOneCreate() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls)
    await openChat(store, typing: "hello")

    await store.send(.composerSubmitted)
    await store.send(.composerSubmitted)
    await settle(store)

    #expect(calls.value.filter { $0.method == "session.create" }.count == 1)
    #expect(calls.value.filter { $0.method == "prompt.submit" }.count == 1)
    #expect(store.state.queuedPrompts.isEmpty)
  }

  @Test func attachmentUploadsBetweenCreateAndSubmit() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls)
    await openChat(store, typing: "look")
    await store.send(.binding(.set(\.attachments, [ComposerAttachment(
      id: UUID(), kind: .image, filename: "p.png", mimeType: "image/png", data: Data([1, 2])
    )])))
    calls.setValue([])

    await store.send(.composerSubmitted)
    await settle(store)

    #expect(calls.value.map(\.method) == ["session.create", "image.attach_bytes", "prompt.submit"])
    #expect(calls.value[safe: 1]?.params["session_id"]?.stringValue == "live1")
    #expect(calls.value[safe: 2]?.params["session_id"]?.stringValue == "live1")
    #expect(store.state.attachments.isEmpty)
  }

  // MARK: Pending model / effort

  private func pickBeforeSend(
    _ store: TestStoreOf<ChatFeature>, model: String = "claude-sonnet-4-6", effort: String? = nil
  ) async {
    await store.send(.modelChipTapped)
    await store.send(.modelPicker(.presented(.task)))
    await settle(store)
    await store.send(.modelPicker(.presented(.modelRowTapped(model: model, providerSlug: "anthropic"))))
    if let effort { await store.send(.modelPicker(.presented(.effortRowTapped(effort)))) }
    await settle(store)
  }

  @Test func pendingPicksGoOutAfterTheCreateOnANormalHost() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls)
    await openChat(store, typing: "hello")
    await pickBeforeSend(store, effort: "high")

    // The chip shows both picks at once; nothing was written (no session yet).
    #expect(store.state.model == "claude-sonnet-4-6")
    #expect(store.state.reasoningEffort == "high")
    #expect(!calls.value.map(\.method).contains("config.set"))
    #expect(!calls.value.map(\.method).contains("session.create"))
    await store.send(.modelPicker(.dismiss))
    calls.setValue([])

    await store.send(.composerSubmitted)
    await settle(store)

    #expect(calls.value.map(\.method) == ["session.create", "config.set", "config.set", "prompt.submit"])
    #expect(calls.value[safe: 1]?.params["key"]?.stringValue == "model")
    #expect(calls.value[safe: 1]?.params["value"]?.stringValue == "claude-sonnet-4-6 --provider anthropic")
    #expect(calls.value[safe: 1]?.params["session_id"]?.stringValue == "live1")
    #expect(calls.value[safe: 2]?.params["key"]?.stringValue == "reasoning")
    #expect(calls.value[safe: 2]?.params["value"]?.stringValue == "high")
    #expect(store.state.model == "claude-sonnet-4-6")
  }

  @Test func pendingModelUsesSessionMutateOnAnAuthorityHost() async {
    let calls = LockIsolated<[Call]>([])
    var state = fresh()
    state.isSessionAuthority = true
    let store = makeStore(state, calls: calls)
    await openChat(store, typing: "hello")
    await pickBeforeSend(store)
    await store.send(.modelPicker(.dismiss))
    calls.setValue([])

    await store.send(.composerSubmitted)
    await settle(store)

    let methods = calls.value.map(\.method)
    #expect(methods.first == "session.create")
    #expect(methods.last == "prompt.submit")
    #expect(methods.contains("session.mutate"))
    #expect(!calls.value.contains { $0.method == "config.set" && $0.params["key"]?.stringValue == "model" })
    let mutate = calls.value.firstIndex { $0.method == "session.mutate" } ?? .max
    #expect(calls.value[safe: mutate]?.params["operation"]?.stringValue == "model")
    #expect(mutate < (methods.firstIndex(of: "prompt.submit") ?? .min))
  }

  @Test func confirmationRequiredOnAnAuthorityHostStopsTheSend() async {
    let calls = LockIsolated<[Call]>([])
    var state = fresh()
    state.isSessionAuthority = true
    let store = makeStore(state, calls: calls) { method, params in
      if method == "session.mutate" {
        return .object([
          "status": .string("confirmation_required"), "confirm": .string("tok"),
          "confirm_message": .string("Costly model."),
        ])
      }
      return try Self.reply(method, params)
    }
    await openChat(store, typing: "hello")
    await pickBeforeSend(store)
    await store.send(.modelPicker(.dismiss))

    await store.send(.composerSubmitted)
    await settle(store)

    #expect(!calls.value.map(\.method).contains("prompt.submit"))
    // Rolled back to the profile's current model the session-less load reported.
    #expect(store.state.model == "claude-opus-4-8")
    #expect(store.state.composerText == "hello")
    #expect(!store.state.isSending)
    #expect(store.state.liveSessionID == "live1")
    #expect(store.state.pendingModelConfirmation?.token == "tok")
    #expect(store.state.errorBanner?.contains("Costly model.") == true)
  }

  @Test func failedModelWriteStopsTheSendAndKeepsTheSession() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls) { method, params in
      if method == "config.set", params["key"]?.stringValue == "model" {
        throw GatewayError.server("unknown model")
      }
      return try Self.reply(method, params)
    }
    await openChat(store, typing: "hello")
    await pickBeforeSend(store, effort: "high")
    await store.send(.modelPicker(.dismiss))
    calls.setValue([])

    await store.send(.composerSubmitted)
    await settle(store)

    // The effort never went out: the model failure stopped the run before it.
    #expect(calls.value.map(\.method) == ["session.create", "config.set"])
    #expect(store.state.errorBanner == "Couldn’t change model: unknown model")
    #expect(store.state.model == "claude-opus-4-8") // the chip rolls back
    #expect(store.state.reasoningEffort == nil)
    #expect(store.state.composerText == "hello")
    #expect(store.state.transcript.isEmpty)
    #expect(store.state.liveSessionID == "live1")
    #expect(!store.state.isSending)

    // The retry sends on the kept session: no second create.
    calls.setValue([])
    await store.send(.composerSubmitted)
    await settle(store)
    #expect(calls.value.map(\.method) == ["prompt.submit"])
  }

  @Test func failedEffortWriteStopsTheSend() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls) { method, params in
      if method == "config.set", params["key"]?.stringValue == "reasoning" {
        throw GatewayError.server("unknown reasoning value: ultra")
      }
      return try Self.reply(method, params)
    }
    await openChat(store, typing: "hello")
    await pickBeforeSend(store, effort: "ultra")
    await store.send(.modelPicker(.dismiss))
    calls.setValue([])

    await store.send(.composerSubmitted)
    await settle(store)

    #expect(calls.value.map(\.method) == ["session.create", "config.set", "config.set"])
    #expect(!store.state.extendedReasoningSupported) // the 4002 latch applies as today
    #expect(store.state.reasoningEffort == nil)
    #expect(store.state.composerText == "hello")
    #expect(!store.state.isSending)
  }

  // MARK: Model picker before the first send

  @Test func chipTapLoadsModelOptionsSessionless() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls)
    await openChat(store)
    calls.setValue([])

    await store.send(.modelChipTapped)
    await store.send(.modelPicker(.presented(.task)))
    await settle(store)

    #expect(calls.value == [Call(method: "model.options", params: .object([
      "explicit_only": .bool(true), "profile": .string("work"),
    ]))])
    #expect(store.state.modelPicker?.options != nil)
    #expect(store.state.liveSessionID == nil)
    // The chip names the profile's current model before any session exists.
    #expect(store.state.model == "claude-opus-4-8")
  }

  @Test func refusedSessionlessModelOptionsCreatesTheSessionOnTheChipTap() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls) { method, params in
      if method == "model.options", params["session_id"] == nil {
        throw GatewayError.server("invalid params for model.options: session_id: Field required")
      }
      return try Self.reply(method, params)
    }
    await openChat(store)
    calls.setValue([])

    await store.send(.modelChipTapped)
    await store.send(.modelPicker(.presented(.task)))
    await settle(store)

    #expect(calls.value.map(\.method) == ["model.options", "session.create", "model.options"])
    #expect(calls.value[safe: 2]?.params["session_id"]?.stringValue == "live1")
    #expect(store.state.liveSessionID == "live1")
    #expect(store.state.modelPicker?.sessionID == "live1")
    #expect(store.state.modelPicker?.options != nil)
    #expect(store.state.modelPicker?.error == nil)
  }

  // MARK: Slash commands

  @Test func refusedOpenCatalogLoadsOnACommandShapedFirstSend() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls) { method, params in
      if method == "commands.catalog", params["session_id"] == nil {
        throw GatewayError.server("invalid params for commands.catalog")
      }
      return try Self.reply(method, params)
    }
    await openChat(store, typing: "/status")
    #expect(store.state.commandCatalog == nil)
    #expect(!store.state.commandsUnsupported)
    calls.setValue([])

    await store.send(.composerSubmitted)
    await settle(store)

    let methods = calls.value.map(\.method)
    #expect(Array(methods.prefix(3)) == ["session.create", "commands.catalog", "slash.exec"])
    #expect(calls.value[safe: 1]?.params["session_id"]?.stringValue == "live1")
    #expect(!methods.contains("prompt.submit"))
    #expect(store.state.commandCatalog != nil)
  }

  @Test func commandShapedTextNotInTheCatalogFallsThroughToPromptSubmit() async {
    let calls = LockIsolated<[Call]>([])
    let store = makeStore(fresh(), calls: calls) { method, params in
      if method == "commands.catalog", params["session_id"] == nil {
        throw GatewayError.server("invalid params for commands.catalog")
      }
      return try Self.reply(method, params)
    }
    await openChat(store, typing: "/nosuchcommand please")
    calls.setValue([])

    await store.send(.composerSubmitted)
    await settle(store)

    #expect(calls.value.map(\.method) == ["session.create", "commands.catalog", "prompt.submit"])
    #expect(calls.value[safe: 2]?.params["text"]?.stringValue == "/nosuchcommand please")
    guard case let .message(_, text, _) = store.state.transcript.last?.kind else {
      Issue.record("no user row"); return
    }
    #expect(text == "/nosuchcommand please")
  }

  // MARK: Branches stay on the old gate

  /// `needsFirstCreate` lets only a new PLAIN chat send without a live id; a branch (seeded
  /// or attached) and a resumed chat keep the live-id gate (the reap-recovery race stays shut).
  @Test func aSeededBranchWithNoLiveIDStillCannotSend() {
    let plain = ChatFeature.State(connection: conn, composerText: "hi", status: .ready)
    #expect(plain.liveSessionID == nil)
    #expect(plain.canSend)

    var seeded = ChatFeature.State(connection: conn, composerText: "hi", status: .ready)
    seeded.branchSeed = .init(text: "seed", parentSessionID: "parent")
    #expect(seeded.liveSessionID == nil)
    #expect(!seeded.canSend)

    var attached = ChatFeature.State(connection: conn, composerText: "hi", status: .ready)
    attached.attachLiveSessionID = "branch-live"
    #expect(!attached.canSend)

    let resumed = ChatFeature.State(
      connection: conn, resumeStoredID: "stored", composerText: "hi", status: .ready
    )
    #expect(!resumed.canSend)

    // Not connected yet: nothing can be created.
    let dialing = ChatFeature.State(connection: conn, composerText: "hi")
    #expect(!dialing.canSend)
  }

  /// A spent branch seed on `.ready` degrades to a fresh chat at once (banner + seed drop +
  /// `session.create`), not on the first send: the slot was opened for the branch.
  @Test func spentBranchSeedStillCreatesOnReady() async {
    let calls = LockIsolated<[Call]>([])
    var state = ChatFeature.State(connection: conn, resumeStoredID: nil)
    state.branchSeed = .init(text: "seed", parentSessionID: "parent")
    state.hasReplayedBranchSeed = true
    let store = makeStore(state, calls: calls)

    await store.send(.gatewayEvent(.ready))
    await settle(store)

    #expect(calls.value.first?.method == "session.create")
    #expect(store.state.branchSeed == nil)
    #expect(store.state.liveSessionID == "live1")
    #expect(store.state.errorBanner == "Couldn’t restore the branch — starting a fresh chat.")
  }
}

private extension Array {
  /// Out-of-range reads are `nil`, so a wrong call order records a failure instead of
  /// crashing the run (these tests also run against the pre-fix base).
  subscript(safe index: Int) -> Element? {
    indices.contains(index) ? self[index] : nil
  }
}
