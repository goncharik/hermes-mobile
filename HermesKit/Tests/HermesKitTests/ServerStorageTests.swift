import ComposableArchitecture
import Foundation
import Network
import Testing

@testable import HermesKit

/// Everything stored or sent per server, checked with two servers at once.
@MainActor
struct ServerStorageTests {
  private let t0 = Date(timeIntervalSince1970: 1_750_000_000)

  private func chat(
    _ server: ServerID, _ sessionID: String = "s1", profile: ProfileKey = .named("default")
  ) -> ChatID {
    ChatID(serverID: server, profile: profile, sessionID: sessionID)
  }

  /// Runs `body` over prefs in memory and over real defaults, reopened as a relaunch does.
  private func eachPreferences(
    _ body: (_ prefs: PreferencesClient, _ relaunched: PreferencesClient) throws -> Void
  ) rethrows {
    let memory = PreferencesClient.inMemory()
    try body(memory, memory)
    let suite = "server-storage-\(UUID().uuidString)"
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    try body(
      .live(defaults: UserDefaults(suiteName: suite)!),
      .live(defaults: UserDefaults(suiteName: suite)!)
    )
  }

  // MARK: - Transport

  /// Two password-mode servers on one host, told apart only by the port (cookies ignore it).
  /// Real sockets: the header is the one that left the phone.
  @Test func serversOnOneHostKeepSeparateCookies() async throws {
    let transports = ServerTransports()
    let tokens = BearerTokenStores()
    let keychain = KeychainClient.inMemory(transports: transports)
    let rest = HermesRESTClient.live(transports: transports, tokenStores: tokens)
    let profiles = HermesProfileClient.live(transports: transports, tokenStores: tokens)
    let files = FilePreviewClient.live(transports: transports, tokenStores: tokens)
    let gateway = HermesGatewayClient.live(transports: transports, tokenStores: tokens)

    let servers = [
      (ServerID.test, try await RecordingServer.start()),
      (ServerID.other, try await RecordingServer.start()),
    ]
    var connections: [ServerConnection] = []
    for (id, server) in servers {
      let session = CookieSession(
        cookies: [SerializedCookie(
          name: "hermes_session_at", value: id.rawValue, domain: "127.0.0.1", path: "/"
        )],
        username: "alice", provider: "basic"
      )
      keychain.activateCookieSession(id, session)
      connections.append(
        ServerConnection(serverID: id, baseURL: server.url, auth: .cookie(session))
      )
    }

    // Turn about, so a shared jar would send the wrong one.
    for _ in 1...2 {
      for connection in connections {
        _ = try? await rest.sessions(connection, 1, 0, .recent, .all)
        _ = try? await profiles.list(connection)
        _ = try? await files.readText(connection, "/tmp/a.txt", nil, nil)
        for await _ in gateway.connect(connection) {} // ends: the mint gets no ticket
        _ = try? await rest.status(connection.baseURL)
      }
    }

    for (id, server) in servers {
      let requests = server.requests.value
      for path in ["/api/sessions", "/api/profiles", "/api/fs/read-text", "/api/auth/ws-ticket"] {
        let sent = requests.filter { $0.path == path }
        #expect(sent.count == 2, "\(path) went out \(sent.count) times")
        #expect(
          sent.allSatisfy { $0.cookie == "hermes_session_at=\(id.rawValue)" },
          "\(path) on \(id.rawValue) sent \(sent.map(\.cookie))"
        )
      }
      // The probe belongs to no server: it sends nobody's cookies.
      let probes = requests.filter { $0.path == "/api/status" }
      #expect(probes.count == 2 && probes.allSatisfy { $0.cookie == nil })
      server.stop()
    }
  }

  @Test func oauthServersRefreshSeparately() async throws {
    let keychain = KeychainClient.inMemory()
    let stores = BearerTokenStores()
    let ids = [ServerID.test, .other]
    func session(_ id: ServerID, _ token: String) -> BearerSession {
      BearerSession(
        accessToken: "\(token)-\(id.rawValue)", refreshToken: "refresh-\(id.rawValue)",
        expiresAt: token == "old" ? 0 : 4_000_000_000, provider: "nous", userID: "u"
      )
    }
    func url(_ id: ServerID) -> URL { URL(string: "http://\(id.rawValue):9119")! }
    for id in ids {
      try keychain.saveSession(id, .bearer(session(id, "old")))
      stores.store(for: id).seed(session(id, "old"), baseURL: url(id)) {
        try keychain.saveSession(id, .bearer($0))
      }
    }

    // Only the first server refreshes: once for two readers, against its own address.
    let refreshes = LockIsolated<[URL]>([])
    let rotated = session(.test, "new")
    let expired = session(.test, "old")
    let refresh: @Sendable (URL, BearerSession) async throws -> BearerSession = { url, current in
      refreshes.withValue { $0.append(url) }
      #expect(current == expired)
      await Task.yield()
      return rotated
    }
    async let first = stores.store(for: .test).validAccessToken(refresh: refresh)
    async let second = stores.store(for: .test).validAccessToken(refresh: refresh)
    #expect(try await [first, second] == ["new-server-1", "new-server-1"])
    #expect(refreshes.value == [url(.test)])
    #expect(keychain.loadSession(.test) == .bearer(rotated))
    #expect(stores.store(for: .other).current == session(.other, "old"))
    #expect(keychain.loadSession(.other) == .bearer(session(.other, "old")))

    // A logout of the first (detach before the delete) leaves the second able to refresh and
    // save.
    let store = stores.store(for: .test)
    store.detachPersistence()
    try keychain.deleteSession(.test)
    store.clear(claim: store.claimOwnership())
    let otherRotated = session(.other, "new")
    let token = try await stores.store(for: .other).validAccessToken { _, _ in otherRotated }
    #expect(token == "new-server-2")
    #expect(keychain.loadSession(.other) == .bearer(otherRotated))
    #expect(keychain.loadSession(.test) == .notFound)
    #expect(stores.store(for: .test).current == nil)
  }

  // MARK: - Storage

  @Test func sameSessionIDOnTwoServersStaysSeparate() {
    let mine = chat(.test), theirs = chat(.other)
    eachPreferences { prefs, relaunched in
      prefs.savePinnedIDs(.test, [mine])
      prefs.saveSeenCounts(.test, [mine: 3])
      #expect(relaunched.loadPinnedIDs(.other) == [])
      #expect(relaunched.loadSeenCounts(.other) == [:])
      prefs.savePinnedIDs(.other, [theirs])
      prefs.saveSeenCounts(.other, [theirs: 8])
      prefs.savePinnedIDs(.test, [])
      #expect(relaunched.loadPinnedIDs(.other) == [theirs])
      #expect(relaunched.loadSeenCounts(.test) == [mine: 3])
      #expect(relaunched.loadSeenCounts(.other) == [theirs: 8])
    }

    let chats = ChatSnapshotClient.inMemory()
    for (id, name, offset) in [(mine, "mine", 0.0), (theirs, "theirs", 60)] {
      chats.saveDraft(id, name, t0)
      chats.saveSnapshot(id, ChatSnapshot(model: name, updatedAt: t0))
      chats.setTurnAnchor(id, t0.addingTimeInterval(offset))
    }
    #expect(chats.loadDraft(mine) == "mine")
    #expect(chats.loadDraft(theirs) == "theirs")
    #expect(chats.loadSnapshot(mine)?.model == "mine")
    #expect(chats.loadSnapshot(theirs)?.model == "theirs")
    #expect(chats.turnAnchor(mine) == t0)
    #expect(chats.turnAnchor(theirs) == t0.addingTimeInterval(60))

    chats.deleteDraft(mine)
    chats.deleteSnapshot(mine)
    chats.clearTurnAnchor(mine)
    #expect(chats.loadDraft(mine) == nil)
    #expect(chats.loadDraft(theirs) == "theirs")
    #expect(chats.loadSnapshot(theirs)?.model == "theirs")
    #expect(chats.turnAnchor(theirs) == t0.addingTimeInterval(60))
  }

  @Test func limitsApplyPerServer() throws {
    let store = try ChatSnapshotStore.inMemory()
    let extra = 3
    // The first server is full and has the OLDER data: a cap over both would drop it first.
    for (server, count, age) in [
      (ServerID.test, 0, 0.0), (.other, extra, 1_000_000),
    ] {
      for index in 0..<(ChatSnapshotStore.maxSessions + count) {
        try store.saveSnapshot(
          chat(server, "s\(index)"), ChatSnapshot(updatedAt: t0 + age + Double(index))
        )
      }
      for index in 0..<(ChatSnapshotStore.maxDrafts + count) {
        try store.saveDraft(chat(server, "d\(index)"), text: "x", updatedAt: t0 + age + Double(index))
      }
    }
    func kept(_ server: ServerID) throws -> (sessions: [Int], drafts: [Int]) {
      (
        try (0..<(ChatSnapshotStore.maxSessions + extra)).filter {
          try store.loadSnapshot(chat(server, "s\($0)")) != nil
        },
        try (0..<(ChatSnapshotStore.maxDrafts + extra)).filter {
          try store.loadDraft(chat(server, "d\($0)")) != nil
        }
      )
    }
    let first = try kept(.test), second = try kept(.other)
    #expect(first.sessions == Array(0..<ChatSnapshotStore.maxSessions))
    #expect(first.drafts == Array(0..<ChatSnapshotStore.maxDrafts))
    #expect(second.sessions == Array(extra..<(ChatSnapshotStore.maxSessions + extra)))
    #expect(second.drafts == Array(extra..<(ChatSnapshotStore.maxDrafts + extra)))
  }

  @Test func ownedUpdateSurvivesReadingAnotherServer() {
    let mine = OwnedAgentUpdate(scope: "http://a|alice", actionID: "a-1", requestedAt: t0)
    let theirs = OwnedAgentUpdate(scope: "http://b|bob", actionID: "b-1", requestedAt: t0)
    eachPreferences { prefs, relaunched in
      prefs.saveOwnedAgentUpdate(.test, mine)
      #expect(prefs.loadOwnedAgentUpdate(.other, theirs.scope) == nil)
      #expect(relaunched.loadOwnedAgentUpdate(.test, mine.scope) == mine)

      prefs.saveOwnedAgentUpdate(.other, theirs)
      prefs.clearOwnedAgentUpdate(.other, nil)
      #expect(relaunched.loadOwnedAgentUpdate(.test, mine.scope) == mine)
      // The scope check stays: another account on the same server drops the update.
      #expect(prefs.loadOwnedAgentUpdate(.test, "http://a|carol") == nil)
      #expect(relaunched.loadOwnedAgentUpdate(.test, mine.scope) == nil)
    }
  }

  // MARK: - Clearing one server

  @Test func clearingOneServerLeavesTheOther() throws {
    try eachPreferences { prefs, _ in
      let phone = try TwoServers(preferences: prefs, now: t0)
      let late = phone.chats.wipeCount(.test), untouched = phone.chats.wipeCount(.other)

      phone.cleaner.clear(.test)
      phone.expectCleared(.test)
      phone.expectIntact(.other)
      #expect(prefs.loadServers().map(\.id) == [.test, .other]) // the entry stays
      #expect(prefs.loadAutoSpeakReplies()) // device-wide prefs too

      // A chat write scheduled before the wipe is dropped for the cleared server only.
      let mine = chat(.test), theirs = chat(.other)
      phone.chats.unlessWiped(.test, late) { [chats = phone.chats, t0] in
        chats.saveDraft(mine, "back again", t0)
      }
      #expect(phone.chats.loadDraft(mine) == nil)
      phone.chats.unlessWiped(.other, untouched) { [chats = phone.chats, t0] in
        chats.saveDraft(theirs, "newer", t0 + 1)
      }
      #expect(phone.chats.loadDraft(theirs) == "newer")
      phone.chats.unlessWiped(.test, phone.chats.wipeCount(.test)) { [chats = phone.chats, t0] in
        chats.saveDraft(mine, "after the wipe", t0)
      }
      #expect(phone.chats.loadDraft(mine) == "after the wipe")
    }
  }

  /// The Keychain outlives a deleted app and the server list does not, so after a reinstall the
  /// old sign-in sits under an id nothing knows. A full sign-out deletes it too.
  @Test func fullSignOutDeletesASignInFromBeforeAReinstall() throws {
    let keychain = KeychainClient.inMemory(legacyItem: Data("older still".utf8))
    let old = ServerID(rawValue: "before-reinstall")
    try keychain.saveSession(old, .token("old"))

    let preferences = PreferencesClient.inMemory()
    preferences.saveServers([Server(id: .test, address: "http://test:9119")])
    try keychain.saveSession(.test, .token("new"))
    ServerDataCleaner(
      bearerTokens: BearerTokenStores(), chatSnapshot: .inMemory(), keychain: keychain,
      preferences: preferences
    ).clearAll(signingOutOf: nil)

    #expect(keychain.loadSession(old) == .notFound)
    #expect(keychain.loadSession(.test) == .notFound)
    #expect(keychain.loadLegacySession() == .notFound)
  }

  /// A sign-in as another user clears through the same operation, keeps the new credentials
  /// and touches no other server.
  @Test func signInAsAnotherUserClearsOnlyThatServer() async throws {
    let phone = try TwoServers(preferences: .inMemory(), now: t0)
    let fresh = ServerConnection(
      serverID: .test, baseURL: TwoServers.url(.test),
      auth: .cookie(TwoServers.cookies(.test, user: "bob"))
    )
    try phone.keychain.saveSession(.test, fresh.auth)
    var state = AppFeature.State(
      home: SessionListFeature.State(connection: phone.connection(.test))
    )
    state.reauth = ReauthFeature.State(serverURL: fresh.baseURL, method: .password)
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      quietList(&$0)
      $0.preferences = phone.preferences
      $0.keychain = phone.keychain
      $0.chatSnapshot = phone.chats
      $0[BearerTokenStores.self] = phone.tokens
      $0.push = PushClient.inMemory().client
    }
    store.exhaustivity = .off
    await store.send(.reauth(.presented(.delegate(
      .reauthenticated(connection: fresh, sameUser: false)
    ))))
    await stopList(store)
    await store.finish()

    #expect(phone.keychain.loadSession(.test) == .found(fresh.auth))
    phone.expectCleared(.test, except: .signIn)
    phone.expectIntact(.other)
  }

  // MARK: - Unknown profiles

  /// Data from before chats carried a profile matches by server + session until a loaded row
  /// or a save gives the profile; then the exact key takes its place.
  @Test func unknownProfileIsReplacedByTheExactKey() async throws {
    let old = chat(.test, "a", profile: .unknown)
    let offPage = chat(.test, "off-page", profile: .unknown)
    let foreign = chat(.other, "a", profile: .unknown)
    let exact = chat(.test, "a", profile: .named("work"))

    // A loaded row, in the list: pins and seen counts.
    let prefs = PreferencesClient.inMemory()
    prefs.savePinnedIDs(.test, [old, offPage])
    prefs.saveSeenCounts(.test, [old: 2, offPage: 5])
    prefs.savePinnedIDs(.other, [foreign])
    let store = TestStore(initialState: SessionListFeature.State(
      connection: ServerConnection(baseURL: TwoServers.url(.test), token: "t"),
      seenCounts: prefs.loadSeenCounts(.test), pinnedIDs: prefs.loadPinnedIDs(.test),
      profiles: [Profile(name: "work")], profilesSupported: true
    )) { SessionListFeature() } withDependencies: { $0.preferences = prefs }
    store.exhaustivity = .off
    await store.send(.sessionsResponse(.success([Session(id: exact, messageCount: 3)])))
    await store.finish()
    #expect(store.state.pinnedIDs == [exact, offPage])
    #expect(store.state.seenCounts == [exact: 2, offPage: 5])
    #expect(store.state.unreadSessionIDs == [exact]) // 3 messages, 2 seen: the count carried over
    #expect(prefs.loadPinnedIDs(.test) == [exact, offPage])
    #expect(prefs.loadSeenCounts(.test) == [exact: 2, offPage: 5])
    #expect(prefs.loadPinnedIDs(.other) == [foreign])

    // A save, in the chat database.
    let chats = ChatSnapshotClient.inMemory()
    for id in [old, foreign] {
      chats.saveSnapshot(id, ChatSnapshot(model: "old", updatedAt: t0))
      chats.setTurnAnchor(id, t0)
    }
    let other = chat(.test, "a", profile: .named("home"))
    #expect(chats.loadSnapshot(exact)?.model == "old")
    #expect(chats.loadSnapshot(other)?.model == "old") // still anyone's
    #expect(chats.turnAnchor(exact) == t0)
    chats.saveSnapshot(exact, ChatSnapshot(model: "new", updatedAt: t0 + 1))
    #expect(chats.loadSnapshot(exact)?.model == "new")
    #expect(chats.turnAnchor(exact) == t0) // the anchor came along
    #expect(chats.loadSnapshot(other) == nil) // and is nobody else's now
    #expect(chats.turnAnchor(other) == nil)
    #expect(chats.loadSnapshot(foreign)?.model == "old") // another server's stays unknown
    #expect(chats.turnAnchor(foreign) == t0)
  }

  // MARK: - In-flight guards

  /// One row with the same session id from each server. Every operation on the first server's
  /// row, checked while its request is out, must leave the other one alone.
  @Test func guardsKeepTwoServersApart() async {
    let mine = chat(.test), theirs = chat(.other)
    let rows: IdentifiedArrayOf<Session> = [
      Session(id: mine, title: "Mine", messageCount: 1, pinned: false),
      Session(id: theirs, title: "Theirs", messageCount: 1, pinned: false),
    ]
    let connection = ServerConnection(baseURL: TwoServers.url(.test), token: "t")

    func list(
      _ change: (inout SessionListFeature.State) -> Void = { _ in }
    ) -> TestStoreOf<SessionListFeature> {
      var state = SessionListFeature.State(
        connection: connection, sessions: rows, pinnedIDs: [theirs], profilesSupported: true,
        cronJobsSupported: false
      )
      change(&state)
      let prefs = PreferencesClient.inMemory()
      prefs.savePinMigration(.test, PinMigration(pendingIDs: []))
      let store = TestStore(initialState: state) { SessionListFeature() } withDependencies: {
        $0.preferences = prefs
        $0.hermesREST.archive = { @Sendable _, _, _, _ in try await Task.never() }
        $0.hermesREST.deleteSession = { @Sendable _, _, _ in try await Task.never() }
        $0.hermesREST.rename = { @Sendable _, _, _, _ in try await Task.never() }
        $0.hermesREST.setPinned = { @Sendable _, _, _, _ in try await Task.never() }
      }
      store.exhaustivity = .off
      return store
    }
    let dialog = ConfirmationDialogState<SessionListFeature.Action.Dialog> { TextState("Sure?") }

    // Archive: a response that lands meanwhile drops only the guarded row.
    var store = list { $0.confirmationDialog = dialog }
    await store.send(.confirmationDialog(.presented(.confirmArchive(id: mine))))
    #expect(store.state.archivingIDs == [mine])
    #expect(store.state.sessions.ids == [theirs])
    #expect(store.state.pinnedIDs == [theirs])
    await store.send(.sessionsResponse(.success(rows.elements)))
    #expect(store.state.sessions.ids == [theirs])
    await store.skipInFlightEffects()

    // Delete.
    store = list { $0.confirmationDialog = dialog }
    await store.send(.confirmationDialog(.presented(.confirmDelete(id: mine))))
    #expect(store.state.deletingIDs == [mine])
    await store.send(.sessionsResponse(.success(rows.elements)))
    #expect(store.state.sessions.ids == [theirs])
    await store.skipInFlightEffects()

    // Rename.
    store = list()
    await store.send(.renameButtonTapped(id: mine))
    #expect(store.state.renamingID == mine)
    await store.send(.binding(.set(\.renameDraft, "Renamed")))
    await store.send(.confirmRename)
    #expect(store.state.renamingInFlightIDs == [mine])
    #expect(store.state.sessions[id: mine]?.title == "Renamed")
    #expect(store.state.sessions[id: theirs]?.title == "Theirs")
    await store.skipInFlightEffects()

    // Pin.
    store = list()
    await store.send(.pinSession(id: mine))
    #expect(Set(store.state.pinMutations.keys) == [mine])
    #expect(store.state.pinnedIDs == [theirs, mine])
    #expect(!store.state.canChangePin(id: mine))
    #expect(store.state.canChangePin(id: theirs))
    await store.skipInFlightEffects()

    // Archived: restore and delete.
    let archived = TestStore(initialState: ArchivedSessionsFeature.State(
      sources: [ServerID.test, .other].map {
        ArchivedSessionsFeature.Source(
          scope: SessionScope(serverID: $0),
          connection: ServerConnection(
            serverID: $0, baseURL: TwoServers.url($0), auth: .token("t")
          ),
          hasProfiles: false, deleteSupported: true
        )
      },
      sessions: rows
    )) { ArchivedSessionsFeature() } withDependencies: {
      $0.hermesREST.archive = { @Sendable _, _, _, _ in try await Task.never() }
    }
    archived.exhaustivity = .off
    await archived.send(.restoreButtonTapped(id: mine))
    #expect(archived.state.restoringIDs == [mine])
    #expect(archived.state.sessions.ids == [theirs])
    await archived.send(.deleteButtonTapped(id: theirs))
    #expect(archived.state.deletingIDs == [theirs])
    #expect(archived.state.restoringIDs == [mine])
    #expect(archived.state.sessions.isEmpty)
    await archived.send(.deleteFailed(id: theirs, session: rows[1], index: 0, error: .offline))
    #expect(archived.state.sessions.ids == [theirs])
    #expect(archived.state.restoringIDs == [mine])
    await archived.skipInFlightEffects()

    // The approval badge and the push-finished mark.
    var home = SessionListFeature.State(connection: connection, sessions: rows)
    home.statusSessions = [
      Session(id: mine, title: "Mine", isActive: true),
      Session(id: theirs, title: "Theirs", isActive: true),
    ]
    var app = AppFeature.State(home: home, pendingApprovalSessionIDs: [theirs])
    #expect(app.needsInputSessionIDs.containsMatch(theirs))
    #expect(!app.needsInputSessionIDs.containsMatch(mine))
    #expect(app.agentStatus?.rows.map(\.status) == [.needsInput, .working])
    app.pendingApprovalSessionIDs = []
    app.liveChat = ChatFeature.State(
      connection: connection, resumeStoredID: "s1", profileName: nil
    )
    app.liveChat?.isSending = true
    app.pushFinishedSessionIDs = [theirs]
    #expect(app.agentStatus?.activeCount == 2, "another server's push must not end this turn")
    app.pushFinishedSessionIDs = [mine]
    #expect(app.agentStatus?.activeCount == 1)

    // Opening a chat clears its own entry only.
    app = AppFeature.State(home: home, pendingApprovalSessionIDs: [mine, theirs])
    let appStore = TestStore(initialState: app) { AppFeature() } withDependencies: {
      $0.push = PushClient.inMemory().client
      $0.chatSnapshot = .inMemory()
      $0.continuousClock = TestClock()
      $0.date = .constant(Date(timeIntervalSince1970: 1_780_000_000))
    }
    appStore.exhaustivity = .off
    await appStore.send(.home(.delegate(.openSession(rows[0]))))
    #expect(appStore.state.liveChat?.chatID == mine)
    #expect(appStore.state.pendingApprovalSessionIDs == [theirs])
    await appStore.skipInFlightEffects()
  }
}

