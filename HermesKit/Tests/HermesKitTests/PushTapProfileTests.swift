import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// A push names only a session id, and a chat can be in another profile than the pills show: a new
/// chat goes to the last used one (#63). Its tap opens the chat in its own profile, and a session
/// the server does not find never becomes a new chat.
///
/// The gateway stub keeps its sessions per profile, as the agent does: `session.resume` in the
/// wrong one answers "session not found". A profile it does not have gets `MissingProfile`.
@MainActor
struct PushTapProfileTests {
  private let preferences = PreferencesClient.inMemory()
  private let chats = ChatSnapshotClient.inMemory()
  private let agent = Agent()
  private let push = PushClient.inMemory()
  private let connection = ServerConnection(
    baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok"
  )

  /// How an agent answers a call in a profile it does not have.
  enum MissingProfile: CaseIterable {
    /// Hermes before v2026.9.14.
    case sessionNotFound
    /// Error 4064.
    case doesNotExist
    /// A session-authority host.
    case mismatch

    func message(_ profile: String) -> String {
      switch self {
      case .sessionNotFound: "session not found"
      case .doesNotExist: "Profile '\(profile)' does not exist."
      case .mismatch: "profile_mismatch"
      }
    }
  }

  private final class Agent: Sendable {
    let profiles = LockIsolated<Set<String>>(["default", "work"])
    let missingProfile = LockIsolated(MissingProfile.sessionNotFound)
    /// Session id → profile.
    let sessions = LockIsolated<[String: String]>([:])
    let running = LockIsolated(false)
    let calls = LockIsolated<[String]>([])

    @Sendable func answer(_ method: String, _ params: JSONValue) throws -> JSONValue {
      let profile = params["profile"]?.stringValue ?? "launch"
      calls.withValue { $0.append("\(method) \(profile)") }
      switch method {
      case "session.create":
        sessions.withValue { $0["s-new"] = profile }
        return .object([
          "session_id": .string("live-new"), "stored_session_id": .string("s-new"),
        ])
      case "session.resume":
        guard profile == "launch" || profiles.value.contains(profile) else {
          throw GatewayError.server(missingProfile.value.message(profile))
        }
        guard let id = params["session_id"]?.stringValue, sessions.value[id] == profile else {
          throw GatewayError.server("session not found")
        }
        return .object([
          "session_id": .string("live-again"), "stored_session_id": .string(id),
          "messages": .array([
            .object(["role": .string("user"), "content": .string("hello")]),
          ]),
          "running": .bool(running.value),
        ])
      default:
        return .object([:])
      }
    }

    func count(_ method: String) -> Int { calls.value.count { $0.hasPrefix(method) } }

    /// `GET /api/profiles`; an agent without profiles has no such route.
    @Sendable func profileList(_: ServerConnection) throws -> [Profile] {
      guard !profiles.value.isEmpty else { throw RESTError.notFound }
      return profiles.value.sorted().map { Profile(name: $0, isDefault: $0 == "default") }
    }

    /// `GET /api/sessions/{id}`; `nil` = 404.
    @Sendable func session(
      _ server: ServerConnection, _ id: String, _ profile: String?
    ) -> Session? {
      calls.withValue { $0.append("lookup \(profile ?? "launch")") }
      guard sessions.value[id] == profile ?? "launch" else { return nil }
      return Session(id: ChatID(serverID: server.serverID, profileName: profile, sessionID: id))
    }
  }

  /// The desktop app renamed `work` to `job`.
  private func renameWorkToJob(_ answer: MissingProfile) {
    agent.profiles.setValue(["default", "job"])
    agent.missingProfile.setValue(answer)
  }

  /// The pills show `default`; the last new chat went to `work`.
  private static let pills = SessionFilter(serverID: .test, profileName: "default")

  init() {
    preferences.saveServers([Server(id: .test, address: "http://mac.tailnet:9119")])
    preferences.saveSessionFilter(Self.pills)
    preferences.rememberNewChat(on: .test, profileName: "work")
  }

