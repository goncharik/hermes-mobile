import ComposableArchitecture
import Foundation

/// Lists the sessions of every added server and profile (#63) and supports full-text search.
/// Every server and profile loads by itself (`SessionScope`); the two pills (`State.filter`)
/// narrow what is shown on the phone. Everything a row does goes to the row's own server and
/// profile, which its `ChatID` names. Rules: `docs/features/session-list.md`.
@Reducer
public struct SessionListFeature {
  public struct PinMutation: Equatable, Sendable {
    public var pinned: Bool
    public var previousIndex: Int?
    public var profileName: String

    public init(pinned: Bool, previousIndex: Int?, profileName: String) {
      self.pinned = pinned
      self.previousIndex = previousIndex
      self.profileName = profileName
    }
  }

  /// A profile rename the server has not answered yet: the entry under its old name and its
  /// place in the list.
  public struct PendingProfileRename: Equatable, Identifiable, Sendable {
    public var profile: Profile
    public var index: Int
    public var id: String { profile.id }

    public init(profile: Profile, index: Int) {
      self.profile = profile
      self.index = index
    }
  }

  @ObservableState
  public struct State: Equatable {
    /// The added servers, in list order, with what each one supports and what is wrong with it.
    /// The one the app runs is always in it.
    public var servers: IdentifiedArrayOf<ListServer>
    /// The server the app runs (the first listed one). Moves on when that one is removed.
    public private(set) var runningServerID: ServerID
    /// The choice of the two pills (persisted). It narrows what is shown and what a search asks,
    /// never what is loaded: the widgets and the badge need every server and profile.
    public var filter: SessionFilter
    /// The rows of every server and profile, or the results of the running search. What is on
    /// screen is `visibleSessions`.
    public var sessions: IdentifiedArrayOf<Session>
    /// The rows of the list itself, which a search does not touch — the source of the widgets /
    /// Live Activity projection (`AgentStatusProjection`), and what closing a search brings
    /// back. `nil` until the first server answered: that is the "a cached guess never starts
    /// anything" gate. A server that fails keeps the rows it has here until the app restarts.
    public var statusSessions: IdentifiedArrayOf<Session>?
    public var searchQuery: String
    /// The servers and profiles asked and not answered yet.
    public var pendingScopes: Set<SessionScope> = []
    /// A refused change (archive, rename, pin, …). A server that can't be loaded has its own
    /// line (`serverNotices`).
    public var loadError: String?
    /// A chat a push or a link asked for that is not loaded: the servers are being asked, or none
    /// has it. `AppFeature` runs the lookup and owns this; the user can only hide the message.
    public var chatLookup: ChatLookupStatus?
    /// Reference "now" for relative row timestamps AND the date-section buckets; set from
    /// the date dependency on load (and so on every poll) so the value is controllable
    /// (deterministic snapshots/tests) and the headers re-bucket on the poll cadence.
    public var now: Date
    /// The calendar `dateSections` buckets with (time zone + first weekday). Captured from
    /// `@Dependency(\.sessionListCalendar)` on load alongside `now`, so TestStore and
    /// snapshots pin it through the dependency / init instead of the device's calendar.
    public var calendar: Calendar
    /// Last-seen message count per chat (persisted per server) — drives the unread indicator.
    public var seenCounts: [ChatID: Int]
    /// Pinned chats, order = display order in the top "Pinned" section. Which chats are pinned is
    /// synced with their own server; the order across servers is the phone's.
    /// A pin stored before chats carried a profile takes the exact id of its row when that row
    /// loads (`resolveStoredProfiles`).
    public var pinnedIDs: [ChatID]
    /// Profile pin writes in flight, guarding duplicate pin changes for the same ID.
    public var pinMutations: [ChatID: PinMutation] = [:]
    /// Ids whose archive PATCH is currently IN FLIGHT. Transient: an id is added when its
    /// PATCH starts and removed on BOTH success and failure. While an id is here, a list/search
    /// response that lands during the in-flight window filters it out (suppressing a stale row),
    /// and the poll skips its server and profile. On success the in-flight fetch is cancelled so no stale response can
    /// land after the id is cleared; future authoritative fetches exclude archived sessions
    /// server-side (`archived=exclude`), so no permanent filter is needed.
    public var archivingIDs: Set<ChatID>
    /// Ids whose `DELETE /api/sessions/{id}` is currently IN FLIGHT. Same transient
    /// contract as `archivingIDs`: added when the DELETE starts, removed on success and
    /// failure; while an id is here a landing list/search response filters it out and the
    /// poll skips, so a reload can't resurrect the optimistically-removed row.
    public var deletingIDs: Set<ChatID>
    /// The persisted default destructive action for the trailing swipe (Archive/Delete);
    /// loaded with the other prefs. Views must read `effectiveSwipeAction(for:)`, which clamps
    /// this to `.archive` while the row's server lacks the DELETE capability.
    public var defaultSwipeAction: SessionSwipeAction
    /// The bottom bar's selected tab. In-memory only (a launch starts on Sessions); views
    /// read `effectiveTab`, which falls back to Sessions while there is no cron content (or,
    /// for Settings, no seeded `settings` state).
    public var selectedTab: SessionListTab
    /// Whether the Sessions tab's search field is open — opened from the toolbar's search
    /// button, it replaces the nav bar row; closing clears the query.
    public var isSearchPresented: Bool
    /// Ids whose rename PATCH is currently IN FLIGHT. Transient: added when the PATCH starts,
    /// removed on success/failure. The poll skips their servers and profiles (like
    /// `archivingIDs`) so a fetch landing mid-PATCH can't clobber the optimistic title with the
    /// server's old one.
    public var renamingInFlightIDs: Set<ChatID>
    /// Session currently being renamed (drives the rename alert's presentation); nil = no alert.
    public var renamingID: Session.ID?
    /// The editable title text bound to the rename alert's `TextField`.
    public var renameDraft: String
    /// The inline push card at the top of the Sessions tab, or `nil` for none. Set by
    /// `setupPush`'s verdicts: a server's plugin is ready but notification permission was never
    /// asked → `.enableNotifications`; a server's plugin is not ready → `.installPlugin`, about
    /// `pushInstallServer` — each only while the prompt isn't snoozed. Every card button clears
    /// it. The system permission prompt fires only from the card's Turn on button, never on list
    /// appearance.
    public var pushCard: SessionListFeature.PushCard?
    /// How far the one device token is: a server that turns out ready later either registers with
    /// it at once, or waits for it with the others.
    var pushToken: PushToken = .notAsked

    enum PushToken: Equatable {
      case notAsked
      /// The permission was asked, or the token is on its way.
      case requested
      case received(String)
    }
    /// Whether the dismissible tips row (#136) is on: `true` until the user taps Hide, which
    /// persists `onboardingTipsDismissed` (cleared on logout, so the next sign-in shows them
    /// again). Seeded from the pref when the list is built and re-read with the other prefs.
    /// Views read `showsOnboardingTipsRow`, which also hides it while searching / on Cron Jobs.
    public var showsOnboardingTips: Bool
    /// Cron jobs fetched from `GET /api/cron/jobs` of every server that has it. Empty until the
    /// first fetch lands. What the Cron Jobs tab shows is `sortedCronJobs`.
    public var cronJobs: IdentifiedArrayOf<CronJob>
    /// The job whose inline run-peek is expanded — single-open so the section stays
    /// scannable (mirrors the desktop sidebar's peek).
    public var expandedCronJobID: CronJobID?
    /// The expanded job's recent runs, fetched from `GET /api/cron/jobs/{id}/runs` (newest
    /// first, capped to `cronPeekLimit`): session rows (`isCron`, open a chat) plus
    /// script-only `cron_output` rows (plain text). `nil` = not loaded yet (spinner), `[]` =
    /// "No runs yet". One slot for the ONE expanded job — cleared whenever the expansion
    /// changes, so a run list never shows under the wrong job.
    public var expandedCronRuns: [Session]?
    /// The expanded job's FIRST runs load failed ("Couldn't load runs"). A failed refresh
    /// keeps the runs already shown and leaves this false.
    public var expandedCronRunsFailed: Bool
    /// Job ids whose trigger/pause/resume/delete request is IN FLIGHT. Transient double-fire
    /// guard (mirrors `archivingIDs`): added when the request starts, removed on success/failure.
    public var cronActionInFlightIDs: Set<CronJobID>
    /// Non-`nil` while the transient "Session ID copied" toast is showing. Purely transient
    /// confirmation state: raised by a copy, cleared by the timed expiry. It's a counter
    /// rather than a `Bool` so a re-copy while the toast is already up is still an
    /// observable change — that's what re-announces the copy to VoiceOver (a `Bool` would
    /// stay `true` and the announcement would be swallowed).
    public var copiedIDToastToken: Int?
    /// The Settings TAB's state: seeded fresh when the tab is selected and dropped when it is
    /// left (`closeSettingsTab()`), so it carries the old sheet's open/close semantics — a
    /// re-seed on every visit, child effects cancelled on leave.
    @Presents public var settings: SettingsFeature.State?
    @Presents public var archived: ArchivedSessionsFeature.State?
    /// Monotonic count of `archived` sheet presentations, bumped each time the sheet is
    /// (re)presented. The sheet's DELETE round-trips (parent-run — see
    /// `Action.archivedDeleteSucceeded`) capture it at initiation so a late outcome can be
    /// correlated with the presentation that started it: after a dismiss-and-reopen the
    /// same session id can be deleted AGAIN, and re-injecting the FIRST request's outcome
    /// into the new sheet would clear the new operation's guard and resurrect its row —
    /// leaving the second request's real outcome with nowhere to land. A stale-generation
    /// outcome is applied at the list instead (capability verdict / banner), exactly like
    /// an outcome landing after dismissal.
    public var archivedSheetGeneration: Int = 0
    @Presents public var addProfile: AddProfileFeature.State?
    /// Pin writes are single-flight per row, independently of archive/delete.
    public func canChangePin(id: Session.ID) -> Bool {
      sessions[id: id] != nil && pinMutations[id] == nil
    }

    @Presents public var confirmationDialog: ConfirmationDialogState<Action.Dialog>?

    // MARK: Servers and profiles

    /// The connection of the server the app runs. Without a usable sign-in it carries an empty
    /// token: the server's own answer says what is wrong.
    public var connection: ServerConnection {
      get {
        connection(to: runningServerID) ?? ServerConnection(
          serverID: runningServerID, baseURL: URL(string: "http://localhost")!, auth: .token("")
        )
      }
      set { servers[id: runningServerID]?.connection = newValue }
    }

    /// The same for any added server; `nil` when it is not one.
    func connection(to id: ServerID) -> ServerConnection? {
      guard let server = servers[id: id] else { return nil }
      return server.connection ?? parseServerURL(server.server.address).map {
        ServerConnection(serverID: id, baseURL: $0, auth: .token(""))
      }
    }

    /// Read what is stored about every server: whether it has profiles, and its sign-in.
    mutating func readStoredServers(
      preferences: PreferencesClient, keychain: KeychainClient, bearerTokens: BearerTokenStores
    ) {
      for id in servers.ids {
        servers[id: id]?.profilesSupported = preferences.knowsProfiles(of: id)
        servers[id: id]?.readSignIn(keychain: keychain, bearerTokens: bearerTokens)
      }
    }

    /// Take a server's new sign-in.
    mutating func adopt(_ connection: ServerConnection) {
      servers[id: connection.serverID]?.connection = connection
      servers[id: connection.serverID]?.signInProblem = nil
    }

    /// Another user signed in on a server: nothing of the old one's stays. The stored data is the
    /// caller's (`ServerDataCleaner`). What the server supports is asked again.
    mutating func resetServer(_ connection: ServerConnection) {
      let id = connection.serverID
      guard let server = servers[id: id]?.server else { return }
      forgetRows(of: id)
      servers[id: id] = ListServer(server: server, connection: connection)
      dropGoneScopes()
    }

    /// A server was removed: forget everything of it. What is stored is the caller's
    /// (`ServerDataCleaner`); the requests under way and the push card are `Action.serverRemoved`'s.
    mutating func removeServer(_ id: ServerID) {
      guard servers.count > 1, servers.remove(id: id) != nil else { return }
      if runningServerID == id, let first = servers.first { runningServerID = first.id }
      forgetRows(of: id)
      dropGoneScopes()
      for ids in [\Self.archivingIDs, \.deletingIDs, \.renamingInFlightIDs] {
        self[keyPath: ids] = self[keyPath: ids].filter { $0.serverID != id }
      }
      cronActionInFlightIDs = cronActionInFlightIDs.filter { $0.serverID != id }
      if renamingID?.serverID == id {
        renamingID = nil
        renameDraft = ""
      }
      settings?.removeServer(id)
    }

    private mutating func forgetRows(of id: ServerID) {
      sessions.removeAll { $0.id.serverID == id }
      statusSessions?.removeAll { $0.id.serverID == id }
      cronJobs.removeAll { $0.id.serverID == id }
      if expandedCronJobID?.serverID == id {
        expandedCronJobID = nil
        expandedCronRuns = nil
        expandedCronRunsFailed = false
      }
      pinnedIDs.removeAll { $0.serverID == id }
      seenCounts = seenCounts.filter { $0.key.serverID != id }
      pinMutations = pinMutations.filter { $0.key.serverID != id }
    }

    /// Whether a push can come from any server. One that never said it has no plugin counts.
    var isPushAvailable: Bool { servers.contains(where: \.pushAvailable) }

    /// The server the install card is about: the first one without a ready push plugin.
    public var pushInstallServer: ListServer? { servers.first { !$0.pushAvailable } }

    /// The name the install card gives it; `nil` with one server, where it goes without saying.
    public var pushInstallServerName: String? {
      servers.count > 1 ? pushInstallServer?.server.shortName : nil
    }

    /// The servers the Add profile screen offers: those known to have profiles.
    var addProfileServers: IdentifiedArrayOf<AddProfileFeature.ServerOption> {
      IdentifiedArray(uniqueElements: servers.compactMap { server in
        guard server.profilesSupported, let connection = server.connection else { return nil }
        return AddProfileFeature.ServerOption(
          name: server.server.shortName, connection: connection
        )
      })
    }

    /// Whether a load is running. Setting it marks every server and profile as asked, or as
    /// answered.
    public internal(set) var isLoading: Bool {
      get { !pendingScopes.isEmpty }
      set { pendingScopes = newValue ? Set(scopes) : [] }
    }

    /// Everything the list loads.
    public var scopes: [SessionScope] { servers.flatMap(\.scopes) }

    /// The part of it the pills show.
    public var shownScopes: [SessionScope] { scopes.filter(filter.shows) }

    /// The profile a request about a chat or a job of `scope` names.
    func wireProfile(_ scope: SessionScope) -> String? {
      servers[id: scope.serverID]?.wireProfile(scope.profileName)
    }

    /// Whether the row's server can delete sessions. Off for an unknown server.
    public func deleteSupported(for id: Session.ID) -> Bool {
      servers[id: id.serverID]?.deleteSupported ?? false
    }

    /// The destructive action a row's trailing swipe actually offers: the persisted preference,
    /// clamped back to `.archive` while its server lacks the DELETE capability (a stale
    /// `.delete` pref must never surface a dead button).
    public func effectiveSwipeAction(for id: Session.ID) -> SessionSwipeAction {
      deleteSupported(for: id) ? defaultSwipeAction : .archive
    }

    /// What the tips row says a swipe does: the same clamp, while no server can delete.
    public var tipsSwipeAction: SessionSwipeAction {
      servers.contains(where: \.deleteSupported) ? defaultSwipeAction : .archive
    }

    /// The server pill is hidden with one server.
    public var showsServerPill: Bool { servers.count > 1 }

    /// The profile pill shows with one profile too, and hides only when no server has profiles.
    public var showsProfilePill: Bool { servers.contains(where: \.profilesSupported) }

    public var serverPillTitle: String {
      filter.serverID.flatMap { servers[id: $0]?.server.shortName } ?? "All servers"
    }

    public var profilePillTitle: String { filter.profileName ?? "All profiles" }

    public var profileMenu: ProfileFilterMenu {
      ProfileFilterMenu(servers: servers, filter: filter)
    }

    /// One line above the list per server with a problem, whatever the pills show.
    public var serverNotices: [ServerNotice] {
      servers.compactMap { server in
        server.problem.map {
          ServerNotice(
            id: server.id, name: server.server.shortName, problem: $0,
            isRetrying: retryingServerIDs.contains(server.id)
          )
        }
      }
    }

    /// The servers whose Retry was tapped and which have not answered since.
    public var retryingServerIDs: Set<ServerID> = []

    /// Where a card's chat lives: its server and profile with two or more servers; with one,
    /// the profile when that server has more than one.
    public func origin(of scope: SessionScope) -> SessionOrigin {
      guard let server = servers[id: scope.serverID] else { return SessionOrigin() }
      let isOne = servers.count == 1
      return SessionOrigin(
        serverName: isOne ? nil : server.server.shortName,
        profileName: server.profilesSupported && (!isOne || server.profiles.count > 1)
          ? scope.profileName : nil
      )
    }

