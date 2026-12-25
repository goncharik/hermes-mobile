import ComposableArchitecture
import Foundation

// What the session list shows, as pure rules: it loads one page per server and profile, merges
// the pages into one set of rows, and the two filter pills narrow that set on the phone (#63).

/// One source of the session list: a server and a profile on it. A server without profiles has
/// one, under the default name, which its rows carry too.
public struct SessionScope: Hashable, Sendable {
  public let serverID: ServerID
  public let profileName: String

  public init(serverID: ServerID, profileName: String? = nil) {
    self.serverID = serverID
    self.profileName = profileName ?? ProfileKey.defaultName
  }
}

/// A fixed order of servers and profiles. Rows merged in it do not depend on who answered last, so
/// rows that a list sorts as equal never swap places on a refresh.
extension SessionScope: Comparable {
  public static func < (lhs: SessionScope, rhs: SessionScope) -> Bool {
    (lhs.serverID.rawValue, lhs.profileName) < (rhs.serverID.rawValue, rhs.profileName)
  }
}

public extension ChatID {
  /// The server and profile the chat's row was loaded from. A row always knows its profile.
  var scope: SessionScope { SessionScope(serverID: serverID, profileName: profile.name) }
}

public extension CronJobID {
  var scope: SessionScope { SessionScope(serverID: serverID, profileName: profile.name) }
}

extension IdentifiedArray where Element == Session, ID == ChatID {
  /// Take a fresh page of one server and profile: it replaces that scope's rows and leaves every
  /// other scope's. A page can list a session twice (#78): the first one counts. The scopes stay
  /// in their fixed order, the rows of one in its server's.
  mutating func replaceRows(of scope: SessionScope, with page: [Session]) {
    self = IdentifiedArray(
      (filter { $0.id.scope != scope } + page).sorted { $0.id.scope < $1.id.scope },
      uniquingIDsWith: { first, _ in first }
    )
  }
}

/// The rows newest first; a row without a date goes last. Equal dates keep their order.
func newestFirst(_ sessions: some Sequence<Session>) -> [Session] {
  sessions.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
}

/// The row updated last. Equal dates go by the fixed order of the scopes, so the same row wins
/// whatever order they came in.
func newest(of sessions: some Sequence<Session>) -> Session? {
  newestFirst(sessions.sorted { $0.id.scope < $1.id.scope }).first
}

/// The pins of several servers in the one order kept on the phone. Each server owns which of its
/// chats are pinned (`pinned`); `order` only places them. A pin the order does not know goes
/// last, in its server's own order.
func orderedPins(_ pinned: [[ChatID]], order: [ChatID]) -> [ChatID] {
  let all = pinned.flatMap { $0 }
  let known = Set(all)
  var placed = Set<ChatID>()
  return (order.filter(known.contains) + all).filter { placed.insert($0).inserted }
}

/// The choice of the two pills above the sessions. A chosen profile always has its server.
public struct SessionFilter: Codable, Equatable, Sendable {
  public private(set) var serverID: ServerID?
  public private(set) var profileName: String?

  /// Nothing chosen: every server and profile.
  public static let all = SessionFilter()

  private init() {}

  public init(serverID: ServerID, profileName: String? = nil) {
    self.serverID = serverID
    self.profileName = profileName
  }

  public func shows(_ scope: SessionScope) -> Bool {
    (serverID == nil || serverID == scope.serverID)
      && (profileName == nil || profileName == scope.profileName)
  }

  /// The server pill's choice; `nil` is "All servers". The profile stays only when the new
  /// server has one of that name.
  public func choosing(server: ListServer?) -> SessionFilter {
    guard let server else { return .all }
    let keepsProfile = profileName.map(server.hasProfile) ?? false
    return SessionFilter(serverID: server.id, profileName: keepsProfile ? profileName : nil)
  }

  /// What is left of a choice when its server or profile is gone. A profile is judged only by a
  /// loaded list.
  func validated(for servers: IdentifiedArrayOf<ListServer>) -> SessionFilter {
    guard let serverID else { return self }
    guard let server = servers[id: serverID] else { return .all }
    guard let profileName, !server.hasProfile(profileName) else { return self }
    guard server.profilesSupported, server.profiles.isEmpty else {
      return SessionFilter(serverID: serverID)
    }
    return self
  }
}

/// One added server as the session list knows it: its connection, what it supports, and what is
/// wrong with it.
public struct ListServer: Equatable, Identifiable, Sendable {
  public var server: Server
  /// `nil` while there is no usable sign-in; `signInProblem` says why.
  public var connection: ServerConnection?
  public var signInProblem: ServerProblem?
  /// Default + custom. Empty until the server's list is loaded, and without the profiles API.
  public var profiles: IdentifiedArrayOf<Profile>
  public var profilesSupported: Bool
  /// The last profiles probe got no answer, or had no sign-in to ask with, so the next load asks
  /// again. What was known stays.
  public var needsProfilesProbe = false
  /// Off after a delete answered that the endpoint is missing (`isMissingEndpointVerdict`).
  public var deleteSupported: Bool
  /// Off after `/api/cron/jobs` answered 404: the server's cron runs are listed flat instead.
  public var cronJobsSupported: Bool
  /// Off while the server has no `hermes-push` plugin that is ready (the hub says so, or the
  /// register answered 404). On until it is known, so a registration is tried.
  public var pushAvailable: Bool
  /// Profile renames in flight, by old name. The server can leave the old name out of a list it
  /// answers meanwhile, so a reload puts these entries back.
  public var pendingProfileRenames: IdentifiedArrayOf<SessionListFeature.PendingProfileRename> = []
  /// The profiles whose last load failed.
  public var loadProblems: [String: ServerProblem] = [:]

