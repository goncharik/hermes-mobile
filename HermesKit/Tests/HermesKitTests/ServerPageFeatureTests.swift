import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// Settings → Servers and the page of one server (#63, `docs/features/settings.md`). The app
/// runs `.test`; `.other` is a second server in the list, so a request that goes to "the
/// current one" instead of the page's shows.
@MainActor
struct ServerPageFeatureTests {
  private let connection = ServerConnection(
    baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok"
  )
  private let servers = [
    Server(id: .test, name: "Home", address: "http://mac.tailnet:9119"),
    Server(id: .other, address: "http://other.tailnet:9119"),
  ]
  private let t0 = Date(timeIntervalSince1970: 1_791_021_600)

  // MARK: - Helpers

  private func page(
    pushPlugin: PushPluginInfo? = nil,
    pluginUpdate: ServerPageFeature.State.PluginUpdateStatus = .idle
  ) -> ServerPageFeature.State {
    ServerPageFeature.State(
      info: SettingsServer(server: servers[0], connection: connection),
      pushPlugin: pushPlugin, pluginUpdate: pluginUpdate
    )
  }

  private func storedPreferences() -> PreferencesClient {
    let preferences = PreferencesClient.inMemory()
    preferences.saveServers(servers)
    return preferences
  }

  /// Every request a page makes on appearance, answered quietly.
  private func quiet(_ values: inout DependencyValues) {
    values.hermesREST.status = { @Sendable _ in ServerStatus() }
    values.hermesREST.validateConnection = { @Sendable _ in }
    values.hermesREST.pushPluginInfo = { @Sendable _ in PushPluginInfo(status: .unknown) }
    values.hermesProfiles.list = { @Sendable _ in throw RESTError.notFound }
    values.keychain.loadSession = { @Sendable _ in .token("tok2") }
    values.push = PushClient.inMemory(granted: false, status: .notDetermined).client
    values.continuousClock = TestClock()
    values.date = .constant(t0)
  }

  /// The whole app on the Settings tab, over real clients in memory.
  private func appStore(
    preferences: PreferencesClient, snapshots: ChatSnapshotClient = .inMemory(),
    _ prepare: @escaping (inout DependencyValues) -> Void
  ) -> StoreOf<AppFeature> {
    var home = SessionListFeature.State(connection: connection, servers: servers)
    home.profilesSupported = true
    home.profiles = [Profile(name: "default", isDefault: true), Profile(name: "work")]
    home.filter = SessionFilter(serverID: .test, profileName: "work")
    let store = Store(initialState: AppFeature.State(home: home)) {
      AppFeature()
    } withDependencies: {
      quiet(&$0)
      $0.uuid = .incrementing
      $0.chatSnapshot = snapshots
      $0.preferences = preferences
      $0.hermesREST.sessions = { @Sendable _, _, _, _, _ in [] }
      $0.hermesREST.cronJobs = { @Sendable _, _ in throw RESTError.notFound }
      $0.hermesREST.pushPluginStatus = { @Sendable _ in .unknown }
      $0.hermesProfiles.sessions = { @Sendable _, _, _, _, _, _, _ in [] }
      prepare(&$0)
    }
    store.send(.home(.selectTab(.settings)))
    return store
  }

  private func open(_ server: ServerID, in store: StoreOf<AppFeature>) {
    store.send(.home(.settings(.presented(.serverRowTapped(server)))))
    send(.task, in: store)
  }

  private func close(in store: StoreOf<AppFeature>) {
    guard let id = store.home?.settings?.path.ids.last else { return }
    store.send(.home(.settings(.presented(.path(.popFrom(id: id))))))
  }

  private func send(_ action: ServerPageFeature.Action, in store: StoreOf<AppFeature>) {
    guard let id = store.home?.settings?.path.ids.last else {
      Issue.record("no page is open")
      return
    }
    store.send(.home(.settings(.presented(.path(.element(id: id, action: .server(action)))))))
  }

  private func openPage(_ store: StoreOf<AppFeature>) -> ServerPageFeature.State? {
    store.home?.settings?.path.last?[case: \.server]
  }

  // MARK: - The list of servers

  @Test func serversAreListedByNameOrAddress() async {
    let store = TestStore(
      initialState: SettingsFeature.State(connection: connection, servers: servers)
    ) {
      SettingsFeature()
    } withDependencies: {
      quiet(&$0)
      $0.hermesREST.validateConnection = { @Sendable connection in
        if connection.serverID == .other { throw RESTError.unauthorized }
      }
    }
    store.exhaustivity = .off
    #expect(store.state.servers.map(\.server.displayName) == ["Home", "http://other.tailnet:9119"])

    await store.send(.task)
    await store.skipReceivedActions()
    #expect(store.state.servers.map(\.problem?.label) == [nil, "Needs sign-in"])

    // A row pushes the page of its own server.
    await store.send(.serverRowTapped(.other))
    let page = store.state.path.last?[case: \.server]
    #expect(page?.info.id == .other)
    #expect(page?.address == "http://other.tailnet:9119")
    #expect(page?.info.connection.token == "tok2")
  }