    /// A cron job row names its server and its profile, each when more than one is shown.
    public func origin(of id: CronJobID) -> SessionOrigin {
      guard let server = servers[id: id.serverID] else { return SessionOrigin() }
      let shown = shownScopes
      return SessionOrigin(
        serverName: Set(shown.map(\.serverID)).count > 1 ? server.server.shortName : nil,
        profileName: shown.count > 1 && server.profilesSupported ? id.profile.name : nil
      )
    }

    /// Follow the stored server list: a new server comes in, a removed one goes with everything
    /// loaded from it, a changed address needs its sign-in read again.
    mutating func syncServers(_ preferences: PreferencesClient) {
      let listed = preferences.loadServers()
      var synced = IdentifiedArrayOf<ListServer>()
      if !listed.contains(where: { $0.id == runningServerID }), let own = servers[id: runningServerID] {
        synced.append(own)
      }
      for server in listed {
        var entry = servers[id: server.id]
          ?? ListServer(server: server, profilesSupported: preferences.knowsProfiles(of: server.id))
        if !Server.isSameAddress(entry.server.address, server.address), server.id != runningServerID {
          entry.connection = nil
        }
        entry.server = server
        synced.updateOrAppend(entry)
      }
      guard synced != servers else { return }
      servers = synced
      dropGoneScopes()
    }

    /// Forget what was loaded from a server or profile that is no longer there. Its rows carry
    /// its name, so nothing would ever replace them.
    mutating func dropGoneScopes() {
      let scopes = Set(scopes)
      func isGone(_ scope: SessionScope) -> Bool { !scopes.contains(scope) }
      if sessions.contains(where: { isGone($0.id.scope) }) {
        sessions.removeAll { isGone($0.id.scope) }
      }
      if statusSessions?.contains(where: { isGone($0.id.scope) }) == true {
        statusSessions?.removeAll { isGone($0.id.scope) }
      }
      // A server without the profiles API lists the jobs of all its profiles at once.
      let unscoped = Set(servers.filter { !$0.profilesSupported }.ids)
      cronJobs.removeAll { isGone($0.id.scope) && !unscoped.contains($0.id.serverID) }
      pendingScopes.formIntersection(scopes)
      for id in servers.ids {
        for name in servers[id: id]?.loadProblems.keys.map({ $0 }) ?? []
        where isGone(SessionScope(serverID: id, profileName: name)) {
          servers[id: id]?.loadProblems[name] = nil
        }
      }
      retryingServerIDs = retryingServerIDs.filter { servers[id: $0] != nil }
      filter = filter.validated(for: servers)
    }

    /// Take a chat out of everything the list holds (archived or deleted).
    mutating func removeRow(_ id: Session.ID) {
      sessions.remove(id: id)
      if statusSessions?[id: id] != nil { statusSessions?.remove(id: id) }
    }

    /// Change a chat's row wherever the list holds it.
    mutating func updateRow(_ id: Session.ID, _ update: (inout Session) -> Void) {
      if var row = sessions[id: id] {
        update(&row)
        if row != sessions[id: id] { sessions[id: id] = row }
      }
      if var row = statusSessions?[id: id] {
        update(&row)
        if row != statusSessions?[id: id] { statusSessions?[id: id] = row }
      }
    }

    /// Whether a push or a link means this chat. What it does not name matches any chat, and so
    /// does a profile on a server without the profiles API: there every call goes without one.
    func isRequested(_ id: ChatID, by request: SessionRequest) -> Bool {
      guard id.sessionID == request.sessionID, request.server == nil || request.server == id.serverID
      else { return false }
      guard let profileName = request.profileName,
        servers[id: id.serverID]?.profilesSupported == true
      else { return true }
      return id.profile == ProfileKey(profileName)
    }

    /// The loaded chat a push or a link means; of several, the one updated last.
    func row(for request: SessionRequest, except stale: ChatID? = nil) -> Session? {
      newest(
        of: (sessions.elements + (statusSessions?.elements ?? []))
          .filter { isRequested($0.id, by: request) && $0.id != stale }
      )
    }

    /// Give the pins and seen counts stored without a profile the exact id of their loaded
    /// row. Returns whether anything changed, so the caller persists it.
    mutating func resolveStoredProfiles() -> Bool {
      let rows = sessions.ids
      let pins = pinnedIDs.resolvingProfiles(from: rows)
      let counts = seenCounts.resolvingProfiles(from: rows)
      guard pins != pinnedIDs || counts != seenCounts else { return false }
      pinnedIDs = pins
      seenCounts = counts
      return true
    }

    /// A renamed profile keeps its chats and jobs: what is keyed by the old name moves to the
    /// new one. The in-flight guards stay as they are — their replies carry the old ids.
    mutating func renameProfileKeys(from old: String, to new: String, on server: ServerID) {
      let oldScope = SessionScope(serverID: server, profileName: old)
      let newScope = SessionScope(serverID: server, profileName: new)
      // A load under the old name is dropped when it lands; the next one asks for the new name.
      pendingScopes.remove(oldScope)
      if filter == SessionFilter(serverID: server, profileName: old) {
        filter = SessionFilter(serverID: server, profileName: new)
      }
      if let problem = servers[id: server]?.loadProblems.removeValue(forKey: old) {
        servers[id: server]?.loadProblems[new] = problem
      }
      if let index = archived?.sources.firstIndex(where: { $0.scope == oldScope }) {
        // A sheet opened during the request took the old name: its Restore and Delete must go
        // out with the new one.
        archived?.sources[index].scope = newScope
        archived?.renameRows { $0.renamingProfile(old, to: new, on: server) }
      }
      func renamed(_ rows: IdentifiedArrayOf<Session>) -> IdentifiedArrayOf<Session> {
        IdentifiedArray(rows.map { row in
          var row = row
          row.id = row.id.renamingProfile(old, to: new, on: server)
          return row
        }, uniquingIDsWith: { first, _ in first })
      }
      sessions = renamed(sessions)
      statusSessions = statusSessions.map(renamed)
      expandedCronRuns = expandedCronRuns.map { renamed(IdentifiedArray($0, uniquingIDsWith: { first, _ in first })).elements }
      renamingID = renamingID?.renamingProfile(old, to: new, on: server)
      pinnedIDs = pinnedIDs.map { $0.renamingProfile(old, to: new, on: server) }
      seenCounts = Dictionary(
        seenCounts.map { ($0.key.renamingProfile(old, to: new, on: server), $0.value) },
        uniquingKeysWith: max
      )
      cronJobs = IdentifiedArray(cronJobs.map { job in
        var job = job
        job.id = job.id.renamingProfile(old, to: new, on: server)
        return job
      }, uniquingIDsWith: { first, _ in first })
      expandedCronJobID = expandedCronJobID?.renamingProfile(old, to: new, on: server)
    }

    /// `connection` is the server the app runs, and `profiles` … `cronJobsSupported` and
    /// `pushAvailable` are its facts. `servers` is the stored list; the sign-ins of the others are read by the first load.
    public init(
      connection: ServerConnection,
      servers: [Server] = [],
      filter: SessionFilter = .all,
      sessions: IdentifiedArrayOf<Session> = [],
      statusSessions: IdentifiedArrayOf<Session>? = nil,
      searchQuery: String = "",
      isLoading: Bool = false,
      loadError: String? = nil,
      now: Date = Date(timeIntervalSince1970: 0),
      calendar: Calendar = .autoupdatingCurrent,
      seenCounts: [ChatID: Int] = [:],
      pinnedIDs: [ChatID] = [],
      pinMutations: [ChatID: PinMutation] = [:],
      archivingIDs: Set<ChatID> = [],
      deletingIDs: Set<ChatID> = [],
      deleteSupported: Bool = true,
      defaultSwipeAction: SessionSwipeAction = .default,
      selectedTab: SessionListTab = .sessions,
      isSearchPresented: Bool = false,
      renamingInFlightIDs: Set<ChatID> = [],
      renamingID: Session.ID? = nil,
      renameDraft: String = "",
      profiles: IdentifiedArrayOf<Profile> = [],
      profilesSupported: Bool = false,
      pushAvailable: Bool = true,
      pushCard: SessionListFeature.PushCard? = nil,
      showsOnboardingTips: Bool = true,
      cronJobs: IdentifiedArrayOf<CronJob> = [],
      cronJobsSupported: Bool = true,
      expandedCronJobID: CronJobID? = nil,
      expandedCronRuns: [Session]? = nil,
      expandedCronRunsFailed: Bool = false,
      cronActionInFlightIDs: Set<CronJobID> = [],
      copiedIDToastToken: Int? = nil,
      settings: SettingsFeature.State? = nil,
      addProfile: AddProfileFeature.State? = nil
    ) {
      var listed = servers
      if !listed.contains(where: { $0.id == connection.serverID }) {
        listed.insert(
          Server(id: connection.serverID, address: connection.baseURL.absoluteString), at: 0
        )
      }
      self.servers = IdentifiedArray(
        listed.map { server in
          guard server.id == connection.serverID else { return ListServer(server: server) }
          return ListServer(
            server: server, connection: connection.auth == .token("") ? nil : connection,
            profiles: profiles, profilesSupported: profilesSupported,
            deleteSupported: deleteSupported, cronJobsSupported: cronJobsSupported,
            pushAvailable: pushAvailable
          )
        },
        uniquingIDsWith: { first, _ in first }
      )
      self.runningServerID = connection.serverID
      self.filter = filter
      self.sessions = sessions
      self.statusSessions = statusSessions
      self.searchQuery = searchQuery
      self.loadError = loadError
      self.now = now
      self.calendar = calendar
      self.seenCounts = seenCounts
      self.pinnedIDs = pinnedIDs
      self.pinMutations = pinMutations
      self.archivingIDs = archivingIDs
      self.deletingIDs = deletingIDs
      self.defaultSwipeAction = defaultSwipeAction
      self.selectedTab = selectedTab
      self.isSearchPresented = isSearchPresented
      self.renamingInFlightIDs = renamingInFlightIDs
      self.renamingID = renamingID
      self.renameDraft = renameDraft
      self.pushCard = pushCard
      self.showsOnboardingTips = showsOnboardingTips
      self.cronJobs = cronJobs
      self.expandedCronJobID = expandedCronJobID
      self.expandedCronRuns = expandedCronRuns
      self.expandedCronRunsFailed = expandedCronRunsFailed
      self.cronActionInFlightIDs = cronActionInFlightIDs
      self.copiedIDToastToken = copiedIDToastToken
      self.settings = settings
      self.addProfile = addProfile
      self.isLoading = isLoading
    }

    /// Dismiss everything the list can present (sheets, the action sheet, the rename alert) —
    /// for routing that can arrive while one is up (an App Intent, #93), so the chat it opens
    /// isn't left behind a sheet. NOT the Settings tab: it is no presentation, and nil-ing it
    /// here (from `AppFeature`, outside the list's `ifLet`) would leave its effects running. In
    /// compact the chat's marker leaves the tab through `AppFeature`'s path rule; in regular
    /// the chat seats in the detail column beside it.
    mutating func dismissPresentations() {
      archived = nil
      addProfile = nil
      confirmationDialog = nil
      renamingID = nil
      renameDraft = ""
    }

    /// Copy the list facts Settings was seeded with into the open tab (no-op when closed), and
    /// take a server's name as it is typed there.
    /// Only the list-owned facts: the Live Activity prefs and the swipe default are Settings'
    /// own (it writes them and tells the list).
    mutating func syncSettingsSeed() {
      guard var seeded = settings else { return }
      seeded.syncRunningServer(connection)
      for server in servers {
        seeded.syncCapabilities(
          of: server.id, deleteSupported: server.deleteSupported, pushAvailable: server.pushAvailable
        )
      }
      seeded.syncAddProfileServers(addProfileServers)
      if seeded != settings { settings = seeded }
      for row in seeded.servers where servers[id: row.id]?.server.name != row.server.name {
        servers[id: row.id]?.server.name = row.server.name
      }
    }

    /// Leave the Settings tab: drop its state and fall back to Sessions. Every path that
    /// clears `settings` goes through here, so `selectedTab == .settings` never outlives it.
    mutating func closeSettingsTab() {
      settings = nil
      if selectedTab == .settings {
        selectedTab = .sessions
      }
    }

