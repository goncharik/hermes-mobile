import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// A push names only a session id, and a chat can be in another profile than the list shows: a new
/// chat goes to the last used one (#63). Its tap opens the chat in its own profile, and a session
/// the server does not find never becomes a new chat.
///
/// The gateway stub keeps its sessions per profile, as the agent does: `session.resume` in the
/// wrong one answers "session not found".
@MainActor
struct PushTapProfileTests {
  private let preferences = PreferencesClient.inMemory()
  private let chats = ChatSnapshotClient.inMemory()
  private let agent = Agent()
  private let connection = ServerConnection(
    baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok"
  )

  private final class Agent: Sendable {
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
  }

  init() {
    preferences.saveServers([Server(id: .test, address: "http://mac.tailnet:9119")])
    // The list shows `default`; the last new chat went to `work`.
    preferences.saveSelectedProfileID(.test, "default")
    preferences.rememberNewChat(on: .test, profileName: "work")
  }

  private func makeStore(_ state: AppFeature.State) -> TestStoreOf<AppFeature> {
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: { [preferences, chats, agent] in
      $0.preferences = preferences
      $0.keychain = .inMemory()
      $0.chatSnapshot = chats
      $0.continuousClock = TestClock()
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      $0.uuid = .incrementing
      $0.push = PushClient.inMemory().client
      $0.hermesProfiles.list = { @Sendable _ in
        [Profile(name: "default", isDefault: true), Profile(name: "work")]
      }
      $0.hermesProfiles.sessions = { @Sendable _, _, _, _, _, _, _ in [] }
      $0.hermesREST.cronJobs = { @Sendable _, _ in [] }
      $0.hermesREST.setUnread = { @Sendable _, _, _, _ in }
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { $0.yield(GatewayFrame(.ready)) } }
      $0.hermesGateway.send = { @Sendable method, params in try agent.answer(method, params) }
    }
    store.exhaustivity = .off
    return store
  }

  private func listStore() -> TestStoreOf<AppFeature> {
    makeStore(AppFeature.State(home: SessionListFeature.State(
      connection: connection, selectedProfileName: "default", profilesSupported: true
    )))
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
    #expect(store.state.home?.selectedProfileName == "default", sourceLocation: sourceLocation)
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
    await appear(store)
    expectChatInWork(store)
    #expect(
      store.state.liveChat?.pendingInteraction
        == (type == "approval" ? .approval(ChatFeature.recoveredApprovalRequest) : nil)
    )
    #expect(store.state.pendingApprovalSessionIDs.isEmpty)
    await end(store)
  }

  /// A chat this phone never had is asked for in the list's profile, as before.
  @Test func anUnknownSessionOpensInTheListsProfile() async {
    agent.sessions.setValue(["s-desktop": "default"])
    let store = listStore()
    await store.send(.pushTapped(PushTap(sessionID: "s-desktop")))
    await store.receive(\.home.delegate.openSession)
    await appear(store)
    #expect(store.state.liveChat?.chatID == .test("s-desktop", profile: "default"))
    #expect(store.state.liveChat?.hasHydrated == true)
    await end(store)
  }

  /// Without the profiles API every call stays profile-less (#114), whatever is stored.
  @Test func anAgentWithoutProfilesIsAskedWithoutOne() async {
    chats.saveSnapshot(.test("s1", profile: "work"), ChatSnapshot())
    let store = makeStore(AppFeature.State(home: SessionListFeature.State(connection: connection)))
    await store.send(.pushTapped(PushTap(sessionID: "s1")))
    await store.receive(\.home.delegate.openSession)
    #expect(store.state.liveChat?.profileName == nil)
    await end(store)
  }

  // MARK: Not found

  /// The session is in a profile the phone doesn't know of, or it was deleted, listed or not: the
  /// chat says so and no new one is created. The guessed profile is not remembered.
  @Test(arguments: [false, true])
  func aSessionThatIsNotFoundCreatesNoChat(isListed: Bool) async {
    agent.sessions.setValue(["s-far": "work"])
    let store = makeStore(AppFeature.State(home: SessionListFeature.State(
      connection: connection,
      sessions: isListed ? [Session(id: .test("s-far", profile: "default"))] : [],
      selectedProfileName: "default", profilesSupported: true
    )))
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
