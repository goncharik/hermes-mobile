import ComposableArchitecture
import Foundation

/// Why a listed server can't be used right now: the short status under its name.
public enum ServerProblem: Equatable, Sendable {
  case cannotConnect
  case needsSignIn

  /// The launch routing's rule: only a credentials rejection asks for a sign-in.
  init(_ error: RESTError) {
    self = ConnectionFailedFeature.isRetryable(error) ? .cannotConnect : .needsSignIn
  }

  public var label: String {
    switch self {
    case .cannotConnect: "Can't connect"
    case .needsSignIn: "Needs sign-in"
    }
  }
}

/// One added server as Settings shows it: a row of the Servers section, and the facts its page
/// opens with (`docs/features/settings.md`).
public struct SettingsServer: Equatable, Identifiable, Sendable {
  public var server: Server
  /// Carries an empty token until the sign-in of a server the app does not run is read.
  public var connection: ServerConnection
  /// The app runs this server (the first listed one).
  public var isRunning: Bool
  public var problem: ServerProblem?
  /// The `/api/status` version; `nil` hides the Agent row.
  public var agentVersion: String?
  /// Whether the agent has `DELETE /api/sessions/{id}`: the session list's verdict.
  public var deleteSupported: Bool
  /// Whether this server can send pushes: the session list's verdict, on until it is known.
  public var pushAvailable: Bool
  /// The Keychain did not answer for this server. Retried, never read as a sign-out.
  var signInUnreadable = false

  public var id: ServerID { server.id }

  /// Whether the push guide offers "Ask agent". A new chat opens on any listed server the app can
  /// sign in to: the running one, or one whose stored sign-in was read.
  public var canAskAgent: Bool { isRunning || connection.auth != .token("") }

  public init(
    server: Server, connection: ServerConnection, isRunning: Bool = true,
    problem: ServerProblem? = nil, agentVersion: String? = nil, deleteSupported: Bool = true,
    pushAvailable: Bool = true
  ) {
    self.server = server
    self.connection = connection
    self.isRunning = isRunning
    self.problem = problem
    self.agentVersion = agentVersion
    self.deleteSupported = deleteSupported
    self.pushAvailable = pushAvailable
  }

  /// Read the stored sign-in of a server the app does not run; the running one brings its own.
  /// A no-op once it is read.
  mutating func readSignIn(keychain: KeychainClient, bearerTokens: BearerTokenStores) {
    guard !isRunning, connection.auth == .token("") else { return }
    signInUnreadable = false
    switch keychain.loadSession(id) {
    case let .found(session):
      connection.auth = session
      bearerTokens.restore(connection, keychain: keychain, onlyIfEmpty: true)
    case .notFound:
      break // the check below gets the server's own answer
    case .unreadable:
      signInUnreadable = true
      problem = .cannotConnect
    }
  }
}

/// What one look at a server found out.
public struct ServerCheck: Equatable, Sendable {
  public var problem: ServerProblem?
  public var agentVersion: String?

  public init(problem: ServerProblem? = nil, agentVersion: String? = nil) {
    self.problem = problem
    self.agentVersion = agentVersion
  }
}

/// Ask a server for its version and whether the sign-in still works. The version is
/// informational: a failed `/api/status` only leaves a debug-log note.
func checkServer(
  _ connection: ServerConnection, rest: HermesRESTClient, debugLog: DebugLogClient
) async -> ServerCheck {
  async let version: String? = {
    do {
      return try await rest.status(connection.baseURL).version
    } catch {
      if !Task.isCancelled { debugLog.note("api.status", asRESTError(error).message) }
      return nil
    }
  }()
  async let problem: ServerProblem? = {
    do {
      try await rest.validateConnection(connection)
      return nil
    } catch {
      return ServerProblem(ConnectionFailure(error, step: .sessionsProbe).reason)
    }
  }()
  return await ServerCheck(problem: problem, agentVersion: version)
}

extension HermesRESTClient {
  /// How a server lets a user sign in. One that does not answer gets the token field.
  func signInCapability(_ baseURL: URL) async -> ServerAuthCapability {
    guard let status = try? await status(baseURL) else { return .tokenOnly }
    let providers = status.authRequired == true ? (try? await authProviders(baseURL)) ?? nil : nil
    return ServerAuthCapability(from: status, providers: providers)
  }
}

