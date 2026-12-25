import ComposableArchitecture
import Foundation

/// The Add-profile form (presented as a sheet from the profile pill's menu and from a server's
/// page in Settings). Mirrors the desktop's create-profile dialog: a name (validated against
/// `ProfileName`), a "clone from default" toggle, and an optional SOUL.md body — plus, with
/// several servers, the server it is created on.
///
/// Creating is a two-call sequence (matching the desktop): `profiles.create` then, when
/// the SOUL.md text is non-blank, `profiles.updateSoul`. On success it emits
/// `.delegate(.created(name:connection:))` so the pills can switch to the new profile; on
/// failure it surfaces the `RESTError.message` (a server 400 detail verbatim) in an
/// inline error banner and keeps what was typed.
@Reducer
public struct AddProfileFeature {
  /// One server the profile can be created on.
  public struct ServerOption: Equatable, Identifiable, Sendable {
    public var name: String
    public var connection: ServerConnection
    public var id: ServerID { connection.serverID }

    public init(name: String, connection: ServerConnection) {
      self.name = name
      self.connection = connection
    }
  }

  @ObservableState
  public struct State: Equatable {
    /// The servers offered: those with the profiles API. Never empty.
    public var servers: IdentifiedArrayOf<ServerOption>
    /// The Server row's choice.
    public var serverID: ServerID
    /// The Server row is hidden with one added server.
    public var showsServerRow: Bool
    public var name: String
    public var cloneFromDefault: Bool
    public var soul: String
    public var isCreating: Bool
    public var errorBanner: String?

    /// Inline name validation: `nil` while the field is empty (so the form starts clean),
    /// otherwise `ProfileName.hint` when the typed name fails the profile-name pattern.
    public var nameError: String? {
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      return ProfileName.isValid(trimmed) ? nil : ProfileName.hint
    }

    /// The Create button is enabled only for a non-empty, valid name that isn't already
    /// being created.
    public var canCreate: Bool {
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      return !trimmed.isEmpty && ProfileName.isValid(trimmed) && !isCreating
    }

    /// Where the profile is created.
    public var connection: ServerConnection? { servers[id: serverID]?.connection }

    /// Offer `servers`, starting on the one of `connection`, which is offered in any case.
    public init(
      connection: ServerConnection,
      servers: IdentifiedArrayOf<ServerOption> = [],
      showsServerRow: Bool = false,
      name: String = "",
      cloneFromDefault: Bool = true,
      soul: String = "",
      isCreating: Bool = false,
      errorBanner: String? = nil
    ) {
      var offered = servers
      if offered[id: connection.serverID] == nil {
        let host = connection.baseURL.host() ?? connection.baseURL.absoluteString
        offered.insert(ServerOption(name: host, connection: connection), at: 0)
      }
      self.servers = offered
      self.serverID = connection.serverID
      self.showsServerRow = showsServerRow
      self.name = name
      self.cloneFromDefault = cloneFromDefault
      self.soul = soul
      self.isCreating = isCreating
      self.errorBanner = errorBanner
    }
  }

  public enum Action: BindableAction {
    case binding(BindingAction<State>)
    case createTapped
    /// Result of the create-then-soul sequence — the success payload is the new name.
    case createResponse(Result<String, RESTError>)
    case cancelTapped
    case delegate(Delegate)

    @CasePathable
    public enum Delegate {
      /// A profile was created on the server of `connection` — the pills switch to it.
      case created(name: String, connection: ServerConnection)
    }
  }

  @Dependency(\.hermesProfiles) var profiles
  @Dependency(\.dismiss) var dismiss

  public init() {}

  public var body: some ReducerOf<Self> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding:
        return .none

      case .createTapped:
        guard state.canCreate, let connection = state.connection else { return .none }
        state.isCreating = true
        state.errorBanner = nil
        let name = state.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let soul = state.soul.trimmingCharacters(in: .whitespacesAndNewlines)
        return .run { [profiles, cloneFromDefault = state.cloneFromDefault] send in
          do {
            try await profiles.create(connection, name, cloneFromDefault)
            if !soul.isEmpty {
              try await profiles.updateSoul(connection, name, soul)
            }
            await send(.createResponse(.success(name)))
          } catch let error as RESTError {
            await send(.createResponse(.failure(error)))
          } catch {
            await send(.createResponse(.failure(.unreachable)))
          }
        }

      case let .createResponse(.success(name)):
        state.isCreating = false
        // The Server row is locked while the request runs.
        guard let connection = state.connection else { return .none }
        return .send(.delegate(.created(name: name, connection: connection)))

      case let .createResponse(.failure(error)):
        state.isCreating = false
        state.errorBanner = error.message
        return .none

      case .cancelTapped:
        return .run { [dismiss] _ in await dismiss() }

      case .delegate:
        return .none
      }
    }
  }
}
