import ComposableArchitecture
import Foundation
import HermesWidgetKit
import Testing

@testable import HermesKit

/// Settings → Servers: "+ Add server" and "Remove server" (#63), over the whole app. See
/// `TwoServerPhone`.
@MainActor
struct ServerManagementTests {
  private typealias Phone = TwoServerPhone

  private static let homeChat = Phone.id("a", Phone.homeDefault)
  private static let workChat = Phone.id("c", Phone.workCoder)
  nonisolated private static let cookies = CookieSession(
    cookies: [
      SerializedCookie(name: "hermes_session_at", value: "v", domain: "work.tailnet", path: "/"),
    ],
    username: "alice", provider: "basic"
  )

  private func openSettings(_ store: StoreOf<AppFeature>) {
    store.send(.home(.selectTab(.settings)))
  }

  private func send(_ action: ConnectionFeature.Action, to store: StoreOf<AppFeature>) {
    store.send(.home(.settings(.presented(.addServer(.presented(action))))))
  }

  private func adding(_ store: StoreOf<AppFeature>) -> ConnectionFeature.State? {
    store.home?.settings?.addServer
  }

  /// "+ Add server", an address typed and Continue tapped.
  private func typeAddress(_ address: String, _ store: StoreOf<AppFeature>) {
    openSettings(store)
    store.send(.home(.settings(.presented(.addServerTapped))))
    send(.addingServer(.binding(.set(\.addressText, address))), to: store)
    send(.addingServer(.continueButtonTapped), to: store)
  }

  private func signIn(_ action: SignInStep.Action, _ store: StoreOf<AppFeature>) throws {
    let id = try #require(adding(store)?.path.ids.last)
    send(.path(.element(id: id, action: .signIn(action))), to: store)
  }

  private func signInStep(_ store: StoreOf<AppFeature>) -> SignInStep.State? {
    adding(store).flatMap { state in state.path.ids.last.flatMap { state.path[id: $0, case: \.signIn] } }
  }

  /// Agents that answer the probe: at `work.tailnet:9119` only, not on the port the typed host
  /// means first.
  private func probe(_ values: inout DependencyValues, status: ServerStatus = ServerStatus()) {
    values.hermesREST.probeStatus = { @Sendable url in
      url.port == 9119 ? .success(status) : .failure(.refused)
    }
    values.hermesREST.status = { @Sendable _ in status } // the added server's Settings row
    values.hermesREST.authProviders = { @Sendable _ in [] }
  }

  // MARK: Add server

  @Test func addingAServerShowsItsChats() async throws {
    let phone = try TwoServerPhone(servers: [Phone.home])
    phone.agents.pushServers.setValue([.test, .other])
    phone.preferences.savePushDeviceToken("device")
    let store = await phone.launchedApp { probe(&$0) }
    func registered() -> Set<ServerID> {
      Set(phone.agents.scopes(of: "register").map(\.serverID))
    }
    await waitUntil { store.home?.pushToken == .requested }
    // The token stream opens right after; until then nothing takes a token.
    await waitUntil {
      if registered().isEmpty { phone.push.emit(token: "device") }
      return registered() == [.test]
    }

    typeAddress("work.tailnet", store)
    await waitUntil { signInStep(store) != nil }
    // Nothing is stored before the sign-in worked.
    #expect(phone.preferences.loadServers() == [Phone.home])
    try signIn(.binding(.set(\.token, "work-token")), store)
    try signIn(.tokenSignInButtonTapped, store)

    await waitUntil { adding(store) == nil }
    // After the others, under the address that answered: the app still runs Home.
    #expect(phone.preferences.loadServers().map(\.id) == [.test, .other])
    #expect(phone.preferences.loadServers().last?.address == "http://work.tailnet:9119")
    #expect(phone.keychain.loadSession(.other) == .found(.token("work-token")))
    #expect(phone.keychain.loadSession(.test) == .found(.token("tok")))
    #expect(store.home?.runningServerID == .test)
    #expect(store.home?.settings?.servers.ids == [.test, .other])

    await waitUntil { store.home?.sessions[id: Self.workChat] != nil }
    #expect(store.home?.sessions[id: Self.homeChat] != nil)
    #expect(store.home?.showsServerPill == true)
    // Its push plugin gets the device token too.
    await waitUntil { registered() == [.test, .other] }
  }

