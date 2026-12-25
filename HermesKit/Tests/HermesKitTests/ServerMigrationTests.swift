import ComposableArchitecture
import Foundation
import GRDB
import Testing

@testable import HermesKit

/// The move of an old install's one server into the server list. Every install here is written
/// in the OLD format by hand (raw defaults keys, the raw Keychain item, a v2 database file),
/// never through today's clients.
@MainActor
struct ServerMigrationTests {
  private let password = AuthSession.cookie(CookieSession(
    cookies: [
      SerializedCookie(name: "hermes_session_at", value: "ACCESS", domain: "mac.tailnet", path: "/")
    ],
    username: "alice", provider: "basic"
  ))
  private let oauth = AuthSession.bearer(BearerSession(
    accessToken: "AT", refreshToken: "RT", expiresAt: 4_000_000_000,
    provider: "nous", userID: "user-42"
  ))

  // MARK: - The three sign-ins

  /// `legacyRaw`: the item of the oldest builds is the bare token, not JSON.
  @Test(arguments: [false, true])
  func tokenServerMigrates(legacyRaw: Bool) async throws {
    let old = try OldInstall(
      .token("sekret"), item: legacyRaw ? Data("sekret".utf8) : nil
    )
    try await expectMigratedOnLaunch(old)
  }

  @Test func passwordServerMigrates() async throws {
    let old = try OldInstall(password)
    try await expectMigratedOnLaunch(old)
    // The launch filled the server's own jar, so its requests are signed in.
    let jar = old.transports.session(for: .migrated).configuration.httpCookieStorage
    #expect(jar?.cookies?.map(\.value) == ["ACCESS"])
  }

  @Test func oauthServerMigrates() async throws {
    let old = try OldInstall(oauth)
    let tokens = try await expectMigratedOnLaunch(old)
    let store = tokens.store(for: .migrated)
    #expect(AuthSession.bearer(try #require(store.current)) == oauth)
    // The store saves a refresh to the server's new item.
    let rotated = BearerSession(
      accessToken: "AT2", refreshToken: "RT2", expiresAt: 1, provider: "nous", userID: "user-42"
    )
    #expect(tokens.store(for: .other).current == nil)
    store.seed(BearerSession(
      accessToken: "AT", refreshToken: "RT", expiresAt: 0, provider: "nous", userID: "user-42"
    ), baseURL: OldInstall.url) { [keychain = old.keychain] in
      try keychain.saveSession(.migrated, .bearer($0))
    }
    _ = try? await store.validAccessToken { _, _ in rotated }
    #expect(old.keychain.loadSession(.migrated) == .bearer(rotated))
  }

  /// Launches the app over the old install and checks everything a user would miss.
  @discardableResult
  private func expectMigratedOnLaunch(_ old: OldInstall) async throws -> BearerTokenStores {
    let probed = LockIsolated<ServerConnection?>(nil)
    let tokens = BearerTokenStores()
    let store = launch(old, tokens: tokens) { probed.setValue($0) }
    await store.send(.task)
    await store.receive(\.autoConnectSucceeded)
    await store.finish()

    let connection = ServerConnection(serverID: .migrated, baseURL: OldInstall.url, auth: old.auth)
    #expect(probed.value == connection)
    #expect(store.state.rootScreen == .home)
    #expect(store.state.home?.connection == connection)
    #expect(store.state.home?.filter == .all) // the pills start with nothing chosen
    #expect(store.state.home?.profilesSupported == true)
    try old.expectMigrated()
    return tokens
  }

  private func launch(
    _ old: OldInstall, keychain: KeychainClient? = nil,
    tokens: BearerTokenStores = BearerTokenStores(),
    validate: @escaping @Sendable (ServerConnection) -> Void = { _ in }
  ) -> TestStoreOf<AppFeature> {
    let store = TestStore(initialState: AppFeature.State()) {
      AppFeature()
    } withDependencies: {
      $0.keychain = keychain ?? old.keychain
      $0.preferences = old.preferences
      $0.retiredCookieJar = old.retiredCookieJar
      $0[BearerTokenStores.self] = tokens
      $0.hermesREST.validateConnection = { @Sendable in validate($0) }
    }
    store.exhaustivity = .off
    return store
  }

