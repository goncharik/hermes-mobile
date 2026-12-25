import Foundation

/// The stable, device-local id of one Hermes server. Everything stored per server is keyed by
/// it, never by the address: an address can change, the id does not.
public struct ServerID: RawRepresentable, Hashable, Codable, Sendable {
  public let rawValue: String

  public init(rawValue: String) { self.rawValue = rawValue }

  /// The one server an install had before the server list existed (`ServerMigration`). A fixed
  /// constant, so a migration that was stopped half way finds its own data on the next run.
  public static let migrated = ServerID(rawValue: "migrated")

  /// The id of a server signed in later.
  public static func new() -> ServerID { ServerID(rawValue: UUID().uuidString.lowercased()) }

  /// The server of a chat only a push named, while more than one server could have it. Never
  /// stored, and never the id of a listed server.
  public static let unknown = ServerID(rawValue: "")
}

/// One entry of the ordered server list (`PreferencesClient.loadServers`). Non-secret: the
/// sign-in lives in the Keychain under the same id.
public struct Server: Codable, Equatable, Identifiable, Sendable {
  public let id: ServerID
  /// The user's name for the server; empty until they give it one.
  public var name: String
  /// The base URL exactly as it was saved at sign-in.
  public var address: String

  public init(id: ServerID, name: String = "", address: String) {
    self.id = id
    self.name = name
    self.address = address
  }

  /// What the app calls the server: its name, or its address while it has none.
  public var displayName: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? address : trimmed
  }

  /// What the app calls the server where the full address is too long: its name, or its host.
  public var shortName: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? URLComponents(string: address)?.host ?? address : trimmed
  }

  /// Whether two addresses name the same server: scheme and host compare case-insensitively,
  /// the port and the path literally (a trailing slash does not count).
  public static func isSameAddress(_ lhs: String, _ rhs: String) -> Bool {
    normalizedAddress(lhs) == normalizedAddress(rhs)
  }

  /// Whether two addresses reach the same agent: scheme, host and port. Stricter than
  /// `isSameAddress`, it keeps an agent from being added twice: a spelled-out default port and a
  /// path (which no request uses) make no difference.
  static func isSameAgent(_ lhs: String, _ rhs: String) -> Bool {
    guard let lhs = agentAddress(lhs), let rhs = agentAddress(rhs) else { return false }
    return lhs == rhs
  }

  private static func agentAddress(_ address: String) -> [String]? {
    guard let parsed = ServerAddress(address), let scheme = parsed.url.scheme?.lowercased()
    else { return nil }
    let port = parsed.url.port ?? (scheme == "https" ? 443 : 80)
    return [scheme, parsed.host, String(port)]
  }

  static func normalizedAddress(_ address: String) -> String {
    let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard var parts = URLComponents(string: trimmed), parts.host != nil else { return trimmed }
    parts.scheme = parts.scheme?.lowercased()
    parts.host = parts.host?.lowercased()
    while parts.path.hasSuffix("/") { parts.path.removeLast() }
    return parts.string ?? trimmed
  }
}

/// The profile half of an identity. An omitted profile and the literal `default` are the same
/// one (the rule of `AppFeature.isSameProfile`).
public enum ProfileKey: Hashable, Sendable {
  case named(String)
  /// Data stored before identities carried a profile, or a push, which names only a session.
  case unknown

  public static let defaultName = "default"

  public init(_ name: String?) { self = .named(name ?? Self.defaultName) }

  /// The profile's name; `nil` when it is unknown.
  public var name: String? {
    if case let .named(name) = self { return name }
    return nil
  }
}

/// Which chat: server + profile + session id. The same session id on another server or profile
/// is another chat, so everything that keys a chat uses this, never the bare session id. The
/// bare `sessionID` is only for the wire (RPC params, REST paths, push) and for copying.
public struct ChatID: Hashable, Sendable {
  public let serverID: ServerID
  public let profile: ProfileKey
  public let sessionID: String

  public init(serverID: ServerID, profile: ProfileKey, sessionID: String) {
    self.serverID = serverID
    self.profile = profile
    self.sessionID = sessionID
  }

  /// `profileName` nil is the `default` profile, not an unknown one.
  public init(serverID: ServerID, profileName: String?, sessionID: String) {
    self.init(serverID: serverID, profile: ProfileKey(profileName), sessionID: sessionID)
  }

  /// The same chat for all we know: equal, or equal but for a server or a profile one side does
  /// not know.
  public func matches(_ other: ChatID) -> Bool {
    sessionID == other.sessionID
      && (serverID == other.serverID || serverID == .unknown || other.serverID == .unknown)
      && (profile == other.profile || profile == .unknown || other.profile == .unknown)
  }