// MARK: - Fixtures

/// A phone with two password-mode servers and something of every kind stored for each.
@MainActor
private struct TwoServers {
  enum Kept { case signIn }

  let preferences: PreferencesClient
  let transports = ServerTransports()
  let keychain: KeychainClient
  let chats = ChatSnapshotClient.inMemory()
  let tokens = BearerTokenStores()
  private let now: Date

  static func url(_ server: ServerID) -> URL { URL(string: "http://\(server.rawValue):9119")! }

  static func cookies(_ server: ServerID, user: String = "alice") -> CookieSession {
    CookieSession(
      cookies: [
        SerializedCookie(name: "hermes_session_at", value: user, domain: server.rawValue, path: "/")
      ],
      username: user, provider: "basic"
    )
  }

  func connection(_ server: ServerID) -> ServerConnection {
    ServerConnection(
      serverID: server, baseURL: Self.url(server), auth: .cookie(Self.cookies(server))
    )
  }

  var cleaner: ServerDataCleaner {
    ServerDataCleaner(
      bearerTokens: tokens, chatSnapshot: chats, keychain: keychain, preferences: preferences
    )
  }

  init(preferences: PreferencesClient, now: Date) throws {
    self.preferences = preferences
    self.now = now
    keychain = .inMemory(transports: transports)
    preferences.saveAutoSpeakReplies(true)
    preferences.saveServers([ServerID.test, .other].map {
      Server(id: $0, address: Self.url($0).absoluteString)
    })
    for server in [ServerID.test, .other] {
      let id = Self.chat(server)
      try keychain.saveSession(server, connection(server).auth)
      keychain.activateCookieSession(server, Self.cookies(server))
      tokens.store(for: server).seed(Self.bearer, baseURL: Self.url(server))
      preferences.savePinnedIDs(server, [id])
      preferences.savePinMigration(server, PinMigration(pendingIDs: [id]))
      preferences.saveSeenCounts(server, [id: 1])
      preferences.saveProfilesSupported(server, true)
      preferences.saveLastUsedProfile(server, "work")
      preferences.saveOwnedAgentUpdate(server, owned)
      chats.saveDraft(id, "draft", now)
      chats.saveSnapshot(id, ChatSnapshot(model: "m", updatedAt: now))
      chats.setTurnAnchor(id, now)
    }
  }

