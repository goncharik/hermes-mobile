import Foundation
import Testing

@testable import HermesKit

struct PreferencesClientTests {
  @Test(arguments: [false, true])
  func pinMigrationCheckpointsAreServerScopedAndIdentityResettable(live: Bool) {
    let suiteName = "hermes.prefs.pin-migration.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let prefs = live ? PreferencesClient.live(defaults: defaults) : .inMemory()
    let pending = PinMigration(pendingIDs: ["b", "a"])
    let completed = PinMigration(pendingIDs: [])
    #expect(prefs.loadPinMigration(.test) == nil)
    prefs.savePinMigration(.test, pending)
    prefs.savePinMigration(.other, completed)
    let reloaded = live ? PreferencesClient.live(defaults: defaults) : prefs
    #expect(reloaded.loadPinMigration(.test) == pending)
    #expect(reloaded.loadPinMigration(.other) == completed)
    prefs.clearServerPrefs(.test)
    #expect(reloaded.loadPinMigration(.test) == nil)
    #expect(reloaded.loadPinMigration(.other) == completed)
    prefs.clearServerPrefs(.other)
    #expect(reloaded.loadPinMigration(.other) == nil)
  }

  // MARK: Server list

  private let mac = Server(id: .test, name: "Mac", address: "http://mac.tailnet:9119")
  private let office = Server(id: .other, address: "http://office.tailnet:9119")

  @Test func inMemoryServerListRoundTripAndClear() {
    let prefs = PreferencesClient.inMemory()
    #expect(prefs.loadServers() == [])

    prefs.saveServers([office, mac])
    #expect(prefs.loadServers() == [office, mac]) // order preserved

    prefs.saveServers([])
    #expect(prefs.loadServers() == [])
  }

  @Test func liveServerListBacksOntoProvidedDefaults() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test")!
    suite.removePersistentDomain(forName: "hermes.prefs.test")
    let prefs = PreferencesClient.live(defaults: suite)

    prefs.saveServers([office, mac])
    #expect(PreferencesClient.live(defaults: suite).loadServers() == [office, mac])

