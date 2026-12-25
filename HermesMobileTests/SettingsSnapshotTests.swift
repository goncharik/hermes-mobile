import ComposableArchitecture
import HermesKit
import SnapshotTesting
import SwiftUI
import XCTest

@testable import HermesMobile

final class SettingsSnapshotTests: SnapshotTestCase {
  /// The five-group Form runs well past one phone screen; every Form fixture renders at this
  /// height so the whole Form is in frame and the groups below the fold
  /// (Feedback, About) are proven too, not just the Servers block.
  private let formHeight: CGFloat = 1_800
  /// The same for one server's page.
  private let pageHeight: CGFloat = 1_100

  /// Named, as after the user typed a name on its page.
  private let homeServer = Server(
    id: ServerID(rawValue: "server-1"), name: "Home", address: "http://mac.tailnet:9119"
  )

  private var homeConnection: ServerConnection {
    ServerConnection(
      serverID: homeServer.id, baseURL: connection.baseURL, auth: connection.auth
    )
  }

  /// A fully loaded Settings with one server: the post-`.task` facts (bundle info, icon
  /// catalog, agent version) are SEEDED, because the fixtures swallow `.task` (see `ignoring`).
  private func loadedState(
    servers: [Server]? = nil,
    notificationsEnabled: Bool = false,
    deleteSupported: Bool = true
  ) -> SettingsFeature.State {
    SettingsFeature.State(
      connection: homeConnection,
      servers: servers ?? [homeServer],
      notificationsEnabled: notificationsEnabled,
      deleteSupported: deleteSupported,
      agentVersion: "0.12.0",
      bundleInfo: .test,
      appIconCatalog: .testCatalog,
      selectedAppIcon: nil
    )
  }

  private func settingsView(_ state: SettingsFeature.State) -> some View {
    SettingsView(
      store: Store(initialState: state) { SettingsFeature().ignoring(\.task) }
    )
  }

  /// One server's page, loaded the same way.
  private func pageState(
    auth: AuthSession? = nil,
    problem: ServerProblem? = nil,
    pushAvailable: Bool = true,
    pushPlugin: PushPluginInfo? = PushPluginInfo(
      status: .ready, version: PushSetup.minimumPluginVersion, canUpdateGit: true
    ),
    pluginUpdate: ServerPageFeature.State.PluginUpdateStatus = .idle,
    testPushStatus: ServerPageFeature.State.TestPushStatus = .idle,
    profiles: [Profile] = []
  ) -> ServerPageFeature.State {
    var connection = homeConnection
    if let auth { connection.auth = auth }
    return ServerPageFeature.State(
      info: SettingsServer(
        server: homeServer, connection: connection, problem: problem, agentVersion: "0.12.0",
        pushAvailable: pushAvailable
      ),
      pushPlugin: pushPlugin,
      pluginUpdate: pluginUpdate,
      testPushStatus: testPushStatus,
      profiles: IdentifiedArray(uniqueElements: profiles),
      profilesSupported: !profiles.isEmpty
    )
  }

  private func pageView(_ state: ServerPageFeature.State) -> some View {
    NavigationStack {
      ServerPageView(
        store: Store(initialState: state) { ServerPageFeature().ignoring(\.task) }
      )
    }
  }

  private let cookieAuth = AuthSession.cookie(
    CookieSession(cookies: [], username: "alice", provider: "basic")
  )
  private let bearerAuth = AuthSession.bearer(
    BearerSession(
      accessToken: "at", refreshToken: "rt", expiresAt: 1, provider: "nous", userID: "user-42"
    )
  )

  // MARK: Servers (#63)

  /// The main screen with one server: its name in the Servers section, no status under it.
  func testServersSection_oneServer_dark() {
    assertSnapshot(of: settingsView(loadedState()), as: deviceImage(height: formHeight))
  }

  func testServersSection_oneServer_light() {
    assertSnapshot(
      of: settingsView(loadedState()), as: deviceImage(appearance: .light, height: formHeight)
    )
  }