    /// True while a search query is active — the list shows flat results, not date
    /// sections.
    public var isSearching: Bool {
      !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The rows the pills show — what every list on screen is built from.
    public var visibleSessions: [Session] {
      filter == .all ? sessions.elements : sessions.filter { filter.shows($0.id.scope) }
    }

    /// The search results on screen: one server and profile answers in its own order, several
    /// are merged by date.
    public var searchResults: [Session] {
      shownScopes.count > 1 ? newestFirst(visibleSessions) : visibleSessions
    }

    /// Cron-scheduled sessions, pulled out of the interactive list. Sorted by recency
    /// (`updatedAt` desc, `nil` last), mirroring `chronologicalSessions`.
    public var cronSessions: [Session] {
      newestFirst(visibleSessions.filter(\.isCron))
    }

    /// The Cron Jobs tab's flat runs: those of the servers without the jobs API. (With it runs
    /// are shown under their job and don't gate the tab.)
    public var flatCronRuns: [Session] {
      cronSessions.filter { servers[id: $0.id.serverID]?.cronJobsSupported == false }
    }

    /// The non-cron remainder — everything the pinning/chronological/date-section computeds
    /// operate on, so cron sessions never feed the interactive sections (a pinned-but-cron
    /// id surfaces only under Cron Jobs).
    public var interactiveSessions: [Session] {
      visibleSessions.filter { !$0.isCron }
    }

    /// Runs shown in a job's inline peek — enough to glance at history without turning the
    /// section into a full history browser (mirrors the desktop sidebar's limit).
    public static let cronPeekLimit = 5

    /// The Cron Jobs tab's job rows, desktop-style: the fetched jobs only, sorted soonest
    /// next-run first, no-next-run last, then title. A job's runs are NOT derived from the
    /// session list (upstream `local-*` run ids carry no job id); the expanded job loads them
    /// from `/runs` into `expandedCronRuns`. A server without the jobs API has none — the view
    /// lists its runs flat (`flatCronRuns`).
    public var sortedCronJobs: [CronJob] {
      cronJobs.filter { showsCronJob($0.id) }.sorted(by: Self.cronJobOrder)
    }

    private func showsCronJob(_ id: CronJobID) -> Bool {
      servers[id: id.serverID]?.cronJobsSupported == true && filter.shows(id.scope)
    }

    /// Whether there is cron content for the Cron Jobs tab. With the jobs API only the jobs
    /// count — a job with no runs stays reachable for Run now / Pause / Resume / Delete, and
    /// runs (incl. a deleted job's) never bring the tab back on their own. Without it, the
    /// flat fallback's cron runs.
    public var hasCronContent: Bool {
      cronJobs.contains { showsCronJob($0.id) } || !flatCronRuns.isEmpty
    }

    /// Whether the bottom bar shows the tab pill: always (Settings is always a tab), except
    /// while the search field is open or a query is active (search is a Sessions-only mode).
    public var showsTabBar: Bool {
      !isSearchPresented && !isSearching
    }

    /// The tabs the pill offers: Sessions, Cron Jobs only with cron content, then Settings.
    public var availableTabs: [SessionListTab] {
      hasCronContent ? [.sessions, .cron, .settings] : [.sessions, .settings]
    }

    /// The tab the home screen actually renders: `selectedTab` while the tab bar shows and
    /// that tab exists, else Sessions — so a profile or poll that drops every cron row never
    /// strands an empty tab, and a Settings selection without seeded state never renders.
    public var effectiveTab: SessionListTab {
      guard showsTabBar else { return .sessions }
      switch selectedTab {
      case .sessions: return .sessions
      case .cron: return hasCronContent ? .cron : .sessions
      case .settings: return settings != nil ? .settings : .sessions
      }
    }

    /// Whether the Sessions tab shows the "No sessions" placeholder: no search hit (or, outside
    /// search, no interactive session — cron runs live in their own tab) and nothing the pills
    /// show is loading or failed.
    public var showsEmptyPlaceholder: Bool {
      effectiveTab == .sessions && !isLoadingShown && loadError == nil
        && !servers.contains { $0.problem != nil && (filter.serverID ?? $0.id) == $0.id }
        && (isSearching ? visibleSessions.isEmpty : interactiveSessions.isEmpty)
    }

    /// Whether a server or profile the pills show was asked and has not answered yet. While a
    /// server's profiles are not known, its one load stands for the chosen profile too.
    public var isLoadingShown: Bool {
      pendingScopes.contains { scope in
        filter.shows(scope)
          || filter.serverID == scope.serverID && servers[id: scope.serverID]?.profiles.isEmpty == true
      }
    }

    /// Whether the push card renders: a verdict set it, on the Sessions tab, and never with a
    /// search query active. While it shows, the "No sessions" placeholder flows as a row under
    /// it instead of floating centred over the list (where a tall card would collide with it).
    public var showsPushCard: Bool {
      pushCard != nil && effectiveTab == .sessions && !isSearching
    }

    /// Whether the tips row renders under the push card: not hidden by the user, on the
    /// Sessions tab, and never with a search query active (like `showsPushCard`).
    public var showsOnboardingTipsRow: Bool {
      showsOnboardingTips && effectiveTab == .sessions && !isSearching
    }

    /// The tips the row offers, in order. The profiles tip needs the pill it points at; voice and
    /// swipe actions are always available.
    public var onboardingTips: [SessionListFeature.OnboardingTip] {
      (showsProfilePill ? [.profiles] : []) + [.voice, .swipeActions]
    }

    /// Whether the "No sessions" placeholder flows as a row under the leading cards (push card,
    /// tips) instead of floating centred over the list, where it would collide with them.
    public var showsInlineEmptyPlaceholder: Bool {
      showsEmptyPlaceholder && (showsPushCard || showsOnboardingTipsRow)
    }

    /// A non-search load of `scope` that found no interactive session, with no jobs known yet:
    /// its sequential cron fetch decides whether a Cron Jobs tab appears, so the scope stays
    /// pending until that response lands and the list settles once (placeholder and tab bar
    /// together).
    func awaitsCronJobs(_ scope: SessionScope) -> Bool {
      !isSearching && servers[id: scope.serverID]?.cronJobsSupported == true
        && !sessions.contains { $0.id.scope == scope && !$0.isCron }
        && !cronJobs.contains { $0.id.serverID == scope.serverID }
    }

    /// Desktop-parity job ordering: soonest next run first, jobs without a next run sink
    /// to the bottom, then title for stability.
    private static func cronJobOrder(_ a: CronJob, _ b: CronJob) -> Bool {
      switch (a.nextRunAt, b.nextRunAt) {
      case let (l?, r?) where l != r: return l < r
      case (.some, .none): return true
      case (.none, .some): return false
      default: return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
      }
    }

    /// Pinned sessions resolved from `pinnedIDs`, in pin order; stale ids and those the pills
    /// hide are dropped. Cron sessions are excluded (they belong to the Cron Jobs tab), even if
    /// pinned.
    public var pinnedSessions: [Session] {
      pinnedIDs.filter { filter.shows($0.scope) }
        .compactMap { id in sessions[id: id].flatMap { $0.isCron ? nil : $0 } }
    }

    /// The Pinned lane's rows with branch nesting applied WITHIN the pinned slice: a branch
    /// nests (with its elbow stem) only when its parent is also pinned; a pinned branch
    /// whose parent isn't pinned de-nests to a normal row. Top-level order stays the user's
    /// pin order (`sortTopLevelByRecency: false`) — nesting is display-only and must not
    /// reorder pins.
    public var pinnedEntries: [SessionBranchEntry] {
      flattenSessionsWithBranches(pinnedSessions, sortTopLevelByRecency: false)
    }

    /// Non-cron sessions not pinned — these feed the date sections.
    public var unpinnedSessions: [Session] {
      let pinned = Set(pinnedIDs)
      return interactiveSessions.filter { !pinned.contains($0.id) }
    }

    /// Flat, last-active-ordered list of the unpinned sessions — the date sections' source
    /// (pinned sessions render in the top "Pinned" section). `nil` dates sort last.
    public var chronologicalSessions: [Session] { newestFirst(unpinnedSessions) }

    /// The chronological lane's rows with branch nesting applied: branches render under
    /// their parent with elbow stems, and a parent cluster sorts by its freshest member
    /// (activity on a branch lifts the whole group). Applied AFTER the cron partition —
    /// cron rows never reach this lane. Orphans (parent pinned/absent) de-nest.
    public var chronologicalEntries: [SessionBranchEntry] {
      flattenSessionsWithBranches(chronologicalSessions)
    }

    /// The non-search list body: `chronologicalEntries` split into labelled update-date
    /// sections (Today, Yesterday, … — see `SessionDateBucket`). Bucketed against `now`
    /// (poll-refreshed), so headers re-bucket on the same cadence as the age labels. A
    /// parent + branches cluster never splits across a header; pinned and cron rows never
    /// appear here (they own their sections).
    public var dateSections: [SessionDateSection] {
      groupEntriesByDate(chronologicalEntries, now: now, calendar: calendar)
    }

    /// Sessions with new activity since the user last opened them. New agents own this
    /// state server-side so Desktop and mobile agree; an absent field falls back to the
    /// legacy device-local message-count watermark.
    public var unreadSessionIDs: Set<Session.ID> {
      Set(sessions.compactMap { session in
        if let unread = session.unread { return unread ? session.id : nil }
        guard let count = session.messageCount, let seen = seenCounts[session.id], count > seen
        else { return nil }
        return session.id
      })
    }
  }

  public enum Action: BindableAction {
    case binding(BindingAction<State>)
    case task
    /// Another user signed in on this server and `AppFeature` put a new list in place.
    case startForNewUser
    case onDisappear
    case pulledToRefresh
    case pollTick
    /// One server and profile answered its list load, or the running search. The first good
    /// answer of a search sets `replacesAll`: what was shown before goes, whichever server and
    /// profile it was from, and later answers add to it.
    case chatsLoaded(SessionScope, Result<[Session], RESTError>, replacesAll: Bool)
    /// The server pill's choice; `nil` = "All servers".
    case serverPicked(ServerID?)
    /// The profile pill's choice, which also picks the profile's server; `nil` = "All profiles".
    case profilePicked(SessionScope?)
    /// The button of a server's problem line: Retry asks that server again, Sign in raises the
    /// re-sign-in sheet for it.
    case serverNoticeButtonTapped(ServerID)
    /// A server has a new sign-in: ask it again, and nobody else.
    case serverReconnected(ServerID)
    case sessionTapped(Session.ID)
    case newSessionButtonTapped
    case pinSession(id: Session.ID)
    case unpinSession(id: Session.ID)
    case pinMigrationFinished(server: ServerID, id: Session.ID, profileName: String, error: RESTError?)
    case pinWriteFinished(id: Session.ID, profileName: String, error: RESTError?)
    /// Put a row's session id on the pasteboard and raise the transient confirmation toast.
    case copyIDButtonTapped(id: Session.ID)
    /// The copy toast's dwell time elapsed — hide it.
    case copiedIDToastExpired
    /// A bottom-bar tab was tapped. Selecting Settings seeds its state; leaving it drops it.
    case selectTab(SessionListTab)
    /// The toolbar's search button: open the search field.
    case searchButtonTapped
    /// The search field's close button: hide it and clear the query.
    case searchCloseTapped
    case archiveButtonTapped(id: Session.ID)
    /// Archive RPC succeeded — clear the transient in-flight guard and cancel (or, when
    /// one is pending, restart — see `cancelOrRestartFetch`) any fetch that started
    /// during the PATCH window so a stale response can't land after the guard is gone.
    case archiveSucceeded(id: Session.ID)
    /// Archive RPC failed — the server still has the session. Clear the in-flight guard and
    /// roll back locally: re-insert the `session` at its saved `index`, restore the
    /// pin at `pinIndex` (nil if it wasn't pinned) and the prior `seenCount`, persist, and
    /// surface the error. `searchQuery` is the list the PATCH was issued from — the row
    /// re-insert is dropped when that changed mid-flight, while the pin/seen restore always
    /// applies (see `rollBackFailedRemoval` for the rule).
    case archiveFailed(
      id: Session.ID, session: Session, index: Int, pinIndex: Int?, seenCount: Int?,
      searchQuery: String, error: RESTError
    )
    /// Ask to permanently delete a session (presents the confirmation dialog).
    case deleteButtonTapped(id: Session.ID)
    /// Delete RPC succeeded — clear the transient in-flight guard, emit
    /// `Delegate.sessionDeleteSucceeded`, and cancel/restart any fetch that started
    /// during the DELETE window (mirrors `archiveSucceeded`). `profileName` is the profile
    /// the DELETE was sent with.
    case deleteSucceeded(id: Session.ID, profileName: String?)
    /// Delete RPC failed. Clear the in-flight guard and roll back locally (same rollback
    /// payload + same context rule as archive — see `rollBackFailedRemoval`). A definitive
    /// 404/405 `error` additionally flips the server's `deleteSupported` off SILENTLY (older
    /// agent — no banner, mirror the capability flips); any other error surfaces the banner.
    case deleteFailed(
      id: Session.ID, session: Session, index: Int, pinIndex: Int?, seenCount: Int?,
      searchQuery: String, error: RESTError
    )
    /// The archived sheet's DELETE round-trip finished. The round-trip runs HERE, not in
    /// the sheet — a presented child's effects are cancelled on dismissal, so a sheet-run
    /// DELETE racing Done/swipe-down would be silently dropped after the cache wipe
    /// already happened (see `ArchivedSessionsFeature.Delegate.deleted`). Success is
    /// re-injected into the sheet while it still owns the delete, and the badge delegate
    /// fires. `generation` is the sheet presentation the delete was initiated under
    /// (`State.archivedSheetGeneration`) — the session id alone is ambiguous across a
    /// dismiss-and-reopen, where a re-deleted id could pair with a STALE outcome.
    /// `profileName` is the profile the DELETE was sent with (as in `deleteSucceeded`).
    case archivedDeleteSucceeded(id: Session.ID, profileName: String?, generation: Int)
    /// The archived sheet's DELETE failed: re-injected into the sheet while it still owns
    /// the delete (rollback + capability verdict happen there); with the sheet gone — or
    /// when `generation` shows the outcome belongs to a PREVIOUS presentation of the
    /// sheet — the verdict/banner applies to the list so the outcome never vanishes.
    case archivedDeleteFailed(
      id: Session.ID, session: Session, index: Int, generation: Int, error: RESTError
    )
    /// Open the rename alert for a row: seeds `renameDraft` with the row's current title.
    case renameButtonTapped(id: Session.ID)
    /// Commit the rename: optimistically update the row's title and fire the REST PATCH.
    case confirmRename
    /// Rename PATCH succeeded — the optimistic value stands.
    case renameSucceeded(id: Session.ID)
    /// Rename PATCH failed — restore `previousTitle` and surface the error.
    case renameFailed(id: Session.ID, previousTitle: String?, error: RESTError)
    /// Dismiss the rename alert without applying changes.
    case cancelRename
    case confirmationDialog(PresentationAction<Dialog>)
    case settings(PresentationAction<SettingsFeature.Action>)
    /// Open the Archived sessions sheet (from the top-trailing menu).
    case archivedButtonTapped
    case archived(PresentationAction<ArchivedSessionsFeature.Action>)
    // MARK: Profiles
    /// A server answered the `profiles.list` probe; its sessions are loaded next.
    case profilesLoaded(ServerID, Result<[Profile], RESTError>)
    /// "+ Add profile", the profile pill's last menu item: open the Add-profile sheet.
    case addProfileTapped
    case addProfile(PresentationAction<AddProfileFeature.Action>)
    /// Rename PATCH succeeded (asked on a server's page in Settings, run here) — only now does
    /// the profile change its name. `AppFeature` observes it to move the profile's unsent drafts
    /// and a live chat to the new name (#183). `server` is the server asked, `nil` = the one the
    /// app runs. The same for the three replies below.
    case renameProfileSucceeded(name: String, newName: String, server: ServerID? = nil)
    /// Rename PATCH failed — surface the error; nothing was changed before the reply.
    case renameProfileFailed(name: String, server: ServerID? = nil)
    /// Delete PATCH succeeded — the profile goes with its rows. `AppFeature` observes it to drop
    /// the profile's unsent drafts (#183).
    case deleteProfileSucceeded(name: String, server: ServerID? = nil)
    /// Delete failed — surface the error (no local state was changed yet).
    case deleteProfileFailed(server: ServerID? = nil)
    /// Event-driven working-glow patch from the open chat (routed by `AppFeature` from
    /// `ChatFeature.Delegate.runningChanged`): set the row's `isActive` INSTANTLY so the glow
    /// clears/lights the moment the agent stops/starts, rather than waiting for the next poll.
    /// Always server-confirmed (the delegate only fires from `message.start`/`complete`/`error`
    /// and the `session.resume` `running` flag) — a cached `running-guess` never reaches here,
    /// so it can never start a glow on its own. The poll remains the backstop for not-open
    /// sessions. A no-op for an unknown id (the session isn't in the current list).
    case setSessionRunning(id: Session.ID, running: Bool)
    /// The open chat archived or deleted this session from its own ⋯ menu and the server
    /// acknowledged it. Drop the row and its device-local pin/seen entries, and restart a fetch in flight so it can't resurrect the row.
    case sessionRemovedElsewhere(id: Session.ID)
    // MARK: Cron jobs
    /// Result of one server and profile's `GET /api/cron/jobs` fetch (runs alongside every
    /// session load). Success stores the jobs; a definitive `.notFound` flips the server's
    /// `cronJobsSupported` off (older agent → flat fallback, fetch skipped from then on);
    /// transient failures keep the previous jobs so the section doesn't flap.
    case cronJobsLoaded(SessionScope, Result<[CronJob], RESTError>)
    /// Toggle a job's inline run-peek (single-open: expanding one collapses another).
    /// Expanding fetches the job's runs from `/runs`; collapsing cancels that fetch.
    case cronJobTapped(id: CronJobID)
    /// Result of the expanded job's `/runs` fetch. Dropped when `jobID` is no longer the
    /// expanded job (a late response after a collapse or switch).
    case cronRunsResponse(jobID: CronJobID, Result<[Session], RESTError>)
    /// A run row under the expanded job was tapped: a session run (`isCron`) opens its chat;
    /// a script-only `cron_output` row has no session and does nothing.
    case cronRunTapped(id: Session.ID)
    /// "Run now" on a job row — `POST /api/cron/jobs/{id}/trigger`.
    case triggerCronJob(id: CronJobID)
    /// Pause a job — `POST /api/cron/jobs/{id}/pause`.
    case pauseCronJob(id: CronJobID)
    /// Resume a paused job — `POST /api/cron/jobs/{id}/resume`.
    case resumeCronJob(id: CronJobID)
    /// "Delete" on a job row: raise the confirmation dialog (`Dialog.confirmDeleteCronJob`).
    /// Confirming sends `DELETE /api/cron/jobs/{id}`.
    case deleteCronJobTapped(id: CronJobID)
    /// A cron action RPC finished: lift the in-flight guard; on success refetch from the
    /// server (see `CronJobActionKind`); on failure surface the banner. No optimistic mutation — job
    /// state is server-computed and the refetch/poll reconciles. A delete's success (or 404:
    /// already gone) drops the job locally first so the row disappears at once.
    case cronJobActionFinished(id: CronJobID, kind: CronJobActionKind, error: RESTError?)
    // MARK: Push notifications
    /// Kicks off contextual push setup once the list appears (right after login): first probe
    /// the `hermes-push` plugin readiness of every server, then branch on each result. Fired from
    /// `.task`.
    case setupPush
    /// Result of one server's plugin-readiness probe (`rest.pushPluginStatus`). `ready` →
    /// register with a token that is already here, else read the notification permission (no
    /// prompt); `notReady` → set the server's `pushAvailable` off and show the install card unless
    /// snoozed; `unknown` → leave capability as-is (don't nag).
    case pushPluginStatusLoaded(ServerID, PushPluginStatus)
    /// The current notification permission, read once the plugin is ready. `authorized` /
    /// `provisional` → silent register (and clear any snooze); `notDetermined` → the Turn on
    /// card unless snoozed; `denied` → nothing.
    case pushAuthorizationStatusLoaded(PushAuthorizationStatus)
    /// Begin the permission-request + token-observe flow (only when the plugin is ready).
    case requestPushAuthorization
    /// The install card's "Ask my agent to install it" — open a new chat with the install
    /// prompt pre-filled in the composer (bubbles up via the create delegate).
    case pushCardAskAgentButtonTapped
    /// The enable card's "Turn on" — the only path to the system permission prompt.
    case pushCardEnableButtonTapped
    /// Either card's "Not now" / "Later" — hide + snooze (Fibonacci backoff on the count).
    case pushCardNotNowButtonTapped
    /// The tips row's "Hide" — hide the row and persist the choice until the next logout.
    case onboardingTipsHideButtonTapped
    /// A device token arrived from `PushClient.register()` (initial registration OR an OS
    /// rotation) — (re-)register it with every server. Carries the lowercase-hex token.
    case pushTokenReceived(String)
    /// `rest.registerPush` succeeded on that server → push is available there.
    case pushRegistered(ServerID)
    /// `rest.registerPush` failed; a `.notFound` flips the server's `pushAvailable` off (plugin
    /// not installed).
    case pushRegisterFailed(ServerID, RESTError)
    // MARK: Adding and removing servers
    /// A server was added in Settings (signed in and stored): load its chats and set up push.
    case serverAdded(ServerConnection)
    /// `AppFeature` removed a server; the state is changed already. Its requests end here, and the
    /// push card becomes the one for the servers that are left.
    case serverRemoved(ServerID, scopes: [SessionScope])
    /// The "Chat not found" message was closed.
    case chatLookupDismissed
    case delegate(Delegate)

