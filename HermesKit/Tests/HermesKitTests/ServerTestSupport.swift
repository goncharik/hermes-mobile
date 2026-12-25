import ComposableArchitecture
import Foundation

@testable import HermesKit

// One-server shorthands. Most suites run one server and don't care which: here a bare session
// id, connection or stub means the server `.test`, in the `default` profile. Suites about
// several servers (`ServerStorageTests`, `ServerMigrationTests`) spell the server out.

extension ServerID {
  /// The first id `PreferencesClient.inMemory()` hands out, so a sign-in in a test lands on it.
  static let test = ServerID(rawValue: "server-1")
  static let other = ServerID(rawValue: "server-2")
}

extension ServerConnection {
  init(baseURL: URL, auth: AuthSession) {
    self.init(serverID: .test, baseURL: baseURL, auth: auth)
  }

  init(baseURL: URL, token: String) {
    self.init(serverID: .test, baseURL: baseURL, auth: .token(token))
  }
}

// MARK: - Identities

extension ChatID: ExpressibleByStringLiteral {
  public init(stringLiteral value: String) { self = .test(value) }

  static func test(_ sessionID: String, profile: String? = nil) -> ChatID {
    ChatID(serverID: .test, profileName: profile, sessionID: sessionID)
  }

  /// A chat named by a push alone, so with its profile unknown. Before any server is listed it
  /// counts for the migrated one, until the landing gives the real server.
  static func pushed(_ sessionID: String, on server: ServerID) -> ChatID {
    ChatID(serverID: server, profile: .unknown, sessionID: sessionID)
  }
}

extension ChatID: ExpressibleByStringInterpolation {}
extension ChatID: ExpressibleByUnicodeScalarLiteral {}
extension ChatID: ExpressibleByExtendedGraphemeClusterLiteral {}

extension CronJobID: ExpressibleByStringLiteral {
  public init(stringLiteral value: String) { self = .test(value) }

  static func test(_ jobID: String, profile: String? = nil) -> CronJobID {
    CronJobID(serverID: .test, profileName: profile, jobID: jobID)
  }
}

extension CronJobID: ExpressibleByUnicodeScalarLiteral {}
extension CronJobID: ExpressibleByExtendedGraphemeClusterLiteral {}

// MARK: - Storage

extension KeychainRead: ExpressibleByNilLiteral {
  public init(nilLiteral: ()) { self = .notFound }

  static func token(_ token: String) -> KeychainRead { .found(.token(token)) }
  static func cookie(_ session: CookieSession) -> KeychainRead { .found(.cookie(session)) }
  static func bearer(_ session: BearerSession) -> KeychainRead { .found(.bearer(session)) }
}

extension KeychainClient {
  func loadSession() -> KeychainRead { loadSession(.test) }
  func saveSession(_ session: AuthSession) throws { try saveSession(.test, session) }
  func deleteSession() throws { try deleteSession(.test) }
}

extension PreferencesClient {
  /// Stubs a list of one server, `.test`, with this address (`nil` = no server). A sign-in to
  /// any other address gets `.other`.
  var loadServerURL: @Sendable () -> String? {
    get { { [loadServers] in loadServers().first?.address } }
    set {
      loadServers = { newValue().map { [Server(id: .test, address: $0)] } ?? [] }
      newServerID = { _ in .other }
    }
  }

  func saveServerURL(_ address: String) { saveServers([Server(id: .test, address: address)]) }

  func loadPinnedIDs() -> [ChatID] { loadPinnedIDs(.test) }
  func savePinnedIDs(_ ids: [ChatID]) { savePinnedIDs(.test, ids) }
  func loadSeenCounts() -> [ChatID: Int] { loadSeenCounts(.test) }
  func saveSeenCounts(_ counts: [ChatID: Int]) { saveSeenCounts(.test, counts) }
  func loadLastUsedProfile() -> String? { loadLastUsedProfile(.test) }
  func saveLastUsedProfile(_ name: String) { saveLastUsedProfile(.test, name) }

  func loadOwnedAgentUpdate(_ scope: String) -> OwnedAgentUpdate? {
    loadOwnedAgentUpdate(.test, scope)
  }

  func saveOwnedAgentUpdate(_ owned: OwnedAgentUpdate) { saveOwnedAgentUpdate(.test, owned) }
  func clearOwnedAgentUpdate(_ actionID: String?) { clearOwnedAgentUpdate(.test, actionID) }
}

extension ChatSnapshotClient {
  func loadDraft(_ sessionID: String, _ profile: String?) -> String? {
    loadDraft(.test(sessionID, profile: profile))
  }