    prefs.saveServers([])
    #expect(suite.object(forKey: "hermes.servers-v1") == nil) // removed, not set empty
    #expect(prefs.loadServers() == [])
  }

  /// A sign-in to an address already in the list reuses its entry and id, whatever the case of
  /// the host or a trailing slash; another port is another server and gets a new id.
  @Test func aKnownAddressKeepsItsServerID() {
    let prefs = PreferencesClient.inMemory()
    prefs.saveServers([mac])
    #expect(prefs.serverID(forAddress: "HTTP://Mac.Tailnet:9119/") == mac.id)
    #expect(prefs.server(atAddress: "http://mac.tailnet:9120") == nil)
  }

  /// Two sign-in attempts to a server not listed yet share one id, so they share its token
  /// store and Keychain item; a removed server gets a new id when it is added again.
  @Test func aNewAddressReservesOneIDUntilItIsListed() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.reserved")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.reserved")
    for prefs in [PreferencesClient.inMemory(), .live(defaults: suite)] {
      let first = prefs.serverID(forAddress: "http://new:9119")
      #expect(prefs.serverID(forAddress: "http://NEW:9119/") == first)
      #expect(prefs.serverID(forAddress: "http://new:9120") != first)
      #expect(prefs.loadServers() == [])

      prefs.putServerFirst(first, address: "http://new:9119")
      #expect(prefs.serverID(forAddress: "http://new:9119") == first)
      prefs.removeServer(first)
      #expect(prefs.serverID(forAddress: "http://new:9119") != first)
    }
  }

  @Test func theSignedInServerGoesFirstAndKeepsItsName() {
    let prefs = PreferencesClient.inMemory()
    prefs.saveServers([office, mac])
    prefs.putServerFirst(mac.id, address: mac.address)
    #expect(prefs.loadServers() == [mac, office])
    let added = Server(id: ServerID(rawValue: "server-3"), address: "http://new:9119")
    prefs.putServerFirst(added.id, address: added.address)
    #expect(prefs.loadServers() == [added, mac, office])
    prefs.removeServer(mac.id)
    #expect(prefs.loadServers() == [added, office])
  }

  @Test func inMemoryPinnedIDsRoundTrip() {
    let prefs = PreferencesClient.inMemory()
    #expect(prefs.loadPinnedIDs() == [])

    prefs.savePinnedIDs(["s1", "s2"])
    #expect(prefs.loadPinnedIDs() == ["s1", "s2"]) // order preserved

    prefs.savePinnedIDs([])
    #expect(prefs.loadPinnedIDs() == [])
  }

  @Test func livePinnedIDsBacksOntoProvidedDefaults() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.pinned")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.pinned")
    let prefs = PreferencesClient.live(defaults: suite)

    #expect(prefs.loadPinnedIDs() == [])
    prefs.savePinnedIDs(["a", "b"])
    #expect(suite.object(forKey: "hermes.server.server-1.pinned-chats") != nil)
    #expect(PreferencesClient.live(defaults: suite).loadPinnedIDs() == ["a", "b"])

    prefs.savePinnedIDs([])
    #expect(suite.object(forKey: "hermes.server.server-1.pinned-chats") == nil) // removed
  }

  /// The stored form carries the whole identity: the profile, and that one is unknown.
  @Test func liveChatIdentitiesSurviveARelaunch() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.identities")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.identities")
    let ids: [ChatID] = [
      .test("a", profile: "work"), .test("a"), ChatID.test("a").withUnknownProfile,
    ]
    let counts = Dictionary(uniqueKeysWithValues: zip(ids, 1...))
    let prefs = PreferencesClient.live(defaults: suite)
    prefs.savePinnedIDs(ids)
    prefs.saveSeenCounts(counts)
    let relaunched = PreferencesClient.live(defaults: suite)
    #expect(relaunched.loadPinnedIDs() == ids)
    #expect(relaunched.loadSeenCounts() == counts)
  }

  @Test func inMemoryDefaultSwipeActionRoundTripAndDefault() {
    let prefs = PreferencesClient.inMemory()
    #expect(prefs.loadDefaultSessionSwipeAction() == .archive) // default when unset

    prefs.saveDefaultSessionSwipeAction(.delete)
    #expect(prefs.loadDefaultSessionSwipeAction() == .delete)

    prefs.saveDefaultSessionSwipeAction(.archive)
    #expect(prefs.loadDefaultSessionSwipeAction() == .archive)
  }

  @Test func liveDefaultSwipeActionBacksOntoProvidedDefaults() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.swipe")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.swipe")
    let prefs = PreferencesClient.live(defaults: suite)

    #expect(prefs.loadDefaultSessionSwipeAction() == .archive) // default when unset
    prefs.saveDefaultSessionSwipeAction(.delete)
    #expect(suite.string(forKey: "hermes.default-session-swipe-action") == "delete")
    #expect(prefs.loadDefaultSessionSwipeAction() == .delete)
  }

  @Test func liveDefaultSwipeActionDefaultsWhenValueIsGarbage() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.swipe.garbage")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.swipe.garbage")
    suite.set("shred", forKey: "hermes.default-session-swipe-action")
    let prefs = PreferencesClient.live(defaults: suite)
    #expect(prefs.loadDefaultSessionSwipeAction() == .archive) // unknown raw value → default
  }

  @Test func liveClientDropsRetiredListPrefKeys() {
    // The grouping mode and the cron-section hide / collapse toggles are retired (the list
    // is always date-sectioned and cron runs have their own tab). A build that persisted any
    // of them leaves the key behind; building the live client clears them, untranslated,
    // and leaves the prefs that are still in use alone.
    let suite = UserDefaults(suiteName: "hermes.prefs.test.retired.list.prefs")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.retired.list.prefs")
    let retired = ["hermes.session-grouping-mode", "hermes.show-cron-section", "hermes.cron-section-collapsed"]
    for key in retired { suite.set(true, forKey: key) }
    suite.set("delete", forKey: "hermes.default-session-swipe-action")
    let prefs = PreferencesClient.live(defaults: suite)

    for key in retired { #expect(suite.object(forKey: key) == nil, "\(key) is cleared") }
    #expect(prefs.loadDefaultSessionSwipeAction() == .delete)
  }

  /// What the list keeps between launches: the pills' choice, the order of the pins of every
  /// server, and whether a server has profiles.
  @Test func inMemoryListPrefsRoundTrip() {
    expectListPrefsRoundTrip(.inMemory())
  }

  @Test func liveListPrefsBackOntoProvidedDefaults() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.list")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.list")
    expectListPrefsRoundTrip(.live(defaults: suite))
    // A new launch reads the same values.
    let next = PreferencesClient.live(defaults: suite)
    #expect(next.loadSessionFilter() == SessionFilter(serverID: .other, profileName: "work"))
    #expect(next.loadPinOrder() == [ChatID(serverID: .other, profileName: "work", sessionID: "b"), "a"])
    #expect(next.loadProfilesSupported(.other))
  }

  private func expectListPrefsRoundTrip(_ prefs: PreferencesClient) {
    #expect(prefs.loadSessionFilter() == .all) // nothing chosen after the update
    #expect(prefs.loadPinOrder() == [])
    #expect(!prefs.loadProfilesSupported(.other))
    prefs.saveSessionFilter(SessionFilter(serverID: .other, profileName: "work"))
    let order: [ChatID] = [ChatID(serverID: .other, profileName: "work", sessionID: "b"), "a"]
    prefs.savePinOrder(order)
    prefs.saveProfilesSupported(.other, true)
    #expect(prefs.loadSessionFilter() == SessionFilter(serverID: .other, profileName: "work"))
    #expect(prefs.loadPinOrder() == order)
    #expect(prefs.loadProfilesSupported(.other))
    #expect(!prefs.loadProfilesSupported(.test))
  }

  /// The old list showed one profile and stored which. That choice goes; what it proved — the
  /// server has profiles — stays.
  @Test func liveClientDropsTheOldListsStoredProfile() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.profile")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.profile")
    PreferencesClient.live(defaults: suite).saveServers([Server(id: .test, address: "http://a")])
    suite.set("work", forKey: "hermes.server.server-1.list-profile")

    let prefs = PreferencesClient.live(defaults: suite)
    #expect(suite.object(forKey: "hermes.server.server-1.list-profile") == nil)
    #expect(prefs.loadProfilesSupported(.test))
    #expect(prefs.loadSessionFilter() == .all)
    #expect(prefs.loadLastUsedProfile() == nil) // the list's selection is not a use
  }

  /// Where the next new chat starts (#63): the last server, and the last profile of each.
  @Test func liveLastUsedPairBacksOntoProvidedDefaults() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.last-used")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.last-used")
    let prefs = PreferencesClient.live(defaults: suite)
    prefs.saveServers([
      Server(id: .test, address: "http://a"), Server(id: .other, address: "http://b"),
    ])
    #expect(prefs.loadLastUsedServer() == nil)

    prefs.rememberNewChat(on: .test, profileName: "work")
    prefs.rememberNewChat(on: .other, profileName: nil) // a server without profiles
    #expect(suite.string(forKey: "hermes.server.server-1.last-profile") == "work")
    #expect(suite.string(forKey: "hermes.last-used-server") == "server-2")
    #expect(prefs.loadLastUsedProfile(.test) == "work")
    #expect(prefs.loadLastUsedProfile(.other) == nil)
    #expect(prefs.loadLastUsedServer() == .other)
    #expect(prefs.loadSessionFilter() == .all)

    prefs.removeServer(.other)
    #expect(prefs.loadLastUsedServer() == nil)
    prefs.clearServerPrefs(.test)
    #expect(prefs.loadLastUsedProfile(.test) == nil)
  }

  // MARK: Read replies aloud (#74)

  @Test func inMemoryAutoSpeakRepliesRoundTripAndClear() {
    let prefs = PreferencesClient.inMemory()
    #expect(prefs.loadAutoSpeakReplies() == false) // default off

    prefs.saveAutoSpeakReplies(true)
    #expect(prefs.loadAutoSpeakReplies() == true)

    prefs.saveAutoSpeakReplies(false)
    #expect(prefs.loadAutoSpeakReplies() == false)

    prefs.saveAutoSpeakReplies(true)
    prefs.clearAutoSpeakReplies()
    #expect(prefs.loadAutoSpeakReplies() == false)
  }

  @Test func liveAutoSpeakRepliesBacksOntoProvidedDefaults() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.autospeak")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.autospeak")
    let prefs = PreferencesClient.live(defaults: suite)

    #expect(prefs.loadAutoSpeakReplies() == false) // unset → off
    prefs.saveAutoSpeakReplies(true)
    #expect(suite.object(forKey: "hermes.auto-speak-replies") as? Bool == true)
    #expect(prefs.loadAutoSpeakReplies() == true)

    prefs.clearAutoSpeakReplies()
    #expect(suite.object(forKey: "hermes.auto-speak-replies") == nil) // removed, not set false
    #expect(prefs.loadAutoSpeakReplies() == false)
  }

  // MARK: Model picker collapse + favorites (#130)

  @Test func inMemoryModelPickerPrefsRoundTripAndClear() {
    let prefs = PreferencesClient.inMemory()
    #expect(prefs.loadCollapsedModelProviders() == []) // default: every card expanded
    #expect(prefs.loadFavoriteModels() == [])

    prefs.saveCollapsedModelProviders(["openrouter", "cursor"])
    let favorites = [
      FavoriteModel(providerID: "openrouter", model: "anthropic/claude-opus-4.6"),
      FavoriteModel(providerID: "anthropic", model: "claude-opus-4-6"),
    ]
    prefs.saveFavoriteModels(favorites)
    #expect(prefs.loadCollapsedModelProviders() == ["openrouter", "cursor"])
    #expect(prefs.loadFavoriteModels() == favorites) // star order preserved

    prefs.clearModelPickerPrefs()
    #expect(prefs.loadCollapsedModelProviders() == [])
    #expect(prefs.loadFavoriteModels() == [])
  }

  @Test func liveModelPickerPrefsBackOntoProvidedDefaults() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.modelpicker")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.modelpicker")
    let prefs = PreferencesClient.live(defaults: suite)

    #expect(prefs.loadCollapsedModelProviders() == [])
    #expect(prefs.loadFavoriteModels() == [])

    prefs.saveCollapsedModelProviders(["openrouter", "cursor"])
    #expect(suite.array(forKey: "hermes.model-picker.collapsed-providers") as? [String] == ["cursor", "openrouter"])
    #expect(prefs.loadCollapsedModelProviders() == ["openrouter", "cursor"])

    let favorites = [
      FavoriteModel(providerID: "openrouter", model: "anthropic/claude-opus-4.6"),
      FavoriteModel(providerID: "anthropic", model: "claude-opus-4-6"),
    ]
    prefs.saveFavoriteModels(favorites)
    #expect(suite.data(forKey: "hermes.model-picker.favorite-models") != nil) // JSON blob
    #expect(prefs.loadFavoriteModels() == favorites)

    // A rebuilt client (app relaunch) reads the same values back.
    let relaunched = PreferencesClient.live(defaults: suite)
    #expect(relaunched.loadCollapsedModelProviders() == ["openrouter", "cursor"])
    #expect(relaunched.loadFavoriteModels() == favorites)

    prefs.clearModelPickerPrefs()
    #expect(suite.object(forKey: "hermes.model-picker.collapsed-providers") == nil) // removed
    #expect(suite.object(forKey: "hermes.model-picker.favorite-models") == nil)
    #expect(prefs.loadCollapsedModelProviders() == [])
    #expect(prefs.loadFavoriteModels() == [])
  }

  @Test func liveFavoriteModelsDecodeFailureFallsBackToEmpty() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.modelpicker.corrupt")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.modelpicker.corrupt")
    suite.set(Data("not json".utf8), forKey: "hermes.model-picker.favorite-models")
    suite.set("garbage", forKey: "hermes.model-picker.collapsed-providers") // wrong type
    let prefs = PreferencesClient.live(defaults: suite)

    #expect(prefs.loadFavoriteModels() == [])
    #expect(prefs.loadCollapsedModelProviders() == [])
  }

  // MARK: Live Activity (#138)

  @Test func inMemoryLiveActivityPrefsDefaultOnRoundTripAndClear() {
    let prefs = PreferencesClient.inMemory()
    #expect(prefs.loadLiveActivityEnabled()) // default on
    #expect(prefs.loadLiveActivityShowsTitles()) // default on

    prefs.saveLiveActivityEnabled(false)
    prefs.saveLiveActivityShowsTitles(false)
    #expect(prefs.loadLiveActivityEnabled() == false)
    #expect(prefs.loadLiveActivityShowsTitles() == false)

    prefs.clearLiveActivityPrefs()
    #expect(prefs.loadLiveActivityEnabled())
    #expect(prefs.loadLiveActivityShowsTitles())
  }

  @Test func liveLiveActivityPrefsBackOntoProvidedDefaults() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.liveactivity")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.liveactivity")
    let prefs = PreferencesClient.live(defaults: suite)

    #expect(prefs.loadLiveActivityEnabled()) // unset → on
    #expect(prefs.loadLiveActivityShowsTitles()) // unset → on
    prefs.saveLiveActivityEnabled(false)
    prefs.saveLiveActivityShowsTitles(false)
    #expect(suite.object(forKey: "hermes.live-activity-enabled") as? Bool == false)
    #expect(suite.object(forKey: "hermes.live-activity-shows-titles") as? Bool == false)
    #expect(prefs.loadLiveActivityEnabled() == false)
    #expect(prefs.loadLiveActivityShowsTitles() == false)

    prefs.clearLiveActivityPrefs()
    #expect(suite.object(forKey: "hermes.live-activity-enabled") == nil) // removed, not set
    #expect(suite.object(forKey: "hermes.live-activity-shows-titles") == nil)
    #expect(prefs.loadLiveActivityEnabled())
    #expect(prefs.loadLiveActivityShowsTitles())
  }

  // MARK: Push prompt snooze

  @Test func inMemoryPushPromptSnoozeRoundTripAndClear() {
    let prefs = PreferencesClient.inMemory()
    #expect(prefs.loadPushPromptSnooze() == nil) // never snoozed

    let until = Date(timeIntervalSince1970: 1_750_000_000)
    prefs.savePushPromptSnooze(3, until)
    let snooze = prefs.loadPushPromptSnooze()
    #expect(snooze?.count == 3)
    #expect(snooze?.until == until)

    prefs.clearPushPromptSnooze()
    #expect(prefs.loadPushPromptSnooze() == nil)
  }

  @Test func livePushPromptSnoozeBacksOntoProvidedDefaults() {
    let suite = UserDefaults(suiteName: "hermes.prefs.test.pushsnooze")!
    suite.removePersistentDomain(forName: "hermes.prefs.test.pushsnooze")
    let prefs = PreferencesClient.live(defaults: suite)

    #expect(prefs.loadPushPromptSnooze() == nil) // no `until` persisted yet
    let until = Date(timeIntervalSince1970: 1_750_000_000)
    prefs.savePushPromptSnooze(2, until)
    #expect(suite.integer(forKey: "hermes.push-prompt-snooze-count") == 2)
    let snooze = prefs.loadPushPromptSnooze()
    #expect(snooze?.count == 2)
    #expect(snooze?.until == until)

    prefs.clearPushPromptSnooze()
    #expect(prefs.loadPushPromptSnooze() == nil)
  }
}