  private func makeStore(_ state: AppFeature.State) -> TestStoreOf<AppFeature> {
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: { [preferences, chats, agent, push] in
      $0.preferences = preferences
      $0.keychain = .inMemory()
      $0.chatSnapshot = chats
      $0.continuousClock = TestClock()
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      $0.uuid = .incrementing
      $0.push = push.client
      $0.hermesProfiles.list = agent.profileList
      $0.hermesREST.session = agent.session
      $0.hermesProfiles.sessions = { @Sendable _, _, _, _, _, _, _ in [] }
      $0.hermesREST.cronJobs = { @Sendable _, _ in [] }
      $0.hermesREST.setUnread = { @Sendable _, _, _, _ in }
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { $0.yield(GatewayFrame(.ready)) } }
      $0.hermesGateway.send = { @Sendable method, params in try agent.answer(method, params) }
    }
    store.exhaustivity = .off
    return store
  }

  private func listStore(
    filter: SessionFilter? = nil, sessions: IdentifiedArrayOf<Session> = [],
    profiles: IdentifiedArrayOf<Profile> = [], layout: AppFeature.Layout = .compact
  ) -> TestStoreOf<AppFeature> {
    makeStore(AppFeature.State(home: SessionListFeature.State(
      connection: connection, filter: filter ?? Self.pills, sessions: sessions,
      profiles: profiles, profilesSupported: true
    ), layout: layout))
  }

  /// A launch after iOS closed the app, by the tap itself: no list rows are loaded yet.
  private func coldLaunchTap(type: String = "complete") async -> TestStoreOf<AppFeature> {
    let store = makeStore(AppFeature.State())
    await store.send(.pushTapped(PushTap(sessionID: "s1", type: type)))
    await store.send(.autoConnectSucceeded(connection))
    await store.receive(\.pushTapped)
    await store.receive(\.sessionLookedUp)
    return store
  }

  /// Send the first message of a new chat (it goes to `work`) and go back to the list.
  private func startChatAndLeave(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.home(.delegate(.createSession(initialComposerText: nil))))
    #expect(store.state.liveChat?.profileName == "work")
    await store.send(.liveChat(.task))
    await store.receive(\.liveChat.gatewayFrame)
    await store.send(.liveChat(.binding(.set(\.composerText, "hello"))))
    await store.send(.liveChat(.composerSubmitted))
    await store.receive(\.liveChat.firstSendCreated)
    await store.send(.liveChat(.gatewayEvent(.messageStart)))
    await store.skipReceivedActions(strict: false)
    await store.send(.path(.popFrom(id: store.state.path.ids.last!)))
    await store.send(.chatViewDisappeared)
    await store.skipReceivedActions(strict: false)
  }

  private func end(_ store: TestStoreOf<AppFeature>) async {
    await store.skipReceivedActions(strict: false)
    await store.skipInFlightEffects(strict: false)
  }

  /// The tapped chat's view appears, connects and hydrates.
  private func appear(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.liveChat(.task))
    await store.receive(\.liveChat.activateResult)
  }

  private func expectChatInWork(
    _ store: TestStoreOf<AppFeature>, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let chat = store.state.liveChat
    #expect(chat?.chatID == .test("s-new", profile: "work"), sourceLocation: sourceLocation)
    #expect(chat?.liveSessionID == "live-again", sourceLocation: sourceLocation)
    #expect(chat?.errorBanner == nil, sourceLocation: sourceLocation)
    #expect(store.state.path.map(\.sessionKey) == ["s-new"], sourceLocation: sourceLocation)
    #expect(store.state.home?.filter == Self.pills, sourceLocation: sourceLocation)
    // The one create is the first message's.
    #expect(agent.count("session.create") == 1, sourceLocation: sourceLocation)
  }

  // MARK: The profile

  @Test func theBannerTapAfterTheTurnOpensTheChatInItsProfile() async {
    let store = listStore()
    await startChatAndLeave(store)
    // The turn ends while the list is up, which closes the chat.
    await store.send(.liveChat(.gatewayEvent(.messageComplete(text: "done", usage: nil))))
    await store.receive(\.clearLiveChat)
    #expect(store.state.liveChat == nil)

    await store.send(.pushTapped(PushTap(sessionID: "s-new", type: "complete")))
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    expectChatInWork(store)
    await end(store)
  }

  @Test(arguments: ["complete", "approval"])
  func theColdLaunchTapOpensTheChatInItsProfile(type: String) async {
    let first = listStore()
    await startChatAndLeave(first)
    await end(first)
    // iOS closed the app; the turn is still waiting for the approval, or is over.
    agent.running.setValue(type == "approval")

    let store = makeStore(AppFeature.State())
    await store.send(.pushTapped(PushTap(sessionID: "s-new", type: type)))
    #expect(store.state.pendingPushTap != nil)
    await store.send(.autoConnectSucceeded(connection))
    await store.receive(\.pushTapped)
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    expectChatInWork(store)
    #expect(
      store.state.liveChat?.pendingInteraction
        == (type == "approval" ? .approval(ChatFeature.recoveredApprovalRequest) : nil)
    )
    #expect(store.state.pendingApprovalSessionIDs.isEmpty)
    await end(store)
  }

  /// A chat this phone never had opens in the profile that has it, whatever the pills show.
  @Test(arguments: ["default", nil], ["default", "work"])
  func aChatThatIsNotLoadedOpensInItsProfile(chosen: String?, profile: String) async {
    agent.sessions.setValue(["s-desktop": profile])
    let store = listStore(
      filter: chosen.map { SessionFilter(serverID: .test, profileName: $0) } ?? .all
    )
    await store.send(.pushTapped(PushTap(sessionID: "s-desktop")))
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    #expect(store.state.liveChat?.chatID == .test("s-desktop", profile: profile))
    #expect(store.state.liveChat?.hasHydrated == true)
    await end(store)
  }

  /// Without the profiles API every call stays profile-less (#114), whatever is stored.
  @Test func anAgentWithoutProfilesIsAskedWithoutOne() async {
    agent.profiles.setValue([])
    agent.sessions.setValue(["s1": "launch"])
    chats.saveSnapshot(.test("s1", profile: "work"), ChatSnapshot())
    let store = makeStore(AppFeature.State(home: SessionListFeature.State(connection: connection)))
    await store.send(.pushTapped(PushTap(sessionID: "s1")))
    await store.receive(\.home.delegate.openSession)
    #expect(store.state.liveChat?.storedSessionID == "s1")
    #expect(store.state.liveChat?.profileName == nil)
    #expect(agent.calls.value.filter { $0.hasPrefix("lookup") } == ["lookup launch"])
    await end(store)
  }

  // MARK: A profile renamed on another device

  /// The phone stored the chat under `work`, which the desktop app renamed to `job`. The chat opens
  /// there with its draft, though nothing on the phone names `job` yet.
  @Test(arguments: ["complete", "approval"])
  func aChatOfAProfileRenamedElsewhereOpensWithItsDraft(type: String) async {
    renameWorkToJob(.doesNotExist)
    chats.saveSnapshot(
      .test("s1", profile: "work"), ChatSnapshot(updatedAt: Date(timeIntervalSince1970: 1))
    )
    chats.saveDraft(.test("s1", profile: "work"), "half a thought", Date(timeIntervalSince1970: 1))
    agent.sessions.setValue(["s1": "job"])
    agent.running.setValue(type == "approval")

    let store = await coldLaunchTap(type: type)
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    let chat = store.state.liveChat
    #expect(chat?.chatID == .test("s1", profile: "job"))
    #expect(chat?.hasHydrated == true)
    #expect(chat?.errorBanner == nil)
    #expect(chat?.composerText == "half a thought")
    #expect(
      chat?.pendingInteraction
        == (type == "approval" ? .approval(ChatFeature.recoveredApprovalRequest) : nil)
    )
    #expect(store.state.path.map(\.sessionKey) == ["s1"])
    #expect(agent.count("session.resume work") == 0)
    #expect(agent.count("session.resume job") == 1)
    #expect(agent.count("session.create") == 0)
    #expect(chats.loadDraft(.test("s1", profile: "job")) == "half a thought")
    #expect(chats.loadDraft(.test("s1", profile: "work")) == nil)

    await store.send(.liveChat(.persistNow))
    await end(store)
    #expect(chats.storedProfile(.test, "s1") == "job")
  }

  /// The app was open during the rename and has read the new list of profiles, but the chat is too
  /// old for the loaded rows. Its draft is still stored under the old name, and comes along.
  @Test func aRenameTheListHasReadKeepsTheDraft() async {
    renameWorkToJob(.doesNotExist)
    chats.saveSnapshot(
      .test("s1", profile: "work"), ChatSnapshot(updatedAt: Date(timeIntervalSince1970: 1))
    )
    chats.saveDraft(.test("s1", profile: "work"), "half a thought", Date(timeIntervalSince1970: 1))
    agent.sessions.setValue(["s1": "job"])
    let store = listStore(
      filter: SessionFilter(serverID: .test, profileName: "job"),
      profiles: [Profile(name: "default", isDefault: true), Profile(name: "job")]
    )

    await store.send(.pushTapped(PushTap(sessionID: "s1")))
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    #expect(store.state.liveChat?.chatID == .test("s1", profile: "job"))
    #expect(store.state.liveChat?.composerText == "half a thought")
    #expect(agent.count("session.resume work") == 0)
    #expect(chats.loadDraft(.test("s1", profile: "job")) == "half a thought")
    #expect(chats.loadDraft(.test("s1", profile: "work")) == nil)
    await end(store)
  }

  /// A draft typed under the new name since is the newer one: it wins.
  @Test func aDraftUnderTheNewNameIsKept() async {
    renameWorkToJob(.doesNotExist)
    chats.saveSnapshot(
      .test("s1", profile: "work"), ChatSnapshot(updatedAt: Date(timeIntervalSince1970: 1))
    )
    chats.saveDraft(.test("s1", profile: "work"), "old", Date(timeIntervalSince1970: 1))
    chats.saveDraft(.test("s1", profile: "job"), "new", Date(timeIntervalSince1970: 2))
    agent.sessions.setValue(["s1": "job"])

    let store = await coldLaunchTap()
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    #expect(store.state.liveChat?.composerText == "new")
    await end(store)
  }

  /// A widget still links the chat under `work`, and the list has its row under `job` already.
  @Test func aWidgetLinkWithTheOldNameOpensTheChatInItsNewProfile() async {
    renameWorkToJob(.doesNotExist)
    agent.sessions.setValue(["s1": "job"])
    let store = listStore(filter: .all, sessions: [Session(id: .test("s1", profile: "job"))])
    await store.send(.launchIntentReceived(.openSession(id: "s1", profile: "work")))
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    #expect(store.state.liveChat?.chatID == .test("s1", profile: "job"))
    #expect(store.state.liveChat?.hasHydrated == true)
    #expect(agent.count("session.resume") == 1)
    await end(store)
  }

  /// The phone keeps more drafts than snapshots, so the draft can be all it has of the chat. The
  /// old name then comes from the link.
  @Test func aWidgetLinkWithTheOldNameBringsTheDraft() async {
    renameWorkToJob(.doesNotExist)
    chats.saveDraft(.test("s1", profile: "work"), "half a thought", Date(timeIntervalSince1970: 1))
    agent.sessions.setValue(["s1": "job"])
    let store = listStore(filter: .all)
    await store.send(.launchIntentReceived(.openSession(id: "s1", profile: "work")))
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    #expect(store.state.liveChat?.chatID == .test("s1", profile: "job"))
    #expect(store.state.liveChat?.composerText == "half a thought")
    #expect(chats.loadDraft(.test("s1", profile: "job")) == "half a thought")
    #expect(chats.loadDraft(.test("s1", profile: "work")) == nil)
    await end(store)
  }

  /// No profile has it: the list says so, no chat opens, and what the phone keeps of it stays.
  @Test func aChatThatNoProfileHasKeepsItsDraft() async {
    chats.saveSnapshot(
      .test("s1", profile: "work"), ChatSnapshot(updatedAt: Date(timeIntervalSince1970: 1))
    )
    chats.saveDraft(.test("s1", profile: "work"), "half a thought", Date(timeIntervalSince1970: 1))

    let store = await coldLaunchTap()
    #expect(
      store.state.home?.chatLookup == .notFound("Chat not found. It may have been deleted.")
    )
    #expect(store.state.liveChat == nil)
    #expect(Set(agent.calls.value) == ["lookup default", "lookup work"])
    await end(store)
    #expect(chats.loadDraft(.test("s1", profile: "work")) == "half a thought")
  }

  // MARK: Not found

  /// The list still has the row of a chat under a profile it left. Its tap finds nothing there. The
  /// next one looks the chat up, or takes the row loaded since, and opens it with the text typed
  /// meanwhile.
  @Test(arguments: [AppFeature.Layout.regular, .compact], [false, true])
  func theNextTapLooksTheChatUpAgain(
    layout: AppFeature.Layout, isLoaded: Bool
  ) async {
    agent.sessions.setValue(["s-far": "work"])
    let store = listStore(
      sessions: [Session(id: .test("s-far", profile: "default"))],
      profiles: [Profile(name: "default", isDefault: true), Profile(name: "work")], layout: layout
    )
    await store.send(.pushTapped(PushTap(sessionID: "s-far")))
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    #expect(store.state.liveChat?.errorBanner == ChatFeature.sessionNotFoundMessage)
    await store.send(.liveChat(.binding(.set(\.composerText, "hi"))))

    if isLoaded {
      await store.send(.home(.sessionsResponse(.success([
        Session(id: .test("s-far", profile: "work"), title: "Far"),
      ]))))
    }
    await store.send(.pushTapped(PushTap(sessionID: "s-far", type: "approval")))
    await store.receive(\.fillLiveChat)
    if layout == .compact { await store.send(.liveChat(.task)) }
    await store.receive(\.liveChat.activateResult)

    let chat = store.state.liveChat
    #expect(chat?.chatID == .test("s-far", profile: "work"))
    #expect(chat?.hasHydrated == true)
    #expect(chat?.errorBanner == nil)
    #expect(chat?.composerText == "hi")
    #expect(store.state.path.count == (layout == .compact ? 1 : 0))
    #expect(store.state.pendingApprovalSessionIDs.isEmpty)
    #expect(agent.count("session.create") == 0)
    await end(store)
  }

  /// A chat that was not found shows nothing of the session, so its pushes are not silenced. Once
  /// the next tap opens it, they are.
  @Test(arguments: [AppFeature.Layout.regular, .compact])
  func aChatThatWasNotFoundDoesNotSilenceItsPushes(layout: AppFeature.Layout) async {
    agent.sessions.setValue(["s-far": "work"])
    let store = listStore(
      sessions: [Session(id: .test("s-far", profile: "default"))],
      profiles: [Profile(name: "default", isDefault: true), Profile(name: "work")], layout: layout
    )
    await store.send(.pushTapped(PushTap(sessionID: "s-far")))
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    #expect(store.state.liveChat?.wasNotFound == true)
    #expect(store.state.currentViewingSessionID == .test("s-far", profile: "default"))
    await store.skipReceivedActions(strict: false)
    #expect(push.currentSession == nil)

    await store.send(.pushTapped(PushTap(sessionID: "s-far", type: "approval")))
    await store.receive(\.fillLiveChat)
    if layout == .compact { await store.send(.liveChat(.task)) }
    await store.receive(\.liveChat.activateResult)
    #expect(store.state.liveChat?.hasHydrated == true)
    await store.skipReceivedActions(strict: false)
    #expect(push.currentSession == "s-far")
    await end(store)
  }

  /// The loaded row is stale: the session was deleted, or is in another profile now. The chat says
  /// so and no new one is created. The row's profile is not remembered.
  @Test func aLoadedSessionThatIsNotFoundCreatesNoChat() async {
    agent.sessions.setValue(["s-far": "work"])
    let store = listStore(sessions: [Session(id: .test("s-far", profile: "default"))])
    await store.send(.pushTapped(PushTap(sessionID: "s-far", type: "approval")))
    await store.receive(\.home.delegate.openSession)
    await appear(store)

    #expect(store.state.liveChat?.errorBanner == ChatFeature.sessionNotFoundMessage)
    #expect(store.state.liveChat?.status == .ready)
    #expect(store.state.liveChat?.storedSessionID == "s-far")
    await store.send(.liveChat(.binding(.set(\.composerText, "hi"))))
    #expect(store.state.liveChat?.canSend == false)

    // The next foreground asks again, and still creates nothing.
    await store.send(.liveChat(.foreground))
    await store.receive(\.liveChat.activateResult)
    #expect(store.state.liveChat?.errorBanner == ChatFeature.sessionNotFoundMessage)

    await store.send(.liveChat(.persistNow))
    await end(store)
    #expect(agent.count("session.create") == 0)
    #expect(agent.count("session.resume default") == 2)
    #expect(chats.storedProfile(.test, "s-far") == nil)
  }

  /// The profile of a loaded row is no guess: a session gone from it is not looked for in the one
  /// the pills show.
  @Test func aLoadedRowIsAskedForInItsOwnProfileOnly() async {
    let store = listStore(sessions: [Session(id: .test("s-gone", profile: "work"))])
    await store.send(.pushTapped(PushTap(sessionID: "s-gone")))
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    #expect(store.state.liveChat?.errorBanner == ChatFeature.sessionNotFoundMessage)
    await end(store)
    #expect(agent.count("session.resume work") == 1)
    #expect(agent.count("session.resume") == 1)
  }

  /// A missing profile creates nothing: a new session there would fail too, or hide the loss.
  @Test(arguments: [MissingProfile.doesNotExist, .mismatch])
  func aListRowOfAProfileThatIsGoneIsNotRecreated(answer: MissingProfile) async {
    renameWorkToJob(answer)
    // The list still shows a row of the old profile.
    let store = listStore()
    await store.send(.home(.delegate(.openSession(
      Session(id: .test("s1", profile: "work"))
    ))))
    await appear(store)
    #expect(store.state.liveChat?.isOpenedByID == false)
    #expect(store.state.liveChat?.errorBanner == answer.message("work"))
    await end(store)
    #expect(agent.count("session.create") == 0)
  }

  /// A chat opened from the list keeps the self-heal of #17.
  @Test func aListRowThatIsGoneIsStillRecreated() async {
    let store = listStore()
    await store.send(.home(.delegate(.openSession(
      Session(id: .test("s-gone", profile: "default"))
    ))))
    await appear(store)
    await store.receive(\.liveChat.sessionResult)
    #expect(agent.count("session.create default") == 1)
    #expect(store.state.liveChat?.storedSessionID == "s-new")
    await end(store)
  }
}