  func saveDraft(_ sessionID: String, _ profile: String?, _ text: String, _ date: Date) {
    saveDraft(.test(sessionID, profile: profile), text, date)
  }

  func deleteDraft(_ sessionID: String, _ profile: String?) {
    deleteDraft(.test(sessionID, profile: profile))
  }
}

// MARK: - Session list

// The list with one server: its facts read straight off the state, and its answers without the
// server and profile they are for (that of the rows, else `default`).

extension SessionListFeature.State {
  var profiles: IdentifiedArrayOf<Profile> {
    get { servers[id: runningServerID]?.profiles ?? [] }
    set { servers[id: runningServerID]?.profiles = newValue }
  }

  var profilesSupported: Bool {
    get { servers[id: runningServerID]?.profilesSupported ?? false }
    set { servers[id: runningServerID]?.profilesSupported = newValue }
  }

  var deleteSupported: Bool {
    get { servers[id: runningServerID]?.deleteSupported ?? false }
    set { servers[id: runningServerID]?.deleteSupported = newValue }
  }

  var cronJobsSupported: Bool {
    get { servers[id: runningServerID]?.cronJobsSupported ?? false }
    set { servers[id: runningServerID]?.cronJobsSupported = newValue }
  }

  var pendingProfileRenames: IdentifiedArrayOf<SessionListFeature.PendingProfileRename> {
    get { servers[id: runningServerID]?.pendingProfileRenames ?? [] }
    set { servers[id: runningServerID]?.pendingProfileRenames = newValue }
  }

  /// What the failed load of its one profile left above the list.
  var loadProblem: ServerProblem? {
    get { servers[id: runningServerID]?.loadProblems.values.first }
    set { servers[id: runningServerID]?.loadProblems = newValue.map { ["default": $0] } ?? [:] }
  }

  /// The list right after a sign-in on `connection` while `old`, without a stored sign-in, is
  /// listed too.
  static func landing(
    on connection: ServerConnection, besides old: Server
  ) -> SessionListFeature.State {
    var state = SessionListFeature.State(connection: connection, servers: [old])
    state.servers[id: old.id]?.signInProblem = .needsSignIn
    return state
  }
}

extension SessionListFeature.Action {
  static func sessionsResponse(_ result: Result<[Session], RESTError>) -> Self {
    let scope = (try? result.get())?.first?.id.scope ?? SessionScope(serverID: .test)
    return .chatsLoaded(scope, result, replacesAll: true)
  }

  static func cronJobsResponse(_ result: Result<[CronJob], RESTError>) -> Self {
    let scope = (try? result.get())?.first?.id.scope ?? SessionScope(serverID: .test)
    return .cronJobsLoaded(scope, result)
  }

  static func profilesResponse(_ result: Result<[Profile], RESTError>) -> Self {
    .profilesLoaded(.test, result)
  }
}

extension SessionListFeature.Action.AllCasePaths {
  var sessionsResponse: AnyCasePath<SessionListFeature.Action, Result<[Session], RESTError>> {
    AnyCasePath(embed: { .sessionsResponse($0) }) {
      if case let .chatsLoaded(_, result, _) = $0 { result } else { nil }
    }
  }

  var cronJobsResponse: AnyCasePath<SessionListFeature.Action, Result<[CronJob], RESTError>> {
    AnyCasePath(embed: { .cronJobsResponse($0) }) {
      if case let .cronJobsLoaded(_, result) = $0 { result } else { nil }
    }
  }

  var profilesResponse: AnyCasePath<SessionListFeature.Action, Result<[Profile], RESTError>> {
    AnyCasePath(embed: { .profilesResponse($0) }) {
      if case let .profilesLoaded(_, result) = $0 { result } else { nil }
    }
  }
}

extension ArchivedSessionsFeature.State {
  init(
    connection: ServerConnection, profileName: String? = nil,
    sessions: IdentifiedArrayOf<Session> = [], isLoading: Bool = false, loadError: String? = nil,
    now: Date = Date(timeIntervalSince1970: 0), restoringIDs: Set<ChatID> = [],
    deletingIDs: Set<ChatID> = [], deleteSupported: Bool = true, copiedIDToastToken: Int? = nil
  ) {
    let source = ArchivedSessionsFeature.Source(
      scope: SessionScope(serverID: connection.serverID, profileName: profileName),
      connection: connection, hasProfiles: profileName != nil, deleteSupported: deleteSupported
    )
    self.init(
      sources: [source], sessions: sessions, loadError: loadError, now: now,
      restoringIDs: restoringIDs, deletingIDs: deletingIDs, copiedIDToastToken: copiedIDToastToken
    )
    self.isLoading = isLoading
  }