  /// Two servers in list order: the second has no name, so its address stands there, and a
  /// problem with its status below.
  private var twoServersState: SettingsFeature.State {
    let other = Server(id: ServerID(rawValue: "server-2"), address: "http://studio.tailnet:9119")
    var state = loadedState(servers: [homeServer, other])
    state.servers[id: other.id]?.problem = .needsSignIn
    return state
  }

  func testServersSection_twoServersProblem_dark() {
    assertSnapshot(of: settingsView(twoServersState), as: deviceImage())
  }

  func testServersSection_twoServersProblem_light() {
    assertSnapshot(of: settingsView(twoServersState), as: deviceImage(appearance: .light))
  }

  /// "Add server" ends the section, under every server.
  private var addServerState: SettingsFeature.State {
    loadedState(servers: [
      homeServer,
      Server(id: ServerID(rawValue: "server-2"), name: "Work", address: "http://work.tailnet:9119"),
    ])
  }

  func testServersSection_addServer_dark() {
    assertSnapshot(of: settingsView(addServerState), as: deviceImage())
  }

  func testServersSection_addServer_light() {
    assertSnapshot(of: settingsView(addServerState), as: deviceImage(appearance: .light))
  }

  // MARK: The page of a server

  /// The page ends with Remove server and what it does.
  func testServerPage_removeServer_dark() {
    assertSnapshot(
      of: pageView(pageState(auth: cookieAuth)), as: deviceImage(height: pageHeight)
    )
  }

  func testServerPage_removeServer_light() {
    assertSnapshot(
      of: pageView(pageState(auth: cookieAuth)),
      as: deviceImage(appearance: .light, height: pageHeight)
    )
  }

  /// Token regime: the re-paste field with its Save button, and no Profiles section on an
  /// agent without the profiles API.
  func testServerPage_token_dark() {
    assertSnapshot(of: pageView(pageState()), as: deviceImage(height: pageHeight))
  }

  func testServerPage_token_light() {
    assertSnapshot(
      of: pageView(pageState()), as: deviceImage(appearance: .light, height: pageHeight)
    )
  }

  private var passwordProfilesState: ServerPageFeature.State {
    pageState(
      auth: cookieAuth,
      profiles: [Profile(name: "default", isDefault: true), Profile(name: "work")]
    )
  }

  /// Password (cookie) regime: "Password · alice" and NO token field. With the profiles API
  /// the list is there; only the custom profile has the edit menu.
  func testServerPage_passwordProfiles_dark() {
    assertSnapshot(of: pageView(passwordProfilesState), as: deviceImage(height: pageHeight))
  }

  func testServerPage_passwordProfiles_light() {
    assertSnapshot(
      of: pageView(passwordProfilesState),
      as: deviceImage(appearance: .light, height: pageHeight)
    )
  }

  /// OAuth (bearer) regime whose sign-in was refused: "nous · user-42", no token field, and
  /// Sign in in place of Reconnect.
  func testServerPage_bearerNeedsSignIn() {
    assertSnapshot(
      of: pageView(pageState(auth: bearerAuth, problem: .needsSignIn)),
      as: deviceImage(height: pageHeight)
    )
  }

  /// Push not available on this server (plugin missing) → "not available" note, no test button.
  func testServerPage_pushUnavailable() {
    assertSnapshot(
      of: pageView(pageState(pushAvailable: false, pushPlugin: nil)),
      as: deviceImage(height: pageHeight)
    )
  }

  /// Test notification just sent → confirmation label.
  func testServerPage_testSent() {
    assertSnapshot(
      of: pageView(pageState(testPushStatus: .sent)), as: deviceImage(height: pageHeight)
    )
  }