/// Settings → Servers → one server: its name, sign-in, agent (with the updater), profiles and
/// push plugin. Every request goes to THIS page's server (`State.info.connection`), whichever
/// server the app runs.
///
/// Leaving the page cancels its effects, so what must outlive it does not run here: a profile
/// rename or delete goes up to `SessionListFeature` by delegate, and an agent update is found
/// again through its persisted ownership (`AgentUpdateFeature`).
@Reducer
public struct ServerPageFeature {
  @ObservableState
  public struct State: Equatable {
    /// Mirrored into the Servers section by `SettingsFeature` while the page is open.
    public var info: SettingsServer
    public var token: String
    /// Transient confirmation after saving the token.
    public var savedConfirmation: Bool
    public var reconnect: ReconnectStatus
    /// The agent updater beside the Agent row (`docs/features/agent-update.md`). Its
    /// `connection` is derived from this state's on every read, so a saved token reaches it
    /// without a hand-kept copy.
    public var agentUpdate: AgentUpdateFeature.State {
      get {
        var child = agentUpdateStorage
        child.connection = info.connection
        return child
      }
      set {
        // The stored copy's `connection` is never read (the getter overrides it); keeping it
        // fixed means it can't drift into `State` equality.
        var child = newValue
        child.connection = agentUpdateStorage.connection
        agentUpdateStorage = child
      }
    }
    /// Everything of `agentUpdate` but its connection; read it only through `agentUpdate`.
    var agentUpdateStorage: AgentUpdateFeature.State
    /// What the agent's plugin hub reports about `hermes-push`, read on appearance. `nil`
    /// until the probe lands, which reads as "offer nothing".
    public var pushPlugin: PushPluginInfo?
    /// Drives the plugin-update row: button state and the result label under it.
    public var pluginUpdate: PluginUpdateStatus
    /// Drives the "Send test notification" button + result label.
    public var testPushStatus: TestPushStatus
    public var profiles: IdentifiedArrayOf<Profile>
    /// Whether the agent has the profiles API: the last probe's verdict until this page's own
    /// answers. The Profiles section is hidden without it.
    public var profilesSupported: Bool
    /// Renames the server has not answered yet, as in the session list.
    public var pendingProfileRenames: IdentifiedArrayOf<SessionListFeature.PendingProfileRename>
    /// Custom profile being renamed (drives the rename alert); nil = no alert.
    public var renamingProfileName: String?
    /// The editable text bound to the rename alert's `TextField`.
    public var profileRenameDraft: String
    /// A refused rename or delete, shown under the profiles.
    public var profilesError: String?
    /// The servers the Add profile screen offers, and whether the app has more servers than this
    /// one: the session list's facts, kept current by `SettingsFeature`.
    var addProfileServers: IdentifiedArrayOf<AddProfileFeature.ServerOption> = []
    var hasOtherServers = false
    @Presents public var addProfile: AddProfileFeature.State?
    @Presents public var signIn: ReauthFeature.State?
    @Presents public var confirmationDialog: ConfirmationDialogState<Action.Dialog>?

    public enum ReconnectStatus: Equatable, Sendable { case idle, connecting, connected }

    /// The outcome of a "send test notification" attempt.
    public enum TestPushStatus: Equatable, Sendable { case idle, sending, sent, failed }

    /// State of the in-app "update the plugin" action.
    public enum PluginUpdateStatus: Equatable, Sendable {
      case idle
      case updating
      /// Pulled new commits — the agent MUST be restarted before the new code runs.
      case updated
      /// The pull succeeded but changed nothing ("Already up to date").
      case alreadyCurrent
      /// The agent refused or the request failed; carries the server's reason verbatim.
      case failed(String)
    }

    public init(
      info: SettingsServer,
      pushPlugin: PushPluginInfo? = nil,
      pluginUpdate: PluginUpdateStatus = .idle,
      testPushStatus: TestPushStatus = .idle,
      profiles: IdentifiedArrayOf<Profile> = [],
      profilesSupported: Bool = false
    ) {
      self.info = info
      self.token = info.connection.token ?? ""
      self.savedConfirmation = false
      self.reconnect = .idle
      self.agentUpdateStorage = AgentUpdateFeature.State(connection: info.connection)
      self.pushPlugin = pushPlugin
      self.pluginUpdate = pluginUpdate
      self.testPushStatus = testPushStatus
      self.profiles = profiles
      self.profilesSupported = profilesSupported
      self.pendingProfileRenames = []
      self.renamingProfileName = nil
      self.profileRenameDraft = ""
      self.profilesError = nil
    }