  /// A Keychain that does not answer is not a sign-out: nothing is asked with an empty token,
  /// and the page's next look reads it again.
  @Test func anUnreadableSignInIsRetried() async {
    let locked = LockIsolated(true)
    let asked = LockIsolated<[String?]>([])
    let store = TestStore(
      initialState: SettingsFeature.State(connection: connection, servers: servers)
    ) {
      SettingsFeature()
    } withDependencies: {
      quiet(&$0)
      $0.keychain.loadSession = { @Sendable _ in locked.value ? .unreadable(-25308) : .token("tok2") }
      $0.hermesREST.validateConnection = { @Sendable connection in
        if connection.serverID == .other { asked.withValue { $0.append(connection.token) } }
      }
    }
    store.exhaustivity = .off

    await store.send(.task)
    await store.skipReceivedActions()
    #expect(store.state.servers[id: .other]?.problem == .cannotConnect)
    #expect(asked.value.isEmpty)

    locked.setValue(false)
    await store.send(.serverRowTapped(.other))
    let id = store.state.path.ids[0]
    await store.send(.path(.element(id: id, action: .server(.reconnectTapped))))
    await store.skipReceivedActions()
    #expect(asked.value == ["tok2"])
    #expect(store.state.servers[id: .other]?.problem == nil)
    #expect(store.state.path[id: id, case: \.server]?.token == "tok2")
  }

  // MARK: - Name

  @Test func editingTheNameSavesIt() async {
    let preferences = storedPreferences()
    let store = TestStore(
      initialState: SettingsFeature.State(connection: connection, servers: servers)
    ) {
      SettingsFeature()
    } withDependencies: {
      $0.preferences = preferences
    }
    store.exhaustivity = .off
    await store.send(.serverRowTapped(.other))
    let id = store.state.path.ids[0]

    await store.send(.path(.element(id: id, action: .server(.binding(.set(\.name, "Work mac "))))))
    #expect(preferences.loadServers().map(\.name) == ["Home", "Work mac"])
    #expect(store.state.servers[id: .other]?.server.displayName == "Work mac")

    await store.send(.path(.element(id: id, action: .server(.binding(.set(\.name, ""))))))
    #expect(preferences.loadServers().map(\.name) == ["Home", ""])
    #expect(store.state.servers[id: .other]?.server.displayName == "http://other.tailnet:9119")
  }

  // MARK: - The page's server

