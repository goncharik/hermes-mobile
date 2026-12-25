import Foundation

/// Clears what the phone stores about servers. The ONE place that knows everything a server
/// owns: Keychain item, cookies, tokens, prefs, chats and drafts.
struct ServerDataCleaner {
  var bearerTokens: BearerTokenStores
  var chatSnapshot: ChatSnapshotClient
  var keychain: KeychainClient
  var preferences: PreferencesClient

  /// Clear one server; no other server and no device-wide pref is touched. Its list entry
  /// stays (`PreferencesClient.removeServer` drops it).
  ///
  /// `replacement` is the sign-in another user just made on this server: its credentials are
  /// already stored, so they stay, and only what an older sign-in of a different kind left
  /// goes. Without one, the tokens go too.
  ///
  /// `keepsTokens` leaves the tokens in memory for the caller, which still has to sign out on the
  /// server with them and drains them itself (`AppFeature.signOutOnServer`).
  func clear(_ server: ServerID, replacement: AuthSession? = nil, keepsTokens: Bool = false) {
    if replacement?.isBearer != true {
      // Detached BEFORE the Keychain delete — see `BearerTokenStore.detachPersistence`.
      let tokens = bearerTokens.store(for: server)
      tokens.detachPersistence()
      if !keepsTokens { tokens.abandon() }
    }
    switch replacement {
    case nil:
      try? keychain.deleteSession(server) // empties the cookie jar too
    case .bearer, .token:
      keychain.activateCookieSession(server, CookieSession(cookies: [], username: "", provider: ""))
    case .cookie:
      break
    }
    preferences.clearServerPrefs(server)
    chatSnapshot.wipeServer(server)
  }

  /// A full sign-out: every server, the server list and every pref a logout resets. The caller
  /// still owes the server-side half (`AppFeature.signOutOnServer`) for the server of
  /// `connection`, which needs that server's tokens and drains them itself.
  func clearAll(signingOutOf connection: ServerConnection?) {
    // `.migrated` as well: a migration that stopped half way has not listed it yet.
    let servers = Set(preferences.loadServers().map(\.id) + [.migrated])
      .union([connection?.serverID].compactMap(\.self))
    for server in servers {
      let tokens = bearerTokens.store(for: server)
      tokens.detachPersistence() // BEFORE the delete — see `detachPersistence`
      if server != connection?.serverID { tokens.abandon() }
      try? keychain.deleteSession(server)
      preferences.clearServerPrefs(server)
    }
    // After every detach above. Also reaches items under ids the app no longer knows: the
    // Keychain outlives a deleted app, the server list does not.
    try? keychain.deleteAllSessions()
    preferences.clearLegacyServerData()
    preferences.clearLegacyServerAddress()
    preferences.saveServers([])
    preferences.clearLastUsedServer()
    preferences.saveSessionFilter(.all)
    preferences.savePinOrder([])
    chatSnapshot.wipeAll() // cached chats, turn anchors, unsent drafts (#183)

    preferences.saveDefaultSessionSwipeAction(.default)
    preferences.clearAutoSpeakReplies()
    preferences.clearModelPickerPrefs() // collapsed providers + favorites (#130)
    preferences.clearLiveActivityPrefs() // both toggles back to on (#138)
    preferences.clearOnboardingTipsDismissed() // the next sign-in shows the tips again (#136)
  }
}

private extension AuthSession {
  var isBearer: Bool {
    if case .bearer = self { return true }
    return false
  }
}
