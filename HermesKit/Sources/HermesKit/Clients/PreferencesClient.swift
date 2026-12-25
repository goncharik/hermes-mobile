import ComposableArchitecture
import DependenciesMacros
import Foundation

/// Serializes the owned-update slot's read-modify-write (compare-and-clear) across threads.
private let ownedUpdateLock = NSLock()

/// Legacy pins not yet reconciled with server membership.
/// Pending IDs survive incomplete lists, profile switches, and failed writes. Retire them only
/// on explicit server true or an acknowledged upload.
public struct PinMigration: Equatable, Sendable {
  public var pendingIDs: [ChatID]

  public init(pendingIDs: [ChatID]) { self.pendingIDs = pendingIDs }
}

/// The prefs of the one server an install had before the server list, as `ServerMigration`
/// reads them. A field is `nil` when its key was never written, so a repeated migration never
/// overwrites moved data with "nothing".
public struct LegacyServerPrefs: Equatable, Sendable {
  public var address: String
  public var pinnedIDs: [String]?
  public var seenCounts: [String: Int]?
  /// The pending ids of the pin migration recorded for `address`.
  public var pinMigration: [String]?
  public var selectedProfile: String?
  public var ownedUpdate: OwnedAgentUpdate?

  public init(
    address: String, pinnedIDs: [String]? = nil, seenCounts: [String: Int]? = nil,
    pinMigration: [String]? = nil, selectedProfile: String? = nil,
    ownedUpdate: OwnedAgentUpdate? = nil
  ) {
    self.address = address
    self.pinnedIDs = pinnedIDs
    self.seenCounts = seenCounts
    self.pinMigration = pinMigration
    self.selectedProfile = selectedProfile
    self.ownedUpdate = ownedUpdate
  }
}

/// Non-secret, persisted app preferences: the server list (so the app can auto-reconnect on
/// launch; the sign-ins live in `KeychainClient`), the data of each server, and the device-wide
/// settings. Live implementation backs onto `UserDefaults`; an in-memory variant is used for
/// previews and tests. What is per server and what is device-wide: `docs/features/servers.md`.
@DependencyClient
public struct PreferencesClient: Sendable {
  /// The servers, in the user's order. The app runs the first one.
  public var loadServers: @Sendable () -> [Server] = { [] }
  public var saveServers: @Sendable (_ servers: [Server]) -> Void
  /// The unique id for a server signed in for the first time: the same one for every attempt to
  /// one address until the server is listed. Use `serverID(forAddress:)`, which reuses the
  /// entry of a known address.
  public var newServerID: @Sendable (_ address: String) -> ServerID = { _ in .new() }

  // Per server. Every endpoint takes the server first.

  /// Last-seen message count per chat — used to flag unread activity.
  public var loadSeenCounts: @Sendable (_ server: ServerID) -> [ChatID: Int] = { _ in [:] }
  public var saveSeenCounts: @Sendable (_ server: ServerID, _ counts: [ChatID: Int]) -> Void
  /// Pinned chats, ordered = display order in the top "Pinned" section.
  public var loadPinnedIDs: @Sendable (_ server: ServerID) -> [ChatID] = { _ in [] }
  public var savePinnedIDs: @Sendable (_ server: ServerID, _ ids: [ChatID]) -> Void
  /// Legacy pin migration snapshot of one server.
  public var loadPinMigration: @Sendable (_ server: ServerID) -> PinMigration? = { _ in nil }
  public var savePinMigration: @Sendable (_ server: ServerID, _ migration: PinMigration) -> Void
  public var clearPinMigration: @Sendable (_ server: ServerID) -> Void
  /// Whether the last profiles probe of a server found the profiles API. Read it through
  /// `knowsProfiles(of:)`.
  public var loadProfilesSupported: @Sendable (_ server: ServerID) -> Bool = { _ in false }
  public var saveProfilesSupported: @Sendable (_ server: ServerID, _ supported: Bool) -> Void
  /// The profile of the last new chat that was SENT on a server: where the next one starts.
  /// Written by `rememberNewChat` only, besides a profile rename or delete.
  public var loadLastUsedProfile: @Sendable (_ server: ServerID) -> String? = { _ in nil }
  public var saveLastUsedProfile: @Sendable (_ server: ServerID, _ name: String) -> Void
  public var clearLastUsedProfile: @Sendable (_ server: ServerID) -> Void
  /// The agent update THIS phone started (`OwnedAgentUpdate`: action id + POST time, no
  /// secret), so reopening Settings or relaunching re-observes it instead of losing it. One
  /// slot per server: loading it under a different `scope` (server + account) drops it.
  public var loadOwnedAgentUpdate:
    @Sendable (_ server: ServerID, _ scope: String) -> OwnedAgentUpdate? = { _, _ in nil }
  public var saveOwnedAgentUpdate:
    @Sendable (_ server: ServerID, _ owned: OwnedAgentUpdate) -> Void
  /// Compare-and-clear: drops the slot only while it still names `actionID`, so settling an
  /// old run can't erase a newer one; `nil` clears whatever is stored.
  public var clearOwnedAgentUpdate: @Sendable (_ server: ServerID, _ actionID: String?) -> Void