    /// The Name field, as typed.
    public var name: String {
      get { info.server.name }
      set { info.server.name = newValue }
    }

    public var address: String { info.server.address }

    /// The sign-in type row (`AuthSession.settingsLabel`): identity only, never a secret.
    public var authLabel: String { info.connection.auth.settingsLabel }

    /// The token re-paste field exists only in the token regime; a gated (password / OAuth)
    /// session has no token to edit.
    public var showsTokenField: Bool { info.connection.auth.isToken }

    public var canSaveToken: Bool {
      !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && token != info.connection.token
    }

    /// Whether this server can send pushes: the session list's verdict. It also knows a plugin
    /// that is installed but not loaded yet, so `pushPlugin` never overrides it.
    public var pushAvailable: Bool { info.pushAvailable }

    /// The installed plugin is behind `PushSetup.minimumPluginVersion` AND the agent can pull
    /// it in place → offer the one-tap update.
    ///
    /// Stays `false` once an update has been attempted: after a successful pull the hub reports
    /// the NEW version off disk while the running agent still has the old code loaded, so
    /// re-offering the button would be misleading — the outstanding action is a restart, which
    /// only the user can do.
    public var pluginUpdateAvailable: Bool {
      guard pluginUpdate == .idle, let pushPlugin else { return false }
      return pushPlugin.isOutdated && pushPlugin.canUpdateGit
    }

    /// The plugin is behind but the agent can't pull it (pip install, hand-copied directory,
    /// or an agent too old to report `can_update_git`) → point the user at the chat prompt
    /// instead of a button that would only 400.
    public var pluginUpdateNeedsManualSteps: Bool {
      guard pluginUpdate == .idle, let pushPlugin else { return false }
      return pushPlugin.isOutdated && !pushPlugin.canUpdateGit
    }

    /// Take a connection made elsewhere (a token saved, a new sign-in).
    mutating func adopt(_ connection: ServerConnection) {
      guard info.connection != connection else { return }
      info.connection = connection
      token = connection.token ?? ""
    }

    /// The server renamed a profile.
    mutating func profileRenamed(_ name: String, to newName: String) {
      pendingProfileRenames.remove(id: name)
      profiles.renameProfile(name, to: newName)
    }

    /// The server deleted a profile.
    mutating func profileDeleted(_ name: String) {
      pendingProfileRenames.remove(id: name)
      profiles.remove(id: name)
    }

    /// The server refused a rename or delete; nothing was changed before the reply.
    mutating func profileChangeFailed(_ name: String?, message: String) {
      if let name { pendingProfileRenames.remove(id: name) }
      profilesError = message
    }
  }

  public enum Action: BindableAction {
    case binding(BindingAction<State>)
    case task
    case checked(ServerCheck)
    case saveTokenTapped
    case reconnectTapped
    case signInTapped
    /// The server's answer on how to sign in, asked only when no sign-in is stored.
    case signInMethodLoaded(ServerAuthCapability)
    case signIn(PresentationAction<ReauthFeature.Action>)
    case agentUpdate(AgentUpdateFeature.Action)
    /// What the plugin hub reports about `hermes-push`, read on appearance.
    case pushPluginInfoLoaded(PushPluginInfo)
    /// User tapped "Update plugin" — asks the agent to `git pull` it in place.
    case updatePluginTapped
    case pluginUpdateResult(PluginUpdateOutcome)
    case sendTestPushTapped
    case testPushResult(Bool)
    /// The push guide's "Ask agent" button: open a new chat with the install prompt.
    case askAgentToInstallTapped
    case profilesLoaded(Result<[Profile], RESTError>)
    case addProfileTapped
    case addProfile(PresentationAction<AddProfileFeature.Action>)
    /// Open the rename alert, seeded with the profile's name.
    case renameProfileTapped(name: String)
    case confirmRenameProfile
    case cancelRenameProfile
    case deleteProfileTapped(name: String)
    /// "Remove server", the last row: ask first.
    case removeServerTapped
    case confirmationDialog(PresentationAction<Dialog>)
    case delegate(Delegate)

    @CasePathable
    public enum Dialog: Equatable, Sendable {
      case confirmDeleteProfile(name: String)
      case confirmRemoveServer
    }

