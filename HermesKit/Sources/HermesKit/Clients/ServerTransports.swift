import ComposableArchitecture
import Foundation

/// The `URLSession`s of the app, one per server, each with its own cookie jar.
///
/// Cookies are scoped by host and path but NOT by port, so two servers on one host would
/// overwrite each other's sign-in in one jar. Every live client (`HermesRESTClient`,
/// `HermesProfileClient`, `FilePreviewClient`, `HermesGatewayClient` with its ws-ticket mint)
/// asks here for the session of the server it talks to; no client keeps a session of its own.
///
/// The jars live in memory. The Keychain item is the durable copy of a cookie sign-in, and
/// `KeychainClient.loadSession` / `activateCookieSession` fill the jar from it.
public final class ServerTransports: Sendable {
  /// The process-wide set the live clients use.
  public static let live = ServerTransports()

  /// For requests made before a server exists (status probe, provider list, OAuth token
  /// exchange): a session whose jar no server shares.
  public let probe: URLSession

  private let makeSession: @Sendable () -> URLSession
  private let sessions = LockIsolated<[ServerID: URLSession]>([:])

  /// `makeSession` runs once per server and once for `probe`. An ephemeral configuration
  /// comes with a private in-memory jar; a bare `HTTPCookieStorage()` silently stores nothing.
  public init(
    makeSession: @escaping @Sendable () -> URLSession = { URLSession(configuration: .ephemeral) }
  ) {
    self.makeSession = makeSession
    self.probe = makeSession()
  }

  /// The server's session, made on first use and kept for the life of the process.
  public func session(for server: ServerID) -> URLSession {
    sessions.withValue { sessions in
      if let session = sessions[server] { return session }
      let session = makeSession()
      sessions[server] = session
      return session
    }
  }

  /// Put a cookie sign-in into the server's jar, replacing whatever the jar held, so a sign-in
  /// as another user can't mix two users' cookies.
  public func activate(_ session: CookieSession, for server: ServerID) {
    flushCookies(of: server)
    let jar = self.session(for: server).configuration.httpCookieStorage
    for cookie in session.cookies.compactMap(\.httpCookie) { jar?.setCookie(cookie) }
  }

  /// Empty the server's jar.
  public func flushCookies(of server: ServerID) {
    guard let jar = session(for: server).configuration.httpCookieStorage else { return }
    for cookie in jar.cookies ?? [] { jar.deleteCookie(cookie) }
  }
}
