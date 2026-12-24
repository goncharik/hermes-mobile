import ComposableArchitecture
import DependenciesMacros
import Foundation
import Security

/// What reading one Keychain item said. "Not there" and "could not be read" are different
/// answers: the first means signed out, the second (a locked or failing Keychain) says nothing
/// about the sign-in and must be retried, never treated as a sign-out.
public enum KeychainRead: Equatable, Sendable {
  case found(AuthSession)
  case notFound
  case unreadable(OSStatus)

  /// The stored session; `nil` for both other answers.
  public var session: AuthSession? {
    if case let .found(session) = self { return session }
    return nil
  }
}

/// Stores the Hermes auth session of each server: a bare token in `.token` mode, the cookie
/// payload + username in `.cookie` mode, or the token pair in `.bearer` mode. Live
/// implementation backs onto the iOS Keychain; an in-memory variant is used for previews and
/// feature tests.
///
/// A session is persisted as a JSON-encoded `AuthSession`, one Keychain item per `ServerID`.
@DependencyClient
public struct KeychainClient: Sendable {
  /// Load one server's session. For a `.cookie` session this also fills the server's cookie
  /// jar (`ServerTransports`), so its requests authenticate on a fresh launch.
  public var loadSession: @Sendable (_ server: ServerID) -> KeychainRead = { _ in .notFound }
  /// Persist one server's full session (token payload, or cookies + username).
  public var saveSession: @Sendable (_ server: ServerID, _ session: AuthSession) throws -> Void
  /// Clear one server's session. The live implementation also empties the server's cookie jar,
  /// so no stale cookie outlives the logout.
  public var deleteSession: @Sendable (_ server: ServerID) throws -> Void
  /// Clear every stored session: each server's, those of servers the app no longer lists, and
  /// the pre-server-list one. For a full sign-out. Cookie jars are left to `deleteSession`.
  public var deleteAllSessions: @Sendable () throws -> Void
  /// Put a freshly-captured `.cookie` session into the server's jar. Call this right after
  /// `passwordLogin` (BEFORE the first authenticated REST call): the login cookies are captured
  /// in an isolated jar, so authenticated calls would otherwise 401 until the next launch.
  /// Replaces what the jar held, so a user switch can't mix old and new cookies.
  public var activateCookieSession:
    @Sendable (_ server: ServerID, _ session: CookieSession) -> Void = { _, _ in }

  /// The one item an install had before the server list (`ServerMigration` moves it).
  public var loadLegacySession: @Sendable () -> KeychainRead = { .notFound }
  public var deleteLegacySession: @Sendable () throws -> Void
}

public enum KeychainError: Error, Equatable, Sendable {
  case unhandled(OSStatus)
}

public extension KeychainClient {
  /// Keychain-backed implementation (generic password items).
  static func live(
    service: String = "dev.honcharenko.HermesMobile",
    transports: ServerTransports = .live
  ) -> KeychainClient {
    // Capture only the Sendable strings; build the (non-Sendable) query dicts inside
    // each closure so nothing non-Sendable crosses the @Sendable boundary.
    @Sendable func identity(_ account: String) -> [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
      ]
    }
    @Sendable func load(_ account: String) -> KeychainRead {
      var query = identity(account)
      query[kSecReturnData as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      var item: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &item)
      switch status {
      case errSecSuccess: return decodeSession(item as? Data)
      case errSecItemNotFound: return .notFound
      default: return .unreadable(status)
      }
    }
    @Sendable func save(_ account: String, _ session: AuthSession) throws {
      let data = try JSONEncoder().encode(session)
      // Update in place, so a failed write never costs the item that was there.
      let updated = SecItemUpdate(
        identity(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary
      )
      if updated == errSecSuccess { return }
      guard updated == errSecItemNotFound else { throw KeychainError.unhandled(updated) }
      var add = identity(account)
      add[kSecValueData as String] = data
      add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
      let added = SecItemAdd(add as CFDictionary, nil)
      guard added == errSecSuccess else { throw KeychainError.unhandled(added) }
    }
    @Sendable func delete(_ account: String) throws {
      let status = SecItemDelete(identity(account) as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw KeychainError.unhandled(status)
      }
    }
    return KeychainClient(
      loadSession: { server in
        let read = load(account(of: server))
        if case let .found(.cookie(session)) = read { transports.activate(session, for: server) }
        return read
      },
      saveSession: { try save(account(of: $0), $1) },
      deleteSession: { server in
        // The jar goes first: a failing Keychain must not leave live cookies behind.
        transports.flushCookies(of: server)
        try delete(account(of: server))
      },
      deleteAllSessions: {
        // The service holds nothing but sign-ins. iOS deletes every match in one call; macOS,
        // which runs the tests, deletes one per call.
        let all = [
          kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
        ] as [String: Any]
        var status = errSecSuccess
        while status == errSecSuccess { status = SecItemDelete(all as CFDictionary) }
        guard status == errSecItemNotFound else { throw KeychainError.unhandled(status) }
      },
      activateCookieSession: { transports.activate($1, for: $0) },
      loadLegacySession: { load(legacyAccount) },
      deleteLegacySession: { try delete(legacyAccount) }
    )
  }

  /// Deterministic in-memory store for previews and tests. `legacyItem` is the raw data of the
  /// pre-server-list item. Cookies go only into the `transports` a test hands over.
  static func inMemory(
    legacyItem: Data? = nil, transports: ServerTransports? = nil
  ) -> KeychainClient {
    let sessions = LockIsolated<[ServerID: AuthSession]>([:])
    let legacy = LockIsolated(legacyItem)
    return KeychainClient(
      loadSession: { server in
        guard let session = sessions.value[server] else { return .notFound }
        if case let .cookie(cookies) = session { transports?.activate(cookies, for: server) }
        return .found(session)
      },
      saveSession: { server, session in sessions.withValue { $0[server] = session } },
      deleteSession: { server in
        transports?.flushCookies(of: server)
        sessions.withValue { $0[server] = nil }
      },
      deleteAllSessions: {
        sessions.setValue([:])
        legacy.setValue(nil)
      },
      activateCookieSession: { transports?.activate($1, for: $0) },
      loadLegacySession: { legacy.value.map { decodeSession($0) } ?? .notFound },
      deleteLegacySession: { legacy.setValue(nil) }
    )
  }
}

private let legacyAccount = "session-token"

private func account(of server: ServerID) -> String { "server-session.\(server.rawValue)" }

/// Decode a persisted `AuthSession`. Falls back to treating a legacy raw-string payload
/// (a bare token written by older builds) as `.token` so existing installs keep working.
/// Data that is neither is unreadable, not absent: something is stored there.
private func decodeSession(_ data: Data?) -> KeychainRead {
  guard let data else { return .unreadable(errSecDecode) }
  if let session = try? JSONDecoder().decode(AuthSession.self, from: data) {
    return .found(session)
  }
  if let token = String(data: data, encoding: .utf8), !token.isEmpty {
    return .found(.token(token))
  }
  return .unreadable(errSecDecode)
}

extension KeychainClient: DependencyKey {
  public static var liveValue: KeychainClient { .live() }
  // Feature tests get a working in-memory store by default (deterministic, isolated).
  public static var testValue: KeychainClient { .inMemory() }
}

public extension DependencyValues {
  var keychain: KeychainClient {
    get { self[KeychainClient.self] }
    set { self[KeychainClient.self] = newValue }
  }
}
