import Foundation

/// The ONE builder for the params of a session-scoped gateway RPC (#212): every frame that
/// carries a `session_id` is built here, so the slot's profile can't be forgotten on a path.
///
/// A multi-profile gateway routes a call with no `profile` to its LAUNCH profile, so an RPC on
/// another profile's session fails (`model.options` → `not_found`, `prompt.submit` →
/// `permission_denied`). Each method whose Hermes contract declares `profile` therefore gets
/// the slot's literal profile name (`"default"` included, #114).
///
/// `profile` goes ONLY on `profileScopedMethods`: Hermes' gateway `Params` models are
/// `extra="forbid"` (`tui_gateway/contracts/base.py`), so an undeclared key is rejected with
/// `invalid_params`. The set mirrors the methods whose params extend the profile-carrying
/// `SessionParams` (`tui_gateway/contracts/common.py`, NousResearch/hermes-agent).
///
/// `session.mutate` is the one member whose contract does NOT declare it: only a
/// session-authority host serves the method, and that host's dispatcher
/// (`gateway/session_controls.py`, v0.22.1+) picks the owning profile from the `profile` key
/// and strips it BEFORE the contract check. Without the key the launch profile answers, and a
/// model pick or branch in another profile's chat fails with `not_found` (r71). Desktop's
/// `canonical-protocol.ts` sends it too.
///
/// The legacy `clarify.respond` / `sudo.respond` / `secret.respond`
/// answers don't declare it and keep their exact shape.
///
/// A nil profile (the agent has no profiles API) writes no `profile` key on any method, so
/// those frames stay byte-identical to the pre-#212 literals.
public enum GatewayParams {
  /// The methods that carry `profile`: the contracts that declare it, plus `session.mutate`.
  public static let profileScopedMethods: Set<String> = [
    "prompt.submit",
    "image.attach_bytes",
    "pdf.attach",
    "file.attach",
    "approval.respond",
    "session.resume",
    "session.activate",
    "session.title",
    "session.usage",
    "session.compress",
    "session.interrupt",
    "session.steer",
    "session.events.since",
    "session.mutate",
    "model.options",
    "config.set",
    "commands.catalog",
    "command.dispatch",
    "slash.exec",
  ]

  /// `fields` plus `session_id` (always; it wins over a `session_id` in `fields`) and, when
  /// `profile` is non-nil AND `method` is in `profileScopedMethods`, `profile`.
  public static func session(
    _ method: String, sessionID: String, profile: String?, _ fields: [String: JSONValue] = [:]
  ) -> JSONValue {
    var params = fields
    params["session_id"] = .string(sessionID)
    if let profile, profileScopedMethods.contains(method) {
      params["profile"] = .string(profile)
    }
    return .object(params)
  }

  /// The params of a session-scoped read sent BEFORE the chat has a session (r11): a new chat
  /// creates its server session only on the first send, so the open-time `commands.catalog`
  /// and a pre-send `model.options` go out with no `session_id`. Hermes declares
  /// `session_id` optional on both (`CommandsCatalogParams` / `ModelOptionsParams`); with no
  /// session the gateway scopes them to `profile`. `fields` plus `profile` under the same
  /// `profileScopedMethods` rule as `session(_:sessionID:profile:_:)`; a `session_id` in
  /// `fields` is dropped so this builder can never address a session.
  public static func sessionless(
    _ method: String, profile: String?, _ fields: [String: JSONValue] = [:]
  ) -> JSONValue {
    var params = fields
    params.removeValue(forKey: "session_id")
    if let profile, profileScopedMethods.contains(method) {
      params["profile"] = .string(profile)
    }
    return .object(params)
  }
}
