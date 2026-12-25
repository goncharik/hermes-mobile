import ComposableArchitecture
import Foundation

/// The Settings tab, in five groups: Servers, App, Notifications, Feedback, About.
/// Everything about one server is on its page (`ServerPageFeature`); this screen keeps the
/// device-wide rows. The rows push through `path` (`SettingsPath`: a server's page, App Icon,
/// Diagnostics, Acknowledgements). The live debug log lives in `DiagnosticsFeature`, subscribed
/// only while that screen is on screen.
///
/// A page's own delegates go up as `.server`, with the connection of that page. "+ Add server"
/// presents the onboarding's Server and Sign in steps as a sheet (`addServer`); nothing is stored
/// before a sign-in worked, and `AppFeature` clears what an abandoned one left.
@Reducer
public struct SettingsFeature {
  @ObservableState
  public struct State: Equatable {
    /// The connection of the server the app runs, as the session list last gave it.
    public var connection: ServerConnection
    /// The added servers, in list order. An open page is the source of its own row
    /// (`mirrorOpenPages`).
    public var servers: IdentifiedArrayOf<SettingsServer>
    /// The sub-screens pushed from the Form (rendered by `SettingsView`'s `NavigationStack`).
    public var path: StackState<SettingsPath.State>
    /// Build + device facts (version row, feedback links), read on appearance.
    public var bundleInfo: BundleInfo?
    /// The icons this build can switch between, read on appearance (labels the App Icon row
    /// and seeds the picker).
    public var appIconCatalog: AppIconCatalog
    /// The current `alternateIconName`; `nil` is the build's primary icon.
    public var selectedAppIcon: String?
    /// The "Notify me about approvals" toggle, reflecting the OS authorization status:
    /// `true` when notifications are authorized (or provisional), `false` otherwise. Read
    /// on appearance from `PushClient.authorizationStatus()`; turning it ON triggers the
    /// contextual permission prompt.
    public var notificationsEnabled: Bool
    /// `true` when notifications were denied at the OS level — the view shows guidance to
    /// enable them in iOS Settings (opening the URL is a thin view concern). Set when the
    /// authorization request is declined or status reads `.denied`.
    public var notificationsDenied: Bool
    /// The session list's default trailing-swipe action, edited via the picker below and
    /// persisted immediately (seeded from the list's current value when presenting).
    public var defaultSwipeAction: SessionSwipeAction
    /// The "Live Activity" toggle (#138), seeded from `PreferencesClient` when presenting;
    /// flipping it persists at once and tells `AppFeature` (off ends the activity).
    public var liveActivityEnabled: Bool
    /// The nested "Show session titles" toggle (shown only while `liveActivityEnabled`);
    /// off omits the headline title from the activity content.
    public var liveActivityShowsTitles: Bool
    /// Whether iOS lets the app show Live Activities (the per-app switch in iOS Settings),
    /// read on appearance. `false` turns the Live Activity footer into an "off in iOS
    /// Settings" note; the toggle stays usable (the pref is kept for when iOS allows them).
    public var liveActivitiesAllowedBySystem: Bool
    /// The "+ Add server" sheet.
    @Presents public var addServer: ConnectionFeature.State?

