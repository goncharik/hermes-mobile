import Foundation
import Testing

@testable import HermesKit

struct KeychainClientTests {
  private func cookie(_ name: String, _ value: String) -> SerializedCookie {
    SerializedCookie(name: name, value: value, domain: "test.local", path: "/")
  }

  /// The cookies a server's own jar holds, by name.
  private func jar(_ transports: ServerTransports, _ server: ServerID = .test) -> [String: String] {
    let cookies = transports.session(for: server).configuration.httpCookieStorage?.cookies ?? []
    return Dictionary(uniqueKeysWithValues: cookies.map { ($0.name, $0.value) })
  }

  // MARK: Token-mode (byte-identical to before)

  @Test func inMemoryTokenRoundTrip() throws {
    let kc = KeychainClient.inMemory()
    #expect(kc.loadSession() == .notFound)
    try kc.saveSession(.token("abc"))
    #expect(kc.loadSession() == .token("abc"))
    try kc.saveSession(.token("def")) // overwrite
    #expect(kc.loadSession() == .token("def"))
    try kc.deleteSession()
    #expect(kc.loadSession() == .notFound)
  }

  // MARK: Cookie-mode

  @Test func cookieSessionSerializeStoreLoad() throws {
    let kc = KeychainClient.inMemory()
    let cookieSession = CookieSession(
      cookies: [cookie("hermes_session_at", "ACCESS"), cookie("hermes_session_rt", "REFRESH")],
      username: "alice",
      provider: "basic"
    )
    try kc.saveSession(.cookie(cookieSession))

    let loaded = kc.loadSession()
    #expect(loaded == .cookie(cookieSession))
    // The token shim is nil for a cookie session.
    #expect(loaded.session?.token == nil)
  }

  @Test func loadRehydratesCookiesIntoTheServersJar() throws {
    let transports = ServerTransports()
    let kc = KeychainClient.inMemory(transports: transports)
    try kc.saveSession(.cookie(CookieSession(
      cookies: [cookie("hermes_session_at", "ACCESS")], username: "alice", provider: "basic"
    )))
    #expect(jar(transports).isEmpty)

    _ = kc.loadSession()
    #expect(jar(transports) == ["hermes_session_at": "ACCESS"])
    #expect(jar(transports, .other).isEmpty)
  }

  @Test func deleteClearsCookieSession() throws {
    let kc = KeychainClient.inMemory()
    try kc.saveSession(.cookie(CookieSession(cookies: [], username: "a", provider: "basic")))
    #expect(kc.loadSession() != .notFound)
    try kc.deleteSession()
    #expect(kc.loadSession() == .notFound)
  }

  /// Logout must flush gated cookies out of the jar the live transports read — not just clear
  /// the Keychain item. Without this, stale gated-session cookies linger after logout.
  @Test func deleteFlushesTheServersJarOnly() throws {
    let transports = ServerTransports()
    let kc = KeychainClient.inMemory(transports: transports)
    for server in [ServerID.test, .other] {
      kc.activateCookieSession(server, CookieSession(
        cookies: [cookie("hermes_session_at", server.rawValue)], username: "a", provider: "basic"
      ))
    }

    try kc.deleteSession(.test)
    #expect(jar(transports).isEmpty)
    #expect(jar(transports, .other) == ["hermes_session_at": ServerID.other.rawValue])
  }

  /// A fresh in-app login must push its captured cookies into the server's jar immediately
  /// (not just on next launch) so the live REST/WS transports authenticate — and must flush
  /// any prior cookies first so a user-switch can't mix them (review recheck finding).
  @Test func activateCookieSessionReplacesWhatTheJarHeld() {
    let transports = ServerTransports()
    let kc = KeychainClient.inMemory(transports: transports)
    kc.activateCookieSession(.test, CookieSession(
      cookies: [cookie("stale", "OLD")], username: "bob", provider: "basic"
    ))
    #expect(jar(transports) == ["stale": "OLD"])

    kc.activateCookieSession(.test, CookieSession(
      cookies: [cookie("hermes_session_at", "NEW")], username: "alice", provider: "basic"
    ))
    #expect(jar(transports) == ["hermes_session_at": "NEW"])
  }

