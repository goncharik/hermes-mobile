import ComposableArchitecture
import Foundation

/// Moves the one server an install had before the server list to its own entry, `.migrated`:
/// the Keychain item, pins, unread counts, pin migration, last profile and owned update. The
/// chat database moves its own rows (`ChatSnapshotStore`, v3).
///
/// Two rules make a run that stopped anywhere safe to repeat:
/// - the old data goes only after everything new was read back, and the old address goes last,
///   so an unfinished run is always found again;
/// - what is no longer there in the old place is not written, so a repeated run never replaces
///   moved data with nothing.
///
/// The app starts on the new data only after `run` returned: a throw means "try again", and
/// nothing was lost.
struct ServerMigration {
  /// A step that wrote or removed something, in order.
  enum Step: CaseIterable, Sendable {
    case signInWritten
    case prefsWritten
    case serverListed
    case sharedCookiesEmptied
    case oldSignInRemoved
    case oldPrefsRemoved
    case oldAddressRemoved
  }

  enum Failure: Error, Equatable {
    case notReadBack
  }

  var keychain: KeychainClient
  var preferences: PreferencesClient
  var retiredCookieJar: RetiredCookieJar
  /// Tests stop a run here.
  var afterStep: (Step) throws -> Void = { _ in }

  /// Does nothing when there is no old address. Throws when the Keychain can't be read or
  /// written, or when something written does not read back.
  func run() throws {
    guard let old = preferences.loadLegacyServer() else { return }
    let server = ServerID.migrated

    let signIn = keychain.loadLegacySession()
    switch signIn {
    case let .found(session): try keychain.saveSession(server, session)
    case .notFound: break
    case let .unreadable(status): throw KeychainError.unhandled(status)
    }
    try afterStep(.signInWritten)

    let moved = MovedPrefs(old, to: server)
    moved.save(to: preferences, server: server)
    try afterStep(.prefsWritten)

    preferences.putServerFirst(server, address: old.address)
    try afterStep(.serverListed)

    guard signIn == .notFound || keychain.loadSession(server) == signIn,
          moved.isSaved(in: preferences, server: server),
          preferences.loadServers().first.map({ $0.id == server && $0.address == old.address })
          == true
    else { throw Failure.notReadBack }

    // Its cookies are in the Keychain item, which fills the server's own jar.
    retiredCookieJar.empty()
    try afterStep(.sharedCookiesEmptied)
    try keychain.deleteLegacySession()
    try afterStep(.oldSignInRemoved)
    preferences.clearLegacyServerData()
    try afterStep(.oldPrefsRemoved)
    preferences.clearLegacyServerAddress()
    try afterStep(.oldAddressRemoved)
  }
}

/// The old prefs keyed for their server. Pins and counts had no profile, so theirs is unknown
/// until a loaded row gives it. `nil` = not in the old place.
private struct MovedPrefs {
  var ownedUpdate: OwnedAgentUpdate?
  var pinMigration: PinMigration?
  var pinnedIDs: [ChatID]?
  var seenCounts: [ChatID: Int]?
  var selectedProfile: String?

  init(_ old: LegacyServerPrefs, to server: ServerID) {
    func chat(_ sessionID: String) -> ChatID {
      ChatID(serverID: server, profile: .unknown, sessionID: sessionID)
    }
    ownedUpdate = old.ownedUpdate
    pinMigration = old.pinMigration.map { PinMigration(pendingIDs: $0.map(chat)) }
    pinnedIDs = old.pinnedIDs?.map(chat)
    seenCounts = old.seenCounts.map { counts in
      Dictionary(uniqueKeysWithValues: counts.map { (chat($0.key), $0.value) })
    }
    selectedProfile = old.selectedProfile
  }

  func save(to preferences: PreferencesClient, server: ServerID) {
    if let ownedUpdate { preferences.saveOwnedAgentUpdate(server, ownedUpdate) }
    if let pinMigration { preferences.savePinMigration(server, pinMigration) }
    if let pinnedIDs { preferences.savePinnedIDs(server, pinnedIDs) }
    if let seenCounts { preferences.saveSeenCounts(server, seenCounts) }
    if let selectedProfile { preferences.saveSelectedProfileID(server, selectedProfile) }
  }

  func isSaved(in preferences: PreferencesClient, server: ServerID) -> Bool {
    if let ownedUpdate,
       preferences.loadOwnedAgentUpdate(server, ownedUpdate.scope) != ownedUpdate { return false }
    if let pinMigration, preferences.loadPinMigration(server) != pinMigration { return false }
    if let pinnedIDs, preferences.loadPinnedIDs(server) != pinnedIDs { return false }
    if let seenCounts, preferences.loadSeenCounts(server) != seenCounts { return false }
    if let selectedProfile, preferences.loadSelectedProfileID(server) != selectedProfile {
      return false
    }
    return true
  }
}

/// The process-wide cookie jar every server shared before each got its own
/// (`ServerTransports`). iOS keeps it on disk, so the migration empties it once; nothing else
/// may use it.
struct RetiredCookieJar: Sendable {
  var empty: @Sendable () -> Void
}

extension RetiredCookieJar: DependencyKey {
  static let liveValue = RetiredCookieJar(empty: {
    let jar = HTTPCookieStorage.shared
    for cookie in jar.cookies ?? [] { jar.deleteCookie(cookie) }
  })
  static let testValue = RetiredCookieJar(empty: {})
}

extension DependencyValues {
  var retiredCookieJar: RetiredCookieJar {
    get { self[RetiredCookieJar.self] }
    set { self[RetiredCookieJar.self] = newValue }
  }
}