  // What an install had before the server list. Only `ServerMigration` and a full sign-out use
  // these.

  /// `nil` when there is no old address, so nothing to move.
  public var loadLegacyServer: @Sendable () -> LegacyServerPrefs? = { nil }
  /// Drops the old per-server prefs but keeps the old address, which marks the migration as
  /// unfinished.
  public var clearLegacyServerData: @Sendable () -> Void
  public var clearLegacyServerAddress: @Sendable () -> Void

  // Device-wide.

  /// The choice of the session list's two pills.
  public var loadSessionFilter: @Sendable () -> SessionFilter = { .all }
  public var saveSessionFilter: @Sendable (_ filter: SessionFilter) -> Void
  /// The order of the pinned chats of every server. Which chats are pinned is in each server's
  /// `loadPinnedIDs`; read and write both through `loadPins(of:)` / `savePins(_:of:)`.
  public var loadPinOrder: @Sendable () -> [ChatID] = { [] }
  public var savePinOrder: @Sendable (_ ids: [ChatID]) -> Void
  /// The server of the last new chat that was SENT. It can name a server that is gone.
  public var loadLastUsedServer: @Sendable () -> ServerID? = { nil }
  public var saveLastUsedServer: @Sendable (_ server: ServerID) -> Void
  public var clearLastUsedServer: @Sendable () -> Void
  /// Which destructive action the session list's trailing swipe defaults to
  /// (archive vs permanent delete). Device-local UI pref; reset on logout.
  public var loadDefaultSessionSwipeAction: @Sendable () -> SessionSwipeAction = { .default }
  public var saveDefaultSessionSwipeAction: @Sendable (_ action: SessionSwipeAction) -> Void
  /// Last APNs device token we registered with the agent (lowercase hex). Non-secret — it's
  /// just the routing address. Persisted so logout can `unregisterPush` with the right token
  /// even if the live `register()` stream isn't currently producing one. Cleared on logout.
  public var loadPushDeviceToken: @Sendable () -> String? = { nil }
  public var savePushDeviceToken: @Sendable (_ token: String) -> Void
  public var clearPushDeviceToken: @Sendable () -> Void
  /// Push info-sheet snooze: the number of "Later" taps so far (drives the Fibonacci backoff)
  /// and the Date until which the sheet stays suppressed. `nil` count/date means never snoozed.
  /// Cleared on logout (and when the plugin becomes ready, so a later uninstall re-prompts fresh).
  public var loadPushPromptSnooze: @Sendable () -> (count: Int, until: Date)? = { nil }
  public var savePushPromptSnooze: @Sendable (_ count: Int, _ until: Date) -> Void
  public var clearPushPromptSnooze: @Sendable () -> Void
  /// "Read replies aloud" (#74). Device-local, default off — deliberately NOT the server's
  /// `voice.auto_tts` (the messaging gateway's voice-reply default; desktop decoupled the two
  /// upstream). Never touches `/api/config`. Cleared on logout.
  public var loadAutoSpeakReplies: @Sendable () -> Bool = { false }
  public var saveAutoSpeakReplies: @Sendable (_ enabled: Bool) -> Void
  public var clearAutoSpeakReplies: @Sendable () -> Void
  /// Model picker (#130): the provider ids (`ModelOptions.Provider.id`) whose cards are
  /// collapsed. Default empty = every card expanded (desktop parity). Device-global, cleared
  /// on logout via `clearModelPickerPrefs()`.
  public var loadCollapsedModelProviders: @Sendable () -> Set<String> = { [] }
  public var saveCollapsedModelProviders: @Sendable (_ providerIDs: Set<String>) -> Void
  /// Model picker (#130): starred models, order = star order (the Favorites card's order).
  /// Device-global, cleared on logout via `clearModelPickerPrefs()`.
  public var loadFavoriteModels: @Sendable () -> [FavoriteModel] = { [] }
  public var saveFavoriteModels: @Sendable (_ favorites: [FavoriteModel]) -> Void
  /// The aggregate "running agents" Live Activity (#138). Device-local, default ON.
  public var loadLiveActivityEnabled: @Sendable () -> Bool = { true }
  public var saveLiveActivityEnabled: @Sendable (_ enabled: Bool) -> Void
  /// Whether the Live Activity shows the headline session's title (off = workspace only).
  /// Device-local, default ON.
  public var loadLiveActivityShowsTitles: @Sendable () -> Bool = { true }
  public var saveLiveActivityShowsTitles: @Sendable (_ shows: Bool) -> Void
  /// Resets both Live Activity prefs to their defaults (on). Called on logout.
  public var clearLiveActivityPrefs: @Sendable () -> Void
  /// Whether the user hid the session list's onboarding tips row (#136). Device-local UI pref,
  /// default `false` (tips shown). Cleared on logout, so the next sign-in shows them again;
  /// deliberately NOT identity-scoped — a re-auth user switch keeps it.
  public var loadOnboardingTipsDismissed: @Sendable () -> Bool = { false }
  public var saveOnboardingTipsDismissed: @Sendable (_ dismissed: Bool) -> Void
  public var clearOnboardingTipsDismissed: @Sendable () -> Void
}