  public var id: ServerID { server.id }

  public init(
    server: Server, connection: ServerConnection? = nil, signInProblem: ServerProblem? = nil,
    profiles: IdentifiedArrayOf<Profile> = [], profilesSupported: Bool = false,
    deleteSupported: Bool = true, cronJobsSupported: Bool = true, pushAvailable: Bool = true
  ) {
    self.server = server
    self.connection = connection
    self.signInProblem = signInProblem
    self.profiles = profiles
    self.profilesSupported = profilesSupported
    self.deleteSupported = deleteSupported
    self.cronJobsSupported = cronJobsSupported
    self.pushAvailable = pushAvailable
  }

  /// What the list loads from this server. Until its profiles are known, the default one.
  public var scopes: [SessionScope] {
    guard profilesSupported, !profiles.isEmpty else { return [SessionScope(serverID: id)] }
    return profiles.map { SessionScope(serverID: id, profileName: $0.name) }
  }

  /// The server's one line above the list; a refused sign-in is the thing to fix first.
  public var problem: ServerProblem? {
    if let signInProblem { return signInProblem }
    return loadProblems.values.contains(.needsSignIn) ? .needsSignIn : loadProblems.values.first
  }

  public func hasProfile(_ name: String) -> Bool { profilesSupported && profiles[id: name] != nil }

  /// The profile a request names: the literal one, `"default"` included, and none on a server
  /// without the profiles API. An omitted profile means the server's LAUNCH profile, not
  /// `"default"` (#114).
  func wireProfile(_ name: String?) -> String? {
    profilesSupported ? name ?? ProfileKey.defaultName : nil
  }

  /// Read the stored sign-in, once. The bearer store is seeded here, before any request.
  mutating func readSignIn(keychain: KeychainClient, bearerTokens: BearerTokenStores) {
    guard connection == nil else { return }
    // An address is parsed before it is listed.
    guard let url = parseServerURL(server.address) else {
      signInProblem = .cannotConnect
      return
    }
    switch keychain.loadSession(id) {
    case let .found(session):
      let connection = ServerConnection(serverID: id, baseURL: url, auth: session)
      bearerTokens.restore(connection, keychain: keychain, onlyIfEmpty: true)
      self.connection = connection
      signInProblem = nil
    case .notFound:
      signInProblem = .needsSignIn
    case .unreadable:
      // Retried, never read as a sign-out.
      signInProblem = .cannotConnect
    }
  }
}

/// The small line above the list for a server with a problem.
public struct ServerNotice: Equatable, Identifiable, Sendable {
  public var id: ServerID
  public var name: String
  public var problem: ServerProblem
  /// Retry was tapped and the server has not answered yet.
  public var isRetrying: Bool

  public init(id: ServerID, name: String, problem: ServerProblem, isRetrying: Bool = false) {
    self.id = id
    self.name = name
    self.problem = problem
    self.isRetrying = isRetrying
  }

  public var text: String {
    switch problem {
    case .cannotConnect: "Can't reach \(name)"
    case .needsSignIn: "\(name) needs sign-in"
    }
  }

  public var buttonTitle: String {
    switch problem {
    case .cannotConnect: "Retry"
    case .needsSignIn: "Sign in"
    }
  }
}

/// What the profile pill's menu offers. Built here so its rules are tested; the view draws it.
public struct ProfileFilterMenu: Equatable, Sendable {
  public enum Item: Hashable, Sendable {
    case allProfiles
    case profile(SessionScope)
    case addProfile
  }

  public struct Section: Equatable, Identifiable, Sendable {
    public var id: String
    /// The server's name, when the menu is grouped by server.
    public var title: String?
    public var items: [Item]
  }

  public var sections: [Section]

  /// Clear first, "+ Add profile" last. With no server chosen the profiles are grouped by
  /// server: two servers can both have `default`.
  init(servers: IdentifiedArrayOf<ListServer>, filter: SessionFilter) {
    let shown = servers.filter {
      $0.profilesSupported && (filter.serverID == nil || filter.serverID == $0.id)
    }
    let grouped = servers.count > 1 && filter.serverID == nil
    sections = [Section(id: "all", items: [.allProfiles])]
      + shown.map { server in
        Section(
          id: server.id.rawValue, title: grouped ? server.server.shortName : nil,
          items: server.scopes.map(Item.profile)
        )
      }
      + [Section(id: "add", items: [.addProfile])]
  }
}

/// Where a chat or a cron job lives, as its card or row names it. `nil` leaves a part out.
public struct SessionOrigin: Equatable, Sendable {
  public var serverName: String?
  public var profileName: String?

  public init(serverName: String? = nil, profileName: String? = nil) {
    self.serverName = serverName
    self.profileName = profileName
  }

  /// One line, e.g. "Work · default"; `nil` when there is nothing to name.
  public var label: String? {
    let parts = [serverName, profileName].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }
}