  var isLoading: Bool {
    get { !pendingScopes.isEmpty }
    set { pendingScopes = newValue ? Set(sources.map(\.scope)) : [] }
  }

  var deleteSupported: Bool {
    get { sources[0].deleteSupported }
    set { sources[0].deleteSupported = newValue }
  }
}

extension ArchivedSessionsFeature.Action {
  static func archivedResponse(_ result: Result<[Session], RESTError>) -> Self {
    let scope = (try? result.get())?.first?.id.scope ?? SessionScope(serverID: .test)
    return .archivedLoaded(scope, result)
  }
}

extension ArchivedSessionsFeature.Action.AllCasePaths {
  var archivedResponse: AnyCasePath<ArchivedSessionsFeature.Action, Result<[Session], RESTError>> {
    AnyCasePath(embed: { .archivedResponse($0) }) {
      if case let .archivedLoaded(_, result) = $0 { result } else { nil }
    }
  }
}

// MARK: - Transports and tokens

extension ServerTransports {
  /// Every server and the pre-server requests over one stubbed session.
  convenience init(session: URLSession) { self.init(makeSession: { session }) }
}

extension BearerTokenStores {
  /// The one server's store, for suites that look into it. Every other server has its own.
  convenience init(_ store: BearerTokenStore) { self.init([.test: store]) }
}

extension DependencyValues {
  /// The token store of the one server.
  var bearerTokens: BearerTokenStore {
    get { self[BearerTokenStores.self].store(for: .test) }
    set { self[BearerTokenStores.self] = BearerTokenStores(newValue) }
  }
}

extension HermesRESTClient {
  static func live(
    session: URLSession, tokenStore: BearerTokenStore = BearerTokenStore()
  ) -> HermesRESTClient {
    .live(
      transports: ServerTransports(session: session), tokenStores: BearerTokenStores(tokenStore)
    )
  }
}

extension HermesProfileClient {
  static func live(session: URLSession) -> HermesProfileClient {
    .live(transports: ServerTransports(session: session), tokenStores: BearerTokenStores())
  }
}

extension FilePreviewClient {
  static func live(
    session: URLSession, tokenStore: BearerTokenStore, temporaryDirectory: URL
  ) -> FilePreviewClient {
    .live(
      transports: ServerTransports(session: session), tokenStores: BearerTokenStores(tokenStore),
      temporaryDirectory: temporaryDirectory
    )
  }
}

extension HermesGatewayClient {
  func connect(_ baseURL: URL, _ auth: AuthSession) -> AsyncStream<GatewayFrame> {
    connect(ServerConnection(baseURL: baseURL, auth: auth))
  }

  /// `make` for one server: the transport is built from the URL alone.
  static func make(
    requestTimeout: Duration = .seconds(30),
    longRequestTimeout: Duration = .seconds(120),
    clock: any Clock<Duration> = ContinuousClock(),
    mintTicket: @escaping @Sendable (_ server: ServerConnection) async throws -> String = { _ in
      throw GatewayError.ticketUnavailable(cause: "no ticket minter")
    },
    makeTransport: @escaping @Sendable (_ wsURL: URL) -> any WebSocketTransport
  ) -> HermesGatewayClient {
    make(
      requestTimeout: requestTimeout, longRequestTimeout: longRequestTimeout, clock: clock,
      mintTicket: mintTicket, makeTransport: { wsURL, _ in makeTransport(wsURL) }
    )
  }
}

// MARK: - Sign-in

func performNativeOAuthLogin(
  baseURL: URL, provider: String?, rest: HermesRESTClient, keychain: KeychainClient,
  oauthLogin: OAuthLoginClient, bearerTokens: BearerTokenStore
) async -> Result<NativeOAuthLoginSuccess, OAuthFlowError> {
  await performNativeOAuthLogin(
    serverID: .test, baseURL: baseURL, provider: provider, rest: rest, keychain: keychain,
    oauthLogin: oauthLogin, bearerTokens: BearerTokenStores(bearerTokens)
  )
}

extension ReauthFeature.State {
  init(
    serverURL: URL, method: AuthMethod, provider: String = "basic",
    providerDisplayName: String = "", previousUsername: String = "", previousUserID: String = "",
    username: String? = nil, password: String = "", token: String = "", status: Status = .idle
  ) {
    self.init(
      serverID: .test, serverURL: serverURL, method: method, provider: provider,
      providerDisplayName: providerDisplayName, previousUsername: previousUsername,
      previousUserID: previousUserID, username: username, password: password, token: token,
      status: status
    )
  }
}
