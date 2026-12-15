import Foundation
import Testing

@testable import HermesKit

/// #212: `GatewayParams.session` is the one builder of session-scoped RPC params. It always
/// writes `session_id`, and writes `profile` only for a non-nil profile on a method whose
/// Hermes contract declares it (Hermes rejects unknown keys).
struct GatewayParamsTests {
  static let scoped: [String] = [
    "prompt.submit", "image.attach_bytes", "pdf.attach", "file.attach", "approval.respond",
    "session.resume", "session.activate", "session.title", "session.usage", "session.compress",
    "session.interrupt", "session.steer", "session.events.since", "model.options", "config.set",
    "commands.catalog", "command.dispatch", "slash.exec",
  ]
  static let unscoped: [String] = ["session.mutate", "clarify.respond", "sudo.respond", "secret.respond"]

  @Test func theSetIsExactlyTheProfileDeclaringMethods() {
    #expect(GatewayParams.profileScopedMethods == Set(Self.scoped))
    #expect(GatewayParams.profileScopedMethods.isDisjoint(with: Self.unscoped))
  }

  @Test(arguments: scoped, ["work", "default"])
  func scopedMethodsCarryTheLiteralProfile(method: String, profile: String) {
    let params = GatewayParams.session(method, sessionID: "s1", profile: profile, ["k": .string("v")])
    #expect(params == .object([
      "session_id": .string("s1"), "k": .string("v"), "profile": .string(profile),
    ]))
  }

  @Test(arguments: unscoped, ["work", "default"])
  func unscopedMethodsNeverCarryAProfile(method: String, profile: String) {
    let params = GatewayParams.session(method, sessionID: "s1", profile: profile, ["k": .string("v")])
    #expect(params == .object(["session_id": .string("s1"), "k": .string("v")]))
  }

  @Test(arguments: scoped + unscoped)
  func aNilProfileWritesNoProfileKey(method: String) {
    let params = GatewayParams.session(method, sessionID: "s1", profile: nil, ["k": .string("v")])
    #expect(params == .object(["session_id": .string("s1"), "k": .string("v")]))
    #expect(params["profile"] == nil)
  }

  /// Without a profile the helper reproduces the pre-#212 literal dicts byte for byte.
  @Test func nilProfileEqualsTodaysLiteralDicts() {
    #expect(GatewayParams.session("session.interrupt", sessionID: "s", profile: nil)
      == .object(["session_id": .string("s")]))
    #expect(GatewayParams.session("session.resume", sessionID: "s", profile: nil, ["omit_messages": .bool(true)])
      == .object(["session_id": .string("s"), "omit_messages": .bool(true)]))
    #expect(GatewayParams.session("model.options", sessionID: "s", profile: nil, ["explicit_only": .bool(true)])
      == .object(["session_id": .string("s"), "explicit_only": .bool(true)]))
    #expect(GatewayParams.session("session.events.since", sessionID: "s", profile: nil, ["last_seen": .number(41)])
      == .object(["session_id": .string("s"), "last_seen": .number(41)]))
    #expect(GatewayParams.session(
      "sudo.respond", sessionID: "s", profile: nil, ["request_id": .string("r"), "password": .string("pw")]
    ) == .object(["session_id": .string("s"), "request_id": .string("r"), "password": .string("pw")]))
  }

  @Test func sessionIDAlwaysWins() {
    let params = GatewayParams.session(
      "session.title", sessionID: "real", profile: nil, ["session_id": .string("stale"), "title": .string("t")]
    )
    #expect(params == .object(["session_id": .string("real"), "title": .string("t")]))
  }

  // MARK: Session-less reads (r11)

  /// The pre-send `commands.catalog` / `model.options` carry the profile but never a
  /// `session_id` — not even one smuggled in through `fields`.
  @Test func sessionlessCarriesTheProfileAndNoSessionID() {
    #expect(GatewayParams.sessionless("commands.catalog", profile: "work")
      == .object(["profile": .string("work")]))
    #expect(GatewayParams.sessionless("model.options", profile: "default", ["explicit_only": .bool(true)])
      == .object(["explicit_only": .bool(true), "profile": .string("default")]))
    #expect(GatewayParams.sessionless(
      "model.options", profile: nil, ["explicit_only": .bool(true), "session_id": .string("x")]
    ) == .object(["explicit_only": .bool(true)]))
  }

  @Test(arguments: unscoped)
  func sessionlessKeepsTheProfileRule(method: String) {
    #expect(GatewayParams.sessionless(method, profile: "work", ["k": .string("v")])
      == .object(["k": .string("v")]))
  }
}