public extension PreferencesClient {
  /// Drop the model picker's collapse + favorites prefs. Part of every logout ("logout clears
  /// every prefs entry"); deliberately NOT in `clearServerPrefs` — like the read-aloud
  /// toggle they are device-global UI prefs, not tied to an account.
  func clearModelPickerPrefs() {
    saveCollapsedModelProviders([])
    saveFavoriteModels([])
  }
}

public extension PreferencesClient {
  /// The list entry with this address, if any.
  func server(atAddress address: String) -> Server? {
    loadServers().first { Server.isSameAddress($0.address, address) }
  }

  /// The id to sign in under: a known address keeps its entry's id, a new one gets a new id.
  /// Writes nothing; `putServerFirst` or `appendServer` lists the server once the sign-in worked.
  func serverID(forAddress address: String) -> ServerID {
    server(atAddress: address)?.id ?? newServerID(address)
  }

  /// List a server that just signed in as the first entry, the one the app runs. A known id
  /// keeps its name and takes the new address.
  func putServerFirst(_ id: ServerID, address: String) {
    var servers = loadServers()
    var entry = servers.first { $0.id == id } ?? Server(id: id, address: address)
    entry.address = address
    servers.removeAll { $0.id == id }
    saveServers([entry] + servers)
  }

  /// List a server added in Settings after the others: the first one stays the one the app runs.
  func appendServer(_ id: ServerID, address: String) {
    saveServers(loadServers().filter { $0.id != id } + [Server(id: id, address: address)])
  }

