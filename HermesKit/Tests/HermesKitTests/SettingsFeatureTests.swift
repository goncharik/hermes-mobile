import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

@MainActor
struct SettingsFeatureTests {
  private let connection = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok")

  @Test func clearTokenDeletesAndEmitsDisconnect() async {
    let deleted = LockIsolated(false)
    let preferences = PreferencesClient.inMemory()
    // Two servers: a full sign-out clears every one of them.
    preferences.saveServers([
      Server(id: .test, address: "http://mac.tailnet:9119"),
      Server(id: .other, address: "http://other.tailnet:9119"),
    ])
    preferences.savePinnedIDs(["s1"])
    preferences.saveSeenCounts(["s1": 4])
    preferences.saveDefaultSessionSwipeAction(.delete)
    preferences.saveProfilesSupported(.other, true)
    preferences.saveSessionFilter(SessionFilter(serverID: .other, profileName: "staging"))
    preferences.savePinOrder(["s1"])
    preferences.savePinMigration(.test,PinMigration(pendingIDs: ["legacy"]))
    preferences.savePinMigration(.other,PinMigration(pendingIDs: []))
    preferences.saveAutoSpeakReplies(true)
    preferences.saveCollapsedModelProviders(["openrouter"])
    preferences.saveFavoriteModels([FavoriteModel(providerID: "anthropic", model: "claude-opus-4-6")])
    preferences.saveLiveActivityEnabled(false)
    preferences.saveLiveActivityShowsTitles(false)
    preferences.saveOnboardingTipsDismissed(true)
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      // Logout deletes the full session (token + any gated cookies), not just the token.
      $0.keychain.deleteSession = { @Sendable _ in deleted.setValue(true) }
      $0.preferences = preferences
      $0.dismiss = DismissEffect {}
    }