    @CasePathable
    public enum Dialog: Equatable {
      case confirmArchive(id: Session.ID)
      case confirmDelete(id: Session.ID)
      case confirmDeleteCronJob(id: CronJobID)
    }

    /// Which cron job action finished — decides the post-success reconcile.
    public enum CronJobActionKind: Equatable, Sendable {
      /// Run now: full load (a new run session) plus the expanded job's runs.
      case trigger
      /// Pause/resume: jobs-only refetch.
      case pauseResume
      /// Delete: drop the job (404 = already gone = success), supersede a pending list load
      /// (which refetches jobs), else a jobs-only refetch.
      case delete
    }

    @CasePathable
    public enum Delegate {
      /// `byID`: a push or widget tap named the session (`ChatFeature.State.isOpenedByID`).
      case openSession(Session, byID: Bool = false)
      /// Open a NEW chat, on the last used server and profile or, for the push card and the
      /// push guide, on `server`. `initialComposerText` (when non-nil) is pre-filled in the composer
      /// but NOT sent — used by the push "Ask agent to install" flow so the user reviews + sends.
      case createSession(initialComposerText: String?, server: ServerID? = nil)
      /// The user confirmed removing this server on its page: `AppFeature` signs out there and
      /// clears its data. The last one is the full sign-out.
      case removeServer(ServerID)
      /// The user confirmed archiving this session (the optimistic removal + PATCH follow).
      /// Emitted FIRST so the parent can tear the live-chat slot down when it matches — a
      /// detached slot's socket must not keep streaming into a now-archived session.
      case sessionArchived(id: Session.ID)
      /// The user confirmed permanently deleting this session (the optimistic removal +
      /// DELETE follow). Emitted FIRST, like `sessionArchived`, so the parent tears the
      /// live-chat slot down when it matches AND wipes the session's cached snapshot +
      /// turn anchor — a deleted session must not repaint from cache.
      case sessionDeleted(id: Session.ID)
      /// The server CONFIRMED a permanent delete (main list or archived sheet). Distinct
      /// from `sessionDeleted` (optimistic, at initiation): cleanup that must NOT survive
      /// a failed delete keys off this one — `AppFeature` drops the session's
      /// pending-approval badge entry here, because after a failed delete the approval is
      /// still pending on the server and nothing short of a fresh push would repopulate
      /// the entry. The session's unsent draft (#183) goes here too, keyed by `profileName`:
      /// the profile the DELETE was sent with, not the one selected when the reply lands.
      case sessionDeleteSucceeded(id: Session.ID, profileName: String?)
      /// The Settings "Live Activity" toggle changed (Settings persisted it) — forwarded so
      /// `AppFeature`, which owns the activity, ends or starts it (#138).
      case liveActivityToggled(Bool)
      /// The Settings "Show session titles" toggle changed (Settings persisted it).
      case liveActivityShowsTitlesToggled(Bool)
      /// The user signed in again on a server's page (the credentials are stored). `AppFeature`
      /// routes it like the re-login sheet: another user drops the old user's data.
      case serverSignedIn(ServerConnection, sameUser: Bool)
      /// "Sign in" on a server's problem line: `AppFeature` raises the re-sign-in sheet for that
      /// server.
      case serverNeedsSignIn(ServerID)
    }
  }

  /// The inline push card's variant (`State.pushCard`).
  public enum PushCard: Equatable, Sendable {
    /// The plugin is ready and permission was never asked: preview + "Turn on".
    case enableNotifications
    /// The plugin isn't installed / enabled: "Ask my agent to install it".
    case installPlugin
  }

  /// One card in the dismissible tips row (`State.onboardingTips`). The copy lives in the view.
  public enum OnboardingTip: Equatable, Sendable {
    /// Pick a profile in the pill above the sessions (only with the profiles API).
    case profiles
    /// Swipe a session to archive/delete or rename it.
    case swipeActions
    /// Dictate with the mic in a chat.
    case voice
  }

  // `fetch` is per server and profile, so a slow one is never cancelled by (or holds up) the
  // others; a new load of the same scope replaces the one in flight. `search` is one effect over
  // the shown scopes. A search cancels every list load and a list load cancels the search, so a
  // late list response can't overwrite search results (and vice versa). `poll` is the separate
  // timer loop. `cronRuns` is the expanded job's `/runs` fetch — its own id so it never cancels
  // (or is cancelled by) the list load it rides alongside. `pushTokens` covers the permission
  // read and the token stream together on purpose: a Turn on tap during the read cancels it, so a
  // stale `.notDetermined` can't bring the card back. `pushProbe` and `pushRegister` are one
  // server's plugin probe and its register: the servers never wait for each other.
  // `profilesProbe` is a server's profiles probe, NEVER `fetch`: a list load landing before a
  // slow `/api/profiles` would cancel it silently, and the server's other profiles would be
  // missing until the next `.task`. `refreshes` covers a server's list loads and its jobs-only
  // refetches (made outside `.task` and `load`): they run side by side and end with their user,
  // whatever profiles the server has by then.
  private enum CancelID: Hashable {
    case fetch(SessionScope), profilesProbe(ServerID), refreshes(ServerID)
    case pushProbe(ServerID), pushRegister(ServerID)
    case search, poll, pushTokens, copyIDToast, cronRuns
  }

  /// How often the list auto-refreshes while visible, to keep `isActive` (working glow) fresh.
  private static let pollInterval: Duration = .seconds(10)

  /// Rows per slice of a list load: interactive sessions, then cron runs (the desktop's
  /// `CRON_SECTION_LIMIT`), fetched as independent source-scoped pages.
  static let interactivePageSize = 50
  static let cronPageSize = 50

  /// How long a copy confirmation (the "Session ID copied" toast) stays up before
  /// auto-dismissing. Same name/value in every feature that confirms a copy.
  static let copiedFeedbackDuration: Duration = .seconds(1.5)

  @Dependency(\.hermesREST) var rest
  @Dependency(\.hermesProfiles) var profiles
  @Dependency(\.continuousClock) var clock
  @Dependency(\.date.now) var now
  @Dependency(\.sessionListCalendar) var calendar
  @Dependency(\.preferences) var preferences
  @Dependency(\.keychain) var keychain
  @Dependency(\.bearerTokens) var bearerTokens
  @Dependency(\.push) var push
  @Dependency(\.pasteboard) var pasteboard

  public init() {}

