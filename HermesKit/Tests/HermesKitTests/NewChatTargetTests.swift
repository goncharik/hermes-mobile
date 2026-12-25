import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// Where a new chat goes (#63): it starts on the server and profile of the last new chat that was
/// SENT, the empty hero's menus put it elsewhere, and the first send creates it on that pair.
///
/// The app runs `.test`, the first of the listed servers; `.other` is the second one. The gateway
/// stub connects at once and answers the first send; `Calls` records which server was dialled and
/// what `session.create` carried.
@MainActor
struct NewChatTargetTests {
  private let preferences = PreferencesClient.inMemory()
  private let keychain = KeychainClient.inMemory()
  private let calls = Calls()
  private let connection = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok")

  private final class Calls: Sendable {
    let dials = LockIsolated<[ServerConnection]>([])
    let creates = LockIsolated<[JSONValue]>([])
    let failsCreate = LockIsolated(false)
    /// Tokens the servers no longer take: a dial with one closes without a `.ready`.
    let refusedTokens = LockIsolated<Set<String>>([])
  }

  nonisolated private static let profiles: [ServerID: [Profile]] = [
    .test: [Profile(name: "default", isDefault: true), Profile(name: "work"), Profile(name: "home")],
    .other: [Profile(name: "default", isDefault: true), Profile(name: "coder")],
  ]

  init() throws {
    preferences.saveServers([
      Server(id: .test, address: "http://mac.tailnet:9119"),
      Server(id: .other, name: "Studio", address: "http://studio.tailnet:9119"),
    ])
    try keychain.saveSession(.test, .token("tok"))
    try keychain.saveSession(.other, .token("tok-2"))
  }

  private func makeStore(
    listProfile: String = "default", layout: AppFeature.Layout = .compact,
    profiles: [ServerID: [Profile]] = Self.profiles, clock: TestClock<Duration> = TestClock()
  ) -> TestStoreOf<AppFeature> {
    let home = SessionListFeature.State(
      connection: connection,
      profiles: IdentifiedArray(uniqueElements: profiles[.test] ?? []),
      selectedProfileName: listProfile, profilesSupported: true
    )
    let store = TestStore(initialState: AppFeature.State(home: home, layout: layout)) {
      AppFeature()
    } withDependencies: { [preferences, keychain, calls] in
      $0.preferences = preferences
      $0.keychain = keychain
      $0.continuousClock = clock
      $0.chatSnapshot = .inMemory()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.uuid = .incrementing
      $0.push = PushClient.inMemory().client
      $0.hermesProfiles.list = { @Sendable in profiles[$0.serverID] ?? [] }
      $0.hermesProfiles.sessions = { @Sendable _, _, _, _, _, _, _ in [] }
      $0.hermesREST.cronJobs = { @Sendable _, _ in [] }
      $0.hermesREST.pushPluginStatus = { @Sendable _ in .unknown }
      $0.hermesGateway.connect = { @Sendable connection in
        calls.dials.withValue { $0.append(connection) }
        let isRefused = connection.token.map(calls.refusedTokens.value.contains) ?? false
        return AsyncStream {
          if isRefused { $0.finish() } else { $0.yield(GatewayFrame(.ready)) }
        }
      }
      $0.hermesGateway.send = { @Sendable method, params in
        guard method == "session.create" else { return .object([:]) }
        calls.creates.withValue { $0.append(params) }
        if calls.failsCreate.value { throw GatewayError.server("boom") }
        return .object([
          "session_id": .string("live-new"), "stored_session_id": .string("stored-new"),
        ])
      }
    }
    store.exhaustivity = .off
    return store
  }