  func expectCleared(_ server: ServerID, except kept: Kept? = nil) {
    if kept != .signIn {
      #expect(keychain.loadSession(server) == .notFound)
      #expect(cookies(in: server).isEmpty)
    }
    let id = Self.chat(server)
    #expect(tokens.store(for: server).current == nil)
    #expect(preferences.loadPinnedIDs(server) == [])
    #expect(preferences.loadPinMigration(server) == nil)
    #expect(preferences.loadSeenCounts(server) == [:])
    #expect(!preferences.loadProfilesSupported(server))
    #expect(preferences.loadLastUsedProfile(server) == nil)
    #expect(preferences.loadOwnedAgentUpdate(server, owned.scope) == nil)
    #expect(chats.loadDraft(id) == nil)
    #expect(chats.loadSnapshot(id) == nil)
    #expect(chats.turnAnchor(id) == nil)
  }

  func expectIntact(_ server: ServerID) {
    let id = Self.chat(server)
    #expect(cookies(in: server) == ["alice"])
    #expect(keychain.loadSession(server) == .found(connection(server).auth))
    #expect(tokens.store(for: server).current == Self.bearer)
    #expect(preferences.loadPinnedIDs(server) == [id])
    #expect(preferences.loadPinMigration(server)?.pendingIDs == [id])
    #expect(preferences.loadSeenCounts(server) == [id: 1])
    #expect(preferences.loadProfilesSupported(server))
    #expect(preferences.loadLastUsedProfile(server) == "work")
    #expect(preferences.loadOwnedAgentUpdate(server, owned.scope) == owned)
    #expect(chats.loadDraft(id) == "draft")
    #expect(chats.loadSnapshot(id)?.model == "m")
    #expect(chats.turnAnchor(id) == now)
  }