  /// Its server or its profile is not known.
  var isVague: Bool { serverID == .unknown || profile == .unknown }

  /// This chat under another session id (same server and profile).
  public func with(sessionID: String) -> ChatID {
    ChatID(serverID: serverID, profile: profile, sessionID: sessionID)
  }

  /// This chat with its profile not known.
  public var withUnknownProfile: ChatID {
    ChatID(serverID: serverID, profile: .unknown, sessionID: sessionID)
  }

  /// This chat after `server` renamed a profile.
  func renamingProfile(_ old: String, to new: String, on server: ServerID) -> ChatID {
    guard serverID == server, profile == .named(old) else { return self }
    return ChatID(serverID: serverID, profile: .named(new), sessionID: sessionID)
  }
}

/// Which cron job: server + profile + job id, for the same reason as `ChatID`.
public struct CronJobID: Hashable, Sendable {
  public let serverID: ServerID
  public let profile: ProfileKey
  public let jobID: String

  public init(serverID: ServerID, profileName: String?, jobID: String) {
    self.serverID = serverID
    self.profile = ProfileKey(profileName)
    self.jobID = jobID
  }

  /// This job after `server` renamed a profile.
  func renamingProfile(_ old: String, to new: String, on server: ServerID) -> CronJobID {
    guard serverID == server, profile == .named(old) else { return self }
    return CronJobID(serverID: serverID, profileName: new, jobID: jobID)
  }
}

// MARK: - Unknown profiles

public extension Collection where Element == ChatID {
  /// Whether the collection names this chat, an unknown profile on either side included.
  func containsMatch(_ id: ChatID) -> Bool { contains { $0.matches(id) } }

  /// The exact identities among `rows` for the entries here whose profile is unknown.
  fileprivate func exactIDs(from rows: some Sequence<ChatID>) -> [ChatID: ChatID] {
    let unknown = Set(filter { $0.profile == .unknown })
    guard !unknown.isEmpty else { return [:] }
    var exact: [ChatID: ChatID] = [:]
    for row in rows where row.profile != .unknown {
      let key = row.withUnknownProfile
      if unknown.contains(key), exact[key] == nil { exact[key] = row }
    }
    return exact
  }
}

public extension [ChatID] {
  /// Replace every entry whose profile is unknown with the matching loaded row's exact id,
  /// keeping its place. An entry whose exact id is already listed is dropped.
  func resolvingProfiles(from rows: some Sequence<ChatID>) -> [ChatID] {
    let exact = exactIDs(from: rows)
    guard !exact.isEmpty else { return self }
    var kept = Set<ChatID>()
    let known = Set(self)
    return compactMap { id in
      guard let row = exact[id] else { return kept.insert(id).inserted ? id : nil }
      return !known.contains(row) && kept.insert(row).inserted ? row : nil
    }
  }
}

public extension Set<ChatID> {
  /// The set form of `[ChatID].resolvingProfiles(from:)`.
  func resolvingProfiles(from rows: some Sequence<ChatID>) -> Set<ChatID> {
    let exact = exactIDs(from: rows)
    return exact.isEmpty ? self : Set(map { exact[$0] ?? $0 })
  }

  /// Add a chat, replacing the entries that name it with an unknown server or profile. Such an
  /// `id` itself is not added next to an entry for the same chat.
  mutating func insertMatching(_ id: ChatID) {
    if id.isVague, containsMatch(id) { return }
    self = filter { !($0.isVague && $0.matches(id)) }
    insert(id)
  }

  /// Drop every entry that names this chat. Returns whether there was one.
  @discardableResult
  mutating func removeMatching(_ id: ChatID) -> Bool {
    let before = count
    self = filter { !$0.matches(id) }
    return count != before
  }
}

public extension [ChatID: Int] {
  /// Drop every count of this chat, one stored without a profile included.
  mutating func removeMatching(_ id: ChatID) {
    for key in keys where key.matches(id) { self[key] = nil }
  }

  /// The dictionary form: an exact entry wins over the unknown one it replaces.
  func resolvingProfiles(from rows: some Sequence<ChatID>) -> [ChatID: Int] {
    let exact = keys.exactIDs(from: rows)
    guard !exact.isEmpty else { return self }
    var resolved = self
    for (unknown, row) in exact {
      guard let count = resolved.removeValue(forKey: unknown) else { continue }
      if resolved[row] == nil { resolved[row] = count }
    }
    return resolved
  }
}