  // MARK: - Repeating and stopping

  @Test func runningTwiceChangesNothing() throws {
    let old = try OldInstall(password)
    try old.migration().run()
    try old.expectMigrated()

    // Data written after the migration must survive a second run too.
    let later = ChatID(serverID: .migrated, profileName: nil, sessionID: "later")
    old.preferences.savePinnedIDs(.migrated, [later])
    try old.keychain.saveSession(.migrated, .token("later"))
    let added = Server(id: .other, address: "http://other:9119")
    old.preferences.putServerFirst(added.id, address: added.address)

    try old.migration().run()
    #expect(old.preferences.loadPinnedIDs(.migrated) == [later])
    #expect(old.keychain.loadSession(.migrated) == .token("later"))
    #expect(old.preferences.loadServers().map(\.id) == [.other, .migrated])
    #expect(old.cookieJarEmptied.value == 1)
  }

  private struct Stopped: Error {}

  @Test(arguments: ServerMigration.Step.allCases)
  func stoppingAtAnyStepLosesNothing(step: ServerMigration.Step) throws {
    for auth in [AuthSession.token("sekret"), password, oauth] {
      let old = try OldInstall(auth)
      #expect(throws: Stopped.self) {
        try old.migration { if $0 == step { throw Stopped() } }.run()
      }
      if step != .oldAddressRemoved {
        #expect(old.preferences.loadLegacyServer() != nil, "an unfinished run must be found again")
      }
      try old.migration().run()
      try old.expectMigrated()
    }
  }

  // MARK: - A Keychain that does not answer

  /// Both reads of a launch: the old item (`migrated: false`) and the server's own.
  @Test(arguments: [false, true])
  func unreadableKeychainIsRetriedNotSignedOut(migrated: Bool) async throws {
    let old = try OldInstall(.token("sekret"))
    if migrated { try old.migration().run() }
    let locked = LockIsolated(true)
    let deletes = LockIsolated(0)
    var keychain = old.keychain
    keychain.loadSession = { [keychain] server in
      locked.value ? .unreadable(errSecInteractionNotAllowed) : keychain.loadSession(server)
    }
    keychain.loadLegacySession = { [keychain] in
      locked.value ? .unreadable(errSecInteractionNotAllowed) : keychain.loadLegacySession()
    }
    keychain.deleteSession = { [keychain] in
      deletes.withValue { $0 += 1 }
      try keychain.deleteSession($0)
    }
    keychain.deleteLegacySession = { [keychain] in
      deletes.withValue { $0 += 1 }
      try keychain.deleteLegacySession()
    }
    let before = old.defaultsContents
    let store = launch(old, keychain: keychain)

    await store.send(.task)
    #expect(store.state.rootScreen == .connectionFailed)
    #expect(store.state.connectionFailed?.serverURL == OldInstall.url)
    #expect(store.state.connectionFailed?.connection == nil)
    #expect(store.state.connectionFailed?.details?.contains("-25308") == true)

    // Still locked: the screen stays.
    await store.send(.connectionFailed(.retryTapped))
    await store.receive(\.connectionFailed.delegate.signInReadRequested)
    #expect(store.state.rootScreen == .connectionFailed)
    #expect(deletes.value == 0)
    #expect(old.defaultsContents == before)

    locked.setValue(false)
    await store.send(.connectionFailed(.retryTapped))
    await store.receive(\.connectionFailed.delegate.signInReadRequested)
    await store.receive(\.connectionFailed.retryTapped)
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(store.state.rootScreen == .home)
    #expect(store.state.home?.connection.auth == .token("sekret"))
    try old.expectMigrated()
  }

  // MARK: - Read back

  /// What was written comes back wrong, for each kind of new data. Nothing old may go.
  @Test(arguments: ["sign-in", "refused sign-in", "pins", "seen counts", "server list"])
  func oldItemsGoOnlyAfterReadBack(broken: String) throws {
    let old = try OldInstall(password)
    var keychain = old.keychain
    var preferences = old.preferences
    switch broken {
    case "sign-in": keychain.loadSession = { _ in .notFound }
    case "refused sign-in":
      keychain.saveSession = { _, _ in throw KeychainError.unhandled(errSecInteractionNotAllowed) }
    case "pins": preferences.savePinnedIDs = { _, _ in }
    case "seen counts": preferences.loadSeenCounts = { _ in [:] }
    default: preferences.saveServers = { _ in }
    }
    #expect(throws: (any Error).self) {
      try ServerMigration(
        keychain: keychain, preferences: preferences, retiredCookieJar: old.retiredCookieJar
      ).run()
    }
    #expect(old.keychain.loadLegacySession() == .found(old.auth))
    let left = try #require(old.preferences.loadLegacyServer())
    #expect(left.address == OldInstall.address)
    #expect(left.pinnedIDs == ["p1", "p2"])
    #expect(left.seenCounts == ["p1": 4, "s1": 7])
    #expect(old.cookieJarEmptied.value == 0)

    // And when the new data can be read: at the first removal it is all there.
    var checked = old.keychain
    checked.deleteLegacySession = { [old] in
      #expect(old.keychain.loadSession(.migrated) == .found(old.auth))
      #expect(old.preferences.loadPinnedIDs(.migrated).count == 2)
      #expect(old.preferences.loadServers().map(\.address) == [OldInstall.address])
      try old.keychain.deleteLegacySession()
    }
    try ServerMigration(
      keychain: checked, preferences: old.preferences, retiredCookieJar: old.retiredCookieJar
    ).run()
    try old.expectMigrated()
  }
}