    /// `servers` is the stored list. `pushAvailable`, `deleteSupported` and `agentVersion` are
    /// facts of the server the app runs, the one of `connection`.
    public init(
      connection: ServerConnection,
      servers: [Server] = [],
      pushAvailable: Bool = true,
      notificationsEnabled: Bool = false,
      notificationsDenied: Bool = false,
      defaultSwipeAction: SessionSwipeAction = .default,
      deleteSupported: Bool = true,
      liveActivityEnabled: Bool = true,
      liveActivityShowsTitles: Bool = true,
      liveActivitiesAllowedBySystem: Bool = true,
      agentVersion: String? = nil,
      bundleInfo: BundleInfo? = nil,
      appIconCatalog: AppIconCatalog = .empty,
      selectedAppIcon: String? = nil,
      path: StackState<SettingsPath.State> = .init()
    ) {
      self.connection = connection
      var listed = servers
      if !listed.contains(where: { $0.id == connection.serverID }) {
        listed.insert(
          Server(id: connection.serverID, address: connection.baseURL.absoluteString), at: 0
        )
      }
      self.servers = IdentifiedArray(
        listed.compactMap { server in
          guard server.id != connection.serverID else {
            return SettingsServer(
              server: server, connection: connection, agentVersion: agentVersion,
              deleteSupported: deleteSupported, pushAvailable: pushAvailable
            )
          }
          // An address is parsed before it is listed, so this drops nothing.
          guard let url = parseServerURL(server.address) else { return nil }
          return SettingsServer(
            server: server,
            connection: ServerConnection(serverID: server.id, baseURL: url, auth: .token("")),
            isRunning: false
          )
        },
        uniquingIDsWith: { first, _ in first }
      )
      self.path = path
      self.bundleInfo = bundleInfo
      self.appIconCatalog = appIconCatalog
      self.selectedAppIcon = selectedAppIcon
      self.notificationsEnabled = notificationsEnabled
      self.notificationsDenied = notificationsDenied
      self.defaultSwipeAction = defaultSwipeAction
      self.liveActivityEnabled = liveActivityEnabled
      self.liveActivityShowsTitles = liveActivityShowsTitles
      self.liveActivitiesAllowedBySystem = liveActivitiesAllowedBySystem
    }

    /// The swipe-action picker is offered while an added server can delete sessions; otherwise
    /// Archive is the only action and the choice would be meaningless.
    public var offersSwipeActionPicker: Bool { servers.contains(where: \.deleteSupported) }

    /// The current icon for the App Icon row (label + preview thumbnail); `nil` until the
    /// catalog loads (or for an unknown name).
    public var selectedAppIconOption: AppIconOption? {
      appIconCatalog.option(for: selectedAppIcon)
    }

    /// The App Icon row value; see `selectedAppIconOption`.
    public var selectedAppIconLabel: String? { selectedAppIconOption?.label }

    /// The About version row, e.g. `"Version 1.0 (79)"`; `nil` until bundle info loads.
    public var versionLabel: String? {
      bundleInfo.map { "Version \($0.versionAndBuild)" }
    }

    /// The Feedback "Report a bug" link: a new issue prefilled with the build facts. Until
    /// bundle info loads (it's a synchronous read on `.task`, so only the first frame) the row
    /// falls back to the issue list rather than an issue missing its environment block.
    public var reportBugURL: URL {
      bundleInfo.map(FeedbackLinks.reportBug) ?? FeedbackLinks.allIssues
    }

    /// The Feedback "Request a feature" link; same fallback as `reportBugURL`.
    public var requestFeatureURL: URL {
      bundleInfo.map(FeedbackLinks.requestFeature) ?? FeedbackLinks.allIssues
    }

    /// Follow what the session list knows about its server while the tab stays open. The
    /// connection is taken only when the list's own changed: a page's edit reaches the list a
    /// step later, by delegate. The app runs another server once the first one is removed.
    mutating func syncRunningServer(_ connection: ServerConnection) {
      let id = connection.serverID
      guard self.connection != connection else { return }
      self.connection = connection
      servers[id: id]?.connection = connection
      updatePages(of: id) { $0.adopt(connection) }
      for server in servers.ids { follow(server) { $0.isRunning = server == id } }
    }

    /// The list's verdicts on what a server supports.
    mutating func syncCapabilities(
      of server: ServerID, deleteSupported: Bool, pushAvailable: Bool
    ) {
      follow(server) {
        $0.deleteSupported = deleteSupported
        $0.pushAvailable = pushAvailable
      }
    }

    /// A server was removed: its row goes, and its page with everything pushed over it.
    mutating func removeServer(_ id: ServerID) {
      servers.remove(id: id)
      if let page = path.ids.first(where: { path[id: $0, case: \.server]?.info.id == id }) {
        path.pop(from: page)
      }
    }

    /// Change a server's facts in its row and on its open page.
    private mutating func follow(_ id: ServerID, _ change: (inout SettingsServer) -> Void) {
      guard var row = servers[id: id] else { return }
      change(&row)
      guard row != servers[id: id] else { return }
      servers[id: id] = row
      updatePages(of: id) { change(&$0.info) }
    }