  public var body: some ReducerOf<Self> {
    BindingReducer()
    Reduce { state, action in
      // The answer to a change that was still under way when its server was removed: there is
      // nothing left to confirm, to put back or to report.
      if let server = action.changedServer, state.servers[id: server] == nil { return .none }
      switch action {
      case .task:
        // Refresh "now", reload persisted prefs, probe every server's profiles (its answer loads
        // the server's sessions), and start the auto-poll loop.
        reloadPrefs(&state)
        state.filter = preferences.loadSessionFilter().validated(for: state.servers)
        return .merge(
          .merge(state.servers.ids.map { probeProfiles(of: $0, &state) }),
          .run { [clock, interval = Self.pollInterval] send in
            while true {
              try await clock.sleep(for: interval)
              await send(.pollTick)
            }
          }
          .cancellable(id: CancelID.poll, cancelInFlight: true),
          // Contextual push setup now that we're past login: decide which push card (if any)
          // to show, or register silently when permission was already granted. The system
          // permission prompt itself waits for the card's Turn on tap.
          .send(.setupPush)
        )

      case .startForNewUser:
        // `AppFeature` replaced this state in place, which cancels nothing by itself: drop what
        // still runs with the old user's credentials, then start as on appearance. The view may
        // send its own `.task` later: everything `.task` starts replaces its earlier run.
        return .concatenate(
          .send(.onDisappear),
          .merge(state.servers.ids.map(cancelRequests)),
          .send(.task)
        )

      case .onDisappear:
        // Stop the poll (and any in-flight fetch / search debounce) when the list goes away.
        return .merge(
          .cancel(id: CancelID.poll),
          .merge(state.servers.ids.map {
            .merge(.cancel(id: CancelID.profilesProbe($0)), .cancel(id: CancelID.pushProbe($0)))
          }),
          cancelLoads(state),
          .cancel(id: CancelID.search),
          .cancel(id: CancelID.pushTokens),
          .cancel(id: CancelID.cronRuns)
        )

      case .pollTick:
        // Skip the auto-refresh while searching (don't fight the user's query). A server and
        // profile is skipped while it has not answered yet (a slow one would be restarted every
        // time and never answer), while an archive or delete is in flight there (don't churn /
        // risk resurrecting the removed row), or a rename PATCH (a fetch could clobber the
        // optimistic title with the old one).
        guard !state.isSearching else { return .none }
        let busy = state.pendingScopes.union(
          state.archivingIDs.union(state.deletingIDs).union(state.renamingInFlightIDs).map(\.scope)
        )
        guard !busy.isEmpty else { return .send(.pulledToRefresh) }
        let ready = state.scopes.filter { !busy.contains($0) }
        guard !ready.isEmpty else { return .none }
        reloadPrefs(&state)
        return load(ready, &state)

      case .pulledToRefresh:
        // A plain reload — does NOT (re)start the poll loop.
        return load(&state)

      case let .serverPicked(id):
        return applyFilter(state.filter.choosing(server: id.flatMap { state.servers[id: $0] }), &state)

      case let .profilePicked(scope):
        if let scope {
          return applyFilter(
            SessionFilter(serverID: scope.serverID, profileName: scope.profileName), &state
          )
        }
        // "All profiles" keeps a chosen server; with one server there is nothing to keep.
        let server = state.showsServerPill ? state.filter.serverID : nil
        return applyFilter(server.map { SessionFilter(serverID: $0) } ?? .all, &state)

      case let .serverNoticeButtonTapped(id):
        guard let server = state.servers[id: id], let problem = server.problem else { return .none }
        switch problem {
        case .needsSignIn: return .send(.delegate(.serverNeedsSignIn(id)))
        case .cannotConnect: return .send(.serverReconnected(id))
        }

      case let .serverReconnected(id):
        // Its line stays until the server answered. Push follows then too (`applyChats`); without
        // a line the sign-in is new, and push is set up for it now.
        let hasProblem = state.servers[id: id]?.problem != nil
        if hasProblem { state.retryingServerIDs.insert(id) }
        reloadPrefs(&state)
        // An answer to the old sign-in must not land any more. Each request is cancelled by name,
        // also those asked again here: `cancelInFlight` acts only once the new one's task runs.
        // A running search asks again at once: it is one effect over all servers, and the others
        // must not wait for this one.
        let restartedSearch = state.isSearching ? search(&state) : .none
        return .merge(
          cancelRequests(to: id), .cancel(id: CancelID.search),
          restartedSearch, probeProfiles(of: id, &state),
          hasProblem ? .none : probePush(of: id, state)
        )

      case let .serverAdded(connection):
        state.syncServers(preferences)
        guard state.servers[id: connection.serverID] != nil else { return .none }
        state.adopt(connection)
        return .merge(
          probeProfiles(of: connection.serverID, &state), probePush(of: connection.serverID, state)
        )

      case let .serverRemoved(id, scopes):
        // The card may have been about the removed server: show what the next launch would.
        switch state.pushCard {
        case .installPlugin where state.pushInstallServer == nil:
          state.pushCard = nil
        case .enableNotifications where !state.isPushAvailable:
          state.pushCard = isPushPromptSnoozed() ? nil : .installPlugin
        case .installPlugin, .enableNotifications, nil:
          break
        }
        // Then what still runs. A running search is one effect over all servers: it asks the
        // others again.
        return .merge(
          cancelRequests(to: id),
          .merge(scopes.map { .cancel(id: CancelID.fetch($0)) }),
          state.expandedCronJobID == nil ? .cancel(id: CancelID.cronRuns) : .none,
          state.isSearching ? search(&state) : .none
        )

      case .chatLookupDismissed:
        if case .notFound = state.chatLookup { state.chatLookup = nil }
        return .none

      case let .sessionRemovedElsewhere(id):
        state.removeRow(id)
        state.pinnedIDs.removeAll { $0.matches(id) }
        state.seenCounts.removeMatching(id)
        // Persist BEFORE the restart: `cancelOrRestartFetch` may reload through `load`,
        // whose `reloadPrefs` would read the OLD pins/seen back into state (and later pin
        // or read writes would persist them again). Synchronous, like the rollback rule.
        savePins(state)
        saveSeenCounts(state, of: id.serverID)
        return cancelOrRestartFetch(id.scope, &state)

      case let .setSessionRunning(id, running):
        // Patch the in-memory row's working flag (drives the glow) the instant the open chat
        // tells us this session's authoritative running state changed. No-op if the session
        // isn't in the current list (e.g. archived/filtered) — the poll handles those. The
        // unfiltered `statusSessions` gets the same patch on its own: a search can hide the
        // row from `sessions` while the widgets still show it.
        state.updateRow(id) { $0.isActive = running }
        return .none

      case let .cronJobsLoaded(scope, result):
        guard state.scopes.contains(scope) else { return .none }
        // The scope's rows landed just before; its load is over either way.
        state.pendingScopes.remove(scope)
        switch result {
        case let .success(jobs):
          state.servers[id: scope.serverID]?.cronJobsSupported = true
          // An unscoped fetch aggregates every profile's jobs file, so it replaces all of the
          // server's jobs. Defensive uniquing (first wins): never crash on a duplicated id (e.g.
          // a copied profile home).
          let isUnscoped = state.wireProfile(scope) == nil
          let others = state.cronJobs.filter {
            isUnscoped ? $0.id.serverID != scope.serverID : $0.id.scope != scope
          }
          state.cronJobs = IdentifiedArray(
            (others + jobs).sorted { $0.id.scope < $1.id.scope },
            uniquingIDsWith: { first, _ in first }
          )
          // A job removed elsewhere (desktop, CLI, a one-shot finishing) takes its expansion
          // with it, so nothing keeps polling its runs.
          return collapseHiddenCronJob(&state)
        case .failure(.notFound):
          // Definitive: an old agent without the cron API. Fall back to the flat section and
          // stop fetching.
          state.servers[id: scope.serverID]?.cronJobsSupported = false
          state.cronJobs.removeAll { $0.id.serverID == scope.serverID }
          return collapseHiddenCronJob(&state)
        case .failure:
          // Anything transient keeps the previous jobs (no flapping).
          return .none
        }

      case let .cronJobTapped(id):
        // Tapping the open job collapses it; any other job becomes the single open one.
        // Either way the runs slot starts empty — never show one job's runs under another.
        guard state.expandedCronJobID != id else { return collapseExpandedCronJob(&state) }
        state.expandedCronJobID = id
        state.expandedCronRuns = nil
        state.expandedCronRunsFailed = false
        // `cancelInFlight` drops the previous job's fetch on a switch.
        return fetchExpandedCronRuns(state)

      case let .cronRunsResponse(jobID, result):
        // A late response for a job that is no longer expanded never lands.
        guard jobID == state.expandedCronJobID else { return .none }
        switch result {
        case let .success(runs):
          state.expandedCronRuns = runs
          state.expandedCronRunsFailed = false
        case .failure:
          // Only a FIRST load failure shows "Couldn't load runs"; a failed refresh keeps
          // the runs already on screen (the next poll retries).
          if state.expandedCronRuns == nil { state.expandedCronRunsFailed = true }
        }
        return .none

      case let .cronRunTapped(id):
        // Looked up in the runs slot, not `state.sessions`: an older run may be outside the
        // list's 50-row cron slice. Script-only `cron_output` rows have no session to open.
        guard let run = state.expandedCronRuns?.first(where: { $0.id == id }), run.isCron
        else { return .none }
        markLocallyRead(id, state: &state)
        return .send(.delegate(.openSession(run)))

      case let .triggerCronJob(id):
        return performCronAction(&state, id: id, kind: .trigger) { rest, conn, jobID, profile in
          try await rest.triggerCronJob(conn, jobID, profile)
        }

      case let .pauseCronJob(id):
        return performCronAction(&state, id: id, kind: .pauseResume) { rest, conn, jobID, profile in
          try await rest.pauseCronJob(conn, jobID, profile)
        }

      case let .resumeCronJob(id):
        return performCronAction(&state, id: id, kind: .pauseResume) { rest, conn, jobID, profile in
          try await rest.resumeCronJob(conn, jobID, profile)
        }

      case let .deleteCronJobTapped(id):
        // The title names the job, so a row whose job vanished (poll, profile switch) since
        // the menu rendered has nothing to confirm.
        guard let job = state.cronJobs[id: id] else { return .none }
        state.confirmationDialog = ConfirmationDialogState {
          TextState("Delete “\(job.title)”?")
        } actions: {
          ButtonState(role: .destructive, action: .confirmDeleteCronJob(id: id)) {
            TextState("Delete")
          }
          ButtonState(role: .cancel) {
            TextState("Cancel")
          }
        } message: {
          TextState(
            "The job and its schedule are removed from the agent. Its past runs are kept on the server but won’t be listed here."
          )
        }
        return .none

      case let .confirmationDialog(.presented(.confirmDeleteCronJob(id))):
        // Not optimistic: the row stays until the server confirms (`.cronJobActionFinished`).
        guard state.servers[id: id.serverID]?.cronJobsSupported == true else { return .none }
        // A confirmed destructive action is never dropped silently by the in-flight guard.
        guard !state.cronActionInFlightIDs.contains(id) else {
          state.loadError = Self.cronJobBusyMessage
          return .none
        }
        return performCronAction(&state, id: id, kind: .delete) { rest, conn, jobID, profile in
          try await rest.deleteCronJob(conn, jobID, profile)
        }

      case let .cronJobActionFinished(id, kind, error):
        state.cronActionInFlightIDs.remove(id)
        // A delete's 404 means the job is already gone — the outcome the user asked for.
        if let error, !(kind == .delete && error == .notFound) {
          // Surface the server's copy verbatim (e.g. a 400 detail) via the existing banner.
          state.loadError = error.message
          return .none
        }
        // Success → reconcile from the server. A trigger just spawned a run session, so load
        // the job's server and profile (sessions + jobs + the expanded job's runs); pause/resume
        // only changed the job, so a jobs-only refetch avoids churning the list.
        switch kind {
        case .trigger:
          // A list load would put ordinary chats in place of the search results: ask the search
          // again instead. Closing it reloads the list, with the new run.
          if state.isSearching { return load(&state) }
          reloadPrefs(&state)
          return load([loadedScope(of: id, state)], &state)
        case .pauseResume:
          return refetchCronJobs(loadedScope(of: id, state), state)
        case .delete:
          // Drop the row now rather than waiting on the refetch; collapsing a deleted
          // expanded job also cancels its runs fetch.
          state.cronJobs.remove(id: id)
          let collapse = state.expandedCronJobID == id ? collapseExpandedCronJob(&state) : .none
          // A list load already in flight may carry a pre-DELETE jobs response that would
          // bring the row back: supersede it. Decided BEFORE `cancelOrRestartFetch`, which
          // restarts exactly when this holds; the restarted load refetches the jobs itself
          // (a search load skips them, and the search's clear reloads them).
          let scope = loadedScope(of: id, state)
          let restartsLoad = state.pendingScopes.contains(scope) || state.isSearching
          let fetch = cancelOrRestartFetch(scope, &state)
          return .merge(collapse, fetch, restartsLoad ? .none : refetchCronJobs(scope, state))
        }

      case .setupPush:
        // Push onboarding (after login, on the list). FIRST probe on every server whether the
        // `hermes-push` plugin is installed + enabled (a REST-only check that works without the
        // WS); the results decide which card to show, whether to register silently, or nothing.
        state.pushToken = .notAsked
        return .merge(
          .cancel(id: CancelID.pushTokens),
          .merge(state.servers.ids.map { probePush(of: $0, state) })
        )

      case let .pushPluginStatusLoaded(id, status):
        guard state.servers[id: id] != nil else { return .none }
        switch status {
        case .ready:
          // Plugin is live → push is available. An install card from an earlier probe is stale
          // now, unless another server still needs it.
          state.servers[id: id]?.pushAvailable = true
          if state.pushCard == .installPlugin, state.pushInstallServer == nil {
            state.pushCard = nil
          }
          switch state.pushToken {
          case let .received(token):
            // The other servers have it already; this one was slower, or is new.
            return registerPush(token, with: id, state)
          case .requested:
            return .none
          case .notAsked:
            // Read the permission WITHOUT prompting: it decides between a silent register and the
            // Turn on card. A Turn on card stays until that read decides.
            return .run { [push] send in
              await send(.pushAuthorizationStatusLoaded(push.authorizationStatus()))
            }
            .cancellable(id: CancelID.pushTokens, cancelInFlight: true)
          }
        case .notReady:
          // Plugin absent / disabled → push isn't available there. Show the install card unless
          // the prompt is currently snoozed (Fibonacci backoff from prior "Later" taps). The Turn
          // on card of another server goes first: its push needs only a tap.
          state.servers[id: id]?.pushAvailable = false
          if state.pushCard == .enableNotifications, state.isPushAvailable {
            return .none
          }
          state.pushCard = isPushPromptSnoozed() ? nil : .installPlugin
          return .none
        case .unknown:
          // Endpoint 404 / network error — can't tell. Don't nag; leave capability as-is.
          return .none
        }

      case let .pushAuthorizationStatusLoaded(status):
        // The server it was read for was removed meanwhile, and no other one can send a push: the
        // permission decides nothing, and the card stays what the plugin checks made it.
        guard state.isPushAvailable else { return .none }
        switch status {
        case .authorized, .provisional:
          // Already granted → register silently (no prompt: `requestAuthorization` resolves
          // at once). With one server, clear any prior snooze so a later uninstall re-prompts
          // fresh; with several, it can be about another one's install card.
          if state.servers.count == 1 { preferences.clearPushPromptSnooze() }
          state.pushCard = state.pushInstallServer == nil || isPushPromptSnoozed()
            ? nil : .installPlugin
          return .send(.requestPushAuthorization)
        case .notDetermined:
          // Never asked → offer the Turn on card unless the user snoozed it.
          state.pushCard = isPushPromptSnoozed() ? nil : .enableNotifications
          return .none
        case .denied:
          // The user said no in the system prompt (or Settings) — don't nag; Settings has the
          // toggle.
          state.pushCard = nil
          return .none
        }

      case .requestPushAuthorization:
        // Contextual permission request. If granted, observe the device-token stream as a
        // long-running cancellable effect — each emitted token (the first registration and any
        // OS rotation) drives a (re-)register. If denied we do nothing further; the toggle in
        // Settings can re-prompt later.
        state.pushToken = .requested
        return .run { [push] send in
          guard await push.requestAuthorization() else { return }
          for await token in push.register() {
            await send(.pushTokenReceived(token))
          }
        }
        .cancellable(id: CancelID.pushTokens, cancelInFlight: true)

      case .pushCardAskAgentButtonTapped:
        // Hide the card and open a new chat with the install prompt pre-filled (NOT sent —
        // the user reviews and sends). Bubbles up via the create delegate, carrying the text.
        // The chat opens on the server that lacks the plugin.
        state.pushCard = nil
        return .send(.delegate(.createSession(
          initialComposerText: PushSetup.installPrompt,
          server: state.pushInstallServer?.id ?? state.runningServerID
        )))

      case .pushCardEnableButtonTapped:
        // The user opted in → the system prompt, then (if granted) the token register.
        state.pushCard = nil
        return .send(.requestPushAuthorization)

      case .pushCardNotNowButtonTapped:
        // Hide + snooze: bump the count and push the next prompt out by the matching
        // Fibonacci interval, persisting both so it survives relaunch. Both card variants
        // share the one snooze.
        state.pushCard = nil
        let count = (preferences.loadPushPromptSnooze()?.count ?? 0) + 1
        let until = now.addingTimeInterval(Double(pushPromptSnoozeDays(laterCount: count)) * 86_400)
        preferences.savePushPromptSnooze(count, until)
        return .none

      case .onboardingTipsHideButtonTapped:
        state.showsOnboardingTips = false
        preferences.saveOnboardingTipsDismissed(true)
        return .none

      case let .pushTokenReceived(token):
        // (Re-)register this device token with every server's push plugin. Persist the token
        // (non-secret) so removing a server can unregister with it even when the live stream
        // isn't producing. A server without the plugin just answers 404.
        preferences.savePushDeviceToken(token)
        state.pushToken = .received(token)
        return .merge(state.servers.ids.map { registerPush(token, with: $0, state) })

      case let .pushRegistered(id):
        // Plugin present → push is available. The app does not sign pushes (the plugin signs
        // with a shared secret), so there's nothing to persist on success.
        state.servers[id: id]?.pushAvailable = true
        return .none

      case let .pushRegisterFailed(id, error):
        // A definitive 404 means the plugin isn't installed — capability-gate the push UI off.
        // Other (transient) failures leave `pushAvailable` as-is so we retry on the next token.
        if error == .notFound {
          state.servers[id: id]?.pushAvailable = false
        }
        return .none

      case .binding(\.searchQuery):
        // Only the searchQuery binding drives the fetch; other bound fields (renameDraft)
        // must NOT trigger a search. A CLEARED query (trimmed-empty — the field's
        // clear/cancel, or backspacing out the text) reloads the normal list IMMEDIATELY
        // via `load`: there is no keystroke burst to debounce on the way out, and `load`
        // raises `isLoading` — which is what lets `cancelOrRestartFetch` see this fetch
        // as pending. The debounced branch below sets no flag, and with the query already
        // empty `isSearching` no longer covers the window, so a mutation success landing
        // mid-window would otherwise bare-cancel the pending reload and strand the stale
        // search results until the next poll.
        guard state.isSearching else { return leaveSearch(&state) }
        // Clear the previous request's error now, not on response: a mutation may fail
        // while this search is in flight, and its banner must survive the response.
        state.loadError = nil
        return search(&state, debounced: true)

      case .binding:
        // Other bindings (e.g. renameDraft) are pure state edits — no side effects.
        return .none

      case let .chatsLoaded(scope, result, replacesAll):
        // An answer for a profile that was renamed or deleted since has nowhere to go.
        guard state.scopes.contains(scope) else { return .none }
        state.retryingServerIDs.remove(scope.serverID)
        return applyChats(of: scope, result, replacesAll: replacesAll, &state)

      case let .sessionTapped(id):
        guard let session = state.sessions[id: id] else { return .none }
        markLocallyRead(id, state: &state)
        return .send(.delegate(.openSession(session)))

      case let .pinSession(id):
        return setPinned(&state, id: id, pinned: true)

      case let .unpinSession(id):
        return setPinned(&state, id: id, pinned: false)

      case let .pinMigrationFinished(server, id, profileName, error):
        guard let mutation = state.pinMutations[id], mutation.profileName == profileName,
          preferences.loadPinMigration(server)?.pendingIDs.contains(id) == true
        else { return .none }
        state.pinMutations[id] = nil
        // Failed automatic writes remain pending and silent until the next capable list.
        guard error == nil else { return .none }
        retireMigrationPin(server: server, id: id)
        return cancelOrRestartFetch(id.scope, &state)

      case let .pinWriteFinished(id, profileName, error):
        guard let mutation = state.pinMutations[id], mutation.profileName == profileName
        else { return .none }
        state.pinMutations[id] = nil
        if let error {
          state.pinnedIDs.removeAll { $0 == id }
          if let index = mutation.previousIndex {
            state.pinnedIDs.insert(id, at: min(index, state.pinnedIDs.count))
          }
          savePins(state)
          let fetch = cancelOrRestartFetch(id.scope, &state)
          // A fenced-write refusal reads as a sentence; anything else keeps the server's copy.
          state.loadError = error.sessionMutationRefusal == nil
            ? error.message : error.sessionMutationBanner("Couldn’t update the pin.")
          return fetch
        }
        retireMigrationPin(server: id.serverID, id: id)
        return cancelOrRestartFetch(id.scope, &state)

      case let .copyIDButtonTapped(id):
        state.copiedIDToastToken = (state.copiedIDToastToken ?? 0) + 1
        // Copy now; hide the confirmation after a beat. A second copy while the toast is
        // up restarts the dwell (cancelInFlight) so the latest copy owns the countdown.
        return .merge(
          .run { [pasteboard] _ in pasteboard.copy(id.sessionID) },
          .run { [clock] send in
            try await clock.sleep(for: Self.copiedFeedbackDuration)
            await send(.copiedIDToastExpired)
          }
          .cancellable(id: CancelID.copyIDToast, cancelInFlight: true)
        )

      case .copiedIDToastExpired:
        state.copiedIDToastToken = nil
        return .none

      case let .selectTab(tab):
        if tab == .settings {
          state.selectedTab = .settings
          // Re-tapping the open tab keeps its state (and any sub-screen) as is.
          if state.settings == nil {
            seedSettings(&state)
          }
          return .none
        }
        state.closeSettingsTab()
        state.selectedTab = tab
        // Runs aren't polled while the Cron Jobs tab is hidden (see `load`): catch up on return.
        return state.effectiveTab == .cron ? fetchExpandedCronRuns(state) : .none

      case .searchButtonTapped:
        state.isSearchPresented = true
        return .none

      case .searchCloseTapped:
        state.isSearchPresented = false
        guard !state.searchQuery.isEmpty else { return .none }
        // Leaving with a query: drop it and reload the normal list right away — the same
        // immediate reload a cleared query gets through the binding.
        let wasSearching = state.isSearching
        state.searchQuery = ""
        return wasSearching ? leaveSearch(&state) : .none

      case let .archiveButtonTapped(id):
        state.confirmationDialog = ConfirmationDialogState {
          TextState("Archive session?")
        } actions: {
          ButtonState(role: .destructive, action: .confirmArchive(id: id)) {
            TextState("Archive")
          }
          ButtonState(role: .cancel) {
            TextState("Cancel")
          }
        } message: {
          TextState("This hides the session from the list. You can restore it from the server.")
        }
        return .none

      case let .confirmationDialog(.presented(.confirmArchive(id))):
        guard let index = state.sessions.index(id: id),
          let connection = state.servers[id: id.serverID]?.connection
        else { return .none }
        // Capture rollback info BEFORE mutating: the session + its list index, the pin position
        // (if pinned) and prior seen baseline — so a failed RPC can restore everything locally.
        let session = state.sessions[index]
        let pinIndex = state.pinMutations[id] == nil ? state.pinnedIDs.firstIndex(of: id) : nil
        let seenCount = state.seenCounts[id]
        // Optimistic removal: drop from the list + clear its pin/seen entries, persist,
        // then run the RPC. On failure we re-insert and surface the error.
        state.removeRow(id)
        if state.pinMutations[id] == nil { state.pinnedIDs.removeAll { $0 == id } }
        state.seenCounts[id] = nil
        // Mark as in-flight so a fetch landing during the PATCH window filters it out and the
        // poll skips — closing the window where a reload could resurrect the removed row.
        state.archivingIDs.insert(id)
        savePins(state)
        saveSeenCounts(state, of: id.serverID)
        // Cancel any in-flight fetch (list load OR search) too: one started before this
        // archive could land afterward and resurrect the row we just optimistically removed.
        let archiveProfile = state.wireProfile(id.scope)
        let archiveQuery = state.searchQuery
        return .concatenate(
          // Tell the parent FIRST (before the PATCH runs) so it can tear the live-chat slot
          // down when this is the slot's session — the (possibly detached) socket must not
          // keep streaming into a now-archived session.
          .send(.delegate(.sessionArchived(id: id))),
          .merge(
            supersedeFetch(id.scope, state),
            .run { [rest] send in
              do {
                try await rest.archive(connection, id.sessionID, true, archiveProfile)
                await send(.archiveSucceeded(id: id))
              } catch {
                await send(.archiveFailed(
                  id: id, session: session, index: index, pinIndex: pinIndex,
                  seenCount: seenCount, searchQuery: archiveQuery, error: asRESTError(error)
                ))
              }
            }
          )
        )

      case let .deleteButtonTapped(id):
        // Mirror of the archived sheet's guard: the view already hides Delete affordances
        // when the capability is off, but a context menu rendered before the flag flipped
        // can still fire — refuse rather than round-trip a doomed DELETE.
        guard state.deleteSupported(for: id) else { return .none }
        state.confirmationDialog = ConfirmationDialogState {
          TextState("Delete session?")
        } actions: {
          ButtonState(role: .destructive, action: .confirmDelete(id: id)) {
            TextState("Delete")
          }
          ButtonState(role: .cancel) {
            TextState("Cancel")
          }
        } message: {
          TextState("This permanently deletes the session and its history.")
        }
        return .none

      case let .confirmationDialog(.presented(.confirmDelete(id))):
        // Same capability guard as `deleteButtonTapped` — the flag can flip (e.g. mirrored
        // from the archived sheet) while this dialog is already up.
        guard state.deleteSupported(for: id),
          let connection = state.servers[id: id.serverID]?.connection,
          let index = state.sessions.index(id: id)
        else { return .none }
        // Mirror of `.confirmArchive`: capture rollback info BEFORE mutating (session + list
        // index + pin position + seen baseline), then optimistically remove + persist and run
        // the DELETE. On failure everything is restored locally.
        let session = state.sessions[index]
        let pinIndex = state.pinMutations[id] == nil ? state.pinnedIDs.firstIndex(of: id) : nil
        let seenCount = state.seenCounts[id]
        state.removeRow(id)
        if state.pinMutations[id] == nil { state.pinnedIDs.removeAll { $0 == id } }
        state.seenCounts[id] = nil
        // In-flight guard: a fetch landing during the DELETE window filters this id out and
        // the poll skips — closing the window where a reload could resurrect the removed row.
        state.deletingIDs.insert(id)
        savePins(state)
        saveSeenCounts(state, of: id.serverID)
        let deleteProfile = state.wireProfile(id.scope)
        let deleteQuery = state.searchQuery
        return .concatenate(
          // Tell the parent FIRST (before the DELETE runs) so it can tear the live-chat slot
          // down when this is the slot's session and wipe the cached snapshot — the socket
          // must not keep streaming into (and the cache must not repaint) a deleted session.
          .send(.delegate(.sessionDeleted(id: id))),
          .merge(
            // Cancel any in-flight fetch (list load OR search): one started before this
            // delete could land afterward and resurrect the row we just removed.
            supersedeFetch(id.scope, state),
            .run { [rest] send in
              do {
                try await rest.deleteSession(connection, id.sessionID, deleteProfile)
                await send(.deleteSucceeded(id: id, profileName: deleteProfile))
              } catch {
                await send(.deleteFailed(
                  id: id, session: session, index: index, pinIndex: pinIndex,
                  seenCount: seenCount, searchQuery: deleteQuery, error: asRESTError(error)
                ))
              }
            }
          )
        )

      case let .deleteSucceeded(id, profileName):
        finishRemovalPins(&state, id: id)
        // DELETE landed (an `already_absent` body is success by contract) — clear the
        // transient guard so the poll resumes, and cancel/restart any fetch that started
        // during the window (see `cancelOrRestartFetch`): with the guard now gone, its
        // stale response could resurrect the row. The badge delegate fires on CONFIRMED
        // deletes only — see `Delegate.sessionDeleteSucceeded`.
        state.deletingIDs.remove(id)
        return .merge(
          .send(.delegate(.sessionDeleteSucceeded(id: id, profileName: profileName))),
          cancelOrRestartFetch(id.scope, &state)
        )

      case let .deleteFailed(id, session, index, pinIndex, seenCount, searchQuery, error):
        // The delete didn't take — the server still has the session. Lift the guard and
        // roll back (rollback rule: `rollBackFailedRemoval`). A missing-endpoint verdict
        // (`isMissingEndpointVerdict`) → flip the capability off SILENTLY, no banner,
        // like the other capability flips (the flag is server-wide, so it applies
        // whatever the context). Anything else surfaces the banner.
        state.deletingIDs.remove(id)
        rollBackFailedRemoval(
          &state, id: id, session: session, index: index, pinIndex: pinIndex,
          seenCount: seenCount, searchQuery: searchQuery
        )
        if error.isMissingEndpointVerdict {
          state.servers[id: id.serverID]?.deleteSupported = false
        } else {
          state.loadError = error.sessionMutationBanner("Couldn’t delete the session.")
        }
        return resumeFetch(id.scope, &state)

      case .confirmationDialog:
        return .none

      case let .archiveSucceeded(id):
        finishRemovalPins(&state, id: id)
        // PATCH landed — clear the transient guard so the poll resumes. Cancel/restart any
        // fetch that started during the PATCH window (see `cancelOrRestartFetch`): with
        // the guard now gone, its (stale) response could otherwise resurrect the archived
        // row. Future authoritative fetches exclude archived sessions server-side
        // (`archived=exclude`), so no permanent filter is needed.
        state.archivingIDs.remove(id)
        return cancelOrRestartFetch(id.scope, &state)

      case let .archiveFailed(id, session, index, pinIndex, seenCount, searchQuery, error):
        // The archive didn't take — the server still has the session. Lift the in-flight
        // guard, roll back (rollback rule: `rollBackFailedRemoval`), and surface the error.
        state.archivingIDs.remove(id)
        rollBackFailedRemoval(
          &state, id: id, session: session, index: index, pinIndex: pinIndex,
          seenCount: seenCount, searchQuery: searchQuery
        )
        state.loadError = error.sessionMutationBanner("Couldn’t archive the session.")
        return resumeFetch(id.scope, &state)

      case let .renameButtonTapped(id):
        guard let session = state.sessions[id: id] else { return .none }
        state.renamingID = id
        state.renameDraft = session.title ?? ""
        return .none

      case .confirmRename:
        guard let id = state.renamingID, let session = state.sessions[id: id],
          let connection = state.servers[id: id.serverID]?.connection
        else {
          state.renamingID = nil
          state.renameDraft = ""
          return .none
        }
        // Capture the previous title for rollback, then optimistically apply the trimmed draft
        // (an empty draft clears the title, mirroring the server's null/empty behaviour).
        let previousTitle = session.title
        let trimmed = state.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        state.updateRow(id) { $0.title = trimmed.isEmpty ? nil : trimmed }
        state.renamingID = nil
        state.renameDraft = ""
        // Mark as in-flight (poll skips while set) and cancel any in-flight fetch — one started
        // before this PATCH could land mid-window and clobber the optimistic title with the
        // server's old one. Mirrors archive's protection.
        state.renamingInFlightIDs.insert(id)
        let renameProfile = state.wireProfile(id.scope)
        return .merge(
          supersedeFetch(id.scope, state),
          .run { [rest] send in
            do {
              try await rest.rename(connection, id.sessionID, trimmed, renameProfile)
              await send(.renameSucceeded(id: id))
            } catch {
              await send(.renameFailed(
                id: id, previousTitle: previousTitle, error: asRESTError(error)
              ))
            }
          }
        )

      case let .renameSucceeded(id):
        // PATCH landed — the optimistic title stands; lift the in-flight guard so the poll
        // resumes. Cancel/restart any fetch that started during the PATCH window (see
        // `cancelOrRestartFetch`): with the guard now gone, its (stale) response could
        // otherwise clobber the optimistic title with the server's pre-rename value.
        // Mirrors archiveSucceeded's protection.
        state.renamingInFlightIDs.remove(id)
        return cancelOrRestartFetch(id.scope, &state)

      case let .renameFailed(id, previousTitle, error):
        // The rename didn't take (e.g. a 400 for an over-long/duplicate title) — lift the guard,
        // restore the previous title locally, and surface the error.
        state.renamingInFlightIDs.remove(id)
        state.updateRow(id) { $0.title = previousTitle }
        state.loadError = error.sessionMutationBanner("Couldn’t rename the session.")
        return resumeFetch(id.scope, &state)

      case .cancelRename:
        state.renamingID = nil
        state.renameDraft = ""
        return .none

      case .newSessionButtonTapped:
        return .send(.delegate(.createSession(initialComposerText: nil)))

      case .archivedButtonTapped:
        // New presentation → new generation: outcomes of DELETEs initiated under an
        // earlier presentation must not be re-injected into this one (see
        // `archivedSheetGeneration`).
        state.archivedSheetGeneration += 1
        // The sheet shows what the pills show, with each server's delete verdict: an
        // already-flipped flag hides the sheet's Delete affordances from the start.
        state.archived = ArchivedSessionsFeature.State(
          sources: state.shownScopes.compactMap { scope in
            guard let server = state.servers[id: scope.serverID], let connection = server.connection
            else { return nil }
            return ArchivedSessionsFeature.Source(
              scope: scope, connection: connection, hasProfiles: server.profilesSupported,
              deleteSupported: server.deleteSupported, origin: state.origin(of: scope)
            )
          },
          now: state.now
        )
        return .none

      case let .archived(.presented(.delegate(.openSession(session)))):
        // Open from the archived sheet → dismiss it and resume in the main stack.
        state.archived = nil
        return .send(.delegate(.openSession(session)))

      case let .archived(.presented(.delegate(.deleted(id, session, index)))):
        // A delete inside the archived sheet. The sheet already removed the row
        // optimistically; the DELETE round-trip runs HERE — a presented child's effects
        // are cancelled on dismissal, so a sheet-run DELETE racing Done/swipe-down would
        // be silently dropped after the cache wipe already happened. Forward as this
        // list's own `sessionDeleted` FIRST so `AppFeature` wipes the cached snapshot +
        // turn anchor and tears the live-chat slot down when the id matches (an archived
        // session CAN be the slot: opening one from the sheet resumes it without
        // un-archiving, and another client can archive the slot's session).
        guard let source = state.archived?.source(of: id) else { return .none }
        let connection = source.connection
        let profileName = source.wireProfile
        // Stamp the round-trip with the CURRENT presentation so its outcome can only be
        // re-injected into this sheet instance (id alone is ambiguous after a
        // dismiss-and-reopen re-deletes the same session).
        let generation = state.archivedSheetGeneration
        return .concatenate(
          .send(.delegate(.sessionDeleted(id: id))),
          .run { [rest] send in
            do {
              try await rest.deleteSession(connection, id.sessionID, profileName)
              await send(.archivedDeleteSucceeded(
                id: id, profileName: profileName, generation: generation
              ))
            } catch {
              await send(.archivedDeleteFailed(
                id: id, session: session, index: index, generation: generation,
                error: asRESTError(error)
              ))
            }
          }
        )

      case let .archivedDeleteSucceeded(id, profileName, generation):
        finishRemovalPins(&state, id: id)
        // Server confirmed the sheet-initiated delete → the badge delegate fires (see
        // `Delegate.sessionDeleteSucceeded`), and the outcome is re-injected into the
        // sheet ONLY while the SAME presentation (`generation`) still owns this delete
        // (its `deletingIDs` guard holds the id) — a dismissed sheet has nothing to
        // update, and a re-opened one is a different generation whose fresh fetch (or
        // own re-delete of the same id) this must not touch.
        let confirmed: Effect<Action> = .send(
          .delegate(.sessionDeleteSucceeded(id: id, profileName: profileName))
        )
        guard generation == state.archivedSheetGeneration,
          state.archived?.deletingIDs.contains(id) == true
        else { return confirmed }
        return .merge(confirmed, .send(.archived(.presented(.deleteSucceeded(id: id)))))

      case let .archivedDeleteFailed(id, session, index, generation, error):
        // Re-inject into the sheet while the SAME presentation still owns the delete
        // (rollback + capability verdict happen there, and `deleteUnsupported` mirrors
        // back here). With the sheet gone — or the outcome stamped by a PREVIOUS
        // presentation (a stale failure must not clear a re-opened sheet's own guard and
        // resurrect its row) — the outcome must not vanish: apply the capability
        // verdict — it's server-wide — or the failure banner to the list itself.
        if generation == state.archivedSheetGeneration,
          state.archived?.deletingIDs.contains(id) == true {
          return .send(.archived(.presented(.deleteFailed(
            id: id, session: session, index: index, error: error
          ))))
        }
        if error.isMissingEndpointVerdict {
          state.servers[id: id.serverID]?.deleteSupported = false
        } else {
          state.loadError = error.sessionMutationBanner("Couldn’t delete the session.")
        }
        return .none

      case let .archived(.presented(.delegate(.deleteUnsupported(server)))):
        // A delete inside the archived sheet answered 404/405 — mirror the capability
        // verdict onto the list's own flag so its Delete affordances hide too.
        state.servers[id: server]?.deleteSupported = false
        return .none

      case .archived:
        return .none

      // MARK: Profiles

      case let .profilesLoaded(id, .success(result)):
        guard var server = state.servers[id: id] else { return .none }
        server.profilesSupported = true
        server.needsProfilesProbe = false
        server.profiles = .profiles(result, keeping: server.pendingProfileRenames)
        state.servers[id: id] = server
        // Persisted on every successful probe: `AppFeature` reads it as "this agent has the
        // profiles API", so the next launch scopes chats opened before its own probe answers
        // (#114).
        preferences.saveProfilesSupported(id, true)
        return loadProbed(id, &state)

      case let .profilesLoaded(id, .failure(error)):
        guard state.servers[id: id] != nil else { return .none }
        if error == .notFound {
          // Definitive: an old agent. Its one list is unscoped from now on.
          preferences.forgetProfiles(of: id)
          state.servers[id: id]?.profilesSupported = false
          state.servers[id: id]?.profiles = []
        }
        // Anything else is no verdict: what is known of the server's profiles stays, and so do
        // their rows. The next load asks again.
        state.servers[id: id]?.needsProfilesProbe = error != .notFound
        return loadProbed(id, &state)

      case .addProfileTapped:
        let servers = state.addProfileServers
        // The pill's server, else the last used one, else the first that has profiles.
        let wanted = state.filter.serverID ?? preferences.loadLastUsedServer()
        guard let start = servers.first(where: { $0.id == wanted }) ?? servers.first
        else { return .none }
        state.addProfile = AddProfileFeature.State(
          connection: start.connection, servers: servers, showsServerRow: state.servers.count > 1
        )
        return .none

      case let .addProfile(.presented(.delegate(.created(name, connection)))):
        state.addProfile = nil
        return showCreatedProfile(name, on: connection.serverID, &state)

      case .addProfile:
        return .none

      case let .renameProfileSucceeded(name, newName, server):
        let server = server ?? state.runningServerID
        state.servers[id: server]?.pendingProfileRenames.remove(id: name)
        state.servers[id: server]?.profiles.renameProfile(name, to: newName)
        renameStoredProfile(&state, from: name, to: newName, on: server)
        state.settings?.updatePages(of: server) { $0.profileRenamed(name, to: newName) }
        return .none

      case let .renameProfileFailed(name, server):
        state.servers[id: server ?? state.runningServerID]?.pendingProfileRenames.remove(id: name)
        showProfileChangeFailure(&state, "Couldn’t rename the profile.", name, server)
        return .none

      case let .deleteProfileSucceeded(name, server):
        let server = server ?? state.runningServerID
        state.settings?.updatePages(of: server) { $0.profileDeleted(name) }
        // The next new chat can't start in it.
        if preferences.loadLastUsedProfile(server) == name {
          preferences.saveLastUsedProfile(server, ProfileKey.defaultName)
        }
        state.servers[id: server]?.profiles.remove(id: name)
        state.servers[id: server]?.pendingProfileRenames.remove(id: name)
        dropGoneScopes(&state)
        return collapseHiddenCronJob(&state)

      case let .deleteProfileFailed(server):
        showProfileChangeFailure(&state, "Couldn’t delete the profile.", nil, server)
        return .none

      case let .settings(.presented(.delegate(.server(connection, delegate)))):
        return reduceServerPage(delegate, on: connection, &state)

      case let .settings(.presented(.delegate(.serverAdded(connection)))):
        return .send(.serverAdded(connection))

      case let .settings(.presented(.delegate(.defaultSwipeActionChanged(action)))):
        // Mirror the new default immediately (Settings already persisted it) so the swipe
        // rows are right the moment the tab is left.
        state.defaultSwipeAction = action
        return .none

      case let .settings(.presented(.delegate(.liveActivityToggled(enabled)))):
        return .send(.delegate(.liveActivityToggled(enabled)))

      case let .settings(.presented(.delegate(.liveActivityShowsTitlesToggled(shows)))):
        return .send(.delegate(.liveActivityShowsTitlesToggled(shows)))

      case .settings:
        return .none

      case .delegate:
        return .none
      }
    }
    .ifLet(\.$settings, action: \.settings) {
      SettingsFeature()
    }
    .ifLet(\.$archived, action: \.archived) {
      ArchivedSessionsFeature()
    }
    .ifLet(\.$addProfile, action: \.addProfile) {
      AddProfileFeature()
    }
    .ifLet(\.$confirmationDialog, action: \.confirmationDialog)
    // An open Settings tab can stay up for a long time (the old sheet was short-lived) while
    // the list underneath keeps polling: mirror the facts `seedSettings` copied, so a capability
    // flip or a re-auth's new connection reaches it in the same action that changed it. A server's
    // name goes the other way. A no-op while the tab is closed.
    Reduce { state, _ in
      state.syncSettingsSeed()
      return .none
    }
  }