  /// Name a listed server; an empty name is allowed. Surrounding spaces are not saved.
  func renameServer(_ id: ServerID, to name: String) {
    var servers = loadServers()
    guard let index = servers.firstIndex(where: { $0.id == id }) else { return }
    servers[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    saveServers(servers)
  }

  func removeServer(_ id: ServerID) {
    saveServers(loadServers().filter { $0.id != id })
    if loadLastUsedServer() == id { clearLastUsedServer() }
  }

  /// A new chat was sent: the next one starts from its server and profile. `profileName` is nil
  /// on a server without profiles.
  func rememberNewChat(on server: ServerID, profileName: String?) {
    saveLastUsedServer(server)
    if let profileName { saveLastUsedProfile(server, profileName) }
  }

  /// Whether a server is known to have the profiles API, before its next probe answers: the last
  /// probe said so, or a chat was sent in one of its profiles.
  func knowsProfiles(of server: ServerID) -> Bool {
    loadProfilesSupported(server) || loadLastUsedProfile(server) != nil
  }

  /// A server answered that it has no profiles: drop the verdict that it has, and the last used
  /// one.
  func forgetProfiles(of server: ServerID) {
    saveProfilesSupported(server, false)
    clearLastUsedProfile(server)
  }

  /// The pinned chats of `servers`, in the phone's one order.
  func loadPins(of servers: [ServerID]) -> [ChatID] {
    orderedPins(servers.map(loadPinnedIDs), order: loadPinOrder())
  }

  /// Save the pinned chats of `servers`, order included. Another server's stay as they are.
  func savePins(_ pins: [ChatID], of servers: [ServerID]) {
    for server in servers { savePinnedIDs(server, pins.filter { $0.serverID == server }) }
    savePinOrder(pins + loadPinOrder().filter { !servers.contains($0.serverID) })
  }

  /// Drop every pref of one server: pins, unread counts, what is known of its profiles and the
  /// owned update. Its list entry and the device-wide prefs stay. Part of `ServerDataCleaner`.
  func clearServerPrefs(_ server: ServerID) {
    savePins([], of: [server])
    clearPinMigration(server)
    saveSeenCounts(server, [:])
    forgetProfiles(of: server)
    clearOwnedAgentUpdate(server, nil)
  }
}

/// The ids of sign-ins under way to servers not listed yet, one per address. A second attempt
/// to the same address must get the id of the first: "the newest attempt owns the credentials"
/// (`BearerStoreClaim`) holds within ONE server's token store and Keychain item. In memory only
/// — an attempt that never listed its server stored nothing.
private final class ReservedServerIDs: Sendable {
  private let make: @Sendable () -> ServerID
  private let ids = LockIsolated<[String: ServerID]>([:])

  init(make: @escaping @Sendable () -> ServerID) { self.make = make }

  func id(for address: String) -> ServerID {
    ids.withValue { ids in
      let key = Server.normalizedAddress(address)
      let id = ids[key] ?? make()
      ids[key] = id
      return id
    }
  }

  /// The listed servers no longer need a reservation.
  func release(_ servers: [Server]) {
    let listed = Set(servers.map(\.id))
    ids.withValue { ids in ids = ids.filter { !listed.contains($0.value) } }
  }
}

/// A `ChatID` as stored under its server's key. No `profile` = not known.
private struct StoredChat: Codable {
  var profile: String?
  var session: String
  /// The seen message count, in the seen-counts list only.
  var count: Int?

  init(_ id: ChatID, count: Int? = nil) {
    self.profile = id.profile.name
    self.session = id.sessionID
    self.count = count
  }

  func id(on server: ServerID) -> ChatID {
    ChatID(
      serverID: server, profile: profile.map(ProfileKey.named) ?? .unknown, sessionID: session
    )
  }
}

/// One entry of the device-wide pin order: it spans servers, so it names its own.
private struct StoredPin: Codable {
  var server: ServerID
  var chat: StoredChat

  init(_ id: ChatID) {
    server = id.serverID
    chat = StoredChat(id)
  }
}

/// How older builds stored a pin migration, one per server URL.
private struct LegacyPinMigration: Decodable { var pendingIDs: [String] }

private extension UserDefaults {
  /// `nil` when the key is missing or its value does not decode.
  func json<Value: Decodable>(_ type: Value.Type, _ key: String) -> Value? {
    data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
  }