    /// The servers an open page's Add profile screen offers.
    mutating func syncAddProfileServers(
      _ offered: IdentifiedArrayOf<AddProfileFeature.ServerOption>
    ) {
      for id in path.ids {
        guard var page = path[id: id, case: \.server],
          page.addProfileServers != offered || page.hasOtherServers != (servers.count > 1)
        else { continue }
        page.addProfileServers = offered
        page.hasOtherServers = servers.count > 1
        path[id: id, case: \.server] = page
      }
    }

    /// Run `update` on the open page of a server. Returns whether there is one.
    @discardableResult
    mutating func updatePages(
      of server: ServerID, _ update: (inout ServerPageFeature.State) -> Void
    ) -> Bool {
      var found = false
      for id in path.ids {
        guard var page = path[id: id, case: \.server], page.info.id == server else { continue }
        update(&page)
        path[id: id, case: \.server] = page
        found = true
      }
      return found
    }

    /// An open page changes its server's facts (name, sign-in, problem, version): copy them to
    /// the row, and the version to a Diagnostics screen pushed before it landed.
    mutating func mirrorOpenPages() {
      for id in path.ids {
        if let info = path[id: id, case: \.server]?.info, servers[id: info.id] != info {
          servers[id: info.id] = info
        }
        let version = agentVersion
        if let diagnostics = path[id: id, case: \.diagnostics], diagnostics.agentVersion != version {
          path[id: id, case: \.diagnostics]?.agentVersion = version
        }
      }
    }

    /// The version of the agent the app runs, for the diagnostics report.
    public var agentVersion: String? { servers[id: connection.serverID]?.agentVersion }
  }

  public enum Action {
    case task
    /// One server answered on appearance: the status under its name, and its version.
    case serverChecked(ServerID, ServerCheck)
    /// A server's row — pushes its page.
    case serverRowTapped(ServerID)
    /// The current `alternateIconName`, read on appearance; `nil` is the primary icon.
    case currentAppIconLoaded(String?)
    /// The "App Icon" row — pushes the picker.
    case appIconRowTapped
    /// The "Diagnostics" row — pushes the log + copy-report screen.
    case diagnosticsRowTapped
    /// The "Acknowledgements" row — pushes the open-source list.
    case acknowledgementsRowTapped
    case path(StackActionOf<SettingsPath>)
    /// "+ Add server", the last row of the Servers section: opens the sheet.
    case addServerTapped
    case addServer(PresentationAction<ConnectionFeature.Action>)
    /// The current OS authorization status, read on appearance (drives the toggle).
    case authorizationStatusLoaded(PushAuthorizationStatus)
    /// User flipped the "Notify me about approvals" toggle.
    case notificationsToggled(Bool)
    /// Result of the contextual permission prompt (`true` ⇒ granted).
    case authorizationResult(Bool)
    /// User picked a different default swipe action for session rows.
    case defaultSwipeActionChanged(SessionSwipeAction)
    /// User flipped the "Live Activity" toggle (#138).
    case liveActivityToggled(Bool)
    /// User flipped the nested "Show session titles" toggle (#138).
    case liveActivityShowsTitlesToggled(Bool)
    case delegate(Delegate)

    @CasePathable
    public enum Delegate {
      /// A server was added: signed in, stored and listed.
      case serverAdded(ServerConnection)
      /// Something on a server's page, with that page's connection.
      case server(ServerConnection, ServerPageFeature.Action.Delegate)
      /// The default swipe action changed — the session list mirrors it immediately so the
      /// rows are right the moment the tab is left.
      case defaultSwipeActionChanged(SessionSwipeAction)
      /// The Live Activity toggle changed (already persisted) — `AppFeature` ends the
      /// activity on off and starts one on on when agents are active.
      case liveActivityToggled(Bool)
      /// The show-titles toggle changed (already persisted) — `AppFeature` updates the
      /// activity through its `agentStatus` edge.
      case liveActivityShowsTitlesToggled(Bool)
    }
  }

  @Dependency(\.appIcon) var appIcon
  @Dependency(\.bundleInfo) var bundleInfo
  @Dependency(\.keychain) var keychain
  @Dependency(\.liveActivity) var liveActivity
  @Dependency(\.preferences) var preferences
  @Dependency(\.debugLog) var debugLog
  @Dependency(\.hermesREST) var rest
  @Dependency(\.push) var push
  @Dependency(\.bearerTokens) var bearerTokens
  @Dependency(\.continuousClock) var clock