  private func retireMigrationPin(server: ServerID, id: Session.ID) {
    guard var migration = preferences.loadPinMigration(server) else { return }
    migration.pendingIDs.removeAll { $0.matches(id) }
    preferences.savePinMigration(server, migration)
  }

  /// What a server's page in Settings asks for, with the connection of that page.
  private func reduceServerPage(
    _ delegate: ServerPageFeature.Action.Delegate, on connection: ServerConnection,
    _ state: inout State
  ) -> Effect<Action> {
    let server = connection.serverID
    let isRunning = server == state.runningServerID
    switch delegate {
    case .tokenSaved:
      // Read first: `adopt` clears a missing sign-in.
      let problem = state.servers[id: server]?.problem
      state.adopt(connection)
      // The open chat can be on this server, whichever one the app runs: it takes the new token
      // like after a sign-in by the same user.
      let routed = Effect<Action>.send(.delegate(.serverSignedIn(connection, sameUser: true)))
      return problem == nil ? routed : .merge(routed, .send(.serverReconnected(server)))

    case .reconnect:
      // Manual reconnect = re-fetch the server's list over REST.
      return isRunning ? .send(.pulledToRefresh) : .send(.serverReconnected(server))

    case let .signedIn(sameUser):
      let routed = Effect<Action>.send(.delegate(.serverSignedIn(connection, sameUser: sameUser)))
      guard sameUser else {
        // `AppFeature` drops what was the old user's. With one server it builds a fresh list:
        // drop Settings here first, so its effects end with it.
        if isRunning, state.servers.count == 1 { state.closeSettingsTab() }
        return routed
      }
      state.adopt(connection)
      return .merge(
        routed, isRunning ? .send(.pulledToRefresh) : .send(.serverReconnected(server))
      )

    case .installPushPlugin:
      // The push guide's "Ask agent" → leave Settings and open a new chat with the install
      // prompt pre-filled, on the server of that page, whichever one the app runs. The page asks
      // only with a sign-in (`SettingsServer.canAskAgent`).
      state.closeSettingsTab()
      return .send(.delegate(.createSession(
        initialComposerText: PushSetup.installPrompt, server: server
      )))

    case let .profileCreated(name, connection):
      // The Server row of the Add profile screen can name another server than the page's.
      return showCreatedProfile(name, on: connection.serverID, &state)

    case let .renameProfile(name, newName):
      return renameProfile(&state, name, to: newName, on: connection)

    case let .deleteProfile(name):
      return deleteProfile(name, on: connection)

    case .removeServer:
      // The last server is the full sign-out, which drops this whole list: close Settings first,
      // so its effects end with it. With others, only this page goes.
      if state.servers.count == 1 { state.closeSettingsTab() }
      return .send(.delegate(.removeServer(server)))
    }
  }