  /// "New session" from the list, connected.
  private func openNewChat(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.home(.delegate(.createSession(initialComposerText: nil))))
    if store.state.layout == .compact { await store.send(.liveChat(.task)) }
    await store.receive(\.liveChat.gatewayFrame)
  }

  /// The first message, up to the turn the server starts for it.
  private func sendFirstMessage(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.liveChat(.binding(.set(\.composerText, "hello"))))
    await store.send(.liveChat(.composerSubmitted))
    await store.receive(\.liveChat.firstSendCreated)
    await store.send(.liveChat(.gatewayEvent(.messageStart)))
    await store.skipReceivedActions(strict: false)
  }

  private func pickServer(_ id: ServerID, _ store: TestStoreOf<AppFeature>) async {
    await store.send(.liveChat(.newChatServerTapped(id)))
    await store.receive(\.switchLiveChat)
    await store.receive(\.liveChat.gatewayFrame)
    await store.receive(\.newChatProfilesLoaded)
  }

  private func pickProfile(_ name: String, _ store: TestStoreOf<AppFeature>) async {
    await store.send(.liveChat(.newChatProfileTapped(name: name)))
    await store.receive(\.switchLiveChat)
    await store.receive(\.liveChat.gatewayFrame)
  }

  private func expectTarget(
    _ store: TestStoreOf<AppFeature>, _ server: ServerID, _ profile: String?,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(store.state.liveChat?.connection.serverID == server, sourceLocation: sourceLocation)
    #expect(store.state.liveChat?.profileName == profile, sourceLocation: sourceLocation)
  }

  private func end(_ store: TestStoreOf<AppFeature>) async {
    await store.skipReceivedActions(strict: false)
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: Last used values

  @Test func startsFromTheLastSentChat() async {
    let first = makeStore()
    await openNewChat(first)
    // Nothing was sent yet: the server the app runs, its default profile.
    expectTarget(first, .test, "default")
    await pickServer(.other, first)
    await pickProfile("coder", first)
    await sendFirstMessage(first)
    await end(first)

    let next = makeStore()
    await openNewChat(next)
    expectTarget(next, .other, "coder")
    #expect(next.state.liveChat?.connection.auth == .token("tok-2"))
    await end(next)
  }

  @Test func eachServerRemembersItsLastProfile() async {
    preferences.rememberNewChat(on: .other, profileName: "coder")
    preferences.rememberNewChat(on: .test, profileName: "work")
    let store = makeStore()

    await openNewChat(store)
    expectTarget(store, .test, "work")
    await pickServer(.other, store)
    expectTarget(store, .other, "coder")
    await store.send(.liveChat(.newChatServerTapped(.test)))
    await store.receive(\.switchLiveChat)
    expectTarget(store, .test, "work")
    await end(store)
  }

  @Test func aMenuChoiceAloneIsNotRemembered() async {
    preferences.rememberNewChat(on: .test, profileName: "work")
    let store = makeStore()
    await openNewChat(store)
    await pickServer(.other, store)
    await pickProfile("coder", store)

    #expect(preferences.loadLastUsedServer() == .test)
    #expect(preferences.loadLastUsedProfile(.other) == nil)

    // A first send that failed is no use of the pair either, and leaves the menus open.
    calls.failsCreate.setValue(true)
    await store.send(.liveChat(.binding(.set(\.composerText, "hello"))))
    await store.send(.liveChat(.composerSubmitted))
    await store.receive(\.liveChat.firstSendCreated)
    #expect(preferences.loadLastUsedServer() == .test)
    #expect(preferences.loadLastUsedProfile(.other) == nil)
    #expect(store.state.liveChat?.newChatPrompt?.isEnabled == true)

    // The next new chat starts from the last sent one again.
    await store.send(.liveChat(.binding(.set(\.composerText, ""))))
    await store.send(.home(.delegate(.createSession(initialComposerText: nil))))
    await store.receive(\.fillLiveChat)
    expectTarget(store, .test, "work")
    await end(store)
  }

  @Test func theListSelectionDoesNotChangeIt() async {
    preferences.rememberNewChat(on: .test, profileName: "work")
    let store = makeStore(listProfile: "work")

    await store.send(.home(.selectProfile(name: "home")))
    #expect(store.state.home?.selectedProfileName == "home")
    #expect(preferences.loadSelectedProfileID(.test) == "home")
    #expect(preferences.loadLastUsedProfile(.test) == "work")

    await openNewChat(store)
    expectTarget(store, .test, "work")
    // Nor does it move a new chat that is already open.
    await store.send(.home(.selectProfile(name: "default")))
    expectTarget(store, .test, "work")

    // The list starts from the last used profile only while it has no selection of its own.
    let list = SessionListFeature.State.self
    #expect(list.persistedProfileName(preferences, server: .test) == "default")
    preferences.clearSelectedProfileID(.test)
    #expect(list.persistedProfileName(preferences, server: .test) == "work")
    await end(store)
  }

  // MARK: Switching

  @Test func switchingProfileKeepsTextAndAttachments() async {
    let store = makeStore()
    await openNewChat(store)
    let attachment = ComposerAttachment.stub
    await store.send(.liveChat(.binding(.set(\.composerText, "a draft"))))
    await store.send(.liveChat(.attachmentAdded(attachment)))

    await store.send(.liveChat(.newChatProfileTapped(name: "work")))
    // The old socket goes through the slot teardown, then the new chat is dialled.
    await store.receive(\.liveChat.teardown)
    await store.receive(\.clearLiveChat)
    await store.receive(\.switchLiveChat)
    await store.receive(\.liveChat.gatewayFrame)

    expectTarget(store, .test, "work")
    #expect(store.state.liveChat?.composerText == "a draft")
    #expect(store.state.liveChat?.attachments == [attachment])
    #expect(store.state.liveChat?.status == .ready)
    #expect(calls.dials.value.count == 2)
    // The screen under it is the same one.
    #expect(store.state.path.count == 1)
    #expect(calls.creates.value.isEmpty)
    await end(store)
  }

  @Test func switchingServerKeepsTextAndAttachments() async {
    let store = makeStore()
    await openNewChat(store)
    let attachment = ComposerAttachment.stub
    await store.send(.liveChat(.binding(.set(\.composerText, "a draft"))))
    await store.send(.liveChat(.attachmentAdded(attachment)))

    await store.send(.liveChat(.newChatServerTapped(.other)))
    await store.receive(\.liveChat.teardown)
    await store.receive(\.clearLiveChat)
    await store.receive(\.switchLiveChat)
    await store.receive(\.liveChat.gatewayFrame)
    // Nothing is stored about this server, so whether it has profiles comes with the connection;
    // the chat then moves into its default one the same way.
    expectTarget(store, .other, nil)
    await store.receive(\.newChatProfilesLoaded)
    await store.receive(\.switchLiveChat)
    await store.receive(\.liveChat.gatewayFrame)

    expectTarget(store, .other, "default")
    #expect(store.state.liveChat?.composerText == "a draft")
    #expect(store.state.liveChat?.attachments == [attachment])
    #expect(calls.dials.value.map(\.serverID) == [.test, .other, .other])
    #expect(calls.dials.value.last?.auth == .token("tok-2"))
    let prompt = store.state.liveChat?.newChatPrompt
    #expect(prompt?.server?.shortName == "Studio")
    #expect(prompt?.servers.map(\.shortName) == ["mac.tailnet", "Studio"])
    // The menu has the profiles of the chosen server.
    #expect(prompt?.profiles.map(\.name) == ["default", "coder"])
    #expect(calls.creates.value.isEmpty)
    await end(store)
  }

  @Test func switchingDropsThePickedModel() async {
    let store = makeStore()
    await openNewChat(store)
    store.dependencies.hermesGateway.send = { @Sendable method, _ in
      method == "model.options" ? FirstSendDetachedTeardownTests.options : .object([:])
    }
    await store.send(.liveChat(.modelChipTapped))
    await store.send(.liveChat(.modelPicker(.presented(.task))))
    await store.receive(\.liveChat.modelPicker)
    await store.send(.liveChat(.modelPicker(.presented(.modelRowTapped(
      model: "claude-sonnet-4-6", providerSlug: "anthropic"
    )))))
    await store.send(.liveChat(.modelPicker(.dismiss)))
    #expect(store.state.liveChat?.model == "claude-sonnet-4-6")
    #expect(store.state.liveChat?.pendingModelPick != nil)

    await pickProfile("work", store)
    #expect(store.state.liveChat?.model != "claude-sonnet-4-6")
    #expect(store.state.liveChat != nil)
    #expect(store.state.liveChat?.pendingModelPick == nil)
    await end(store)
  }

  @Test func theFirstSendGoesToTheChosenPair() async {
    let store = makeStore()
    await openNewChat(store)
    await pickServer(.other, store)
    await pickProfile("coder", store)
    #expect(calls.creates.value.isEmpty)

    await sendFirstMessage(store)
    #expect(calls.dials.value.last?.serverID == .other)
    #expect(calls.creates.value.map { $0["profile"]?.stringValue } == ["coder"])
    #expect(store.state.liveChat?.chatID?.serverID == .other)
    #expect(preferences.loadLastUsedServer() == .other)
    #expect(preferences.loadLastUsedProfile(.other) == "coder")
    #expect(preferences.loadLastUsedProfile(.test) == nil)
    await end(store)
  }

  @Test func menusAreOffWhileInputLoads() async {
    let store = makeStore()
    await openNewChat(store)
    #expect(store.state.liveChat?.newChatPrompt?.isEnabled == true)

    // A tap that still gets through does nothing.
    func expectOff(_ what: Comment) async {
      #expect(store.state.liveChat?.newChatPrompt?.isEnabled == false, what)
      await store.send(.liveChat(.newChatProfileTapped(name: "work")))
      await store.send(.liveChat(.newChatServerTapped(.other)))
      expectTarget(store, .test, "default")
    }

    let (picked, gate) = AsyncStream.makeStream(of: Void.self)
    let wait = UncheckedSendable(picked)
    store.dependencies.attachmentPicker.pickPhotos = { @Sendable in
      for await _ in wait.value { break }
      return PickedBatch()
    }
    await store.send(.liveChat(.attachPhotosTapped))
    await expectOff("attachment")
    gate.yield()
    await store.receive(\.liveChat.attachmentPickFinished)
    #expect(store.state.liveChat?.newChatPrompt?.isEnabled == true)

    var chat = ChatFeature.State(connection: connection)
    chat.pendingPasteCount = 1
    #expect(chat.newChatPrompt?.isEnabled == false, "paste")
    chat.pendingPasteCount = 0
    for recording in [
      ChatFeature.State.RecordingState.requestingPermission, .recording, .transcribing,
    ] {
      chat.recording = recording
      #expect(chat.newChatPrompt?.isEnabled == false, "\(recording)")
    }
    chat.recording = .idle
    #expect(chat.newChatPrompt?.isEnabled == true)
    chat.firstSendPhase = .creating
    #expect(chat.newChatPrompt?.isEnabled != true, "first send")
    await end(store)
  }

  @Test func theTargetIsFixedAfterTheFirstSend() async {
    let store = makeStore()
    await openNewChat(store)
    await sendFirstMessage(store)

    #expect(store.state.liveChat?.newChatPrompt == nil)
    await store.send(.liveChat(.newChatProfileTapped(name: "work")))
    await store.send(.liveChat(.newChatServerTapped(.other)))
    expectTarget(store, .test, "default")
    #expect(calls.dials.value.count == 1)

    // An emptied chat is an existing one: the tagline, no menus.
    var emptied = ChatFeature.State(connection: connection)
    emptied.storedSessionID = "s1"
    #expect(emptied.newChatPrompt == nil)
    await end(store)
  }

  // MARK: Fallbacks

  @Test func aDeletedProfileFallsBackToDefault() async {
    preferences.rememberNewChat(on: .test, profileName: "gone")
    let store = makeStore()
    await openNewChat(store)
    expectTarget(store, .test, "default")

    // One deleted under an open new chat moves it too.
    await pickProfile("work", store)
    await store.send(.home(.deleteProfileSucceeded(name: "work", server: .test)))
    await store.receive(\.switchLiveChat)
    expectTarget(store, .test, "default")
    await end(store)

    // On a server the list does not run the profiles arrive with the chat's connection.
    preferences.rememberNewChat(on: .other, profileName: "gone")
    let other = makeStore()
    await openNewChat(other)
    expectTarget(other, .other, "gone")
    await other.receive(\.switchLiveChat)
    expectTarget(other, .other, "default")
    await end(other)

    // And a server that is gone falls back to the first one.
    preferences.saveServers([Server(id: .test, address: "http://mac.tailnet:9119")])
    let last = makeStore()
    await openNewChat(last)
    expectTarget(last, .test, "default")
    // With one server there is no server line.
    #expect(last.state.liveChat?.newChatPrompt?.server == nil)
    #expect(last.state.liveChat?.newChatPrompt?.profileName == "default")
    await end(last)
  }

  /// A server whose sign-in cannot be read is no start for a new chat, and the chat stays where
  /// it was started once it can be.
  @Test func anUnreadableSignInFallsBackToTheOwnServer() async throws {
    preferences.rememberNewChat(on: .other, profileName: "coder")
    try keychain.deleteSession(.other)
    let store = makeStore()
    await openNewChat(store)
    expectTarget(store, .test, "default")
    try keychain.saveSession(.other, .token("tok-2"))
    await store.send(.liveChat(.binding(.set(\.composerText, "x"))))
    await store.skipReceivedActions(strict: false)
    expectTarget(store, .test, "default")
    await end(store)
  }

  @Test func aServerWithoutProfilesAsksWithoutOne() async {
    let store = makeStore()
    store.dependencies.hermesProfiles.list = { @Sendable _ in throw RESTError.notFound }
    preferences.rememberNewChat(on: .other, profileName: "coder")
    await openNewChat(store)
    await store.receive(\.switchLiveChat)
    expectTarget(store, .other, nil)
    let prompt = store.state.liveChat?.newChatPrompt
    #expect(prompt != nil)
    #expect(prompt?.profileName == nil)
    #expect(prompt?.profiles == [])
    #expect(preferences.loadLastUsedProfile(.other) == nil)
    await end(store)
  }

  // MARK: Every way in

  @Test func quickActionsAndLinksUseTheLastUsedPair() async {
    preferences.rememberNewChat(on: .other, profileName: "coder")

    // Home Screen quick actions, Shortcuts and the widget's "New chat" link are all intents.
    let links: [LaunchIntent] = [.newChat, .newChatWithDictation, .newChatWithCamera, .newChatWithPhotos]
    for intent in LaunchIntent.quickActions + links.compactMap({
      WidgetDeepLink.intent(from: WidgetDeepLink.url(for: $0))
    }) {
      let store = makeStore(listProfile: "home")
      await store.send(.launchIntentReceived(intent))
      expectTarget(store, .other, "coder")
      await end(store)
    }

    // "Ask my agent" stays on the server it was opened from.
    let ask = makeStore()
    await ask.send(.home(.delegate(.createSession(initialComposerText: "Install", server: .test))))
    expectTarget(ask, .test, "default")
    #expect(ask.state.liveChat?.composerText == "Install")
    await end(ask)
  }

  /// "Ask agent" on the page of a server the app does not run.
  @Test func askAgentChatOpensOnThePagesServer() async {
    preferences.rememberNewChat(on: .test, profileName: "work")
    let store = makeStore()
    let page = ServerConnection(
      serverID: .other, baseURL: URL(string: "http://studio.tailnet:9119")!, auth: .token("tok-2")
    )
    await store.send(.home(.selectTab(.settings)))
    await store.send(.home(.settings(.presented(.delegate(.server(page, .installPushPlugin))))))
    await store.receive(\.home.delegate.createSession)
    #expect(store.state.home?.settings == nil)
    expectTarget(store, .other, nil)
    #expect(store.state.liveChat?.connection == page)

    // The chat connects and moves into the server's default profile, with the prompt kept.
    await store.send(.liveChat(.task))
    await store.receive(\.newChatProfilesLoaded)
    await store.receive(\.switchLiveChat)
    await store.receive(\.liveChat.gatewayFrame)
    expectTarget(store, .other, "default")
    #expect(store.state.liveChat?.composerText == PushSetup.installPrompt)
    #expect(store.state.liveChat?.transcript.isEmpty == true)
    #expect(calls.creates.value.isEmpty)

    #expect(preferences.loadLastUsedServer() == .test)
    #expect(preferences.loadLastUsedProfile(.test) == "work")
    #expect(preferences.loadLastUsedProfile(.other) == nil)
    await end(store)
  }

  @Test func theIPadSeatFollowsTheLastUsedPair() async {
    preferences.rememberNewChat(on: .other, profileName: "coder")
    let store = makeStore(listProfile: "home")
    await store.send(.layoutChanged(.regular))
    // The empty chat beside the list.
    expectTarget(store, .other, "coder")
    #expect(store.state.path.isEmpty)

    // The list's own selection doesn't move it.
    await store.send(.home(.selectProfile(name: "work")))
    expectTarget(store, .other, "coder")
    await end(store)
  }

  // MARK: A chat on another server than the list

  @Test func aBranchOpensOnTheChatsServer() async {
    preferences.rememberNewChat(on: .other, profileName: "coder")
    let store = makeStore()
    await openNewChat(store)
    await sendFirstMessage(store)
    await store.send(.liveChat(.delegate(.branchCreated(.init(
      handle: SessionHandle(sessionID: "live-b", storedSessionID: "branch"), seed: nil
    )))))
    await store.receive(\.fillLiveChat)
    expectTarget(store, .other, "coder")
    #expect(store.state.liveChat?.storedSessionID == "branch")
    await end(store)
  }

  /// A sign-in on one server (from its page) touches the open chat only when it is on that one.
  @Test func aSignInAsAnotherUserTouchesOnlyChatsOnThatServer() async {
    preferences.rememberNewChat(on: .other, profileName: "coder")
    let store = makeStore()
    await openNewChat(store)
    await store.send(.liveChat(.binding(.set(\.composerText, "a draft"))))

    let own = ServerConnection(
      serverID: .test, baseURL: connection.baseURL, auth: .token("another")
    )
    await store.send(.home(.delegate(.serverSignedIn(own, sameUser: false))))
    #expect(store.state.home?.connection == own)
    expectTarget(store, .other, "coder")
    #expect(store.state.liveChat?.composerText == "a draft")
    #expect(store.state.path.count == 1)

    let other = ServerConnection(
      serverID: .other, baseURL: URL(string: "http://studio.tailnet:9119")!, auth: .token("another")
    )
    await store.send(.home(.delegate(.serverSignedIn(other, sameUser: false))))
    await store.receive(\.clearLiveChat)
    #expect(store.state.liveChat == nil)
    #expect(store.state.path.isEmpty)
    #expect(store.state.home?.connection == own)
    #expect(preferences.loadLastUsedProfile(.other) == nil)
    await end(store)
  }

  // MARK: A token saved on a server's page

  /// The sign-in the server's page has after "Save token", which the page stored already.
  private func savedToken(on server: ServerID) throws -> ServerConnection {
    try keychain.saveSession(server, .token("fresh"))
    let address = server == .test ? connection.baseURL : URL(string: "http://studio.tailnet:9119")!
    return ServerConnection(serverID: server, baseURL: address, auth: .token("fresh"))
  }

  private func saveToken(_ page: ServerConnection, _ store: TestStoreOf<AppFeature>) async {
    await store.send(.home(.settings(.presented(.delegate(.server(page, .tokenSaved))))))
    await store.receive(\.home.delegate.serverSignedIn)
  }

  enum WayToNewChat: CaseIterable { case askAgent, newSession }

  /// The empty chat beside the list on an iPad, on a server whose token has changed.
  @Test(arguments: [ServerID.test, .other], WayToNewChat.allCases)
  func aSavedTokenReachesTheOpenChat(server: ServerID, way: WayToNewChat) async throws {
    preferences.rememberNewChat(on: server, profileName: server == .test ? "work" : "coder")
    calls.refusedTokens.setValue(["tok", "tok-2"])
    let clock = TestClock()
    let store = makeStore(clock: clock)
    await store.send(.layoutChanged(.regular))
    await store.send(.liveChat(.task))
    await store.receive(\.liveChat.gatewayClosed)
    #expect(store.state.liveChat?.connection.serverID == server)
    #expect(store.state.liveChat?.status != .ready)
    await store.send(.liveChat(.binding(.set(\.composerText, "a draft"))))
    await store.send(.home(.selectTab(.settings)))

    let page = try savedToken(on: server)
    let dialsBefore = calls.dials.value.count
    #expect(dialsBefore > 0)
    await saveToken(page, store)
    await store.receive(\.liveChat.gatewayFrame)
    #expect(store.state.liveChat?.status == .ready)
    #expect(store.state.liveChat?.connection == page)
    #expect(store.state.liveChat?.composerText == "a draft")
    #expect(store.state.home?.settings != nil)
    #expect(store.state.home?.connection.token == (server == .test ? "fresh" : "tok"))

    switch way {
    case .askAgent:
      await store.send(.home(.settings(.presented(.delegate(.server(page, .installPushPlugin))))))
      await store.receive(\.home.delegate.createSession)
      #expect(store.state.liveChat?.composerText == PushSetup.installPrompt)
    case .newSession:
      await store.send(.home(.delegate(.createSession(initialComposerText: nil))))
      #expect(store.state.liveChat?.composerText == "")
    }
    await store.skipReceivedActions(strict: false)
    #expect(store.state.liveChat?.connection == page)

    // The retry the old token had waiting is gone, and a dropped socket dials with the new one.
    await store.send(.liveChat(.gatewayClosed))
    await clock.advance(by: .seconds(120))
    await store.receive(\.liveChat.gatewayFrame)
    let dialsAfter = calls.dials.value.dropFirst(dialsBefore)
    #expect(dialsAfter.count == 2)
    #expect(dialsAfter.allSatisfy { $0 == page })
    await end(store)
  }

  @Test(arguments: [ServerID.test, .other])
  func aSavedTokenKeepsAWorkingSocket(server: ServerID) async throws {
    preferences.rememberNewChat(on: server, profileName: server == .test ? "work" : "coder")
    let clock = TestClock()
    let store = makeStore(clock: clock)
    await openNewChat(store)
    #expect(store.state.liveChat?.status == .ready)
    await store.send(.liveChat(.binding(.set(\.composerText, "a draft"))))
    await store.send(.home(.selectTab(.settings)))

    let page = try savedToken(on: server)
    await saveToken(page, store)
    await store.skipReceivedActions(strict: false)
    #expect(calls.dials.value.count == 1)
    #expect(store.state.liveChat?.status == .ready)
    #expect(store.state.liveChat?.connection == page)
    #expect(store.state.liveChat?.composerText == "a draft")

    // Its next dial has the new token.
    await store.send(.liveChat(.gatewayClosed))
    await clock.advance(by: .seconds(120))
    await store.receive(\.liveChat.gatewayFrame)
    #expect(calls.dials.value.dropFirst() == [page])
    await end(store)
  }

  /// Not connected, so a sign-in on its own server would dial it again.
  @Test(arguments: [ServerID.test, .other])
  func aSavedTokenLeavesAChatOnAnotherServer(chatServer: ServerID) async throws {
    preferences.rememberNewChat(on: chatServer, profileName: chatServer == .test ? "work" : "coder")
    calls.refusedTokens.setValue(["tok", "tok-2"])
    let store = makeStore()
    await store.send(.layoutChanged(.regular))
    await store.send(.liveChat(.task))
    await store.receive(\.liveChat.gatewayClosed)
    await store.send(.liveChat(.binding(.set(\.composerText, "a draft"))))
    await store.send(.home(.selectTab(.settings)))
    let chat = try #require(store.state.liveChat)
    #expect(chat.connection.serverID == chatServer)
    let dials = calls.dials.value

    try await saveToken(savedToken(on: chatServer == .test ? .other : .test), store)
    await store.skipReceivedActions(strict: false)
    #expect(store.state.liveChat?.connection == chat.connection)
    #expect(store.state.liveChat?.composerText == "a draft")
    #expect(calls.dials.value == dials)
    await end(store)
  }
}

extension ComposerAttachment {
  fileprivate static var stub: ComposerAttachment {
    ComposerAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!, kind: .image,
      filename: "a.png", mimeType: "image/png", data: Data([1])
    )
  }
}