  @Test(arguments: [ServerID.test, .other])
  func actionsUseThePagesServer(server: ServerID) async {
    let asked = LockIsolated<[String: Set<ServerID>]>([:])
    @Sendable func note(_ call: String, _ connection: ServerConnection) {
      asked.withValue { _ = $0[call, default: []].insert(connection.serverID) }
    }
    let savedTokens = LockIsolated<[ServerID: String?]>([:])
    let listed = LockIsolated(0)
    let push = PushClient.inMemory(granted: true, status: .authorized)
    let preferences = storedPreferences()
    preferences.savePushDeviceToken("device")
    let clock = TestClock()
    let store = appStore(preferences: preferences) {
      $0.push = push.client
      $0.continuousClock = clock
      $0.keychain.saveSession = { @Sendable id, session in
        savedTokens.withValue { $0[id] = session.token }
      }
      $0.hermesREST.validateConnection = { @Sendable in note("reconnect", $0) }
      $0.hermesREST.updatePushPlugin = { @Sendable in
        note("plugin", $0)
        return PushPluginUpdateResult(unchanged: false)
      }
      $0.hermesREST.registerPush = { @Sendable connection, _, _, _ in note("register", connection) }
      $0.hermesREST.sendTestPush = { @Sendable in note("test push", $0) }
      $0.hermesREST.checkAgentUpdate = { @Sendable _ in
        AgentUpdateCheck(currentVersion: "1.0", behind: 3, updateAvailable: true, canApply: true)
      }
      $0.hermesREST.agentUpdateStatus = { @Sendable _ in .init(running: false) }
      $0.hermesREST.startAgentUpdate = { @Sendable in
        note("agent", $0)
        return .started(actionID: "a-1")
      }
      $0.hermesProfiles.sessions = { @Sendable _, _, _, _, _, _, _ in
        listed.withValue { $0 += 1 }
        return []
      }
    }
    open(server, in: store)
    await waitUntil { openPage(store)?.agentUpdate.offersUpdate == true }

    // Token
    send(.binding(.set(\.token, "new")), in: store)
    send(.saveTokenTapped, in: store)
    #expect(savedTokens.value == [server: "new"])
    #expect(openPage(store)?.info.connection.token == "new")
    #expect(store.home?.connection.token == (server == .test ? "new" : "tok"))

    // Reconnect: the list is fetched again only when it is this server's.
    asked.setValue([:])
    let fetches = listed.value
    send(.reconnectTapped, in: store)
    await waitUntil { openPage(store)?.reconnect == .connected }
    #expect(asked.value["reconnect"] == [server])
    if server == .test { await waitUntil { listed.value > fetches } }

    send(.updatePluginTapped, in: store)
    await waitUntil { openPage(store)?.pluginUpdate == .updated }
    #expect(asked.value["plugin"] == [server])

    send(.sendTestPushTapped, in: store)
    await advanceUntil(clock, step: .seconds(5), limit: 3) { openPage(store)?.testPushStatus == .sent }
    #expect(asked.value["register"] == [server])
    #expect(asked.value["test push"] == [server])

    await waitUntil { openPage(store)?.agentUpdate.offersUpdate == true }
    send(.agentUpdate(.updateTapped), in: store)
    send(.agentUpdate(.confirmationDialog(.presented(.confirmUpdate))), in: store)
    await waitUntil { openPage(store)?.agentUpdate.owned != nil }
    #expect(asked.value["agent"] == [server])
    for id in [ServerID.test, .other] {
      let scope = ServerConnection(
        serverID: id, baseURL: URL(string: servers[id == .test ? 0 : 1].address)!, auth: .token("")
      ).agentUpdateScope
      #expect((preferences.loadOwnedAgentUpdate(id, scope) != nil) == (id == server))
    }
    if server == .other { #expect(listed.value == fetches) }
  }

  @Test func updateSurvivesOpeningAnotherServersPage() async {
    let posts = LockIsolated<[ServerID]>([])
    // Servers whose status was read, and those read while their update ran. A page is left only
    // after its read went out: an effect can't be cancelled before its task has started.
    let reads = LockIsolated<Set<ServerID>>([])
    let polls = LockIsolated<Set<ServerID>>([])
    let store = appStore(preferences: storedPreferences()) {
      $0.hermesREST.checkAgentUpdate = { @Sendable _ in
        AgentUpdateCheck(currentVersion: "1.0", behind: 3, updateAvailable: true, canApply: true)
      }
      $0.hermesREST.agentUpdateStatus = { @Sendable connection in
        let running = posts.value.contains(connection.serverID)
        reads.withValue { _ = $0.insert(connection.serverID) }
        if running { polls.withValue { _ = $0.insert(connection.serverID) } }
        return .init(running: running)
      }
      $0.hermesREST.startAgentUpdate = { @Sendable connection in
        posts.withValue { $0.append(connection.serverID) }
        return .started(actionID: "a-1")
      }
    }
    open(.other, in: store)
    await waitUntil { openPage(store)?.agentUpdate.offersUpdate == true }
    send(.agentUpdate(.updateTapped), in: store)
    send(.agentUpdate(.confirmationDialog(.presented(.confirmUpdate))), in: store)
    await waitUntil { openPage(store)?.agentUpdate.owned != nil && polls.value == [.other] }
    close(in: store)

    // The other server's page knows nothing of it and still offers its own update.
    open(.test, in: store)
    await waitUntil {
      openPage(store)?.agentUpdate.offersUpdate == true && reads.value.contains(.test)
    }
    #expect(openPage(store)?.agentUpdate.owned == nil)
    close(in: store)

    open(.other, in: store)
    await waitUntil { openPage(store)?.agentUpdate.isRechecking == false }
    #expect(openPage(store)?.agentUpdate.owned?.actionID == "a-1")
    #expect(openPage(store)?.agentUpdate.offersUpdate == false)
    #expect(posts.value == [.other])
  }

  // MARK: - A load on the open page and the agent updater

  /// Every load after the first one.
  enum PageLoad: CaseIterable, Sendable { case reconnect, token, signIn }

  /// Loads the open page again; returns the token its requests have to carry from then on.
  private func load(_ load: PageLoad, _ store: TestStoreOf<ServerPageFeature>) async -> String {
    switch load {
    case .reconnect:
      await store.send(.reconnectTapped)
      return "tok"
    case .token:
      await store.send(.binding(.set(\.token, "fresh")))
      await store.send(.saveTokenTapped)
    case .signIn:
      await signIn(sameUser: true, store)
    }
    return "fresh"
  }

  private func signIn(sameUser: Bool, _ store: TestStoreOf<ServerPageFeature>) async {
    let signedIn = ServerConnection(
      serverID: .test, baseURL: connection.baseURL, auth: .token("fresh")
    )
    await store.send(.signInTapped)
    await store.send(.signIn(.presented(.delegate(
      .reauthenticated(connection: signedIn, sameUser: sameUser)
    ))))
  }

  private func updatePageStore(
    preferences: PreferencesClient = .inMemory(), clock: TestClock<Duration> = TestClock(),
    status: @escaping @Sendable (ServerConnection) async throws -> AgentUpdateActionStatus,
    start: @escaping @Sendable () async throws -> AgentUpdateStart
  ) -> TestStoreOf<ServerPageFeature> {
    let store = TestStore(initialState: page()) {
      ServerPageFeature()
    } withDependencies: {
      quiet(&$0)
      $0.keychain.saveSession = { @Sendable _, _ in }
      $0.preferences = preferences
      $0.continuousClock = clock
      $0.hermesREST.checkAgentUpdate = { @Sendable _ in
        AgentUpdateCheck(currentVersion: "1.0", behind: 3, updateAvailable: true, canApply: true)
      }
      $0.hermesREST.agentUpdateStatus = status
      $0.hermesREST.startAgentUpdate = { @Sendable _ in try await start() }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func confirmUpdate(_ store: TestStoreOf<ServerPageFeature>) async {
    await store.send(.task)
    await store.receive(\.agentUpdate.observed)
    #expect(store.state.agentUpdate.offersUpdate)
    await store.send(.agentUpdate(.updateTapped))
    await store.send(.agentUpdate(.confirmationDialog(.presented(.confirmUpdate))))
  }

  /// The agent restarts, so the read after the load fails. The poll goes on, with the page's
  /// current credentials, until our receipt is there.
  @Test(arguments: PageLoad.allCases)
  func reconnectKeepsFollowingOurRunningUpdate(pageLoad: PageLoad) async {
    let clock = TestClock()
    let tokens = LockIsolated<[String?]>([])
    let posts = LockIsolated(0)
    let store = updatePageStore(clock: clock, status: { connection in
      let read = tokens.withValue { $0.append(connection.token); return $0.count }
      switch read {
      case 1: return .init(running: false)
      case 2: return .init(running: true)
      case 3: throw RESTError.unreachable
      default:
        return .init(running: false, actionID: "a-1", receipt: AgentUpdateReceipt(
          outcome: "success", postVersion: "1.1", startedAt: "2026-10-03T10:00:01+00:00",
          finishedAt: "2026-10-03T10:05:00+00:00", actionID: "a-1"
        ))
      }
    }, start: {
      posts.withValue { $0 += 1 }
      return .started(actionID: "a-1")
    })
    await confirmUpdate(store)
    await store.receive(\.agentUpdate.started)
    await store.receive(\.agentUpdate.observed)
    #expect(store.state.agentUpdate.phase == .running)

    let token = await load(pageLoad, store)
    await store.receive(\.agentUpdate.observed)
    #expect(store.state.agentUpdate.phase == .running)
    #expect(store.state.agentUpdate.owned?.actionID == "a-1")

    await clock.advance(by: .seconds(5))
    await store.receive(\.agentUpdate.delegate.updated)
    #expect(store.state.agentUpdate.phase == .succeeded("1.1"))
    #expect(tokens.value == ["tok", "tok", token, token])
    #expect(posts.value == 1)
    await store.finish()
  }

  /// The answer to the update request was lost. A load whose status read fails keeps it
  /// unsettled; one that finds the server idle offers Update again, after a fresh check.
  @Test(arguments: PageLoad.allCases)
  func reconnectAfterALostAnswerDoesNotOfferUpdate(pageLoad: PageLoad) async {
    let posts = LockIsolated(0)
    let restarting = LockIsolated(false)
    let store = updatePageStore(status: { _ in
      if restarting.value { throw RESTError.unreachable }
      return .init(running: false)
    }, start: {
      posts.withValue { $0 += 1 }
      restarting.setValue(true)
      throw RESTError.unreachable
    })
    await confirmUpdate(store)
    await store.receive(\.agentUpdate.started)
    #expect(store.state.agentUpdate.phase == .uncertain)

    _ = await load(pageLoad, store)
    await store.receive(\.agentUpdate.task)
    #expect(!store.state.agentUpdate.offersUpdate)
    // The page's own check and the status read answer in any order.
    await store.finish(timeout: .seconds(60))
    await store.skipReceivedActions()
    #expect(store.state.agentUpdate.phase == .uncertain)
    #expect(store.state.agentUpdate.offersStatusRecheck)
    #expect(!store.state.agentUpdate.isRechecking)
    #expect(!store.state.agentUpdate.offersUpdate)

    restarting.setValue(false)
    await store.send(.reconnectTapped)
    await store.receive(\.agentUpdate.observed)
    #expect(!store.state.agentUpdate.offersUpdate)
    await store.receive(\.agentUpdate.checked)
    #expect(store.state.agentUpdate.offersUpdate)
    #expect(posts.value == 1)
    await store.finish()
  }

  /// Another user starts from a fresh check: neither a followed run, an unsettled request nor
  /// the late answer to a request still on its way is theirs.
  @Test(arguments: [AgentUpdateFeature.State.Phase.running, .uncertain, .starting])
  func anotherUserDoesNotTakeOverTheUpdate(phase: AgentUpdateFeature.State.Phase) async {
    let preferences = PreferencesClient.inMemory()
    let gate = AgentUpdateTests.Gate()
    let store = updatePageStore(preferences: preferences, status: { connection in
      .init(running: connection.token == "tok" && phase == .running)
    }, start: {
      if phase == .uncertain { throw RESTError.unreachable }
      if phase == .starting { await gate.wait() }
      return .started(actionID: "a-1")
    })
    if phase == .running {
      preferences.saveOwnedAgentUpdate(.test, OwnedAgentUpdate(
        scope: connection.agentUpdateScope, actionID: "a-1", requestedAt: t0
      ))
      await store.send(.task)
      await store.receive(\.agentUpdate.observed)
    } else {
      await confirmUpdate(store)
      if phase == .uncertain { await store.receive(\.agentUpdate.started) }
    }
    #expect(store.state.agentUpdate.phase == phase)

    await signIn(sameUser: false, store)
    await store.receive(\.agentUpdate.anotherUserSignedIn)
    #expect(store.state.agentUpdate.owned == nil)
    #expect(preferences.loadOwnedAgentUpdate(.test, connection.agentUpdateScope) == nil)
    await store.receive(\.agentUpdate.checked)
    gate.open()
    await store.finish()
    await store.skipReceivedActions()
    #expect(store.state.agentUpdate.phase == .ready)
    #expect(store.state.agentUpdate.owned == nil)
  }

  // MARK: - Sign-in

  /// No stored sign-in: the server says how to sign in.
  @Test func signInAsksTheServerWhenNothingIsStored() async {
    let store = TestStore(
      initialState: ServerPageFeature.State(info: SettingsServer(
        server: servers[1],
        connection: ServerConnection(
          serverID: .other, baseURL: URL(string: servers[1].address)!, auth: .token("")
        ),
        isRunning: false, problem: .needsSignIn
      ))
    ) {
      ServerPageFeature()
    } withDependencies: {
      $0.hermesREST.status = { @Sendable _ in
        ServerStatus(authRequired: true, authProviders: ["basic"])
      }
      $0.hermesREST.authProviders = { @Sendable _ in
        [AuthProvider(name: "basic", displayName: "Password", supportsPassword: true)]
      }
    }
    store.exhaustivity = .off

    await store.send(.signInTapped)
    await store.receive(\.signInMethodLoaded)
    #expect(store.state.signIn?.method == .password)
    #expect(store.state.signIn?.serverID == .other)
  }

  /// The push guide's "Ask agent" needs a sign-in on the page's server, not the running server.
  @Test func askAgentIsOfferedOnEverySignedInServer() async {
    func page(auth: AuthSession, isRunning: Bool) -> TestStoreOf<ServerPageFeature> {
      TestStore(
        initialState: ServerPageFeature.State(info: SettingsServer(
          server: servers[1],
          connection: ServerConnection(
            serverID: .other, baseURL: URL(string: servers[1].address)!, auth: auth
          ),
          isRunning: isRunning
        ))
      ) {
        ServerPageFeature()
      }
    }

    let signedIn = page(auth: .token("tok2"), isRunning: false)
    #expect(signedIn.state.info.canAskAgent)
    await signedIn.send(.askAgentToInstallTapped)
    await signedIn.receive(\.delegate.installPushPlugin)

    let signedOut = page(auth: .token(""), isRunning: false)
    #expect(!signedOut.state.info.canAskAgent)
    await signedOut.send(.askAgentToInstallTapped)

    // The running server offers it whatever its sign-in is.
    let running = page(auth: .token(""), isRunning: true)
    #expect(running.state.info.canAskAgent)
    await running.send(.askAgentToInstallTapped)
    await running.receive(\.delegate.installPushPlugin)
  }

  /// Another user on the page of a server the app does not run: only that server's stored data
  /// goes. The running server's list, chats and prefs stay.
  @Test(arguments: [true, false])
  func aSignInTouchesOnlyThePagesServer(sameUser: Bool) async {
    let preferences = storedPreferences()
    preferences.saveLastUsedProfile(.other, "work")
    preferences.saveLastUsedProfile(.test, "work")
    let store = appStore(preferences: preferences) { _ in }
    open(.other, in: store)
    let signedIn = ServerConnection(
      serverID: .other, baseURL: URL(string: servers[1].address)!, auth: .token("fresh")
    )
    send(.signInTapped, in: store)
    send(
      .signIn(.presented(.delegate(.reauthenticated(connection: signedIn, sameUser: sameUser)))), in: store
    )
    #expect(openPage(store)?.signIn == nil)
    #expect(openPage(store)?.info.connection == signedIn)
    await waitUntil {
      (preferences.loadLastUsedProfile(.other) == "work") == sameUser
    }
    #expect(preferences.loadLastUsedProfile(.test) == "work")
    #expect(store.home?.connection == connection)
    #expect(preferences.loadServers().map(\.id) == [.test, .other])
  }

  // MARK: - Profiles

  @Test(arguments: [ServerID.test, .other])
  func profilesCanBeAddedRenamedAndDeleted(server: ServerID) async {
    let names = LockIsolated<[ServerID: [String]]>([.test: ["default"], .other: ["default"]])
    let store = appStore(preferences: storedPreferences()) {
      $0.hermesProfiles.list = { @Sendable connection in
        names.value[connection.serverID]!.map { Profile(name: $0, isDefault: $0 == "default") }
      }
      $0.hermesProfiles.create = { @Sendable connection, name, _ in
        names.withValue { $0[connection.serverID]!.append(name) }
      }
      $0.hermesProfiles.rename = { @Sendable connection, name, newName in
        names.withValue { all in
          all[connection.serverID] = all[connection.serverID]!.map { $0 == name ? newName : $0 }
        }
      }
      $0.hermesProfiles.delete = { @Sendable connection, name in
        names.withValue { $0[connection.serverID]!.removeAll { $0 == name } }
      }
    }
    open(server, in: store)
    await waitUntil { openPage(store)?.profiles.map(\.name) == ["default"] }

    send(.addProfileTapped, in: store)
    #expect(openPage(store)?.addProfile?.serverID == server)
    send(.addProfile(.presented(.binding(.set(\.name, "job")))), in: store)
    send(.addProfile(.presented(.createTapped)), in: store)
    await waitUntil { openPage(store)?.profiles.map(\.name) == ["default", "job"] }
    #expect(openPage(store)?.addProfile == nil)

    send(.renameProfileTapped(name: "job"), in: store)
    #expect(openPage(store)?.profileRenameDraft == "job")
    send(.binding(.set(\.profileRenameDraft, "office")), in: store)
    send(.confirmRenameProfile, in: store)
    await waitUntil { openPage(store)?.profiles.map(\.name) == ["default", "office"] }
    #expect(openPage(store)?.pendingProfileRenames.isEmpty == true)

    send(.deleteProfileTapped(name: "office"), in: store)
    #expect(openPage(store)?.confirmationDialog != nil)
    #expect(names.value[server] == ["default", "office"])
    send(.confirmationDialog(.presented(.confirmDeleteProfile(name: "office"))), in: store)
    await waitUntil { openPage(store)?.profiles.map(\.name) == ["default"] }
    #expect(names.value == [.test: ["default"], .other: ["default"]])
  }

  @Test func defaultProfileCannotBeRenamedOrDeleted() async {
    var state = page()
    state.profilesSupported = true
    state.profiles = [Profile(name: "default", isDefault: true), Profile(name: "work")]
    let store = TestStore(initialState: state) { ServerPageFeature() }

    // Exhaustive: nothing changes and nothing is sent.
    await store.send(.renameProfileTapped(name: "default"))
    await store.send(.deleteProfileTapped(name: "default"))
    await store.send(.renameProfileTapped(name: "work")) {
      $0.renamingProfileName = "work"
      $0.profileRenameDraft = "work"
    }
  }

  @Test(arguments: [ServerID.test, .other], [true, false])
  func draftsFollowARenameOnlyAfterTheReply(server: ServerID, confirmed: Bool) async {
    let snapshots = ChatSnapshotClient.inMemory()
    func draft(_ on: ServerID, _ profile: String) -> String? {
      snapshots.loadDraft(ChatID(serverID: on, profileName: profile, sessionID: "s1"))
    }
    for id in [ServerID.test, .other] {
      snapshots.saveDraft(
        ChatID(serverID: id, profileName: "work", sessionID: "s1"), id.rawValue, t0
      )
    }
    let (reply, answer) = AsyncStream<RESTError?>.makeStream()
    let asked = LockIsolated(false)
    let store = appStore(preferences: storedPreferences(), snapshots: snapshots) {
      $0.hermesProfiles.list = { @Sendable _ in
        [Profile(name: "default", isDefault: true), Profile(name: "work")]
      }
      $0.hermesProfiles.rename = { @Sendable _, _, _ in
        asked.setValue(true)
        for await error in reply {
          if let error { throw error }
          return
        }
      }
    }
    open(server, in: store)
    await waitUntil { openPage(store)?.profiles[id: "work"] != nil }
    send(.renameProfileTapped(name: "work"), in: store)
    send(.binding(.set(\.profileRenameDraft, "office")), in: store)
    send(.confirmRenameProfile, in: store)
    await waitUntil { asked.value }
    // The page may be left before the reply: the rename still ends right.
    if server == .other { close(in: store) }
    #expect(draft(server, "work") == server.rawValue)
    #expect(draft(server, "office") == nil)

    answer.yield(confirmed ? nil : .server(status: 409))
    if confirmed {
      await waitUntil { draft(server, "office") != nil }
      #expect(draft(server, "office") == server.rawValue)
      #expect(draft(server, "work") == nil)
    } else {
      await waitUntil {
        openPage(store)?.profilesError != nil || store.home?.loadError != nil
      }
      #expect(draft(server, "work") == server.rawValue)
      #expect(draft(server, "office") == nil)
    }
    let untouched: ServerID = server == .test ? .other : .test
    #expect(draft(untouched, "work") == untouched.rawValue)
    #expect(store.home?.filter.profileName == (confirmed && server == .test ? "office" : "work"))
  }

  @Test func profilesAreHiddenWithoutSupport() async {
    let preferences = storedPreferences()
    let store = appStore(preferences: preferences) { _ in } // the profiles API answers 404
    open(.other, in: store)
    await waitUntil { openPage(store)?.pushPlugin != nil }
    #expect(openPage(store)?.profilesSupported == false)
    #expect(openPage(store)?.profiles.isEmpty == true)
  }

  // MARK: - Token and sign-in type

  @Test func saveTokenIsOfferedOnlyForAChange() {
    var state = page()
    #expect(state.token == "tok")
    #expect(!state.canSaveToken)
    state.token = "  "
    #expect(!state.canSaveToken)
    state.token = "new"
    #expect(state.canSaveToken)
  }

  @Test func authLabelAndTokenFieldFollowTheRegime() {
    let base = connection.baseURL
    let token = page()
    #expect(token.authLabel == "Token")
    #expect(token.showsTokenField)
    #expect(token.info.connection.auth == .token("tok"))

    let cookie = ServerPageFeature.State(info: SettingsServer(
      server: servers[0],
      connection: ServerConnection(
        baseURL: base,
        auth: .cookie(CookieSession(cookies: [], username: "alice", provider: "basic"))
      )
    ))
    #expect(cookie.authLabel == "Password · alice")
    #expect(!cookie.showsTokenField)

    let bearer = ServerPageFeature.State(info: SettingsServer(
      server: servers[0],
      connection: ServerConnection(
        baseURL: base,
        auth: .bearer(
          BearerSession(
            accessToken: "at", refreshToken: "rt", expiresAt: 1, provider: "nous",
            userID: "user-42"
          )
        )
      )
    ))
    #expect(bearer.authLabel == "nous · user-42")
    #expect(!bearer.showsTokenField)
  }

  // MARK: Test notification

  @Test func sendTestPushTransitionsToSent() async {
    let sent = LockIsolated(false)
    let push = PushClient.inMemory(granted: true, status: .authorized)
    let store = TestStore(initialState: page()) {
      ServerPageFeature()
    } withDependencies: {
      $0.push = push.client
      $0.preferences = .inMemory()
      $0.continuousClock = TestClock()
      $0.hermesREST.registerPush = { @Sendable _, _, _, _ in }
      $0.hermesREST.sendTestPush = { @Sendable _ in sent.setValue(true) }
    }

    await store.send(.sendTestPushTapped) {
      $0.testPushStatus = .sending
    }
    // The register step subscribes to the token stream first.
    push.emit(token: "tok-1")
    await store.receive(\.testPushResult) {
      $0.testPushStatus = .sent
    }
    #expect(sent.value)
  }

  @Test func sendTestPushFailureTransitionsToFailed() async {
    let push = PushClient.inMemory(granted: true, status: .authorized)
    let store = TestStore(initialState: page()) {
      ServerPageFeature()
    } withDependencies: {
      $0.push = push.client
      $0.preferences = .inMemory()
      $0.continuousClock = TestClock()
      $0.hermesREST.registerPush = { @Sendable _, _, _, _ in }
      $0.hermesREST.sendTestPush = { @Sendable _ in throw RESTError.notFound }
    }

    await store.send(.sendTestPushTapped) {
      $0.testPushStatus = .sending
    }
    push.emit(token: "tok-1")
    await store.receive(\.testPushResult) {
      $0.testPushStatus = .failed
    }
  }

  @Test func sendTestPushTimesOutWhenNoTokenAndFailsFast() async {
    // No token is ever emitted (no entitlement / offline / simulator) and nothing is persisted.
    // The bounded wait must expire and the test-send must fail rather than hang on `.sending`.
    let clock = TestClock()
    let sent = LockIsolated(false)
    let push = PushClient.inMemory(granted: true, status: .authorized)
    let store = TestStore(initialState: page()) {
      ServerPageFeature()
    } withDependencies: {
      $0.push = push.client
      $0.preferences = .inMemory() // no persisted token to fall back to
      $0.continuousClock = clock
      $0.hermesREST.registerPush = { @Sendable _, _, _, _ in }
      $0.hermesREST.sendTestPush = { @Sendable _ in sent.setValue(true) }
    }

    await store.send(.sendTestPushTapped) {
      $0.testPushStatus = .sending
    }
    // Advance past the bounded wait → the timeout wins, no token, registration fails.
    await clock.advance(by: .seconds(5))
    await store.receive(\.testPushResult) {
      $0.testPushStatus = .failed
    }
    #expect(sent.value == false) // never reached the test-send
  }

  @Test func sendTestPushFallsBackToPersistedTokenWhenNoneArrives() async {
    // No live token arrives, but a token was persisted on a prior registration — fall back to it.
    let clock = TestClock()
    let sent = LockIsolated(false)
    let registeredToken = LockIsolated<String?>(nil)
    let push = PushClient.inMemory(granted: true, status: .authorized)
    var prefs = PreferencesClient.inMemory()
    prefs.savePushDeviceToken("persisted-tok")
    let store = TestStore(initialState: page()) {
      ServerPageFeature()
    } withDependencies: {
      $0.push = push.client
      $0.preferences = prefs
      $0.continuousClock = clock
      $0.hermesREST.registerPush = { @Sendable _, token, _, _ in registeredToken.setValue(token) }
      $0.hermesREST.sendTestPush = { @Sendable _ in sent.setValue(true) }
    }

    await store.send(.sendTestPushTapped) {
      $0.testPushStatus = .sending
    }
    await clock.advance(by: .seconds(5))
    await store.receive(\.testPushResult) {
      $0.testPushStatus = .sent
    }
    #expect(registeredToken.value == "persisted-tok")
    #expect(sent.value)
  }

  // MARK: Plugin update (hermes-push 0.2.0 subagent filtering)

  /// An outdated, git-updatable plugin offers the one-tap update.
  @Test func outdatedGitPluginOffersTheUpdate() async {
    let store = TestStore(initialState: page()) {
      ServerPageFeature()
    } withDependencies: {
      $0.hermesREST.status = { @Sendable _ in ServerStatus() }
      $0.hermesREST.validateConnection = { @Sendable _ in }
      $0.hermesProfiles.list = { @Sendable _ in throw RESTError.notFound }
      $0.hermesREST.pushPluginInfo = { @Sendable _ in
        PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: true)
      }
    }
    store.exhaustivity = .off

    await store.send(.task)
    await store.receive(\.pushPluginInfoLoaded) {
      $0.pushPlugin = PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: true)
    }
    #expect(store.state.pluginUpdateAvailable)
    #expect(!store.state.pluginUpdateNeedsManualSteps)
  }

  /// Outdated but NOT a git checkout → no button (it would only 400); route to the guide.
  @Test func outdatedNonGitPluginAsksForManualSteps() async {
    let store = TestStore(initialState: page()) {
      ServerPageFeature()
    } withDependencies: {
      $0.hermesREST.status = { @Sendable _ in ServerStatus() }
      $0.hermesREST.validateConnection = { @Sendable _ in }
      $0.hermesProfiles.list = { @Sendable _ in throw RESTError.notFound }
      $0.hermesREST.pushPluginInfo = { @Sendable _ in
        PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: false)
      }
    }
    store.exhaustivity = .off

    await store.send(.task)
    await store.receive(\.pushPluginInfoLoaded)
    #expect(!store.state.pluginUpdateAvailable)
    #expect(store.state.pluginUpdateNeedsManualSteps)
  }

