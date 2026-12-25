import ComposableArchitecture
import Foundation

/// A chat asked for from outside the list: by a push, which knows only the session id, or by a
/// widget / Live Activity link.
public struct SessionRequest: Equatable, Sendable {
  var sessionID: String
  /// The profile and the server a link names; `nil` = not known.
  var profileName: String?
  var server: ServerID?
}

/// What the list says about a chat a push or a link asked for that is not loaded.
public enum ChatLookupStatus: Equatable, Sendable {
  /// The servers are being asked.
  case looking
  /// None has it; the text says so, and names the servers that did not answer.
  case notFound(String)

  public var text: String {
    switch self {
    case .looking: "Looking for the chat…"
    case let .notFound(message): message
    }
  }
}

/// Finds the chat a push or an old link names. A push carries only a session id (the
/// generic-body privacy rule), so every added server is asked for it, in each of its profiles:
/// `GET /api/sessions/{id}`, where a 404 means "not here". Rules: `docs/features/servers.md`.
public struct SessionLookup: Sendable {
  /// One server to ask, with what the list knows about it.
  struct Source: Equatable, Sendable {
    var server: ServerID
    /// `nil` without a sign-in: such a server can't be asked and counts as one that did not answer.
    var connection: ServerConnection?
    /// The profiles the list loaded. Asked when the server's own list can't be read now.
    var knownProfiles: [String]
  }

  /// A chat a server has.
  public struct Hit: Equatable, Sendable {
    var session: Session
    /// The profiles its server has; `nil` without the profiles API. With it, requests about the
    /// chat must name its profile.
    var profileNames: [String]?
  }

  public struct Outcome: Equatable, Sendable {
    /// The chat to open; of several, the one updated last.
    var hit: Hit?
    /// The servers that did not answer, in list order. Empty with no hit = nobody has the chat.
    var silent: [ServerID] = []
  }

  /// The longest a lookup waits for the servers.
  static let timeLimit: Duration = .seconds(10)
  /// How long it still waits for the others after one server has the chat.
  static let grace: Duration = .seconds(2)

  var sessionID: String
  /// The profile a link names. The chat found there is taken before a newer one elsewhere.
  var profileName: String?
  var sources: [Source]
  var rest: HermesRESTClient
  var profiles: HermesProfileClient
  var clock: any Clock<Duration>

  private enum Event: Sendable {
    /// What a server can be asked for: its profiles, or `nil` without the profiles API.
    case scopes(ServerConnection, [String]?)
    case answer(ServerID, Hit?)
    case failure(ServerID)
    case timeUp
  }

  func run() async -> Outcome {
    let order = sources.map(\.server)
    var silent = Set(sources.filter { $0.connection == nil }.map(\.server))
    var hits: [Hit] = []
    await withTaskGroup(of: Event.self) { group in
      /// Requests in flight, by server.
      var open: [ServerID: Int] = [:]
      for source in sources {
        guard let connection = source.connection else { continue }
        open[source.server] = 1
        group.addTask { [profiles] in
          await Self.scopes(of: connection, known: source.knownProfiles, profiles: profiles)
        }
      }
      guard !open.isEmpty else { return }
      group.addTask { [clock] in await Self.wait(Self.timeLimit, on: clock) }

      waiting: while let event = await group.next() {
        switch event {
        case let .scopes(connection, names):
          let asked: [String?] = names ?? [nil]
          open[connection.serverID] = asked.count
          for name in asked {
            group.addTask { [rest, sessionID] in
              do {
                let session = try await rest.session(connection, sessionID, name)
                return .answer(
                  connection.serverID, session.map { Hit(session: $0, profileNames: names) }
                )
              } catch {
                return .failure(connection.serverID)
              }
            }
          }
        case let .answer(server, hit):
          open[server, default: 0] -= 1
          guard let hit else { break }
          if hits.isEmpty { group.addTask { [clock] in await Self.wait(Self.grace, on: clock) } }
          hits.append(hit)
          // The named profile ends the wait only on the one server asked: another can have the
          // chat in a profile of that name too, and the first answer must not decide.
          if sources.count == 1, isInNamedProfile(hit) { break waiting }
        case let .failure(server):
          open[server, default: 0] -= 1
          silent.insert(server)
        case .timeUp:
          silent.formUnion(open.filter { $0.value > 0 }.keys)
          break waiting
        }
        if open.values.allSatisfy({ $0 <= 0 }) { break }
      }
      group.cancelAll()
    }
    return Outcome(hit: best(of: hits), silent: order.filter(silent.contains))
  }

  private func isInNamedProfile(_ hit: Hit) -> Bool {
    guard let profileName else { return false }
    return hit.session.id.profile == ProfileKey(profileName)
  }

  private func best(of hits: [Hit]) -> Hit? {
    let named = hits.filter(isInNamedProfile)
    // The same rule as for the loaded rows (`SessionListFeature.State.row(for:except:)`).
    guard let session = newest(of: (named.isEmpty ? hits : named).map(\.session)) else { return nil }
    return hits.first { $0.session.id == session.id }
  }

  /// The server's own list of profiles: the loaded one can be old, or not loaded yet.
  private static func scopes(
    of connection: ServerConnection, known: [String], profiles: HermesProfileClient
  ) async -> Event {
    do {
      let names = try await profiles.list(connection).map(\.name)
      return .scopes(connection, names.isEmpty ? [ProfileKey.defaultName] : names)
    } catch {
      if asRESTError(error) == .notFound { return .scopes(connection, nil) }
      return known.isEmpty ? .failure(connection.serverID) : .scopes(connection, known)
    }
  }

  private static func wait(_ duration: Duration, on clock: any Clock<Duration>) async -> Event {
    try? await clock.sleep(for: duration)
    return .timeUp
  }
}