  /// Rename a profile. Confirmed-first, NOT optimistic like the session rename: a session opened
  /// before the reply takes its profile name, and so its draft's key, from here (#183). After a
  /// failed rename that draft would be out of reach under a name another profile may own.
  private func renameProfile(
    _ state: inout State, _ name: String, to newName: String, on connection: ServerConnection
  ) -> Effect<Action> {
    if let known = state.servers[id: connection.serverID]?.profiles,
      let index = known.index(id: name) {
      state.servers[id: connection.serverID]?.pendingProfileRenames.updateOrAppend(
        PendingProfileRename(profile: known[index], index: index)
      )
    }
    return .run { [profiles] send in
      let server = connection.serverID
      do {
        try await profiles.rename(connection, name, newName)
        await send(.renameProfileSucceeded(name: name, newName: newName, server: server))
      } catch {
        await send(.renameProfileFailed(name: name, server: server))
      }
    }
  }

  private func deleteProfile(_ name: String, on connection: ServerConnection) -> Effect<Action> {
    .run { [profiles] send in
      let server = connection.serverID
      do {
        try await profiles.delete(connection, name)
        await send(.deleteProfileSucceeded(name: name, server: server))
      } catch {
        await send(.deleteProfileFailed(server: server))
      }
    }
  }

  /// A refused profile change is shown on the server's open page, else on the list.
  private func showProfileChangeFailure(
    _ state: inout State, _ message: String, _ name: String?, _ server: ServerID?
  ) {
    let server = server ?? state.runningServerID
    let shown = state.settings?.updatePages(of: server) {
      $0.profileChangeFailed(name, message: message)
    }
    if shown != true { state.loadError = message }
  }

  /// A confirmed profile rename: move the list's keys, the stored pins, seen counts and pin
  /// migration of `server`, and the pills' choice, to the new name. `AppFeature` moves the chat
  /// store.
  private func renameStoredProfile(
    _ state: inout State, from old: String, to new: String, on server: ServerID
  ) {
    state.renameProfileKeys(from: old, to: new, on: server)
    savePins(state)
    saveSeenCounts(state, of: server)
    preferences.saveSessionFilter(state.filter)
    if preferences.loadLastUsedProfile(server) == old {
      preferences.saveLastUsedProfile(server, new)
    }
    if var migration = preferences.loadPinMigration(server) {
      migration.pendingIDs = migration.pendingIDs.map {
        $0.renamingProfile(old, to: new, on: server)
      }
      preferences.savePinMigration(server, migration)
    }
  }

  private func finishRemovalPins(_ state: inout State, id: Session.ID) {
    // Confirmed removal supersedes a pending pin's rollback, without canceling its RPC.
    state.pinMutations[id]?.previousIndex = nil
    state.pinnedIDs.removeAll { $0.matches(id) }
    savePins(state)
  }

  private func setPinned(_ state: inout State, id: Session.ID, pinned: Bool) -> Effect<Action> {
    guard state.canChangePin(id: id), state.pinnedIDs.contains(id) != pinned else { return .none }
    let previousIndex = state.pinnedIDs.firstIndex(of: id)
    if pinned { state.pinnedIDs.append(id) }
    else { state.pinnedIDs.removeAll { $0 == id } }
    savePins(state)
    // A server-keyed checkpoint is also evidence of pin capability. Search omits
    // pinned, so it must use that evidence rather than the individual search row.
    guard let server = state.servers[id: id.serverID], server.profilesSupported,
      let connection = server.connection,
      preferences.loadPinMigration(server.id) != nil
        || (!state.isSearching && state.sessions[id: id]?.pinned != nil)
    else { return .none }

    let mutation = PinMutation(pinned: pinned, previousIndex: previousIndex,
      profileName: id.scope.profileName)
    state.pinMutations[id] = mutation
    return .run { [rest] send in
      let error: RESTError?
      do {
        try await rest.setPinned(connection, id.sessionID, pinned, mutation.profileName)
        error = nil
      } catch let failure { error = asRESTError(failure) }
      await send(.pinWriteFinished(id: id, profileName: mutation.profileName, error: error))
    }
  }

  private func applyChats(
    of scope: SessionScope, _ result: Result<[Session], RESTError>, replacesAll: Bool,
    _ state: inout State
  ) -> Effect<Action> {
    let server = scope.serverID
    switch result {
    case let .success(sessions):
      let hadProblem = state.servers[id: server]?.problem != nil
      state.servers[id: server]?.loadProblems[scope.profileName] = nil
      // While it could not be reached it could not be set up for push either.
      let push = hadProblem && state.servers[id: server]?.problem == nil
        ? probePush(of: server, state) : .none
      // Loading clears old errors; keep mutation failures raised during this fetch.
      // Belt-and-suspenders: drop any session whose archive PATCH or DELETE is still in
      // flight, so a fetch that completes during that window can't repopulate the removed row.
      let inFlight = state.archivingIDs.union(state.deletingIDs)
      let filtered = inFlight.isEmpty
        ? sessions
        : sessions.filter { !inFlight.contains($0.id) }
      // The list AND search endpoints can return the same session id more than once
      // (#78). `IdentifiedArray(uniqueElements:)` preconditions on unique ids and
      // trapped in the field, so dedupe first — keep the FIRST occurrence (server order).
      if replacesAll, state.isSearching { state.sessions = [] }
      state.sessions.replaceRows(of: scope, with: filtered)
      // Only an unfiltered response feeds the widgets' source. A search cancels every list load
      // and the other way round, so the response landing now is the one the current query
      // started: searching ⇔ a search response.
      if !state.isSearching {
        var rows = state.statusSessions ?? []
        rows.replaceRows(of: scope, with: filtered)
        state.statusSessions = rows
      }
      if !state.awaitsCronJobs(scope) { state.pendingScopes.remove(scope) }
      // Before the seeding and the pin reconcile below, which look rows up by their exact id.
      // Persisted at once: the next `reloadPrefs` reads the store.
      if state.resolveStoredProfiles() {
        savePins(state)
        saveSeenCounts(state, of: server)
      }
      let visible = state.sessions.filter { $0.id.scope == scope }
      // Seed last-seen counts for newly-discovered sessions so they don't all show as
      // unread on first sight; only later increases flag unread.
      var seeded = false
      for session in visible where state.seenCounts[session.id] == nil {
        state.seenCounts[session.id] = session.messageCount ?? 0
        seeded = true
      }
      var effects = [push]
      if seeded { saveSeenCounts(state, of: server) }
      // Only a capable list reconciles membership. Search never imports pins or
      // enrolls legacy migration, and absent/nil list rows leave pending IDs intact.
      if state.servers[id: server]?.profilesSupported == true, !state.isSearching,
        let connection = state.servers[id: server]?.connection,
        visible.contains(where: { $0.pinned != nil }) {
        let oldPins = state.pinnedIDs
        var migration = preferences.loadPinMigration(server)
          ?? PinMigration(pendingIDs: oldPins.filter { $0.serverID == server })
        migration.pendingIDs = migration.pendingIDs.resolvingProfiles(from: visible.ids)
        migration.pendingIDs.removeAll { id in
          visible[id: id]?.pinned == true && state.canChangePin(id: id)
        }
        // Upload only pins the user still has: a local-only unpin (server writes off this
        // launch) leaves its id pending, and pushing it would re-pin it everywhere.
        for session in visible where migration.pendingIDs.contains(session.id)
          && state.pinnedIDs.contains(session.id)
          && session.pinned == false && state.canChangePin(id: session.id) {
          let mutation = PinMutation(pinned: true,
            previousIndex: state.pinnedIDs.firstIndex(of: session.id),
            profileName: scope.profileName)
          state.pinMutations[session.id] = mutation
          effects.append(.run { [rest] send in
            let error: RESTError?
            do {
              try await rest.setPinned(connection, session.sessionID, true, mutation.profileName)
              error = nil
            } catch let failure { error = asRESTError(failure) }
            await send(.pinMigrationFinished(server: server, id: session.id,
              profileName: mutation.profileName, error: error))
          })
        }
        // Persist before dispatch, but retire only explicit true or acknowledged writes.
        preferences.savePinMigration(server, migration)
        let pending = Set(migration.pendingIDs)
        let unpinned = Set(visible.filter {
          $0.pinned == false && !pending.contains($0.id) && state.pinMutations[$0.id] == nil
        }.map(\.id))
        state.pinnedIDs.removeAll { unpinned.contains($0) }
        var membership = Set(state.pinnedIDs)
        for session in visible where session.pinned == true && state.pinMutations[session.id] == nil {
          if membership.insert(session.id).inserted { state.pinnedIDs.append(session.id) }
        }
        if state.pinnedIDs != oldPins { savePins(state) }
      }
      return .merge(effects)

    case let .failure(error):
      // The server's own line says it, above the list. What was loaded from it stays.
      state.pendingScopes.remove(scope)
      state.servers[id: server]?.loadProblems[scope.profileName] = ServerProblem(error)
      // The profile, or the whole profiles API, may be gone: look before the next load.
      if error == .notFound, state.servers[id: server]?.profilesSupported == true {
        state.servers[id: server]?.needsProfilesProbe = true
      }
      return .none
    }
  }

  /// Refresh "now" + the section calendar, clear errors, and reload what is stored: the server
  /// list, the sign-ins that were not readable yet, and the non-secret prefs (seen counts, pins,
  /// swipe action, tips dismissal). Before every load.
  private func reloadPrefs(_ state: inout State) {
    state.now = now
    state.calendar = calendar
    state.loadError = nil
    state.syncServers(preferences)
    for id in state.servers.ids {
      state.servers[id: id]?.readSignIn(keychain: keychain, bearerTokens: bearerTokens)
    }
    let servers = state.servers.ids.elements
    state.seenCounts = servers.map(preferences.loadSeenCounts)
      .reduce(into: [:]) { $0.merge($1) { first, _ in first } }
    state.pinnedIDs = preferences.loadPins(of: servers)
    state.defaultSwipeAction = preferences.loadDefaultSessionSwipeAction()
    state.showsOnboardingTips = !preferences.loadOnboardingTipsDismissed()
  }

  private func savePins(_ state: State) {
    preferences.savePins(state.pinnedIDs, of: state.servers.ids.elements)
  }

  private func saveSeenCounts(_ state: State, of server: ServerID) {
    preferences.saveSeenCounts(server, state.seenCounts.filter { $0.key.serverID == server })
  }

  /// Reload everything: every server and profile, or the running search.
  private func load(_ state: inout State) -> Effect<Action> {
    reloadPrefs(&state)
    return state.isSearching ? search(&state) : load(state.scopes, &state)
  }

  /// Load the list of `scopes`, each by itself. A server whose profiles are to be asked first
  /// loads them all once it answered; one without a sign-in is not asked at all.
  private func load(_ scopes: [SessionScope], _ state: inout State) -> Effect<Action> {
    // The open job's runs refresh with every load of its server (poll, pull-to-refresh, the Run
    // now success), alongside — never inside — the list effect. Only while the Cron Jobs tab is
    // on screen (never on the Sessions tab or while searching).
    var effects: [Effect<Action>] = []
    if state.effectiveTab == .cron, let job = state.expandedCronJobID,
      scopes.contains(loadedScope(of: job, state)) {
      effects.append(fetchExpandedCronRuns(state))
    }
    effects.append(.cancel(id: CancelID.search))
    var probed = Set<ServerID>()
    for scope in scopes {
      guard let server = state.servers[id: scope.serverID] else { continue }
      guard let connection = server.connection, !server.needsProfilesProbe else {
        if probed.insert(server.id).inserted { effects.append(probeProfiles(of: server.id, &state)) }
        continue
      }
      state.pendingScopes.insert(scope)
      effects.append(loadList(
        of: scope, on: connection, profile: server.wireProfile(scope.profileName),
        cronJobsSupported: server.cronJobsSupported
      ))
    }
    return .merge(effects)
  }

  /// The two source slices of one server and profile, then its cron jobs.
  private func loadList(
    of scope: SessionScope, on connection: ServerConnection, profile: String?,
    cronJobsSupported: Bool
  ) -> Effect<Action> {
    .run { [rest, profiles] send in
      await send(.chatsLoaded(
        scope,
        fetchSessions(rest: rest, profiles: profiles, connection: connection, profile: profile),
        replacesAll: false
      ))
      // Refresh the cron jobs in the SAME effect, after the list, so the two responses
      // arrive in a deterministic order (no racy merge). Skipped once the agent proved it lacks
      // the API.
      if cronJobsSupported {
        await send(.cronJobsLoaded(
          scope, fetchCronJobs(rest: rest, connection: connection, profile: profile)
        ))
      }
    }
    .cancellable(id: CancelID.fetch(scope), cancelInFlight: true)
    .cancellable(id: CancelID.refreshes(scope.serverID))
  }

  /// Ask what the pills show for the current query: one effect, every server and profile at the
  /// same time, each answer sent on as it comes.
  private func search(_ state: inout State, debounced: Bool = false) -> Effect<Action> {
    struct Source {
      var scope: SessionScope
      var connection: ServerConnection
      var profile: String?
    }
    let sources = state.shownScopes.compactMap { scope -> Source? in
      guard let server = state.servers[id: scope.serverID], let connection = server.connection
      else { return nil }
      return Source(
        scope: scope, connection: connection, profile: server.wireProfile(scope.profileName)
      )
    }
    let cancelled = cancelLoads(state)
    let asked = Set(sources.map(\.scope))
    // While the user types nothing is asked yet: only what a list load left open stays open.
    state.pendingScopes = debounced ? state.pendingScopes.intersection(asked) : asked
    let query = state.searchQuery.trimmingCharacters(in: .whitespaces)
    return .merge(
      cancelled,
      .run { [rest, clock] send in
        if debounced { try await clock.sleep(for: .milliseconds(300)) }
        await withTaskGroup(of: (SessionScope, Result<[Session], RESTError>).self) { group in
          for source in sources {
            group.addTask {
              do {
                return (
                  source.scope,
                  .success(try await rest.search(source.connection, query, source.profile))
                )
              } catch {
                return (source.scope, .failure(asRESTError(error)))
              }
            }
          }
          var isFirst = true
          for await (scope, result) in group {
            guard !Task.isCancelled else { return }
            let isGood = if case .success = result { true } else { false }
            await send(.chatsLoaded(scope, result, replacesAll: isFirst && isGood))
            if isGood { isFirst = false }
          }
        }
      }
      .cancellable(id: CancelID.search, cancelInFlight: true)
    )
  }

  /// The query is gone: show the list again as it was, and reload it right away.
  private func leaveSearch(_ state: inout State) -> Effect<Action> {
    if let rows = state.statusSessions { state.sessions = rows }
    return load(&state)
  }

  /// A server's profiles probe answered: load what it has now.
  private func loadProbed(_ id: ServerID, _ state: inout State) -> Effect<Action> {
    dropGoneScopes(&state)
    let collapse = collapseHiddenCronJob(&state)
    reloadPrefs(&state)
    // The list itself loads when the search closes.
    guard !state.isSearching else { return .merge(collapse, search(&state)) }
    // The probe's own failure must not ask again in the same breath: load what is known.
    let needsProbe = state.servers[id: id]?.needsProfilesProbe ?? false
    state.servers[id: id]?.needsProfilesProbe = false
    let loads = load(state.servers[id: id]?.scopes ?? [], &state)
    state.servers[id: id]?.needsProfilesProbe = needsProbe
    return .merge(collapse, loads)
  }

