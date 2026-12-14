import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// #212: on an agent with the profiles API, every session-scoped RPC a chat sends carries the
/// slot's profile, so a multi-profile gateway doesn't route it to its launch profile. Each flow
/// runs twice: with profile "work" every listed frame has `profile: "work"`; with no profile
/// (no profiles API) no frame has a `profile` key at all. The legacy answers whose contract
/// doesn't declare `profile` (`sudo.respond`, `secret.respond`, `clarify.respond`) keep their
/// exact shape on a profile.
@MainActor
struct ProfileScopedRPCTests {
  private let conn = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "t")
  private func uuid(_ n: Int) -> UUID {
    UUID(uuidString: "00000000-0000-0000-0000-\(String(format: "%012x", n))")!
  }

  nonisolated static let profiles: [String?] = ["work", nil]

  struct Call: Sendable {
    let method: String
    let params: JSONValue
  }

  /// Records every RPC; `reply` answers it (default `{status: streaming}`).
  final class Recorder: Sendable {
    let calls = LockIsolated<[Call]>([])
    let reply: @Sendable (String, JSONValue) throws -> JSONValue

    init(reply: @escaping @Sendable (String, JSONValue) throws -> JSONValue = { _, _ in
      .object(["status": .string("streaming")])
    }) {
      self.reply = reply
    }

    func frames(_ method: String) -> [JSONValue] {
      calls.value.filter { $0.method == method }.map(\.params)
    }
  }

  private func chatStore(_ initial: ChatFeature.State, _ recorder: Recorder) -> TestStoreOf<ChatFeature> {
    let store = TestStore(initialState: initial) { ChatFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.continuousClock = ImmediateClock()
      $0.chatSnapshot = .inMemory()
      $0.preferences = .inMemory()
      $0.hermesGateway.send = { @Sendable method, params in
        recorder.calls.withValue { $0.append(Call(method: method, params: params)) }
        return try recorder.reply(method, params)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func readyState(_ profile: String?) -> ChatFeature.State {
    var state = ChatFeature.State(connection: conn, profileName: profile, status: .ready)
    state.liveSessionID = "live"
    state.storedSessionID = "stored"
    state.awaitsFirstPersist = false
    return state
  }

  /// Every `method` went out at least once; with a profile each such frame carries it, and
  /// without one NO recorded frame (of any method) has a `profile` key.
  private func expectScoped(
    _ recorder: Recorder, _ methods: [String], profile: String?,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    for method in methods {
      let frames = recorder.frames(method)
      #expect(!frames.isEmpty, "\(method) was not sent", sourceLocation: sourceLocation)
      for frame in frames {
        #expect(frame["session_id"] != nil, "\(method) has no session_id", sourceLocation: sourceLocation)
        if let profile {
          #expect(frame["profile"] == .string(profile), "\(method): \(frame)", sourceLocation: sourceLocation)
        }
      }
    }
    if profile == nil {
      let leaked = recorder.calls.value.filter { $0.params["profile"] != nil }.map(\.method)
      #expect(leaked.isEmpty, "profile sent without a profiles API: \(leaked)", sourceLocation: sourceLocation)
    }
  }

  private static let catalog = CommandCatalog(
    commands: [SlashCommand(name: "/status", description: "Show session status")],
    canonical: ["/status": "/status"]
  )

  // MARK: Model picker

  @Test(arguments: profiles)
  func modelOptionsCarriesTheProfile(profile: String?) async {
    let recorder = Recorder { _, _ in .object([:]) }
    let store = TestStore(initialState: ModelPickerFeature.State(sessionID: "live", profile: profile)) {
      ModelPickerFeature()
    } withDependencies: {
      $0.preferences = .inMemory()
      $0.hermesGateway.send = { @Sendable method, params in
        recorder.calls.withValue { $0.append(Call(method: method, params: params)) }
        return try recorder.reply(method, params)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.task)
    await store.finish()
    expectScoped(recorder, ["model.options"], profile: profile)
    #expect(recorder.frames("model.options").first?["explicit_only"] == .bool(true))
  }

  @Test(arguments: profiles)
  func modelChipSeedsThePickerWithTheProfile(profile: String?) async {
    let store = chatStore(readyState(profile), Recorder())
    await store.send(.modelChipTapped)
    #expect(store.state.modelPicker?.sessionID == "live")
    #expect(store.state.modelPicker?.profile == profile)
  }

  @Test(arguments: profiles)
  func modelChipConfigSetCarriesTheProfile(profile: String?) async {
    let recorder = Recorder { _, _ in .object([:]) }
    var initial = readyState(profile)
    initial.modelPicker = ModelPickerFeature.State(sessionID: "live", profile: profile)
    let store = chatStore(initial, recorder)
    await store.send(.pickModel(model: "claude-sonnet-4-6", provider: "anthropic"))
    await store.send(.pickReasoning("high"))
    await store.finish()
    expectScoped(recorder, ["config.set"], profile: profile)
    #expect(recorder.frames("config.set").count == 2)
  }

  // MARK: Hydrate side fetches and attach

  @Test(arguments: profiles)
  func hydrateCatalogAndUsageCarryTheProfile(profile: String?) async {
    let recorder = Recorder { method, _ in
      switch method {
      case "session.resume":
        return .object([
          "session_id": .string("live"), "stored_session_id": .string("stored"),
          "messages": .array([]), "running": .bool(false),
        ])
      default:
        return .object([:])
      }
    }
    let initial = ChatFeature.State(connection: conn, resumeStoredID: "stored", profileName: profile)
    let store = chatStore(initial, recorder)
    await store.send(.gatewayEvent(.ready))
    await store.receive(\.activateResult.success)
    await store.finish()
    expectScoped(recorder, ["session.resume", "commands.catalog", "session.usage"], profile: profile)
    await store.send(.teardown)
  }

  @Test(arguments: profiles)
  func attachLiveActivateCarriesTheProfile(profile: String?) async {
    let recorder = Recorder { method, _ in
      if method == "session.activate" {
        return .object([
          "session_id": .string("branch-live"), "session_key": .string("branch-stored"),
          "messages": .array([]), "running": .bool(false),
        ])
      }
      return .object([:])
    }
    var initial = ChatFeature.State(connection: conn, resumeStoredID: "branch-stored", profileName: profile)
    initial.attachLiveSessionID = "branch-live"
    let store = chatStore(initial, recorder)
    await store.send(.gatewayEvent(.ready))
    await store.receive(\.activateResult.success)
    expectScoped(recorder, ["session.activate"], profile: profile)
    await store.send(.teardown)
  }

  // MARK: Submit paths

  @Test(arguments: profiles)
  func plainSubmitCarriesTheProfile(profile: String?) async {
    let recorder = Recorder()
    var initial = readyState(profile)
    initial.composerText = "hello"
    let store = chatStore(initial, recorder)
    await store.send(.composerSubmitted)
    await store.finish()
    expectScoped(recorder, ["prompt.submit"], profile: profile)
    #expect(recorder.frames("prompt.submit").first?["text"] == .string("hello"))
  }

  @Test(arguments: profiles)
  func queuedDrainSubmitCarriesTheProfile(profile: String?) async {
    let recorder = Recorder()
    var initial = readyState(profile)
    initial.queuedPrompts = [QueuedPrompt(id: uuid(90), text: "next")]
    let store = chatStore(initial, recorder)
    await store.send(.maybeDrainQueue)
    await store.finish()
    expectScoped(recorder, ["prompt.submit"], profile: profile)
    #expect(recorder.frames("prompt.submit").first?["queued"] == .bool(true))
  }

  @Test(arguments: profiles)
  func steerCarriesTheProfile(profile: String?) async {
    let recorder = Recorder { method, _ in
      method == "session.steer" ? .object(["status": .string("queued")]) : .object([:])
    }
    var initial = readyState(profile)
    initial.isSending = true
    initial.queuedPrompts = [QueuedPrompt(id: uuid(90), text: "use tabs")]
    let store = chatStore(initial, recorder)
    await store.send(.queuedPromptSteer(id: uuid(90)))
    await store.receive(\.queuedPromptSteerResult)
    expectScoped(recorder, ["session.steer"], profile: profile)
  }

  @Test(arguments: profiles)
  func attachmentUploadsAndSubmitCarryTheProfile(profile: String?) async {
    let recorder = Recorder { method, _ in
      method == "file.attach" ? .object(["ref_text": .string("@file:notes.txt")]) : .object([:])
    }
    var initial = readyState(profile)
    initial.composerText = "look"
    initial.attachments = [
      ComposerAttachment(id: uuid(1), kind: .image, filename: "p.png", mimeType: "image/png", data: Data([1])),
      ComposerAttachment(id: uuid(2), kind: .pdf, filename: "d.pdf", mimeType: "application/pdf", data: Data([2])),
      ComposerAttachment(id: uuid(3), kind: .file, filename: "notes.txt", mimeType: "text/plain", data: Data([3])),
    ]
    let store = chatStore(initial, recorder)
    await store.send(.composerSubmitted)
    await store.finish()
    expectScoped(
      recorder, ["image.attach_bytes", "pdf.attach", "file.attach", "prompt.submit"], profile: profile
    )
  }

  // MARK: Slash pipeline

  @Test(arguments: profiles)
  func slashExecAndDispatchFallbackCarryTheProfile(profile: String?) async {
    let recorder = Recorder { method, _ in
      switch method {
      case "slash.exec": throw GatewayError.server("needs client dispatch")
      case "command.dispatch": return .object(["type": .string("exec"), "output": .string("ok")])
      default: return .object([:])
      }
    }
    var initial = readyState(profile)
    initial.commandCatalog = Self.catalog
    initial.composerText = "/status"
    let store = chatStore(initial, recorder)
    await store.send(.composerSubmitted)
    await store.finish()
    expectScoped(recorder, ["slash.exec", "command.dispatch"], profile: profile)
  }

  @Test(arguments: profiles)
  func compressCarriesTheProfile(profile: String?) async {
    let recorder = Recorder { _, _ in .object(["message": .string("Compressed.")]) }
    var initial = readyState(profile)
    initial.commandCatalog = Self.catalog
    initial.composerText = "/compress auth flow"
    let store = chatStore(initial, recorder)
    await store.send(.composerSubmitted)
    await store.finish()
    expectScoped(recorder, ["session.compress"], profile: profile)
    #expect(recorder.frames("session.compress").first?["focus_topic"] == .string("auth flow"))
  }

  // MARK: Turn and session controls

  @Test(arguments: profiles)
  func interruptCarriesTheProfile(profile: String?) async {
    let recorder = Recorder { _, _ in .object([:]) }
    var initial = readyState(profile)
    initial.isSending = true
    let store = chatStore(initial, recorder)
    await store.send(.interruptTapped)
    await store.finish()
    expectScoped(recorder, ["session.interrupt"], profile: profile)
  }

  @Test(arguments: profiles)
  func sendNowInterruptCarriesTheProfile(profile: String?) async {
    let recorder = Recorder()
    var initial = readyState(profile)
    initial.isSending = true
    initial.queuedPrompts = [QueuedPrompt(id: uuid(90), text: "now")]
    let store = chatStore(initial, recorder)
    await store.send(.queuedPromptSendNow(id: uuid(90)))
    await store.finish()
    expectScoped(recorder, ["session.interrupt"], profile: profile)
  }

  @Test(arguments: profiles)
  func renameCarriesTheProfile(profile: String?) async {
    let recorder = Recorder { _, _ in .object([:]) }
    var initial = readyState(profile)
    initial.renameDraft = "New title"
    let store = chatStore(initial, recorder)
    await store.send(.confirmRename)
    await store.finish()
    expectScoped(recorder, ["session.title"], profile: profile)
    #expect(recorder.frames("session.title").first?["title"] == .string("New title"))
  }

  @Test(arguments: profiles)
  func legacyApprovalRespondCarriesTheProfile(profile: String?) async {
    let recorder = Recorder { _, _ in .object(["resolved": .number(1)]) }
    var initial = readyState(profile)
    initial.present(.approval(ApprovalRequest(requestID: "a1", command: "rm -rf build")))
    let store = chatStore(initial, recorder)
    await store.send(.respondToApproval(token: store.state.pendingInteractionToken, approve: true, all: false))
    await store.finish()
    expectScoped(recorder, ["approval.respond"], profile: profile)
    #expect(recorder.frames("approval.respond").first?["request_id"] == .string("a1"))
  }

  // MARK: Legacy answers keep their exact shape

  @Test(arguments: [SecretKind.sudo, .secret])
  func legacySecretAnswersOnAProfileHaveNoProfileKey(kind: SecretKind) async {
    let recorder = Recorder { _, _ in .object([:]) }
    var initial = readyState("work")
    initial.present(.secret(kind, SecretPrompt(requestID: "s1", prompt: "Password")))
    let store = chatStore(initial, recorder)
    await store.send(.respondToSecret(token: store.state.pendingInteractionToken, value: "hunter2"))
    await store.finish()
    let method = kind == .sudo ? "sudo.respond" : "secret.respond"
    #expect(recorder.calls.value.map(\.method) == [method])
    #expect(recorder.frames(method) == [.object([
      "session_id": .string("live"), "request_id": .string("s1"),
      (kind == .sudo ? "password" : "value"): .string("hunter2"),
    ])])
  }

  @Test func legacyClarifyAnswerOnAProfileKeepsItsKeys() async {
    let recorder = Recorder { _, _ in .object([:]) }
    var initial = readyState("work")
    initial.present(.clarify(ClarifyRequest(requestID: "c1", question: "Which file?", choices: ["a.txt"])))
    let store = chatStore(initial, recorder)
    await store.send(.skipClarify(token: store.state.pendingInteractionToken))
    await store.finish()
    #expect(recorder.calls.value.map(\.method) == ["clarify.respond"])
    #expect(recorder.frames("clarify.respond") == [.object([
      "session_id": .string("live"), "request_id": .string("c1"), "answer": .string(""),
    ])])
  }
}