/// One install as the last single-server build left it.
private final class OldInstall: Sendable {
  static let address = "http://mac.tailnet:9119"
  static let url = URL(string: address)!

  let auth: AuthSession
  let transports = ServerTransports()
  let keychain: KeychainClient
  let cookieJarEmptied = LockIsolated(0)
  private let suite = "server-migration-\(UUID().uuidString)"
  private let databaseURL = FileManager.default.temporaryDirectory
    .appendingPathComponent("server-migration-\(UUID().uuidString).sqlite")

  private let anchor = Date(timeIntervalSince1970: 1_749_000_000)
  private let rows = [
    ChatRow(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
      kind: .message(role: .user, text: "hello", isComplete: true)
    )
  ]
  /// profile, session, text, date
  private let drafts: [(String, String, String, Double)] = [
    ("default", "s1", "unsent one", 1_749_000_100.5),
    ("work", "s1", "  unsent in work\n", 1_749_000_200),
    ("work", "s2", "another", 1_749_000_300),
  ]
  private var owned: OwnedAgentUpdate {
    OwnedAgentUpdate(
      scope: ServerConnection(serverID: .migrated, baseURL: Self.url, auth: auth).agentUpdateScope,
      actionID: "a-1", requestedAt: anchor
    )
  }

  /// `item` replaces the Keychain item's raw data (default: the sign-in as JSON).
  init(_ auth: AuthSession, item: Data? = nil) throws {
    self.auth = auth
    keychain = .inMemory(
      legacyItem: try item ?? JSONEncoder().encode(auth), transports: transports
    )

    let defaults = UserDefaults(suiteName: suite)!
    defaults.set(Self.address, forKey: "hermes.server-url")
    defaults.set(["p1", "p2"], forKey: "hermes.pinned-session-ids")
    defaults.set(["p1": 4, "s1": 7], forKey: "hermes.seen-message-counts")
    defaults.set(
      [Self.address: Data(#"{"pendingIDs":["p2"]}"#.utf8)], forKey: "hermes.pin-migrations-v1"
    )
    defaults.set("work", forKey: "hermes.selected-profile-id")
    defaults.set(try JSONEncoder().encode(owned), forKey: "hermes.agent-update-owned")
    defaults.set("delete", forKey: "hermes.default-session-swipe-action") // device-wide

    let queue = try DatabaseQueue(path: databaseURL.path)
    try ChatSnapshotStore.migrator.migrate(queue, upTo: "v2: composer drafts")
    let rowJSON = String(decoding: try JSONEncoder().encode(rows[0]), as: UTF8.self)
    try queue.write { db in
      try db.execute(
        sql: #"INSERT INTO "sessions" ("id", "model", "updated_at") VALUES ('s1', 'opus', ?)"#,
        arguments: [anchor.timeIntervalSince1970]
      )
      try db.execute(
        sql: #"INSERT INTO "snapshot_rows" VALUES ('s1', 0, ?)"#, arguments: [rowJSON]
      )
      try db.execute(
        sql: #"INSERT INTO "turn_anchors" VALUES ('s1', ?)"#,
        arguments: [anchor.timeIntervalSince1970]
      )
      for draft in drafts {
        try db.execute(
          sql: #"INSERT INTO "drafts" VALUES (?, ?, ?, ?)"#,
          arguments: [draft.0, draft.1, draft.2, draft.3]
        )
      }
    }
    try queue.close()
  }

  deinit {
    UserDefaults.standard.removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(at: databaseURL)
  }

  /// A client as the next launch builds it.
  var preferences: PreferencesClient { .live(defaults: UserDefaults(suiteName: suite)!) }

  var defaultsContents: NSDictionary {
    (UserDefaults.standard.persistentDomain(forName: suite) ?? [:]) as NSDictionary
  }

  var retiredCookieJar: RetiredCookieJar {
    RetiredCookieJar(empty: { [cookieJarEmptied] in cookieJarEmptied.withValue { $0 += 1 } })
  }

  func migration(
    afterStep: @escaping (ServerMigration.Step) throws -> Void = { _ in }
  ) -> ServerMigration {
    ServerMigration(
      keychain: keychain, preferences: preferences, retiredCookieJar: retiredCookieJar,
      afterStep: afterStep
    )
  }

  /// Everything arrived, and nothing old is left.
  func expectMigrated(sourceLocation: SourceLocation = #_sourceLocation) throws {
    func unknown(_ sessionID: String) -> ChatID {
      ChatID(serverID: .migrated, profile: .unknown, sessionID: sessionID)
    }
    func expect(_ holds: Bool, _ what: String) {
      #expect(holds, "\(what)", sourceLocation: sourceLocation)
    }
    let prefs = preferences
    expect(prefs.loadServers() == [Server(id: .migrated, address: Self.address)], "server list")
    expect(keychain.loadSession(.migrated) == .found(auth), "sign-in")
    expect(prefs.loadPinnedIDs(.migrated) == [unknown("p1"), unknown("p2")], "pins")
    expect(prefs.loadSeenCounts(.migrated) == [unknown("p1"): 4, unknown("s1"): 7], "seen counts")
    expect(prefs.loadPinMigration(.migrated)?.pendingIDs == [unknown("p2")], "pin migration")
    expect(prefs.loadLastUsedProfile(.migrated) == "work", "last profile")
    expect(prefs.loadOwnedAgentUpdate(.migrated, owned.scope) == owned, "owned update")
    expect(prefs.loadDefaultSessionSwipeAction() == .delete, "device-wide prefs")

    let store = try ChatSnapshotStore(path: databaseURL.path)
    for id in [unknown("s1"), ChatID(serverID: .migrated, profileName: "work", sessionID: "s1")] {
      let snapshot = try store.loadSnapshot(id)
      expect(snapshot?.model == "opus" && snapshot?.rows == rows, "snapshot \(id)")
      expect(snapshot?.updatedAt == anchor, "snapshot date \(id)")
      expect(try store.turnAnchor(id) == anchor, "anchor \(id)")
    }
    let stored = try store.queue.read { db in
      try Row.fetchAll(db, sql: #"SELECT * FROM "drafts" ORDER BY "updated_at""#)
    }
    expect(stored.count == drafts.count, "draft count")
    for (row, draft) in zip(stored, drafts) {
      expect(row["server_id"] == "migrated" && row["profile"] == draft.0, "draft key")
      expect(row["session_id"] == draft.1 && row["text"] == draft.2, "draft text")
      expect(row["updated_at"] == draft.3, "draft date")
    }

    expect(keychain.loadLegacySession() == .notFound, "old Keychain item")
    let defaults = UserDefaults(suiteName: suite)!
    for key in [
      "hermes.server-url", "hermes.pinned-session-ids", "hermes.seen-message-counts",
      "hermes.pin-migrations-v1", "hermes.selected-profile-id", "hermes.agent-update-owned",
    ] {
      expect(defaults.object(forKey: key) == nil, "old pref \(key)")
    }
    expect(cookieJarEmptied.value > 0, "old cookie jar")
  }
}