  /// A current plugin — and an agent that reports no version at all — offer nothing.
  @Test func currentOrUnknownPluginOffersNoUpdate() async {
    for info in [
      PushPluginInfo(status: .ready, version: PushSetup.minimumPluginVersion, canUpdateGit: true),
      PushPluginInfo(status: .ready, version: nil, canUpdateGit: true),
      PushPluginInfo(status: .unknown),
    ] {
      let store = TestStore(initialState: page()) {
        ServerPageFeature()
      } withDependencies: {
        $0.hermesREST.status = { @Sendable _ in ServerStatus() }
      $0.hermesREST.validateConnection = { @Sendable _ in }
      $0.hermesProfiles.list = { @Sendable _ in throw RESTError.notFound }
        $0.hermesREST.pushPluginInfo = { @Sendable _ in info }
      }
      store.exhaustivity = .off

      await store.send(.task)
      await store.receive(\.pushPluginInfoLoaded)
      #expect(!store.state.pluginUpdateAvailable)
      #expect(!store.state.pluginUpdateNeedsManualSteps)
    }
  }

  /// A successful pull lands on `.updated` — the state the view renders the RESTART notice
  /// from. It must not read as a plain success: the new code isn't running yet.
  @Test func successfulUpdateRequiresARestart() async {
    let called = LockIsolated(false)
    let store = TestStore(
      initialState: page(
        pushPlugin: PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: true)
      )
    ) {
      ServerPageFeature()
    } withDependencies: {
      $0.hermesREST.updatePushPlugin = { @Sendable _ in
        called.setValue(true)
        return PushPluginUpdateResult(unchanged: false)
      }
    }