  func setJSON(_ value: some Encodable, _ key: String) {
    guard let data = try? JSONEncoder().encode(value) else { return }
    set(data, forKey: key)
  }
}

public extension PreferencesClient {
  /// `UserDefaults`-backed implementation.
  static func live(defaults: UserDefaults = .standard) -> PreferencesClient {
    let serversKey = "hermes.servers-v1"
    let legacyAddressKey = "hermes.server-url"
    let legacySeenKey = "hermes.seen-message-counts"
    let legacyPinnedKey = "hermes.pinned-session-ids"
    let legacyMigrationKey = "hermes.pin-migrations-v1"
    let legacyProfileKey = "hermes.selected-profile-id"
    let legacyOwnedUpdateKey = "hermes.agent-update-owned"
    let sessionFilterKey = "hermes.session-filter"
    let pinOrderKey = "hermes.pin-order"
    let lastServerKey = "hermes.last-used-server"
    let swipeActionKey = "hermes.default-session-swipe-action"
    let pushTokenKey = "hermes.push-device-token"
    let pushSnoozeCountKey = "hermes.push-prompt-snooze-count"
    let pushSnoozeUntilKey = "hermes.push-prompt-snooze-until"
    let autoSpeakKey = "hermes.auto-speak-replies"
    let collapsedProvidersKey = "hermes.model-picker.collapsed-providers"
    let favoriteModelsKey = "hermes.model-picker.favorite-models"
    let liveActivityKey = "hermes.live-activity-enabled"
    let liveActivityTitlesKey = "hermes.live-activity-shows-titles"
    let onboardingTipsDismissedKey = "hermes.onboarding-tips-dismissed"
    // UserDefaults is documented thread-safe but not Sendable.
    nonisolated(unsafe) let store = defaults

    // The per-server keys: one value per server and kind.
    @Sendable func key(_ server: ServerID, _ kind: String) -> String {
      "hermes.server.\(server.rawValue).\(kind)"
    }
    @Sendable func seenKey(_ server: ServerID) -> String { key(server, "seen-message-counts") }
    @Sendable func pinnedKey(_ server: ServerID) -> String { key(server, "pinned-chats") }
    @Sendable func migrationKey(_ server: ServerID) -> String { key(server, "pin-migration") }
    @Sendable func profilesKey(_ server: ServerID) -> String { key(server, "profiles-supported") }
    @Sendable func lastProfileKey(_ server: ServerID) -> String { key(server, "last-profile") }
    @Sendable func ownedUpdateKey(_ server: ServerID) -> String { key(server, "agent-update-owned") }

    // Retired prefs, dropped once when the client is built so an upgrade leaves no orphaned
    // default behind: the workspace/chronological grouping mode (the list is always
    // date-sectioned now) and the cron-section hide and collapse toggles (cron runs live in
    // their own tab now). Not migrated.
    for retired in ["hermes.session-grouping-mode", "hermes.show-cron-section", "hermes.cron-section-collapsed"] {
      store.removeObject(forKey: retired)
    }
    // The list's old one-profile selection is dropped the same way: the pills start with nothing
    // chosen. What it also proved, that the server has profiles, stays.
    for server in store.json([Server].self, serversKey) ?? [] {
      let selectionKey = key(server.id, "list-profile")
      guard store.object(forKey: selectionKey) != nil else { continue }
      store.set(true, forKey: profilesKey(server.id))
      store.removeObject(forKey: selectionKey)
    }

    let reservedIDs = ReservedServerIDs { .new() }
    return PreferencesClient(
      loadServers: { store.json([Server].self, serversKey) ?? [] },
      saveServers: { servers in
        reservedIDs.release(servers)
        // An empty list removes the key, so a logout leaves no default behind.
        if servers.isEmpty {
          store.removeObject(forKey: serversKey)
        } else {
          store.setJSON(servers, serversKey)
        }
      },
      newServerID: { reservedIDs.id(for: $0) },
      loadSeenCounts: { server in
        let stored = store.json([StoredChat].self, seenKey(server)) ?? []
        return Dictionary(
          stored.compactMap { chat in chat.count.map { (chat.id(on: server), $0) } },
          uniquingKeysWith: { first, _ in first }
        )
      },
      saveSeenCounts: { server, counts in
        if counts.isEmpty {
          store.removeObject(forKey: seenKey(server))
        } else {
          store.setJSON(counts.map { StoredChat($0.key, count: $0.value) }, seenKey(server))
        }
      },
      loadPinnedIDs: { server in
        (store.json([StoredChat].self, pinnedKey(server)) ?? []).map { $0.id(on: server) }
      },
      savePinnedIDs: { server, ids in
        if ids.isEmpty {
          store.removeObject(forKey: pinnedKey(server))
        } else {
          store.setJSON(ids.map { StoredChat($0) }, pinnedKey(server))
        }
      },
      loadPinMigration: { server in
        store.json([StoredChat].self, migrationKey(server)).map { stored in
          PinMigration(pendingIDs: stored.map { $0.id(on: server) })
        }
      },
      // Saved even when nothing is pending: an empty migration means "done", a missing one
      // "not started".
      savePinMigration: { server, migration in
        store.setJSON(migration.pendingIDs.map { StoredChat($0) }, migrationKey(server))
      },
      clearPinMigration: { store.removeObject(forKey: migrationKey($0)) },
      loadProfilesSupported: { store.bool(forKey: profilesKey($0)) }, // unset → false
      saveProfilesSupported: { server, supported in
        if supported {
          store.set(true, forKey: profilesKey(server))
        } else {
          store.removeObject(forKey: profilesKey(server))
        }
      },
      loadLastUsedProfile: { store.string(forKey: lastProfileKey($0)) },
      saveLastUsedProfile: { store.set($1, forKey: lastProfileKey($0)) },
      clearLastUsedProfile: { store.removeObject(forKey: lastProfileKey($0)) },
      loadOwnedAgentUpdate: { server, scope in
        ownedUpdateLock.withLock {
          guard let owned = store.json(OwnedAgentUpdate.self, ownedUpdateKey(server)),
                owned.scope == scope
          else {
            store.removeObject(forKey: ownedUpdateKey(server))
            return nil
          }
          return owned
        }
      },
      saveOwnedAgentUpdate: { server, owned in
        ownedUpdateLock.withLock { store.setJSON(owned, ownedUpdateKey(server)) }
      },
      clearOwnedAgentUpdate: { server, actionID in
        ownedUpdateLock.withLock {
          if let actionID {
            guard store.json(OwnedAgentUpdate.self, ownedUpdateKey(server))?.actionID == actionID
            else { return }
          }
          store.removeObject(forKey: ownedUpdateKey(server))
        }
      },
      loadLegacyServer: {
        guard let address = store.string(forKey: legacyAddressKey) else { return nil }
        let migrations = store.dictionary(forKey: legacyMigrationKey) ?? [:]
        let migration = migrations.first { Server.isSameAddress($0.key, address) }?.value as? Data
        return LegacyServerPrefs(
          address: address,
          pinnedIDs: store.array(forKey: legacyPinnedKey) as? [String],
          seenCounts: store.dictionary(forKey: legacySeenKey) as? [String: Int],
          pinMigration: migration.flatMap {
            try? JSONDecoder().decode(LegacyPinMigration.self, from: $0).pendingIDs
          },
          selectedProfile: store.string(forKey: legacyProfileKey),
          ownedUpdate: store.json(OwnedAgentUpdate.self, legacyOwnedUpdateKey)
        )
      },
      clearLegacyServerData: {
        for key in [
          legacyPinnedKey, legacySeenKey, legacyMigrationKey, legacyProfileKey,
          legacyOwnedUpdateKey,
        ] {
          store.removeObject(forKey: key)
        }
      },
      clearLegacyServerAddress: { store.removeObject(forKey: legacyAddressKey) },
      loadSessionFilter: { store.json(SessionFilter.self, sessionFilterKey) ?? .all },
      saveSessionFilter: { filter in
        // Nothing chosen removes the key, so a logout leaves no default behind.
        if filter == .all {
          store.removeObject(forKey: sessionFilterKey)
        } else {
          store.setJSON(filter, sessionFilterKey)
        }
      },
      loadPinOrder: {
        (store.json([StoredPin].self, pinOrderKey) ?? []).map { $0.chat.id(on: $0.server) }
      },
      savePinOrder: { ids in
        if ids.isEmpty {
          store.removeObject(forKey: pinOrderKey)
        } else {
          store.setJSON(ids.map(StoredPin.init), pinOrderKey)
        }
      },
      loadLastUsedServer: { store.string(forKey: lastServerKey).map(ServerID.init(rawValue:)) },
      saveLastUsedServer: { store.set($0.rawValue, forKey: lastServerKey) },
      clearLastUsedServer: { store.removeObject(forKey: lastServerKey) },
      loadDefaultSessionSwipeAction: {
        store.string(forKey: swipeActionKey).flatMap(SessionSwipeAction.init(rawValue:)) ?? .default
      },
      saveDefaultSessionSwipeAction: { store.set($0.rawValue, forKey: swipeActionKey) },
      loadPushDeviceToken: { store.string(forKey: pushTokenKey) },
      savePushDeviceToken: { store.set($0, forKey: pushTokenKey) },
      clearPushDeviceToken: { store.removeObject(forKey: pushTokenKey) },
      loadPushPromptSnooze: {
        // A missing `until` (never snoozed) returns nil; the count defaults to 0 otherwise.
        guard store.object(forKey: pushSnoozeUntilKey) != nil else { return nil }
        let until = Date(timeIntervalSince1970: store.double(forKey: pushSnoozeUntilKey))
        return (count: store.integer(forKey: pushSnoozeCountKey), until: until)
      },
      savePushPromptSnooze: { count, until in
        store.set(count, forKey: pushSnoozeCountKey)
        store.set(until.timeIntervalSince1970, forKey: pushSnoozeUntilKey)
      },
      clearPushPromptSnooze: {
        store.removeObject(forKey: pushSnoozeCountKey)
        store.removeObject(forKey: pushSnoozeUntilKey)
      },
      loadAutoSpeakReplies: { store.bool(forKey: autoSpeakKey) }, // unset → false
      saveAutoSpeakReplies: { store.set($0, forKey: autoSpeakKey) },
      clearAutoSpeakReplies: { store.removeObject(forKey: autoSpeakKey) },
      loadCollapsedModelProviders: {
        Set((store.array(forKey: collapsedProvidersKey) as? [String]) ?? [])
      },
      saveCollapsedModelProviders: { ids in
        // An empty set removes the key, so a logout leaves no default behind.
        if ids.isEmpty {
          store.removeObject(forKey: collapsedProvidersKey)
        } else {
          store.set(ids.sorted(), forKey: collapsedProvidersKey)
        }
      },
      loadFavoriteModels: {
        // Missing or undecodable data → no favorites (a corrupt blob must not crash the picker).
        guard let data = store.data(forKey: favoriteModelsKey) else { return [] }
        return (try? JSONDecoder().decode([FavoriteModel].self, from: data)) ?? []
      },
      saveFavoriteModels: { favorites in
        if favorites.isEmpty {
          store.removeObject(forKey: favoriteModelsKey)
        } else if let data = try? JSONEncoder().encode(favorites) {
          store.set(data, forKey: favoriteModelsKey)
        }
      },
      // Default ON: an unset key reads true (`bool(forKey:)` would read false).
      loadLiveActivityEnabled: { store.object(forKey: liveActivityKey) as? Bool ?? true },
      saveLiveActivityEnabled: { store.set($0, forKey: liveActivityKey) },
      loadLiveActivityShowsTitles: { store.object(forKey: liveActivityTitlesKey) as? Bool ?? true },
      saveLiveActivityShowsTitles: { store.set($0, forKey: liveActivityTitlesKey) },
      clearLiveActivityPrefs: {
        store.removeObject(forKey: liveActivityKey)
        store.removeObject(forKey: liveActivityTitlesKey)
      },
      loadOnboardingTipsDismissed: { store.bool(forKey: onboardingTipsDismissedKey) }, // unset → false
      saveOnboardingTipsDismissed: { store.set($0, forKey: onboardingTipsDismissedKey) },
      clearOnboardingTipsDismissed: { store.removeObject(forKey: onboardingTipsDismissedKey) }
    )
  }