    await store.send(.clearTokenTapped)
    await store.receive(\.delegate.disconnect)
    #expect(deleted.value)
    #expect(preferences.loadServerURL() == nil) // logout forgets the server URL too
    #expect(preferences.loadPinnedIDs() == []) // pins are per-server — cleared on logout
    #expect(preferences.loadSeenCounts() == [:]) // unread state cleared too
    #expect(preferences.loadDefaultSessionSwipeAction() == .archive) // swipe pref reset on logout
    #expect(!preferences.loadProfilesSupported(.other))
    #expect(preferences.loadSessionFilter() == .all) // the pills' choice cleared on logout
    #expect(preferences.loadPinOrder() == [])
    #expect(preferences.loadPinMigration(.test) == nil)
    #expect(preferences.loadPinMigration(.other) == nil)
    #expect(preferences.loadAutoSpeakReplies() == false) // read-aloud toggle off after logout
    #expect(preferences.loadCollapsedModelProviders() == []) // model picker prefs (#130)
    #expect(preferences.loadFavoriteModels() == [])
    #expect(preferences.loadLiveActivityEnabled()) // Live Activity toggles back on (#138)
    #expect(preferences.loadLiveActivityShowsTitles())
    #expect(preferences.loadOnboardingTipsDismissed() == false) // list tips shown again (#136)
  }

  /// The gateway event log belongs to the old server: sign out empties it, so a later
  /// diagnostics report under a new server carries none of its events.
  @Test func clearTokenClearsTheGatewayEventLog() async {
    let debugLog = DebugLogClient.ringBuffer()
    debugLog.note("session.resume", "old server")
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.keychain.deleteSession = { @Sendable _ in }
      $0.preferences = .inMemory()
      $0.chatSnapshot = .inMemory()
      $0.debugLog = debugLog
      $0.dismiss = DismissEffect {}
    }

    await store.send(.clearTokenTapped)
    await store.receive(\.delegate.disconnect)
    #expect(debugLog.snapshot().isEmpty)
  }

  @Test func clearTokenWipesChatSnapshotStore() async {
    // Logout must clear the non-authoritative chat cache (snapshots + turn anchors) too —
    // they are per-server, like the prefs cleared above.
    let chatSnapshot = ChatSnapshotClient.inMemory()
    let now = Date(timeIntervalSince1970: 1_000)
    chatSnapshot.saveSnapshot("s1", ChatSnapshot(model: "claude-opus-4-8", updatedAt: now))
    chatSnapshot.setTurnAnchor("s1", now)
    // Seeded state is present before logout.
    #expect(chatSnapshot.loadSnapshot("s1") != nil)
    #expect(chatSnapshot.turnAnchor("s1") == now)

    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.keychain.deleteSession = { @Sendable _ in }
      $0.preferences = PreferencesClient.inMemory()
      $0.chatSnapshot = chatSnapshot
      $0.dismiss = DismissEffect {}
    }

    await store.send(.clearTokenTapped)
    await store.receive(\.delegate.disconnect)
    // The snapshot store is empty after logout.
    #expect(chatSnapshot.loadSnapshot("s1") == nil)
    #expect(chatSnapshot.turnAnchor("s1") == nil)
  }

  // MARK: Servers

  /// The row's status: the sign-in was refused, or the server didn't answer.
  @Test(arguments: [
    (RESTError.unauthorized, ServerProblem.needsSignIn), (.server(status: 403), .needsSignIn),
    (.offline, .cannotConnect), (.server(status: 502), .cannotConnect),
  ])
  func aFailedCheckShowsTheProblem(error: RESTError, problem: ServerProblem) async {
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.hermesREST.status = { @Sendable _ in ServerStatus() }
      $0.hermesREST.validateConnection = { @Sendable _ in
        throw ConnectionFailure(error, step: .sessionsProbe)
      }
      $0.push = PushClient.inMemory(granted: false, status: .notDetermined).client
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.task)
    await store.receive(\.serverChecked) { $0.servers[id: .test]?.problem = problem }
  }

  /// The picker hides only when no added server can delete sessions.
  @Test func swipePickerNeedsOneServerThatDeletes() {
    var state = SettingsFeature.State(
      connection: connection,
      servers: [
        Server(id: .test, address: "http://mac.tailnet:9119"),
        Server(id: .other, address: "http://other.tailnet:9119"),
      ],
      deleteSupported: false
    )
    #expect(state.offersSwipeActionPicker)
    state.servers[id: .other]?.deleteSupported = false
    #expect(!state.offersSwipeActionPicker)
  }

  // MARK: Appearance seeding (#137)

  /// `.task` reads bundle info + the icon catalog synchronously, then lands the agent version
  /// and the current icon. Every other `.task` effect is stubbed to a no-change outcome.
  @Test func taskSeedsBundleInfoAgentVersionAndCurrentIcon() async {
    let probedURL = LockIsolated<URL?>(nil)
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.appIcon = .inMemory(current: "AppIconHermesNeo")
      $0.hermesREST.status = { @Sendable url in
        probedURL.setValue(url)
        return ServerStatus(version: "0.17.2")
      }
      $0.hermesREST.validateConnection = { @Sendable _ in }
      $0.push = PushClient.inMemory(granted: false, status: .notDetermined).client
    }
    // `.task` merges concurrent effects whose completion order isn't guaranteed.
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.task) {
      $0.bundleInfo = .test
      $0.appIconCatalog = .testCatalog
    }
    await store.finish()
    await store.skipReceivedActions()
    #expect(store.state.servers[id: .test]?.agentVersion == "0.17.2")
    #expect(store.state.selectedAppIcon == "AppIconHermesNeo")
    #expect(probedURL.value == connection.baseURL)
    #expect(store.state.versionLabel == "Version 1.0 (79)")
    #expect(store.state.selectedAppIconLabel == "Hermes Neo")
    #expect(store.state.selectedAppIconOption?.previewAsset == "AppIconPreview-AppIconHermesNeo")
  }

  /// A failed `/api/status` probe leaves the version `nil` (Agent row hidden) — no banner,
  /// only a debug-log note.
  @Test func statusFailureLeavesAgentVersionNil() async {
    let debugLog = DebugLogClient.ringBuffer()
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.debugLog = debugLog
      $0.hermesREST.status = { @Sendable _ in throw RESTError.unreachable }
      $0.hermesREST.validateConnection = { @Sendable _ in }
      $0.push = PushClient.inMemory(granted: false, status: .notDetermined).client
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.task)
    await store.receive(\.serverChecked)
    #expect(store.state.agentVersion == nil)
    #expect(store.state.servers[id: .test]?.problem == nil)
    #expect(debugLog.snapshot().map(\.type) == ["api.status"])
    #expect(debugLog.snapshot().map(\.summary) == [RESTError.unreachable.message])
  }

  /// An agent that answers `/api/status` without a version also leaves the row hidden.
  @Test func statusWithoutVersionLeavesAgentVersionNil() async {
    let store = TestStore(
      initialState: SettingsFeature.State(connection: connection, agentVersion: "stale")
    ) {
      SettingsFeature()
    } withDependencies: {
      $0.hermesREST.status = { @Sendable _ in ServerStatus() }
      $0.hermesREST.validateConnection = { @Sendable _ in }
      $0.push = PushClient.inMemory(granted: false, status: .notDetermined).client
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.task)
    await store.receive(\.serverChecked) { $0.servers[id: .test]?.agentVersion = nil }
  }

  // MARK: Derived labels (#137)

  @Test func labelsAreNilUntilLoaded() {
    let state = SettingsFeature.State(connection: connection)
    #expect(state.versionLabel == nil)
    #expect(state.selectedAppIconLabel == nil)
    #expect(state.agentVersion == nil)
  }

  @Test func feedbackLinksCarryBundleInfoOnceLoaded() {
    var state = SettingsFeature.State(connection: connection)
    #expect(state.reportBugURL == FeedbackLinks.allIssues)
    #expect(state.requestFeatureURL == FeedbackLinks.allIssues)
    state.bundleInfo = .test
    #expect(state.reportBugURL == FeedbackLinks.reportBug(.test))
    #expect(state.requestFeatureURL == FeedbackLinks.requestFeature(.test))
  }

  @Test func selectedAppIconLabelNilMeansPrimary() {
    var state = SettingsFeature.State(connection: connection, appIconCatalog: .testCatalog)
    #expect(state.selectedAppIconLabel == "Gold")
    state.selectedAppIcon = "AppIconHermesClassicBlueprint"
    #expect(state.selectedAppIconLabel == "Hermes Classic Blueprint")
  }

  // MARK: Sub-screen pushes (#137)

  @Test func appIconRowPushesPickerSeededFromParent() async {
    let store = TestStore(
      initialState: SettingsFeature.State(
        connection: connection, appIconCatalog: .testCatalog, selectedAppIcon: "AppIconHermesNeo"
      )
    ) {
      SettingsFeature()
    }

    await store.send(.appIconRowTapped) {
      $0.path[id: 0] = .appIcon(
        AppIconPickerFeature.State(catalog: .testCatalog, selected: "AppIconHermesNeo")
      )
    }
  }

  @Test func diagnosticsRowPushesDiagnosticsSeededFromParent() async {
    let store = TestStore(
      initialState: SettingsFeature.State(connection: connection, agentVersion: "0.17.2")
    ) {
      SettingsFeature()
    }

    await store.send(.diagnosticsRowTapped) {
      $0.path[id: 0] = .diagnostics(
        DiagnosticsFeature.State(
          serverURL: self.connection.baseURL,
          authLabel: "Token",
          agentVersion: "0.17.2"
        )
      )
    }
  }

  /// Diagnostics pushed before `/api/status` answered still gets the version.
  @Test func agentVersionLandingAfterThePushReachesDiagnostics() async {
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    }

    await store.send(.diagnosticsRowTapped) {
      $0.path[id: 0] = .diagnostics(
        DiagnosticsFeature.State(
          serverURL: self.connection.baseURL, authLabel: "Token", agentVersion: nil
        )
      )
    }
    await store.send(.serverChecked(.test, ServerCheck(agentVersion: "0.17.2"))) {
      $0.servers[id: .test]?.agentVersion = "0.17.2"
      $0.path[id: 0, case: \.diagnostics]?.agentVersion = "0.17.2"
    }
  }

  @Test func acknowledgementsRowPushesAcknowledgements() async {
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    }

    await store.send(.acknowledgementsRowTapped) {
      $0.path[id: 0] = .acknowledgements(AcknowledgementsFeature.State())
    }
  }

  /// A confirmed change in the pushed picker updates the App Icon row value.
  @Test func iconChangedDelegateUpdatesSelectedIcon() async {
    let setNames = LockIsolated<[String?]>([])
    let store = TestStore(
      initialState: SettingsFeature.State(connection: connection, appIconCatalog: .testCatalog)
    ) {
      SettingsFeature()
    } withDependencies: {
      $0.appIcon.set = { @Sendable name in setNames.withValue { $0.append(name) } }
    }

    await store.send(.appIconRowTapped) {
      $0.path[id: 0] = .appIcon(AppIconPickerFeature.State(catalog: .testCatalog, selected: nil))
    }
    await store.send(\.path[id: 0].appIcon.iconTapped, "AppIconHermesClassic") {
      $0.path[id: 0, case: \.appIcon]?.selected = "AppIconHermesClassic"
      $0.path[id: 0, case: \.appIcon]?.isApplying = true
    }
    await store.receive(\.path[id: 0].appIcon.setSucceeded) {
      $0.path[id: 0, case: \.appIcon]?.isApplying = false
    }
    await store.receive(\.path[id: 0].appIcon.delegate.iconChanged) {
      $0.selectedAppIcon = "AppIconHermesClassic"
    }
    #expect(setNames.value == ["AppIconHermesClassic"])
    #expect(store.state.selectedAppIconLabel == "Hermes Classic")
  }

  /// A refused change reports what iOS has after the refusal, so the row follows iOS.
  @Test func refusedIconChangeReportsTheCurrentIcon() async {
    struct Refused: Error {}
    let store = TestStore(
      initialState: SettingsFeature.State(
        connection: connection, appIconCatalog: .testCatalog, selectedAppIcon: "AppIconHermesNeo"
      )
    ) {
      SettingsFeature()
    } withDependencies: {
      $0.appIcon.current = { @Sendable in "AppIconHermesClassic" }
      $0.appIcon.set = { @Sendable _ in throw Refused() }
    }

    await store.send(.appIconRowTapped) {
      $0.path[id: 0] = .appIcon(
        AppIconPickerFeature.State(catalog: .testCatalog, selected: "AppIconHermesNeo")
      )
    }
    await store.send(\.path[id: 0].appIcon.iconTapped, nil) {
      $0.path[id: 0, case: \.appIcon]?.selected = nil
      $0.path[id: 0, case: \.appIcon]?.isApplying = true
    }
    await store.receive(\.path[id: 0].appIcon.setFailed) {
      $0.path[id: 0, case: \.appIcon]?.selected = "AppIconHermesClassic"
      $0.path[id: 0, case: \.appIcon]?.errorBanner = AppIconPickerFeature.setFailedBanner
      $0.path[id: 0, case: \.appIcon]?.isApplying = false
    }
    await store.receive(\.path[id: 0].appIcon.delegate.iconChanged) {
      $0.selectedAppIcon = "AppIconHermesClassic"
    }
  }

  /// Popping the picker while `set` is suspended cancels the picker's effect (its delegate
  /// never lands), so the parent re-reads what iOS has.
  @Test func poppingThePickerMidChangeReReadsTheCurrentIcon() async {
    let (gate, hold) = AsyncStream<Void>.makeStream()
    defer { hold.finish() }
    let current = LockIsolated<String?>(nil)
    let store = TestStore(
      initialState: SettingsFeature.State(connection: connection, appIconCatalog: .testCatalog)
    ) {
      SettingsFeature()
    } withDependencies: {
      $0.appIcon.current = { @Sendable in current.value }
      $0.appIcon.set = { @Sendable name in
        // iOS applies the icon; the completion never arrives before the pop.
        current.setValue(name)
        for await _ in gate {}
      }
    }

    await store.send(.appIconRowTapped) {
      $0.path[id: 0] = .appIcon(AppIconPickerFeature.State(catalog: .testCatalog, selected: nil))
    }
    await store.send(\.path[id: 0].appIcon.iconTapped, "AppIconHermesNeo") {
      $0.path[id: 0, case: \.appIcon]?.selected = "AppIconHermesNeo"
      $0.path[id: 0, case: \.appIcon]?.isApplying = true
    }
    await waitUntil({ current.value == "AppIconHermesNeo" })
    await store.send(.path(.popFrom(id: 0))) { $0.path.pop(from: 0) }
    await store.receive(\.currentAppIconLoaded) { $0.selectedAppIcon = "AppIconHermesNeo" }
  }

  /// Popping any other screen leaves the icon alone (no extra read).
  @Test func poppingDiagnosticsDoesNotReadTheIcon() async {
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.appIcon.current = { @Sendable in
        Issue.record("appIcon.current() read on a non-picker pop")
        return nil
      }
    }

    await store.send(.diagnosticsRowTapped) {
      $0.path[id: 0] = .diagnostics(
        DiagnosticsFeature.State(
          serverURL: self.connection.baseURL, authLabel: "Token", agentVersion: nil
        )
      )
    }
    await store.send(.path(.popFrom(id: 0))) { $0.path.pop(from: 0) }
  }

  /// Sign out leaves the home-screen icon alone (iOS owns that choice, not the account).
  @Test func clearTokenNeverTouchesTheAppIcon() async {
    let setCalled = LockIsolated(false)
    let store = TestStore(
      initialState: SettingsFeature.State(
        connection: connection, appIconCatalog: .testCatalog, selectedAppIcon: "AppIconHermesNeo"
      )
    ) {
      SettingsFeature()
    } withDependencies: {
      $0.keychain.deleteSession = { @Sendable _ in }
      $0.preferences = .inMemory()
      $0.chatSnapshot = .inMemory()
      $0.appIcon.set = { @Sendable _ in setCalled.setValue(true) }
      $0.dismiss = DismissEffect {}
    }

    await store.send(.clearTokenTapped)
    await store.receive(\.delegate.disconnect)
    #expect(!setCalled.value)
  }

  // MARK: Notifications (C6)

  @Test func taskLoadsAuthorizationStatusIntoToggle() async {
    let push = PushClient.inMemory(granted: true, status: .authorized)
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.push = push.client
      $0.hermesREST.status = { @Sendable _ in ServerStatus() }
      $0.hermesREST.validateConnection = { @Sendable _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.task)
    await store.receive(\.authorizationStatusLoaded) {
      $0.notificationsEnabled = true
      $0.notificationsDenied = false
    }
  }

  @Test func toggleOnWhenGrantedEnablesAndRegisters() async {
    let registered = LockIsolated<[String]>([])
    let push = PushClient.inMemory(granted: true, status: .notDetermined)
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.push = push.client
      $0.preferences = .inMemory()
      // A non-advancing TestClock: the token arrives first, so the timeout never fires.
      $0.continuousClock = TestClock()
      $0.hermesREST.registerPush = { @Sendable _, token, _, _ in
        registered.withValue { $0.append(token) }
      }
    }

    await store.send(.notificationsToggled(true))
    // The register effect subscribes to the token stream; drive a token in.
    push.emit(token: "tok-1")
    await store.receive(\.authorizationResult) {
      $0.notificationsEnabled = true
      $0.notificationsDenied = false
    }
    #expect(registered.value == ["tok-1"])
  }

  @Test func toggleOnWhenDeniedShowsGuidance() async {
    let push = PushClient.inMemory(granted: false, status: .notDetermined)
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.push = push.client
    }

    await store.send(.notificationsToggled(true))
    await store.receive(\.authorizationResult) {
      $0.notificationsEnabled = false
      $0.notificationsDenied = true
    }
  }

  @Test func toggleOffJustReflectsIntent() async {
    let store = TestStore(
      initialState: SettingsFeature.State(connection: connection, notificationsEnabled: true)
    ) { SettingsFeature() }
    await store.send(.notificationsToggled(false)) {
      $0.notificationsEnabled = false
    }
  }


  // MARK: Default swipe action (issue #73)

  /// Picking a new default persists it via `PreferencesClient` and bubbles a delegate so
  /// the session list mirrors it before the sheet even dismisses.
  @Test func swipeActionChangePersistsAndBubbles() async {
    let preferences = PreferencesClient.inMemory()
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.preferences = preferences
    }

    await store.send(.defaultSwipeActionChanged(.delete)) {
      $0.defaultSwipeAction = .delete
    }
    await store.receive(\.delegate.defaultSwipeActionChanged)
    #expect(preferences.loadDefaultSessionSwipeAction() == .delete)

    // And back — the picker is a toggle both ways, not a one-shot.
    await store.send(.defaultSwipeActionChanged(.archive)) {
      $0.defaultSwipeAction = .archive
    }
    await store.receive(\.delegate.defaultSwipeActionChanged)
    #expect(preferences.loadDefaultSessionSwipeAction() == .archive)
  }

  // MARK: Live Activity (#138)

  /// The "Live Activity" toggle persists at once and tells the parent (`AppFeature` ends or
  /// starts the activity), both ways.
  @Test func liveActivityTogglePersistsAndBubbles() async {
    let preferences = PreferencesClient.inMemory()
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.preferences = preferences
    }

    await store.send(.liveActivityToggled(false)) {
      $0.liveActivityEnabled = false
    }
    await store.receive(\.delegate.liveActivityToggled, false)
    #expect(preferences.loadLiveActivityEnabled() == false)

    await store.send(.liveActivityToggled(true)) {
      $0.liveActivityEnabled = true
    }
    await store.receive(\.delegate.liveActivityToggled, true)
    #expect(preferences.loadLiveActivityEnabled())
  }

  /// "Show session titles" persists at once and tells the parent (the activity drops or
  /// regains its headline title through `AppFeature`'s edge); the main toggle is untouched.
  @Test func showSessionTitlesTogglePersistsAndBubbles() async {
    let preferences = PreferencesClient.inMemory()
    let store = TestStore(initialState: SettingsFeature.State(connection: connection)) {
      SettingsFeature()
    } withDependencies: {
      $0.preferences = preferences
    }

    await store.send(.liveActivityShowsTitlesToggled(false)) {
      $0.liveActivityShowsTitles = false
    }
    await store.receive(\.delegate.liveActivityShowsTitlesToggled, false)
    #expect(preferences.loadLiveActivityShowsTitles() == false)
    #expect(preferences.loadLiveActivityEnabled())

    await store.send(.liveActivityShowsTitlesToggled(true)) {
      $0.liveActivityShowsTitles = true
    }
    await store.receive(\.delegate.liveActivityShowsTitlesToggled, true)
    #expect(preferences.loadLiveActivityShowsTitles())
  }

  /// `.task` reads whether iOS allows Live Activities (the footer's "turned off in iOS
  /// Settings" note), synchronously like the bundle facts.
  @Test func taskReadsWhetherIOSAllowsLiveActivities() async {
    for allowed in [false, true] {
      let store = TestStore(
        initialState: SettingsFeature.State(
          connection: connection, liveActivitiesAllowedBySystem: !allowed
        )
      ) {
        SettingsFeature()
      } withDependencies: {
        $0.liveActivity.areActivitiesEnabled = { allowed }
        $0.hermesREST.status = { @Sendable _ in ServerStatus() }
        $0.hermesREST.validateConnection = { @Sendable _ in }
        $0.push = PushClient.inMemory(granted: false, status: .notDetermined).client
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.task) {
        $0.liveActivitiesAllowedBySystem = allowed
      }
    }
  }
}