    await store.send(.updatePluginTapped) { $0.pluginUpdate = .updating }
    await store.receive(\.pluginUpdateResult) { $0.pluginUpdate = .updated }
    #expect(called.value)
    // The offer is withdrawn once acted on — the outstanding action is a restart, and the hub
    // would report the NEW version off disk while the old code is still loaded.
    #expect(!store.state.pluginUpdateAvailable)
  }

  /// "Already up to date" is a distinct state — there is nothing to restart for.
  @Test func unchangedPullDoesNotAskForARestart() async {
    let store = TestStore(
      initialState: page(
        pushPlugin: PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: true)
      )
    ) {
      ServerPageFeature()
    } withDependencies: {
      $0.hermesREST.updatePushPlugin = { @Sendable _ in PushPluginUpdateResult(unchanged: true) }
    }

    await store.send(.updatePluginTapped) { $0.pluginUpdate = .updating }
    await store.receive(\.pluginUpdateResult) { $0.pluginUpdate = .alreadyCurrent }
  }

  /// The agent's own reason reaches the UI verbatim — the user has to act on it on their host.
  @Test func failedUpdateSurfacesTheServerReason() async {
    let detail = "Plugin 'hermes-push' is not a git checkout; cannot pull updates."
    let store = TestStore(
      initialState: page(
        pushPlugin: PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: true)
      )
    ) {
      ServerPageFeature()
    } withDependencies: {
      $0.hermesREST.updatePushPlugin = { @Sendable _ in
        throw RESTError.server(status: 400, detail: detail)
      }
    }

    await store.send(.updatePluginTapped) { $0.pluginUpdate = .updating }
    await store.receive(\.pluginUpdateResult) { $0.pluginUpdate = .failed(detail) }
  }

  /// A non-`RESTError` failure still resolves the button rather than leaving it spinning.
  @Test func unexpectedUpdateFailureStillResolves() async {
    struct Boom: Error {}
    let store = TestStore(
      initialState: page(
        pushPlugin: PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: true)
      )
    ) {
      ServerPageFeature()
    } withDependencies: {
      $0.hermesREST.updatePushPlugin = { @Sendable _ in throw Boom() }
    }

    await store.send(.updatePluginTapped) { $0.pluginUpdate = .updating }
    await store.receive(\.pluginUpdateResult) {
      $0.pluginUpdate = .failed(RESTError.unreachable.message)
    }
  }

  /// A second tap while a pull is in flight is a no-op — no duplicate request.
  @Test func updateTapIsIgnoredWhileInFlight() async {
    let calls = LockIsolated(0)
    let store = TestStore(
      initialState: page(
        pushPlugin: PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: true),
        pluginUpdate: .updating
      )
    ) {
      ServerPageFeature()
    } withDependencies: {
      $0.hermesREST.updatePushPlugin = { @Sendable _ in
        calls.withValue { $0 += 1 }
        return PushPluginUpdateResult(unchanged: false)
      }
    }

    await store.send(.updatePluginTapped) // already `.updating` → no state change, no effect
    #expect(calls.value == 0)
  }
}