  public init() {}

  public var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .task:
        // Synchronous facts: bundle/device info and the bundle-derived icon catalog.
        state.bundleInfo = bundleInfo.info()
        state.appIconCatalog = appIcon.catalog()
        state.liveActivitiesAllowedBySystem = liveActivity.areActivitiesEnabled()
        // The tab is seeded with the running server's sign-in only.
        for id in state.servers.ids {
          state.servers[id: id]?.readSignIn(keychain: keychain, bearerTokens: bearerTokens)
        }
        return .merge(
          .merge(state.servers.filter { !$0.signInUnreadable }.map { check($0.connection) }),
          .run { [appIcon] send in
            await send(.currentAppIconLoaded(appIcon.current()))
          },
          // Reflect the real OS authorization status in the toggle on appearance.
          .run { [push] send in
            await send(.authorizationStatusLoaded(push.authorizationStatus()))
          }
        )

      case let .serverChecked(id, check):
        state.servers[id: id]?.problem = check.problem
        state.servers[id: id]?.agentVersion = check.agentVersion
        return .none

      case let .serverRowTapped(id):
        guard let server = state.servers[id: id] else { return .none }
        state.path.append(
          .server(
            ServerPageFeature.State(
              info: server,
              profilesSupported: preferences.knowsProfiles(of: id)
            )
          )
        )
        return .none

      case .addServerTapped:
        state.addServer = ConnectionFeature.State(adding: preferences.loadServers())
        return .none

      case let .addServer(.presented(.delegate(.connected(connection)))):
        // The Sign in step stored the sign-in and listed the server, after the others.
        state.addServer = nil
        guard let server = preferences.loadServers().first(where: { $0.id == connection.serverID })
        else { return .none }
        state.servers.updateOrAppend(
          SettingsServer(server: server, connection: connection, isRunning: false)
        )
        return .merge(check(connection), .send(.delegate(.serverAdded(connection))))

      case .addServer:
        return .none

      case let .authorizationStatusLoaded(status):
        switch status {
        case .authorized, .provisional:
          state.notificationsEnabled = true
          state.notificationsDenied = false
        case .denied:
          state.notificationsEnabled = false
          state.notificationsDenied = true
        case .notDetermined:
          state.notificationsEnabled = false
          state.notificationsDenied = false
        }
        return .none

      case let .notificationsToggled(isOn):
        guard isOn else {
          // Turning OFF in-app can't revoke OS permission (only iOS Settings can); just
          // reflect the user's intent on the toggle.
          state.notificationsEnabled = false
          return .none
        }
        // Turning ON: trigger the contextual permission prompt. The result decides whether
        // the toggle stays on (granted → register) or flips back with denial guidance.
        return .run { [push] send in
          await send(.authorizationResult(push.requestAuthorization()))
        }

      case let .authorizationResult(granted):
        if granted {
          state.notificationsEnabled = true
          state.notificationsDenied = false
          // Granted → ensure this device is registered with every server it is signed in to (reuse
          // the C4 register path: obtain a device token within a bounded wait, then register it).
          // Best-effort.
          let connections = state.servers.map(\.connection).filter { $0.auth != .token("") }
          return .run { [rest, push, preferences, clock] _ in
            _ = await ensurePushRegistered(
              rest: rest, push: push, preferences: preferences,
              connections: connections, clock: clock
            )
          }
        } else {
          state.notificationsEnabled = false
          state.notificationsDenied = true
          return .none
        }

      case let .defaultSwipeActionChanged(action):
        state.defaultSwipeAction = action
        preferences.saveDefaultSessionSwipeAction(action)
        // Bubble up so the session list reflects the new default immediately on dismissal.
        return .send(.delegate(.defaultSwipeActionChanged(action)))

      case let .liveActivityToggled(enabled):
        state.liveActivityEnabled = enabled
        preferences.saveLiveActivityEnabled(enabled)
        return .send(.delegate(.liveActivityToggled(enabled)))

      case let .liveActivityShowsTitlesToggled(shows):
        state.liveActivityShowsTitles = shows
        preferences.saveLiveActivityShowsTitles(shows)
        return .send(.delegate(.liveActivityShowsTitlesToggled(shows)))