  /// Ask a server for its profiles; the answer loads its sessions.
  private func probeProfiles(of id: ServerID, _ state: inout State) -> Effect<Action> {
    guard let server = state.servers[id: id] else { return .none }
    guard let connection = server.connection else {
      // Nothing to ask with: its line above the list says why. The first load with a sign-in asks.
      state.servers[id: id]?.needsProfilesProbe = true
      state.pendingScopes.subtract(server.scopes)
      state.retryingServerIDs.remove(id)
      return .none
    }
    state.pendingScopes.formUnion(server.scopes)
    return .run { [profiles] send in
      do {
        await send(.profilesLoaded(id, .success(try await profiles.list(connection))))
      } catch {
        await send(.profilesLoaded(id, .failure(asRESTError(error))))
      }
    }
    .cancellable(id: CancelID.profilesProbe(id), cancelInFlight: true)
  }

  /// Drop a server's requests, whose answers would land for its old user or for a server that is
  /// gone. Its list loads are in `refreshes`.
  private func cancelRequests(to id: ServerID) -> Effect<Action> {
    .merge(
      .cancel(id: CancelID.refreshes(id)), .cancel(id: CancelID.profilesProbe(id)),
      .cancel(id: CancelID.pushProbe(id)), .cancel(id: CancelID.pushRegister(id))
    )
  }

  /// Ask a server whether its push plugin is ready. One without a sign-in is asked when it has one.
  private func probePush(of id: ServerID, _ state: State) -> Effect<Action> {
    guard let connection = state.servers[id: id]?.connection else { return .none }
    return .run { [rest] send in
      let status = (try? await rest.pushPluginStatus(connection)) ?? .unknown
      await send(.pushPluginStatusLoaded(id, status))
    }
    .cancellable(id: CancelID.pushProbe(id), cancelInFlight: true)
  }

  /// Register the device token with a server's push plugin, threading the compile-time APNs env +
  /// app version.
  private func registerPush(
    _ token: String, with id: ServerID, _ state: State
  ) -> Effect<Action> {
    guard let connection = state.servers[id: id]?.connection else { return .none }
    return .run { [rest, push] send in
      do {
        try await rest.registerPush(connection, token, PushClient.apnsEnv, push.appVersion())
        await send(.pushRegistered(id))
      } catch {
        await send(.pushRegisterFailed(id, asRESTError(error)))
      }
    }
    .cancellable(id: CancelID.pushRegister(id), cancelInFlight: true)
  }

  /// `State.dropGoneScopes`, with a pills' choice that went with them saved.
  private func dropGoneScopes(_ state: inout State) {
    let filter = state.filter
    state.dropGoneScopes()
    if state.filter != filter { preferences.saveSessionFilter(state.filter) }
  }

  /// Take and store a choice of the pills. The list only shows less or more of what is loaded; a
  /// running search asks again.
  private func applyFilter(_ filter: SessionFilter, _ state: inout State) -> Effect<Action> {
    guard filter != state.filter else { return .none }
    state.filter = filter
    preferences.saveSessionFilter(filter)
    let collapse = collapseHiddenCronJob(&state)
    return .merge(collapse, state.isSearching ? search(&state) : .none)
  }

  /// A profile was just created: the pills switch to it, and its server is read again.
  private func showCreatedProfile(
    _ name: String, on id: ServerID, _ state: inout State
  ) -> Effect<Action> {
    guard state.servers[id: id] != nil else { return .none }
    state.servers[id: id]?.profilesSupported = true
    state.servers[id: id]?.profiles.append(Profile(name: name))
    return .merge(
      applyFilter(SessionFilter(serverID: id, profileName: name), &state),
      probeProfiles(of: id, &state)
    )
  }

  private func cancelLoads(_ state: State) -> Effect<Action> {
    .merge(Set(state.scopes).union(state.pendingScopes).map { .cancel(id: CancelID.fetch($0)) })
  }

  /// A change to a row starts: a load or search under way could bring the old row back.
  private func supersedeFetch(_ scope: SessionScope, _ state: State) -> Effect<Action> {
    .merge(.cancel(id: CancelID.fetch(scope)), .cancel(id: CancelID.search))
  }

  /// A refused change stopped the scope's load (`supersedeFetch`): start it again, or nothing
  /// would, since the poll waits for it.
  private func resumeFetch(_ scope: SessionScope, _ state: inout State) -> Effect<Action> {
    if state.isSearching { return state.pendingScopes.isEmpty ? .none : search(&state) }
    return state.pendingScopes.contains(scope) ? load([scope], &state) : .none
  }

  /// A successful archive/delete/rename just lifted its in-flight guard — that guard was
  /// the only thing filtering the removed/renamed row out of a landing response, so a
  /// fetch that started during the RPC window must not deliver its stale response now.
  /// When one is actually pending (`pendingScopes`, or an active search whose debounced fetch
  /// may be in flight — and the poll is paused while searching, so nothing would
  /// self-heal), RESTART the current-context fetch: it supersedes the stale one
  /// (`cancelInFlight`) and lands an authoritative post-RPC response instead of stranding
  /// a stuck spinner or stale search results. Otherwise a bare cancel suffices (the poll
  /// is the backstop). Only the row's own server and profile is concerned. A JUST-CLEARED search
  /// is covered by `pendingScopes`: clearing the query reloads everything (`leaveSearch`) — the
  /// debounced search effect is the only fetch that marks nothing.
  private func cancelOrRestartFetch(
    _ scope: SessionScope, _ state: inout State
  ) -> Effect<Action> {
    if state.isSearching { return load(&state) }
    guard state.pendingScopes.contains(scope) else {
      return .cancel(id: CancelID.fetch(scope))
    }
    reloadPrefs(&state)
    return load([scope], &state)
  }

  /// THE rollback rule for a failed archive/delete RPC (the server still has the session,
  /// so the optimistic removal must be undone). Two halves, deliberately asymmetric:
  ///
  /// - **Pin + seen baseline: ALWAYS restored and persisted.** Both are stored for every
  ///   profile of the server at once, keyed by `ChatID`, so the restore is correct whatever
  ///   list the UI shows now; skipping it would permanently lose the pin/unread baseline for
  ///   a session the server kept.
  /// - **The row re-insert applies ONLY while the list still shows the SAME (raw) search query
  ///   the RPC was issued under**, and the row's server and profile are still there. After a
  ///   query change the saved index points into a DIFFERENT result set (the poll is paused while
  ///   searching, so a wrong-query row would stick). A skipped re-insert self-heals: the
  ///   original context's next fetch returns the still-existing row. The unfiltered rows, which
  ///   no query touches, get it back always.
  private func rollBackFailedRemoval(
    _ state: inout State, id: Session.ID, session: Session, index: Int,
    pinIndex: Int?, seenCount: Int?, searchQuery: String
  ) {
    if let pinIndex {
      let pinAt = min(pinIndex, state.pinnedIDs.count)
      state.pinnedIDs.insert(id, at: pinAt)
    }
    state.seenCounts[id] = seenCount
    savePins(state)
    saveSeenCounts(state, of: id.serverID)
    guard state.scopes.contains(id.scope) else { return }
    if searchQuery == state.searchQuery {
      let insertAt = min(index, state.sessions.count)
      state.sessions.insert(session, at: insertAt)
    }
    if state.statusSessions != nil, state.statusSessions?[id: id] == nil {
      state.statusSessions?.append(session)
    }
  }

  /// Whether the push card is currently snoozed — a persisted `until` exists and `now` is
  /// still before it. A cleared snooze (authorized/logout) or an elapsed window returns `false`.
  private func isPushPromptSnoozed() -> Bool {
    guard let snooze = preferences.loadPushPromptSnooze() else { return false }
    return now < snooze.until
  }

  /// Seed the Settings tab from the list's current facts. Fresh on every visit (the tab's
  /// state is dropped on leave), so a capability flip or pref change since the last visit is
  /// always reflected. What each server supports follows in `syncSettingsSeed`.
  private func seedSettings(_ state: inout State) {
    state.settings = SettingsFeature.State(
      connection: state.connection,
      servers: preferences.loadServers(),
      defaultSwipeAction: state.defaultSwipeAction,
      liveActivityEnabled: preferences.loadLiveActivityEnabled(),
      liveActivityShowsTitles: preferences.loadLiveActivityShowsTitles()
    )
  }

  /// Fetch the expanded job's recent runs (`GET /api/cron/jobs/{id}/runs`, capped to
  /// `cronPeekLimit`, profile-scoped like the jobs fetch). A no-op with nothing expanded or
  /// on an agent without the jobs API. `cancelInFlight` on its own id: a refresh or a switch
  /// supersedes the previous fetch without touching the list load.
  private func fetchExpandedCronRuns(_ state: State) -> Effect<Action> {
    guard let jobID = state.expandedCronJobID, let server = state.servers[id: jobID.serverID],
      server.cronJobsSupported, let connection = server.connection
    else { return .none }
    return .run { [rest, profile = server.wireProfile(jobID.profile.name)] send in
      await send(fetchCronRuns(rest: rest, connection: connection, jobID: jobID, profile: profile))
    }
    .cancellable(id: CancelID.cronRuns, cancelInFlight: true)
  }

  /// A jobs-only refetch, outside the list load (a cron action changed a job, not the list).
  private func refetchCronJobs(_ scope: SessionScope, _ state: State) -> Effect<Action> {
    guard let connection = state.servers[id: scope.serverID]?.connection else { return .none }
    return .run { [rest, profile = state.wireProfile(scope)] send in
      await send(.cronJobsLoaded(
        scope, fetchCronJobs(rest: rest, connection: connection, profile: profile)
      ))
    }
    .cancellable(id: CancelID.refreshes(scope.serverID))
  }

  /// The load a job comes from. A server without the profiles API lists the jobs of all its
  /// profiles in its one load.
  private func loadedScope(of job: CronJobID, _ state: State) -> SessionScope {
    state.servers[id: job.serverID]?.profilesSupported == true
      ? job.scope : SessionScope(serverID: job.serverID)
  }

  /// The banner for a confirmed delete that hits the job's in-flight guard.
  static let cronJobBusyMessage = "Another action on this job is still running. Try again in a moment."

  /// Collapse the expanded job: clear the id and its runs slot, and cancel a runs fetch in
  /// flight. THE one collapse path (tap, deleting the expanded job, `collapseHiddenCronJob`).
  private func collapseExpandedCronJob(_ state: inout State) -> Effect<Action> {
    state.expandedCronJobID = nil
    state.expandedCronRuns = nil
    state.expandedCronRunsFailed = false
    return .cancel(id: CancelID.cronRuns)
  }

  /// Collapse the expanded job when it is no longer on screen: gone from its server's jobs, or
  /// hidden by the pills.
  private func collapseHiddenCronJob(_ state: inout State) -> Effect<Action> {
    guard let id = state.expandedCronJobID,
      state.cronJobs[id: id] == nil || !state.filter.shows(id.scope)
    else { return .none }
    return collapseExpandedCronJob(&state)
  }

  /// Shared trigger/pause/resume/delete flow: guard against a double-fire while the job's
  /// RPC is in flight, then run it and funnel the outcome through `.cronJobActionFinished`.
  /// It goes to the job's own server and profile, like the fetch it came from.
  private func performCronAction(
    _ state: inout State,
    id: CronJobID,
    kind: Action.CronJobActionKind,
    rpc: @escaping @Sendable (HermesRESTClient, ServerConnection, String, String?) async throws -> Void
  ) -> Effect<Action> {
    guard !state.cronActionInFlightIDs.contains(id), let server = state.servers[id: id.serverID],
      let connection = server.connection
    else { return .none }
    state.cronActionInFlightIDs.insert(id)
    let profile = server.wireProfile(id.profile.name)
    return .run { [rest] send in
      do {
        try await rpc(rest, connection, id.jobID, profile)
        await send(.cronJobActionFinished(id: id, kind: kind, error: nil))
      } catch let error as RESTError {
        await send(.cronJobActionFinished(id: id, kind: kind, error: error))
      } catch {
        await send(.cronJobActionFinished(id: id, kind: kind, error: .unreachable))
      }
    }
  }

  /// Stored at once, not in an effect: a write still under way when the server is removed would
  /// bring its counts back.
  private func markLocallyRead(_ id: Session.ID, state: inout State) {
    guard let session = state.sessions[id: id] else { return }
    // Preserve the legacy device watermark for older agents. The app-level common-open
    // path owns the shared server acknowledgement so archived and push opens cannot bypass it.
    state.seenCounts[id] = session.messageCount ?? state.seenCounts[id] ?? 0
    if session.unread != nil {
      state.updateRow(id) { $0.unread = false }
    }
    saveSeenCounts(state, of: id.serverID)
  }
}

private extension SessionListFeature.Action {
  /// The server whose answer to a change this is; `nil` for every other action.
  var changedServer: ServerID? {
    switch self {
    case let .archiveSucceeded(id), let .renameSucceeded(id): id.serverID
    case let .archiveFailed(id, _, _, _, _, _, _), let .deleteFailed(id, _, _, _, _, _, _):
      id.serverID
    case let .deleteSucceeded(id, _), let .archivedDeleteSucceeded(id, _, _),
      let .archivedDeleteFailed(id, _, _, _, _), let .renameFailed(id, _, _),
      let .pinWriteFinished(id, _, _), let .pinMigrationFinished(_, id, _, _):
      id.serverID
    case let .cronJobActionFinished(id, _, _): id.serverID
    case let .renameProfileSucceeded(_, _, server), let .renameProfileFailed(_, server),
      let .deleteProfileSucceeded(_, server), let .deleteProfileFailed(server):
      server
    default: nil
    }
  }
}

private enum SessionListCalendarKey: DependencyKey {
  static let liveValue = Calendar.autoupdatingCurrent
  // Same value as `State.calendar`'s default so capturing it on load is a no-op diff in
  // every exhaustive TestStore; date-section tests override it with a pinned calendar.
  static let testValue = Calendar.autoupdatingCurrent
}

public extension DependencyValues {
  /// The calendar the session list's date sections bucket with. A dedicated key rather than
  /// the library's `\.calendar`, whose test value is unimplemented — reading that from the
  /// shared `reloadPrefs` would report an issue in every suite that loads the list.
  var sessionListCalendar: Calendar {
    get { self[SessionListCalendarKey.self] }
    set { self[SessionListCalendarKey.self] = newValue }
  }
}

/// Fetch the cron jobs of one profile; nil (no profiles API) omits the param (see
/// `rest.cronJobs`).
private func fetchCronJobs(
  rest: HermesRESTClient,
  connection: ServerConnection,
  profile: String?
) async -> Result<[CronJob], RESTError> {
  do {
    return .success(try await rest.cronJobs(connection, profile))
  } catch {
    return .failure(asRESTError(error))
  }
}

/// Fetch one job's recent runs (capped to `cronPeekLimit`) and map to a response tagged with
/// the job, so a late answer for a job no longer expanded is dropped.
private func fetchCronRuns(
  rest: HermesRESTClient,
  connection: ServerConnection,
  jobID: CronJobID,
  profile: String?
) async -> SessionListFeature.Action {
  do {
    let runs = try await rest.cronJobRuns(
      connection, jobID.jobID, profile, SessionListFeature.State.cronPeekLimit
    )
    return .cronRunsResponse(jobID: jobID, .success(runs))
  } catch let error as RESTError {
    return .cronRunsResponse(jobID: jobID, .failure(error))
  } catch {
    return .cronRunsResponse(jobID: jobID, .failure(.unreachable))
  }
}

/// Fetch the list of one profile through the profile-scoped endpoint; nil (no profiles API) keeps
/// the unscoped requests.
private func fetchSessions(
  rest: HermesRESTClient,
  profiles: HermesProfileClient,
  connection: ServerConnection,
  profile: String?
) async -> Result<[Session], RESTError> {
  @Sendable func page(_ source: SessionSourceFilter, limit: Int) async throws -> [Session] {
    if let profile {
      return try await profiles.sessions(connection, profile, .exclude, .recent, limit, 0, source)
    }
    return try await rest.sessions(connection, limit, 0, .recent, source)
  }
  do {
    // Two independent slices, like the desktop sidebar: cron runs are always the newest
    // rows, so one shared page lets a busy job starve the interactive list.
    let interactive = try await page(.interactive, limit: SessionListFeature.interactivePageSize)
    let cron = try await page(.cron, limit: SessionListFeature.cronPageSize)
    return .success(mergeSessionSlices(interactive, cron))
  } catch {
    return .failure(asRESTError(error))
  }
}

/// The interactive slice followed by every cron-slice row it doesn't already carry. An agent
/// that ignores the source scoping returns the same unscoped page for both slices, which
/// merges back to that one page.
func mergeSessionSlices(_ interactive: [Session], _ cron: [Session]) -> [Session] {
  let seen = Set(interactive.map(\.id))
  return interactive + cron.filter { !seen.contains($0.id) }
}