  enum GivesUp: CaseIterable {
    case atTheServerStep, atTheSignInStep, duringAPasswordSignIn, bySwipingAwayDuringASignIn
  }

  @Test(arguments: GivesUp.allCases)
  func cancellingAnAddLeavesNothing(when: GivesUp) async throws {
    let phone = try TwoServerPhone(servers: [Phone.home])
    let isValidating = LockIsolated(false)
    let store = await phone.launchedApp {
      probe(&$0, status: ServerStatus(authRequired: true, authProviders: ["basic"]))
      $0.hermesREST.authProviders = { @Sendable _ in
        [AuthProvider(name: "basic", displayName: "Password", supportsPassword: true)]
      }
      $0.hermesREST.passwordLogin = { @Sendable _, _, _, _ in Self.cookies }
      let sessions = $0.hermesREST.sessions
      $0.hermesREST.sessions = { @Sendable connection, limit, offset, order, source in
        guard connection.serverID == .other else {
          return try await sessions(connection, limit, offset, order, source)
        }
        isValidating.setValue(true)
        try await Task.never()
        return []
      }
    }

    typeAddress("work.tailnet", store)
    if when != .atTheServerStep {
      await waitUntil { signInStep(store) != nil }
    }
    if when == .duringAPasswordSignIn || when == .bySwipingAwayDuringASignIn {
      try signIn(.binding(.set(\.username, "alice")), store)
      try signIn(.binding(.set(\.password, "secret")), store)
      try signIn(.passwordSignInButtonTapped, store)
      await waitUntil { isValidating.value }
      // The server is asked with the new cookies already.
      #expect(!phone.cookies(of: .other).isEmpty)
    }
    if when == .bySwipingAwayDuringASignIn {
      store.send(.home(.settings(.presented(.addServer(.dismiss)))))
    } else {
      send(.cancelButtonTapped, to: store)
    }

    await waitUntil { adding(store) == nil }
    #expect(phone.preferences.loadServers() == [Phone.home])
    #expect(phone.keychain.loadSession(.other) == .notFound)
    #expect(phone.cookies(of: .other).isEmpty)
    #expect(await phone.tokens.accessToken(for: .other) == nil)
    #expect(phone.keychain.loadSession(.test) == .found(.token("tok")))
    #expect(store.home?.servers.ids == [.test])
  }

  /// The browser sign-in puts its tokens in place before the server proved them.
  @Test func cancellingAnOAuthSignInLeavesNoTokens() async throws {
    let phone = try TwoServerPhone(servers: [Phone.home])
    let store = await phone.launchedApp()
    openSettings(store)
    store.send(.home(.settings(.presented(.addServerTapped))))
    let url = try #require(URL(string: "http://work.tailnet:9119"))
    let address = try #require(ServerAddress("work.tailnet"))
    let probe = ServerProbe(
      address: address, baseURL: url,
      capability: ServerAuthCapability(oauthProviders: [], supportsNativeFlow: false), version: nil
    )
    send(.addingServer(.delegate(.probeSucceeded(probe))), to: store)
    phone.tokens.store(for: .other).seed(Self.bearer, baseURL: url)
    try phone.keychain.saveSession(.other, .bearer(Self.bearer))

    send(.cancelButtonTapped, to: store)
    await waitUntil { adding(store) == nil }
    #expect(phone.keychain.loadSession(.other) == .notFound)
    #expect(await phone.tokens.accessToken(for: .other) == nil)
  }