      case let .currentAppIconLoaded(name):
        state.selectedAppIcon = name
        return .none

      case .appIconRowTapped:
        state.path.append(
          .appIcon(
            AppIconPickerFeature.State(
              catalog: state.appIconCatalog,
              selected: state.selectedAppIcon
            )
          )
        )
        return .none

      case .diagnosticsRowTapped:
        state.path.append(
          .diagnostics(
            DiagnosticsFeature.State(
              serverURL: state.connection.baseURL,
              authLabel: state.connection.auth.settingsLabel,
              agentVersion: state.agentVersion
            )
          )
        )
        return .none

      case .acknowledgementsRowTapped:
        state.path.append(.acknowledgements(AcknowledgementsFeature.State()))
        return .none

      case let .path(.element(id: _, action: .appIcon(.delegate(.iconChanged(name))))):
        state.selectedAppIcon = name
        return .none

      case let .path(.popFrom(id)):
        // Popping the picker cancels its effects, so a change still in flight never reports
        // back; re-read what iOS has instead. (Runs before the stack removes the element.)
        guard
          state.path.ids.drop(while: { $0 != id })
            .contains(where: { state.path[id: $0]?.is(\.appIcon) == true })
        else { return .none }
        return .run { [appIcon] send in
          await send(.currentAppIconLoaded(appIcon.current()))
        }

      case let .path(.element(id: id, action: .server(.delegate(delegate)))):
        guard let page = state.path[id: id, case: \.server] else { return .none }
        return .send(.delegate(.server(page.info.connection, delegate)))

      case .path:
        return .none

      case .delegate:
        return .none
      }
    }
    .forEach(\.path, action: \.path) {
      SettingsPath.body
    }
    .ifLet(\.$addServer, action: \.addServer) {
      ConnectionFeature()
    }
    Reduce { state, _ in
      state.mirrorOpenPages()
      return .none
    }
  }

  private func check(_ connection: ServerConnection) -> Effect<Action> {
    .run { [rest, debugLog] send in
      let check = await checkServer(connection, rest: rest, debugLog: debugLog)
      await send(.serverChecked(connection.serverID, check))
    }
  }
}

/// Seconds to wait for a fresh device token before falling back to the persisted one. A
/// token may never arrive (no entitlement / offline / simulator), so the wait MUST be bounded
/// — otherwise `testPushStatus` would stay `.sending` forever.
private let pushTokenWaitSeconds: UInt64 = 5

/// Ensure this device is registered with the push plugin of each server — mirrors the C4
/// `SessionListFeature` register path (obtain a device token, `registerPush` it threading the
/// compile-time APNs env + app version). The app never signs pushes (the plugin signs with a
/// shared secret), so there is nothing to persist on success.
///
/// Shared by the toggle-grant and a server page's "send test notification" paths. The wait for a device token
/// is **bounded** (`pushTokenWaitSeconds`): the first emitted token wins, but if none arrives
/// in time we fall back to the last persisted token. Returns `true` when registration
/// succeeded on all of them, so the caller can surface a failure instead of hanging.
@Sendable
func ensurePushRegistered(
  rest: HermesRESTClient,
  push: PushClient,
  preferences: PreferencesClient,
  connections: [ServerConnection],
  clock: any Clock<Duration>
) async -> Bool {
  // Race the live token stream against a timeout; fall back to the persisted token.
  let token: String? = await withTaskGroup(of: String?.self) { group in
    group.addTask {
      for await token in push.register() { return token }
      return nil
    }
    group.addTask {
      try? await clock.sleep(for: .seconds(pushTokenWaitSeconds))
      return nil
    }
    let first = await group.next() ?? nil
    group.cancelAll()
    return first
  } ?? preferences.loadPushDeviceToken()

  guard let token else { return false }
  preferences.savePushDeviceToken(token)
  return await withTaskGroup(of: Bool.self) { group in
    for connection in connections {
      group.addTask {
        do {
          try await rest.registerPush(connection, token, PushClient.apnsEnv, push.appVersion())
          return true
        } catch {
          return false
        }
      }
    }
    return await group.reduce(true) { $0 && $1 }
  }
}
