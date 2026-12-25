import ComposableArchitecture
import Foundation
import HermesKit

// One-server shorthands, as in `HermesKitTests/ServerTestSupport.swift`: a bare session id or
// connection means the server `.test`, in the `default` profile.

extension ServerID {
  static let test = ServerID(rawValue: "server-1")
  /// The second server of the two-server fixtures.
  static let other = ServerID(rawValue: "server-2")
}

extension ServerConnection {
  init(baseURL: URL, auth: AuthSession) {
    self.init(serverID: .test, baseURL: baseURL, auth: auth)
  }

  init(baseURL: URL, token: String) {
    self.init(serverID: .test, baseURL: baseURL, auth: .token(token))
  }
}

extension ArchivedSessionsFeature.State {
  init(
    connection: ServerConnection, sessions: IdentifiedArrayOf<Session> = [], now: Date,
    copiedIDToastToken: Int? = nil
  ) {
    self.init(
      sources: [
        ArchivedSessionsFeature.Source(
          scope: SessionScope(serverID: connection.serverID), connection: connection,
          hasProfiles: false
        ),
      ],
      sessions: sessions, now: now, copiedIDToastToken: copiedIDToastToken
    )
  }
}

extension ChatID: @retroactive ExpressibleByUnicodeScalarLiteral {}
extension ChatID: @retroactive ExpressibleByExtendedGraphemeClusterLiteral {}
extension ChatID: @retroactive ExpressibleByStringInterpolation {}
extension ChatID: @retroactive ExpressibleByStringLiteral {
  public init(stringLiteral value: String) {
    self.init(serverID: .test, profileName: nil, sessionID: value)
  }
}

extension CronJobID: @retroactive ExpressibleByUnicodeScalarLiteral {}
extension CronJobID: @retroactive ExpressibleByExtendedGraphemeClusterLiteral {}
extension CronJobID: @retroactive ExpressibleByStringLiteral {
  public init(stringLiteral value: String) {
    self.init(serverID: .test, profileName: nil, jobID: value)
  }
}