  /// Home is at `home.tailnet:9119`. The typed host answers there only, so it is refused then; the
  /// full address is known without asking.
  @Test(arguments: [
    ("home.tailnet", true), ("http://home.tailnet:9119/", false), ("HTTP://Home.Tailnet:9119", false),
  ])
  func aKnownAddressIsRefused(typed: String, isAsked: Bool) async throws {
    let phone = try TwoServerPhone(servers: [Phone.home])
    let probed = LockIsolated<[URL]>([])
    let store = await phone.launchedApp {
      $0.hermesREST.probeStatus = { @Sendable url in
        probed.withValue { $0.append(url) }
        return url.port == 9119 ? .success(ServerStatus()) : .failure(.refused)
      }
    }
    typeAddress(typed, store)
    await waitUntil { adding(store)?.addingServer?.alreadyAddedMessage != nil }
    #expect(
      adding(store)?.addingServer?.alreadyAddedMessage
        == "This server is already added as “Home”."
    )
    #expect(signInStep(store) == nil)
    #expect(probed.value.isEmpty == !isAsked)
    #expect(phone.preferences.loadServers() == [Phone.home])

    // Another scheme or port is another server.
    send(.addingServer(.binding(.set(\.addressText, "https://home.tailnet:9119"))), to: store)
    #expect(adding(store)?.addingServer?.alreadyAddedMessage == nil)
    send(.addingServer(.continueButtonTapped), to: store)
    await waitUntil { signInStep(store) != nil }
  }

  // MARK: Remove server

  /// Settings → the server's page → Remove server → Remove.
  private func remove(_ server: ServerID, _ store: StoreOf<AppFeature>) throws {
    openSettings(store)
    store.send(.home(.settings(.presented(.serverRowTapped(server)))))
    let page = try #require(store.home?.settings?.path.ids.last)
    func send(_ action: ServerPageFeature.Action) {
      store.send(.home(.settings(.presented(.path(.element(id: page, action: .server(action)))))))
    }
    send(.removeServerTapped)
    #expect(store.home?.settings?.path[id: page, case: \.server]?.confirmationDialog != nil)
    #expect(store.home?.servers[id: server] != nil) // not before the confirmation
    send(.confirmationDialog(.presented(.confirmRemoveServer)))
  }

  private static let bearer = BearerSession(
    accessToken: "access", refreshToken: "refresh",
    expiresAt: Date.distantFuture.timeIntervalSince1970, provider: "nous", userID: "user"
  )

  /// Something of every kind stored for a server.
  private func fill(_ phone: TwoServerPhone, _ id: ChatID) {
    let server = id.serverID
    phone.preferences.savePinnedIDs(server, [id])
    phone.preferences.saveSeenCounts(server, [id: 1])
    phone.preferences.saveLastUsedProfile(server, "kept")
    phone.snapshots.saveDraft(id, "half a thought", Phone.now)
    phone.snapshots.saveSnapshot(id, ChatSnapshot(model: "m", updatedAt: Phone.now))
  }

  private func expectStored(
    _ isStored: Bool, _ phone: TwoServerPhone, _ id: ChatID,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let server = id.serverID
    #expect(phone.preferences.loadPinnedIDs(server).isEmpty != isStored, sourceLocation: sourceLocation)
    #expect(phone.preferences.loadSeenCounts(server).isEmpty != isStored, sourceLocation: sourceLocation)
    #expect(
      phone.preferences.loadLastUsedProfile(server) == (isStored ? "kept" : nil),
      sourceLocation: sourceLocation
    )
    #expect(
      phone.snapshots.loadDraft(id) == (isStored ? "half a thought" : nil),
      sourceLocation: sourceLocation
    )
    #expect(
      phone.snapshots.loadSnapshot(id)?.model == (isStored ? "m" : nil),
      sourceLocation: sourceLocation
    )
    #expect(
      (phone.keychain.loadSession(server) == .notFound) != isStored, sourceLocation: sourceLocation
    )
  }

  @Test func removingAServerLeavesTheOther() async throws {
    let phone = try TwoServerPhone()
    // Work is signed in with a browser account, so signing out has all its steps.
    try phone.keychain.saveSession(.other, .bearer(Self.bearer))
    let workURL = try #require(URL(string: Phone.work.address))
    phone.tokens.store(for: .other).seed(Self.bearer, baseURL: workURL)
    for id in [Self.homeChat, Self.workChat] { fill(phone, id) }
    phone.preferences.savePushDeviceToken("device")
    phone.preferences.saveLastUsedServer(.other)
    phone.preferences.saveSessionFilter(SessionFilter(serverID: .other, profileName: "coder"))
    phone.preferences.saveDefaultSessionSwipeAction(.delete)
    let hops = LockIsolated<[String]>([])
    let store = await phone.launchedApp {
      let tokens = phone.tokens
      let keychain = phone.keychain
      $0.hermesREST.unregisterPush = { @Sendable connection, token in
        let access = await tokens.accessToken(for: connection.serverID)
        let isStored = keychain.loadSession(connection.serverID) != .notFound
        hops.withValue {
          $0.append("unregister \(connection.serverID.rawValue) \(token) \(access ?? "-") \(isStored)")
        }
      }
      $0.hermesREST.logout = { @Sendable connection in
        let access = await tokens.accessToken(for: connection.serverID)
        hops.withValue { $0.append("logout \(connection.serverID.rawValue) \(access ?? "-")") }
      }
    }
    store.send(.deliveredPushReceived(PushTap(sessionID: "c", type: "approval")))
    store.send(.home(.setSessionRunning(id: Self.workChat, running: true)))
    #expect(store.agentStatus?.rows.count == 2)

    try remove(.other, store)

    // Unregister, sign out, then drop the tokens; and only there. The sign-in is off the phone
    // before the first request.
    await waitUntil { hops.value.count == 2 }
    #expect(hops.value == ["unregister server-2 device access false", "logout server-2 access"])
    var isDrained = false
    for _ in 0..<1000 where !isDrained {
      isDrained = await phone.tokens.accessToken(for: .other) == nil
      await Task.yield()
    }
    #expect(isDrained)

    expectStored(false, phone, Self.workChat)
    expectStored(true, phone, Self.homeChat)
    #expect(phone.preferences.loadServers() == [Phone.home])
    #expect(phone.preferences.loadPushDeviceToken() == "device") // Home still uses it
    #expect(phone.preferences.loadDefaultSessionSwipeAction() == .delete) // device-wide

    // The pills and the last used values fall back to Home.
    #expect(store.home?.filter == .all)
    #expect(phone.preferences.loadSessionFilter() == .all)
    #expect(phone.preferences.loadLastUsedServer() == nil)
    store.send(.home(.delegate(.createSession(initialComposerText: nil))))
    await waitUntil { store.liveChat != nil }
    #expect(store.liveChat?.connection.serverID == .test)

    // Its rows are gone from the list, the badge, the widgets and the Live Activity.
    #expect(store.home?.servers.ids == [.test])
    #expect(store.home?.sessions.ids.contains(Self.workChat) == false)
    #expect(store.agentStatus?.rows.map(\.sessionID) == ["a"])
    #expect(store.agentStatus?.activeCount == 0)
    #expect(store.pendingApprovalSessionIDs.isEmpty)
    #expect(store.home?.settings?.servers.ids == [.test] || store.home?.settings == nil)
  }

  /// Work has the push plugin and the permission was never asked, so the list shows the Turn on
  /// card.
  private func appWithTurnOnCard(
    _ phone: TwoServerPhone, homeHasPlugin: Bool
  ) async -> StoreOf<AppFeature> {
    let store = await phone.launchedApp {
      $0.hermesREST.pushPluginStatus = { @Sendable connection in
        connection.serverID == .other || homeHasPlugin ? .ready : .notReady
      }
      $0.push.authorizationStatus = { .notDetermined }
    }
    await waitUntil {
      store.home?.pushCard == .enableNotifications
        && store.home?.servers[id: .test]?.pushAvailable == homeHasPlugin
    }
    #expect(store.home?.pushCard == .enableNotifications)
    return store
  }

  /// With the last server that can send a push gone, "Turn on" would ask for the permission for
  /// nothing. The list shows what the next launch would.
  @Test(arguments: [false, true])
  func removingTheOnlyServerWithThePluginDropsTheTurnOnCard(isSnoozed: Bool) async throws {
    let phone = try TwoServerPhone()
    let store = await appWithTurnOnCard(phone, homeHasPlugin: false)
    if isSnoozed {
      phone.preferences.savePushPromptSnooze(1, Phone.now.addingTimeInterval(86_400))
    }

    try remove(.other, store)
    #expect(store.home?.servers.ids == [.test])
    #expect(store.home?.pushCard == (isSnoozed ? nil : .installPlugin))
  }

  @Test func theTurnOnCardStaysForAServerWithThePlugin() async throws {
    let phone = try TwoServerPhone()
    let store = await appWithTurnOnCard(phone, homeHasPlugin: true)
    try remove(.other, store)
    #expect(store.home?.servers.ids == [.test])
    #expect(store.home?.pushCard == .enableNotifications)
  }

  /// The permission was read for Work, and the answer comes after Work is gone.
  @Test(arguments: [PushAuthorizationStatus.notDetermined, .denied])
  func aLatePermissionAnswerDoesNotChangeTheCard(status: PushAuthorizationStatus) async throws {
    let phone = try TwoServerPhone()
    let store = await appWithTurnOnCard(phone, homeHasPlugin: false)
    try remove(.other, store)
    #expect(store.home?.pushCard == .installPlugin)

    store.send(.home(.pushAuthorizationStatusLoaded(status)))
    #expect(store.home?.pushCard == .installPlugin)
  }

  /// While no server has answered, the widgets still show the rows of an earlier run.
  @Test func removingAServerBeforeAnyAnswerEmptiesTheWidgets() async throws {
    let phone = try TwoServerPhone()
    phone.agents.silent.setValue([.test, .other])
    let written = LockIsolated<[WidgetSessionSnapshot]>([])
    let store = phone.app {
      $0.widgetMirror.write = { @Sendable snapshot in written.withValue { $0.append(snapshot) } }
    }
    store.send(.task)
    await waitUntil { store.home != nil }
    #expect(store.agentStatus == nil)
    try remove(.other, store)
    await waitUntil { !written.value.isEmpty }
    #expect(written.value.map(\.rows) == [[]])
    #expect(written.value.map(\.isSignedIn) == [true])
  }

  /// The first server is the one the app runs: the next one takes its place, now and after a
  /// restart.
  @Test func removingTheFirstServerRunsTheNext() async throws {
    let phone = try TwoServerPhone()
    let store = await phone.launchedApp()
    try remove(.test, store)
    #expect(store.home?.runningServerID == .other)
    #expect(store.home?.sessions.ids.map(\.serverID) == [.other])
    #expect(store.home?.settings?.connection.serverID == .other)
    #expect(store.home?.settings?.path.isEmpty == true) // its page is closed

    let relaunched = await phone.launchedApp()
    #expect(relaunched.home?.runningServerID == .other)
  }

  @Test(arguments: [AppFeature.Layout.compact, .regular])
  func removingTheOpenChatsServerClosesTheChat(layout: AppFeature.Layout) async throws {
    let phone = try TwoServerPhone()
    let store = await phone.launchedApp(AppFeature.State(layout: layout))
    store.send(.home(.sessionTapped(Self.workChat)))
    await waitUntil { store.liveChat?.chatID == Self.workChat }
    store.send(.liveChat(.task))
    store.send(.liveChat(.binding(.set(\.composerText, "unsent"))))
    // In compact the chat stays in the slot behind the list only while it runs.
    store.send(.home(.setSessionRunning(id: Self.workChat, running: true)))

    try remove(.other, store)
    await waitUntil { store.liveChat?.connection.serverID != .other }
    #expect(store.path.isEmpty)
    switch layout {
    case .compact:
      #expect(store.liveChat == nil)
    case .regular:
      // Never a blank detail: a new chat on the server that is left.
      await waitUntil { store.liveChat?.connection.serverID == .test }
      #expect(store.liveChat?.isPristineNewChat == true)
    }
    // The teardown stored nothing of the chat again.
    #expect(phone.snapshots.loadDraft(Self.workChat) == nil)
    #expect(phone.snapshots.loadSnapshot(Self.workChat) == nil)
  }

  /// The chat of the server that stays is not touched.
  @Test func removingAnotherServerKeepsTheOpenChat() async throws {
    let phone = try TwoServerPhone()
    let store = await phone.launchedApp(AppFeature.State(layout: .regular))
    store.send(.home(.sessionTapped(Self.homeChat)))
    await waitUntil { store.liveChat?.chatID == Self.homeChat }
    let generation = store.slotGeneration
    try remove(.other, store)
    #expect(store.liveChat?.chatID == Self.homeChat)
    #expect(store.slotGeneration == generation)
  }

  @Test func removingTheLastServerClearsEverything() async throws {
    let phone = try TwoServerPhone(servers: [Phone.home])
    let preferences = phone.preferences
    fill(phone, Self.homeChat)
    phone.snapshots.setTurnAnchor(Self.homeChat, Phone.now)
    // Left by a server that is not listed any more.
    try phone.keychain.saveSession(.other, .token("old"))
    preferences.savePushDeviceToken("device")
    preferences.savePushPromptSnooze(2, Phone.now)
    preferences.saveLastUsedServer(.test)
    preferences.saveSessionFilter(SessionFilter(serverID: .test, profileName: "family"))
    preferences.savePinOrder([Self.homeChat])
    preferences.saveProfilesSupported(.test, true)
    preferences.saveDefaultSessionSwipeAction(.delete)
    preferences.saveAutoSpeakReplies(true)
    preferences.saveCollapsedModelProviders(["openrouter"])
    preferences.saveFavoriteModels([FavoriteModel(providerID: "anthropic", model: "claude-opus-5-6")])
    preferences.saveLiveActivityEnabled(false)
    preferences.saveLiveActivityShowsTitles(false)
    preferences.saveOnboardingTipsDismissed(true)
    let debugLog = DebugLogClient.ringBuffer()
    let iconChanges = LockIsolated(0)
    let store = await phone.launchedApp {
      $0.debugLog = debugLog
      $0.appIcon.set = { @Sendable _ in iconChanges.withValue { $0 += 1 } }
    }
    debugLog.note("session.resume", "an event of this server")
    store.send(.deliveredPushReceived(PushTap(sessionID: "a", type: "approval")))
    store.send(.home(.sessionTapped(Self.homeChat)))
    await waitUntil { store.liveChat != nil }

    try remove(.test, store)
    await waitUntil { store.home == nil }
    #expect(store.rootScreen == .onboarding)
    #expect(store.onboarding.path.isEmpty) // Welcome
    #expect(store.liveChat == nil)
    #expect(store.path.isEmpty)
    #expect(store.pendingApprovalSessionIDs.isEmpty)
    await waitUntil { phone.agents.count("unregister") == 1 }
    #expect(phone.agents.scopes(of: "unregister").map(\.serverID) == [.test])

    expectStored(false, phone, Self.homeChat)
    #expect(phone.snapshots.turnAnchor(Self.homeChat) == nil)
    #expect(phone.keychain.loadSession(.other) == .notFound)
    #expect(preferences.loadServers().isEmpty)
    #expect(preferences.loadPushDeviceToken() == nil)
    #expect(preferences.loadPushPromptSnooze() == nil)
    #expect(preferences.loadLastUsedServer() == nil)
    #expect(preferences.loadSessionFilter() == .all)
    #expect(preferences.loadPinOrder().isEmpty)
    #expect(!preferences.loadProfilesSupported(.test))
    #expect(preferences.loadDefaultSessionSwipeAction() == .default)
    #expect(!preferences.loadAutoSpeakReplies())
    #expect(preferences.loadCollapsedModelProviders().isEmpty)
    #expect(preferences.loadFavoriteModels().isEmpty)
    #expect(preferences.loadLiveActivityEnabled())
    #expect(preferences.loadLiveActivityShowsTitles())
    #expect(!preferences.loadOnboardingTipsDismissed())
    // A later diagnostics report says nothing about this server. iOS keeps the app icon.
    #expect(debugLog.snapshot().isEmpty)
    #expect(iconChanges.value == 0)
  }
}