  private var owned: OwnedAgentUpdate {
    OwnedAgentUpdate(scope: "scope", actionID: "a-1", requestedAt: now)
  }

  private static let bearer = BearerSession(
    accessToken: "AT", refreshToken: "RT", expiresAt: 4_000_000_000, provider: "nous", userID: "u"
  )

  private static func chat(_ server: ServerID) -> ChatID {
    ChatID(serverID: server, profileName: "default", sessionID: "s1")
  }

  private func cookies(in server: ServerID) -> [String] {
    (transports.session(for: server).configuration.httpCookieStorage?.cookies ?? []).map(\.value)
  }
}

/// A loopback HTTP server that answers every request with `{}` and records what arrived.
private final class RecordingServer: Sendable {
  struct Request: Sendable {
    var path: String
    var cookie: String?
  }

  let requests = LockIsolated<[Request]>([])
  private let listener: NWListener

  var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }

  static func start() async throws -> RecordingServer {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let server = RecordingServer(listener: try NWListener(using: parameters))
    let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
    server.listener.stateUpdateHandler = { continuation.yield($0) }
    server.listener.newConnectionHandler = { [weak server] in server?.serve($0) }
    server.listener.start(queue: .global())
    for await state in states {
      if case .ready = state { break }
      if case let .failed(error) = state { throw error }
    }
    return server
  }

  private init(listener: NWListener) { self.listener = listener }

  func stop() { listener.cancel() }

  private func serve(_ connection: NWConnection) {
    connection.start(queue: .global())
    receive(connection, Data())
  }

  private func receive(_ connection: NWConnection, _ buffer: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
      let buffer = buffer + (data ?? Data())
      let text = String(decoding: buffer, as: UTF8.self)
      guard let end = text.range(of: "\r\n\r\n") else {
        if isComplete || error != nil { connection.cancel() } else { receive(connection, buffer) }
        return
      }
      let lines = text[..<end.lowerBound].components(separatedBy: "\r\n")
      let target = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? ""
      let cookie = lines.first { $0.lowercased().hasPrefix("cookie:") }?
        .dropFirst("cookie:".count).trimmingCharacters(in: .whitespaces)
      requests.withValue {
        $0.append(Request(path: String(target.prefix { $0 != "?" }), cookie: cookie))
      }
      let reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
        + "Content-Length: 2\r\nConnection: close\r\n\r\n{}"
      connection.send(
        content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() }
      )
    }
  }
}