    /// Result of the in-app plugin update, flattened to an `Equatable` shape (the failure
    /// carries the server's message rather than the error value, matching `testPushResult`).
    @CasePathable
    public enum PluginUpdateOutcome: Equatable, Sendable {
      /// Pulled new commits — restart required before the new code runs.
      case updated
      /// "Already up to date" — nothing changed, so nothing to restart for.
      case alreadyCurrent
      case failed(String)
    }

    /// What the rest of the app has to follow. `SettingsFeature` sends it up with the page's
    /// connection, so the receiver knows which server it is about.
    @CasePathable
    public enum Delegate: Equatable, Sendable {
      case tokenSaved
      case reconnect
      /// Signed in again (already stored); another user's sign-in drops the old user's data.
      case signedIn(sameUser: Bool)
      case installPushPlugin
      /// A profile was created, on this page's server or on another one the Server row named.
      case profileCreated(name: String, connection: ServerConnection)
      /// Rename or delete a profile. The session list runs the request, so leaving the page
      /// can't lose the reply (the drafts move only on it).
      case renameProfile(name: String, newName: String)
      case deleteProfile(name: String)
      /// Sign out of this server and clear its data, confirmed. `AppFeature` does it, and the
      /// page goes with the server.
      case removeServer
    }
  }

  private enum CancelID { case load }

  @Dependency(\.bearerTokens) var bearerTokens
  @Dependency(\.continuousClock) var clock
  @Dependency(\.debugLog) var debugLog
  @Dependency(\.hermesProfiles) var profiles
  @Dependency(\.hermesREST) var rest
  @Dependency(\.keychain) var keychain
  @Dependency(\.preferences) var preferences
  @Dependency(\.push) var push

  public init() {}

