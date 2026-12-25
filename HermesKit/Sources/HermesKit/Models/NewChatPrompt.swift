import Foundation

/// The question a new, unsent chat shows under the HERMES AGENT title, and what its two menus
/// offer (#63). Built by `ChatFeature.State.newChatPrompt`; the view only draws it.
public struct NewChatPrompt: Equatable, Sendable {
  /// The profile the chat will be created in; `nil` on a server without profiles, which has no
  /// profile menu.
  public var profileName: String?
  /// The profile menu. Until the server's list is loaded, only the current one.
  public var profiles: [Profile]
  /// The server the chat will be created on; `nil` hides the server line (one server).
  public var server: Server?
  /// The server menu.
  public var servers: [Server]
  /// Off while composer input is loading and while the first send runs.
  public var isEnabled: Bool

  public init(
    profileName: String?, profiles: [Profile] = [], server: Server? = nil, servers: [Server] = [],
    isEnabled: Bool = true
  ) {
    self.profileName = profileName
    self.profiles = profiles
    self.server = server
    self.servers = servers
    self.isEnabled = isEnabled
  }
}

/// A server, and maybe a profile on it, that a new chat was given: picked in a menu, or the
/// server an "Ask my agent" chat was opened from. A chat without one follows the last used pair.
struct NewChatChoice: Equatable, Sendable {
  var server: ServerID
  /// `nil` is the profile last used on that server.
  var profileName: String?
}

/// What is known about one server's profiles.
struct ServerProfiles: Equatable, Sendable {
  var isSupported: Bool
  /// Empty until the list is loaded.
  var profiles: [Profile] = []

  /// The profile a new chat gets when it asks for `name`: a deleted one falls back to the
  /// server's default, and a server without profiles takes none.
  func resolve(_ name: String?) -> String? {
    guard isSupported else { return nil }
    let fallback = profiles.first(where: \.isDefault)?.name ?? ProfileKey.defaultName
    let name = name ?? fallback
    return profiles.isEmpty || profiles.contains { $0.name == name } ? name : fallback
  }

  mutating func rename(_ name: String, to newName: String) {
    for index in profiles.indices where profiles[index].name == name {
      profiles[index].name = newName
    }
  }
}