  /// An outdated, git-updatable plugin → the update row with the one-tap button.
  func testServerPage_pluginUpdateAvailable() {
    let state = pageState(
      pushPlugin: PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: true)
    )
    assertSnapshot(of: pageView(state), as: deviceImage(height: pageHeight))
  }

  /// After a successful pull — the RESTART notice, which is the whole point of that state.
  func testServerPage_pluginUpdatedNeedsRestart() {
    let state = pageState(
      pushPlugin: PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: true),
      pluginUpdate: .updated
    )
    assertSnapshot(of: pageView(state), as: deviceImage(height: pageHeight))
  }

  /// Outdated but not a git checkout → no button, pointer to the guide instead.
  func testServerPage_pluginUpdateNeedsManualSteps() {
    let state = pageState(
      pushPlugin: PushPluginInfo(status: .ready, version: "0.1.0", canUpdateGit: false)
    )
    assertSnapshot(of: pageView(state), as: deviceImage(height: pageHeight))
  }

  // MARK: The Form's other states

  /// Nothing loaded yet (the first frame before `.task` lands): the About version row is
  /// hidden, and the App Icon row has no value. The server has no name: its address shows.
  func testSettingsView_unloaded() {
    let state = SettingsFeature.State(connection: connection)
    assertSnapshot(of: settingsView(state), as: deviceImage())
  }

  /// No server with `DELETE /api/sessions/{id}` — the "Default swipe action" picker must be
  /// hidden entirely (Archive is the only destructive action, so the choice would be
  /// meaningless). `testServersSection_oneServer_dark` shows it.
  func testSettingsView_deleteUnsupported() {
    assertSnapshot(
      of: settingsView(loadedState(deleteSupported: false)),
      as: deviceImage()
    )
  }

  /// The permission toggle on.
  func testSettingsNotificationsEnabled() {
    assertSnapshot(
      of: settingsView(loadedState(notificationsEnabled: true)),
      as: deviceImage(height: formHeight)
    )
  }

  // MARK: Live Activity (#138)

  /// Live Activity on with titles off: "Show session titles" nested under "Live Activity",
  /// with the Lock Screen / Dynamic Island footer. (Both on — the defaults — is every other
  /// Form fixture, e.g. `testSettingsNotificationsEnabled`.)
  func testSettingsLiveActivityOn() {
    var state = loadedState(notificationsEnabled: true)
    state.liveActivityShowsTitles = false
    assertSnapshot(of: settingsView(state), as: deviceImage(height: formHeight))
  }

  /// Live Activity off: the nested "Show session titles" row is gone.
  func testSettingsLiveActivityOff() {
    var state = loadedState(notificationsEnabled: true)
    state.liveActivityEnabled = false
    assertSnapshot(of: settingsView(state), as: deviceImage(height: formHeight))
  }

  /// iOS has Live Activities turned off for the app: the footer says so (the toggles stay).
  func testSettingsLiveActivityDisabledByIOS() {
    var state = loadedState()
    state.liveActivitiesAllowedBySystem = false
    assertSnapshot(of: settingsView(state), as: deviceImage(height: formHeight))
  }

  // MARK: Push guide

  /// The "how push works" info sheet, plugin NOT installed — the install action.
  func testPushSetupGuideView() {
    let view = PushSetupGuideView(pluginInstalled: false, onAskAgent: {})
    assertSnapshot(of: view, as: deviceImage())
  }

  /// Plugin already installed — the action becomes "update".
  func testPushSetupGuideView_installed() {
    let view = PushSetupGuideView(pluginInstalled: true, onAskAgent: {})
    assertSnapshot(of: view, as: deviceImage())
  }

  // MARK: Acknowledgements

  /// Settings → Acknowledgements: every runtime package with its license and an external-link
  /// arrow. (The gateway log moved under Diagnostics — `DiagnosticsSnapshotTests`.)
  func testAcknowledgementsView() {
    assertSnapshot(of: NavigationStack { AcknowledgementsView() }, as: deviceImage())
  }

  func testAcknowledgementsView_light() {
    assertSnapshot(
      of: NavigationStack { AcknowledgementsView() },
      as: deviceImage(appearance: .light)
    )
  }
}