  // MARK: Bearer-mode (native OAuth)

  @Test func bearerSessionRoundTripsAndDeletes() throws {
    let kc = KeychainClient.inMemory()
    let bearer = BearerSession(
      accessToken: "AT",
      refreshToken: "RT",
      expiresAt: 1_800_000_000,
      provider: "nous",
      userID: "user-42"
    )
    try kc.saveSession(.bearer(bearer))

    let loaded = kc.loadSession()
    #expect(loaded == .bearer(bearer))
    // The token shim is nil for a bearer session (no `X-Hermes-Session-Token` path).
    #expect(loaded.session?.token == nil)

    try kc.deleteSession()
    #expect(kc.loadSession() == .notFound)
  }

  @Test func bearerSessionLoadDoesNotTouchTheCookieJar() throws {
    // A `.bearer` session carries no cookies; loading it must not add any to the jar.
    let transports = ServerTransports()
    let kc = KeychainClient.inMemory(transports: transports)
    try kc.saveSession(
      .bearer(
        BearerSession(
          accessToken: "AT", refreshToken: "RT", expiresAt: 0, provider: "nous", userID: "u"
        )
      )
    )
    _ = kc.loadSession()
    #expect(jar(transports).isEmpty)
  }

  @Test func liveKeychainRoundTripsBearerSession() throws {
    // Isolated service so this never collides with a real install or another test.
    let kc = KeychainClient.live(
      service: "dev.honcharenko.HermesMobile.tests.\(UUID().uuidString)",
      transports: ServerTransports()
    )
    let bearer = BearerSession(
      accessToken: "AT",
      refreshToken: "RT",
      expiresAt: 1_800_000_000,
      provider: "nous",
      userID: "user-42"
    )
    do {
      try kc.saveSession(.bearer(bearer))
    } catch let KeychainError.unhandled(status)
      where status == errSecMissingEntitlement || status == errSecInteractionNotAllowed {
      // The macOS `swift test` host runs unsigned or without keychain interaction
      // permission, so the data-protection keychain refuses writes. The encoding path is
      // covered by the in-memory + Codable tests above.
      return
    }
    defer { try? kc.deleteAllSessions() }

    #expect(kc.loadSession() == .bearer(bearer))
    // One item per server.
    #expect(kc.loadSession(.other) == .notFound)
    try kc.saveSession(.other, .token("tok"))
    try kc.saveSession(.token("replaced")) // an existing item is updated in place
    #expect(kc.loadSession() == .token("replaced"))
    try kc.deleteSession()
    #expect(kc.loadSession() == .notFound)
    #expect(kc.loadSession(.other) == .token("tok"))

    // Everything of this app goes, whatever its id; another service's items stay.
    let neighbour = KeychainClient.live(
      service: "dev.honcharenko.HermesMobile.tests.\(UUID().uuidString)",
      transports: ServerTransports()
    )
    try neighbour.saveSession(.token("theirs"))
    defer { try? neighbour.deleteSession() }
    try kc.saveSession(.token("one"))
    try kc.saveSession(ServerID(rawValue: "forgotten"), .token("two"))
    try kc.deleteAllSessions()
    for server in [ServerID.test, .other, ServerID(rawValue: "forgotten")] {
      #expect(kc.loadSession(server) == .notFound)
    }
    #expect(neighbour.loadSession() == .token("theirs"))
    try kc.deleteAllSessions() // nothing left is not an error
  }

  @Test func savingTokenThenCookieReplacesSession() throws {
    let kc = KeychainClient.inMemory()
    try kc.saveSession(.token("tok"))
    #expect(kc.loadSession() == .token("tok"))
    let cookieSession = CookieSession(cookies: [], username: "bob", provider: "basic")
    try kc.saveSession(.cookie(cookieSession))
    #expect(kc.loadSession() == .cookie(cookieSession))
  }
}