  public var body: some ReducerOf<Self> {
    BindingReducer()
    Scope(state: \.agentUpdate, action: \.agentUpdate) {
      AgentUpdateFeature()
    }
    Reduce { state, action in
      switch action {
      case .binding(\.name):
        preferences.renameServer(state.info.id, to: state.name)
        return .none

      case .binding(\.token):
        state.savedConfirmation = false
        return .none

      case .binding:
        return .none

      case .task:
        return load(&state)

      case let .checked(check):
        state.info.problem = check.problem
        state.info.agentVersion = check.agentVersion
        if state.reconnect == .connecting {
          state.reconnect = check.problem == nil ? .connected : .idle
        }
        return .none

      case .saveTokenTapped:
        guard state.canSaveToken else { return .none }
        state.info.connection.token = state.token
        state.savedConfirmation = true
        try? keychain.saveSession(state.info.id, .token(state.token))
        // A new token can change every verdict (the updater probes with it too): look again
        // now rather than on reopen.
        return .merge(.send(.delegate(.tokenSaved)), load(&state))

      case .reconnectTapped:
        guard state.reconnect != .connecting else { return .none }
        state.reconnect = .connecting
        return .merge(.send(.delegate(.reconnect)), load(&state))

      // MARK: Sign in

      case .signInTapped:
        let connection = state.info.connection
        guard connection.auth == .token("") else {
          state.signIn = ReauthFeature.State(expired: connection)
          return .none
        }
        return .run { [rest] send in
          await send(.signInMethodLoaded(rest.signInCapability(connection.baseURL)))
        }

      case let .signInMethodLoaded(capability):
        state.signIn = ReauthFeature.State(
          serverID: state.info.id, serverURL: state.info.connection.baseURL,
          capability: capability
        )
        return .none

      case let .signIn(.presented(.delegate(.reauthenticated(connection, sameUser)))):
        state.signIn = nil
        state.adopt(connection)
        state.info.problem = nil
        return .merge(
          .send(.delegate(.signedIn(sameUser: sameUser))), load(&state, sameUser: sameUser)
        )

      case .signIn:
        return .none

      // MARK: Agent

      case let .agentUpdate(.delegate(.updated(version))):
        // Our update's receipt names the new version; the Agent row follows it.
        if let version { state.info.agentVersion = version }
        return .none

      case .agentUpdate:
        return .none

      // MARK: Push plugin

      case let .pushPluginInfoLoaded(info):
        state.pushPlugin = info
        return .none

      case .updatePluginTapped:
        guard state.pluginUpdate != .updating else { return .none }
        state.pluginUpdate = .updating
        return .run { [rest, connection = state.info.connection] send in
          do {
            let result = try await rest.updatePushPlugin(connection)
            await send(.pluginUpdateResult(result.unchanged ? .alreadyCurrent : .updated))
          } catch let error as RESTError {
            // Surface the agent's own reason (not a git checkout, non-fast-forward, git
            // missing) verbatim — the user has to act on it on their host.
            await send(.pluginUpdateResult(.failed(error.message)))
          } catch {
            await send(.pluginUpdateResult(.failed(RESTError.unreachable.message)))
          }
        }

      case let .pluginUpdateResult(outcome):
        switch outcome {
        case .updated: state.pluginUpdate = .updated
        case .alreadyCurrent: state.pluginUpdate = .alreadyCurrent
        case let .failed(reason): state.pluginUpdate = .failed(reason)
        }
        return .none

      case .sendTestPushTapped:
        state.testPushStatus = .sending
        // Register if needed, then ask the plugin to deliver a sample push. The token wait is
        // bounded inside `ensurePushRegistered` — if no token is ever obtained we fail fast
        // rather than leaving `testPushStatus` stuck on `.sending`.
        return .run { [rest, push, preferences, clock, connection = state.info.connection] send in
          guard await ensurePushRegistered(
            rest: rest, push: push, preferences: preferences,
            connections: [connection], clock: clock
          ) else {
            await send(.testPushResult(false))
            return
          }
          do {
            try await rest.sendTestPush(connection)
            await send(.testPushResult(true))
          } catch {
            await send(.testPushResult(false))
          }
        }

      case let .testPushResult(ok):
        state.testPushStatus = ok ? .sent : .failed
        return .none

      case .askAgentToInstallTapped:
        // The chat opens on this page's server, which needs a sign-in for it.
        guard state.info.canAskAgent else { return .none }
        return .send(.delegate(.installPushPlugin))

      // MARK: Profiles

      case let .profilesLoaded(.success(result)):
        state.profilesSupported = true
        state.profiles = .profiles(result, keeping: state.pendingProfileRenames)
        return .none

      case let .profilesLoaded(.failure(error)):
        // Without an answer there is nothing to list; what is already shown stays.
        if error == .notFound || state.profiles.isEmpty { state.profilesSupported = false }
        return .none

      case .addProfileTapped:
        // Starts on this page's server, whatever the pills show.
        state.addProfile = AddProfileFeature.State(
          connection: state.info.connection, servers: state.addProfileServers,
          showsServerRow: state.hasOtherServers
        )
        return .none

      case let .addProfile(.presented(.delegate(.created(name, connection)))):
        state.addProfile = nil
        return .merge(
          .send(.delegate(.profileCreated(name: name, connection: connection))),
          connection.serverID == state.info.id ? loadProfiles(state) : .none
        )

      case .addProfile:
        return .none

      case let .renameProfileTapped(name):
        guard canEditProfile(name, state) else { return .none }
        state.renamingProfileName = name
        state.profileRenameDraft = name
        return .none

      case .confirmRenameProfile:
        guard let name = state.renamingProfileName else { return .none }
        let newName = ProfileName.renameTarget(from: name, draft: state.profileRenameDraft)
        state.renamingProfileName = nil
        state.profileRenameDraft = ""
        guard let newName, canEditProfile(name, state), let index = state.profiles.index(id: name)
        else { return .none }
        // Confirmed-first, like the session list's rename: the old name stays until the reply.
        state.pendingProfileRenames.append(.init(profile: state.profiles[index], index: index))
        state.profilesError = nil
        return .send(.delegate(.renameProfile(name: name, newName: newName)))

      case .cancelRenameProfile:
        state.renamingProfileName = nil
        state.profileRenameDraft = ""
        return .none

      case let .deleteProfileTapped(name):
        guard canEditProfile(name, state) else { return .none }
        state.confirmationDialog = .deleteProfile(confirm: .confirmDeleteProfile(name: name))
        return .none

      case let .confirmationDialog(.presented(.confirmDeleteProfile(name))):
        guard canEditProfile(name, state) else { return .none }
        state.profilesError = nil
        return .send(.delegate(.deleteProfile(name: name)))

      // MARK: Remove server

      case .removeServerTapped:
        state.confirmationDialog = .removeServer(
          state.info.server.shortName, isLast: !state.hasOtherServers,
          confirm: .confirmRemoveServer
        )
        return .none

      case .confirmationDialog(.presented(.confirmRemoveServer)):
        return .send(.delegate(.removeServer))

      case .confirmationDialog:
        return .none

      case .delegate:
        return .none
      }
    }
    .ifLet(\.$signIn, action: \.signIn) {
      ReauthFeature()
    }
    .ifLet(\.$addProfile, action: \.addProfile) {
      AddProfileFeature()
    }
    .ifLet(\.$confirmationDialog, action: \.confirmationDialog)
  }