  /// Deterministic in-memory store for previews and tests.
  static func inMemory() -> PreferencesClient {
    let servers = LockIsolated<[Server]>([])
    let issuedServerIDs = LockIsolated(0)
    let seen = LockIsolated<[ServerID: [ChatID: Int]]>([:])
    let pinned = LockIsolated<[ServerID: [ChatID]]>([:])
    let migrations = LockIsolated<[ServerID: PinMigration]>([:])
    let swipeAction = LockIsolated<SessionSwipeAction>(.default)
    let profilesSupported = LockIsolated<Set<ServerID>>([])
    let sessionFilter = LockIsolated<SessionFilter>(.all)
    let pinOrder = LockIsolated<[ChatID]>([])
    let lastUsedProfile = LockIsolated<[ServerID: String]>([:])
    let lastUsedServer = LockIsolated<ServerID?>(nil)
    let pushToken = LockIsolated<String?>(nil)
    let pushSnooze = LockIsolated<(count: Int, until: Date)?>(nil)
    let autoSpeak = LockIsolated(false)
    let collapsedProviders = LockIsolated<Set<String>>([])
    let favoriteModels = LockIsolated<[FavoriteModel]>([])
    let liveActivity = LockIsolated(true)
    let liveActivityTitles = LockIsolated(true)
    let ownedUpdate = LockIsolated<[ServerID: OwnedAgentUpdate]>([:])
    let onboardingTipsDismissed = LockIsolated(false)
    let reservedIDs = ReservedServerIDs {
      issuedServerIDs.withValue { count in
        count += 1
        return ServerID(rawValue: "server-\(count)")
      }
    }
    return PreferencesClient(
      loadServers: { servers.value },
      saveServers: {
        reservedIDs.release($0)
        servers.setValue($0)
      },
      newServerID: { reservedIDs.id(for: $0) },
      loadSeenCounts: { seen.value[$0] ?? [:] },
      saveSeenCounts: { server, counts in seen.withValue { $0[server] = counts } },
      loadPinnedIDs: { pinned.value[$0] ?? [] },
      savePinnedIDs: { server, ids in pinned.withValue { $0[server] = ids } },
      loadPinMigration: { migrations.value[$0] },
      savePinMigration: { server, migration in migrations.withValue { $0[server] = migration } },
      clearPinMigration: { server in migrations.withValue { $0[server] = nil } },
      loadProfilesSupported: { profilesSupported.value.contains($0) },
      saveProfilesSupported: { server, supported in
        profilesSupported.withValue {
          if supported { $0.insert(server) } else { $0.remove(server) }
        }
      },
      loadLastUsedProfile: { lastUsedProfile.value[$0] },
      saveLastUsedProfile: { server, name in lastUsedProfile.withValue { $0[server] = name } },
      clearLastUsedProfile: { server in lastUsedProfile.withValue { $0[server] = nil } },
      loadOwnedAgentUpdate: { server, scope in
        ownedUpdate.withValue { slots in
          guard slots[server]?.scope == scope else { slots[server] = nil; return nil }
          return slots[server]
        }
      },
      saveOwnedAgentUpdate: { server, owned in ownedUpdate.withValue { $0[server] = owned } },
      clearOwnedAgentUpdate: { server, actionID in
        ownedUpdate.withValue { slots in
          if actionID == nil || slots[server]?.actionID == actionID { slots[server] = nil }
        }
      },
      loadLegacyServer: { nil },
      clearLegacyServerData: {},
      clearLegacyServerAddress: {},
      loadSessionFilter: { sessionFilter.value },
      saveSessionFilter: { sessionFilter.setValue($0) },
      loadPinOrder: { pinOrder.value },
      savePinOrder: { pinOrder.setValue($0) },
      loadLastUsedServer: { lastUsedServer.value },
      saveLastUsedServer: { lastUsedServer.setValue($0) },
      clearLastUsedServer: { lastUsedServer.setValue(nil) },
      loadDefaultSessionSwipeAction: { swipeAction.value },
      saveDefaultSessionSwipeAction: { swipeAction.setValue($0) },
      loadPushDeviceToken: { pushToken.value },
      savePushDeviceToken: { pushToken.setValue($0) },
      clearPushDeviceToken: { pushToken.setValue(nil) },
      loadPushPromptSnooze: { pushSnooze.value },
      savePushPromptSnooze: { count, until in pushSnooze.setValue((count: count, until: until)) },
      clearPushPromptSnooze: { pushSnooze.setValue(nil) },
      loadAutoSpeakReplies: { autoSpeak.value },
      saveAutoSpeakReplies: { autoSpeak.setValue($0) },
      clearAutoSpeakReplies: { autoSpeak.setValue(false) },
      loadCollapsedModelProviders: { collapsedProviders.value },
      saveCollapsedModelProviders: { collapsedProviders.setValue($0) },
      loadFavoriteModels: { favoriteModels.value },
      saveFavoriteModels: { favoriteModels.setValue($0) },
      loadLiveActivityEnabled: { liveActivity.value },
      saveLiveActivityEnabled: { liveActivity.setValue($0) },
      loadLiveActivityShowsTitles: { liveActivityTitles.value },
      saveLiveActivityShowsTitles: { liveActivityTitles.setValue($0) },
      clearLiveActivityPrefs: {
        liveActivity.setValue(true)
        liveActivityTitles.setValue(true)
      },
      loadOnboardingTipsDismissed: { onboardingTipsDismissed.value },
      saveOnboardingTipsDismissed: { onboardingTipsDismissed.setValue($0) },
      clearOnboardingTipsDismissed: { onboardingTipsDismissed.setValue(false) }
    )
  }
}

extension PreferencesClient: DependencyKey {
  public static var liveValue: PreferencesClient { .live() }
  public static var testValue: PreferencesClient { .inMemory() }
}

public extension DependencyValues {
  var preferences: PreferencesClient {
    get { self[PreferencesClient.self] }
    set { self[PreferencesClient.self] = newValue }
  }
}