  /// The default profile is never renamable or deletable; one with a rename in flight waits.
  private func canEditProfile(_ name: String, _ state: State) -> Bool {
    state.profiles[id: name]?.isDefault == false && state.pendingProfileRenames[id: name] == nil
  }

  /// Read everything the page shows. A second load (a saved token, Reconnect, a sign-in)
  /// replaces the first, so an answer to the old credentials can't land late.
  private func load(_ state: inout State, sameUser: Bool = true) -> Effect<Action> {
    state.info.readSignIn(keychain: keychain, bearerTokens: bearerTokens)
    guard !state.info.signInUnreadable else {
      state.reconnect = .idle
      return .none
    }
    state.adoptStoredToken()
    let connection = state.info.connection
    return .merge(
      .merge(
        .run { [rest, debugLog] send in
          await send(.checked(checkServer(connection, rest: rest, debugLog: debugLog)))
        },
        // Read the installed plugin's version so we can offer an update. Never throws —
        // an unreachable/old agent maps to `.unknown`, which offers nothing.
        .run { [rest] send in
          await send(.pushPluginInfoLoaded(rest.pushPluginInfo(connection)))
        },
        loadProfiles(state)
      )
      .cancellable(id: CancelID.load, cancelInFlight: true),
      // The updater probes the agent's own update endpoints (hidden when absent). It keeps an
      // update that runs or is unsettled, unless another user signed in.
      .send(.agentUpdate(sameUser ? .task : .anotherUserSignedIn))
    )
  }

  private func loadProfiles(_ state: State) -> Effect<Action> {
    .run { [profiles, connection = state.info.connection] send in
      do {
        await send(.profilesLoaded(.success(try await profiles.list(connection))))
      } catch {
        await send(.profilesLoaded(.failure(asRESTError(error))))
      }
    }
  }
}

private extension ServerPageFeature.State {
  /// The token of a sign-in that was read only now, unless the user is typing one.
  mutating func adoptStoredToken() {
    if token.isEmpty { token = info.connection.token ?? "" }
  }
}

extension ConfirmationDialogState {
  /// The one profile-delete confirmation, in the session list and on a server's page.
  static func deleteProfile(confirm action: Action) -> Self {
    ConfirmationDialogState {
      TextState("Delete profile?")
    } actions: {
      ButtonState(role: .destructive, action: action) {
        TextState("Delete")
      }
      ButtonState(role: .cancel) {
        TextState("Cancel")
      }
    } message: {
      TextState("This permanently deletes the profile and its sessions on the server.")
    }
  }

  /// Removing a server from the phone, on its page in Settings. The last one is the sign-out.
  static func removeServer(_ name: String, isLast: Bool, confirm action: Action) -> Self {
    ConfirmationDialogState {
      TextState("Remove \(name)?")
    } actions: {
      ButtonState(role: .destructive, action: action) {
        TextState("Remove")
      }
      ButtonState(role: .cancel) {
        TextState("Cancel")
      }
    } message: {
      TextState(
        "You’ll be signed out, and its pins and unsent drafts on this phone are deleted. "
          + "The chats stay on the server."
          + (isLast ? " It’s your only server, so the app starts over." : "")
      )
    }
  }
}

extension IdentifiedArray where Element == Profile, ID == String {
  /// The server's profile list (a duplicate `name` keeps the first: `uniqueElements:` traps,
  /// #78), with every profile whose rename is still pending kept under its old name. The new
  /// name in the list proves nothing: it can be another profile's.
  static func profiles(
    _ result: [Profile],
    keeping pending: IdentifiedArrayOf<SessionListFeature.PendingProfileRename>
  ) -> Self {
    var profiles = IdentifiedArray(result, uniquingIDsWith: { first, _ in first })
    for rename in pending where profiles[id: rename.id] == nil {
      profiles.insert(rename.profile, at: Swift.min(rename.index, profiles.count))
    }
    return profiles
  }

  /// A confirmed rename. A refresh during the request may have brought the new name already:
  /// that entry is kept.
  mutating func renameProfile(_ name: String, to newName: String) {
    guard let index = index(id: name) else { return }
    var renamed = remove(at: index)
    renamed.name = newName
    if self[id: newName] == nil { insert(renamed, at: index) }
  }
}
