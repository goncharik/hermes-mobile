import ComposableArchitecture
import DependenciesMacros
import Foundation

/// Non-authoritative client persistence for the chat: an instant-paint snapshot (capped
/// transcript tail + model/usage) plus a turn-start anchor for the elapsed timer. Backed by
/// SQLite (`ChatSnapshotStore`) but kept **behind this client boundary** — no reactive
/// `@FetchAll`; the reducer reads once and the server always wins on hydrate. Mirrors the
/// `PreferencesClient` shape with a `live` + `.inMemory()` test variant.
///
/// It also keeps the unsent composer drafts (#183), one per chat. A draft is the user's own
/// text and never goes to the server, so unlike the snapshot nothing rebuilds it. Reducers
/// write drafts SYNCHRONOUSLY, not from an effect: a save still queued behind a clear would
/// bring a sent draft back.
///
/// Everything is keyed by `ChatID` (server + profile + session id). Snapshots and anchors from
/// before that key exist without a profile; they answer for their chat until a write under the
/// exact key replaces them.
@DependencyClient
public struct ChatSnapshotClient: Sendable {
  /// Read the cached snapshot for a chat (or `nil` if none) — used for instant paint.
  public var loadSnapshot: @Sendable (_ id: ChatID) -> ChatSnapshot?
  /// Persist (replace) the cached snapshot for a chat.
  public var saveSnapshot: @Sendable (_ id: ChatID, _ snapshot: ChatSnapshot) -> Void
  /// Record the client-side turn-start instant (the elapsed-timer anchor).
  public var setTurnAnchor: @Sendable (_ id: ChatID, _ startedAt: Date) -> Void
  /// Drop the turn-start anchor (turn completed/errored/interrupted).
  public var clearTurnAnchor: @Sendable (_ id: ChatID) -> Void
  /// Read the persisted turn-start anchor for a chat, if any.
  public var turnAnchor: @Sendable (_ id: ChatID) -> Date?
  /// Wipe ONE chat's snapshot + turn anchor (permanent server-side deletion — a
  /// deleted session must never repaint from the cache). Keeps the draft: it runs when the
  /// delete starts, before the server confirms it.
  public var deleteSnapshot: @Sendable (_ id: ChatID) -> Void
  /// The profile this phone last had a chat in: how a chat a push finds in a renamed profile gets
  /// its draft back. `nil` = the phone never had the chat, or only without a known profile.
  public var storedProfile: @Sendable (_ server: ServerID, _ sessionID: String) -> String?
  /// Read a chat's unsent draft, if any.
  public var loadDraft: @Sendable (_ id: ChatID) -> String?
  /// Save a chat's unsent text exactly as typed; blank text removes the draft.
  public var saveDraft: @Sendable (_ id: ChatID, _ text: String, _ updatedAt: Date) -> Void
  /// Remove a chat's draft.
  public var deleteDraft: @Sendable (_ id: ChatID) -> Void
  /// Move the snapshots, anchors and drafts of one server's profile to another name (a
  /// confirmed rename). If both names hold a draft for one session, the newer one stays. A
  /// `nil` profile is the `default` one, here and in `deleteDrafts`.
  public var moveProfile:
    @Sendable (_ server: ServerID, _ fromProfile: String?, _ toProfile: String?) -> Void
  /// Remove every draft of one server's profile (a confirmed profile delete).
  public var deleteDrafts: @Sendable (_ server: ServerID, _ profile: String?) -> Void
  /// Wipe every snapshot, anchor and draft of one server (`ServerDataCleaner`).
  public var wipeServer: @Sendable (_ server: ServerID) -> Void
  /// Wipe every snapshot, anchor and draft of every server (a full sign-out).
  public var wipeAll: @Sendable () -> Void
  /// Counts the wipes that touched a server: its own and the full ones. Read it when an
  /// asynchronous write is SCHEDULED and pass it to `unlessWiped`.
  public var wipeCount: @Sendable (_ server: ServerID) -> Int = { _ in 0 }
  /// Run `write` only if the server was not wiped since `wipeCount` was read, atomically
  /// against both wipes. Cancelling a write effect is not enough: one that already started
  /// would still put the signed-out user's chat back.
  public var unlessWiped:
    @Sendable (_ server: ServerID, _ since: Int, _ write: @Sendable () -> Void) -> Void
}

public extension ChatSnapshotClient {
  /// SQLite-backed implementation. If the on-disk store can't be opened, falls back to a
  /// no-op cache so a persistence failure never breaks the app (the cache is optional).
  static func live() -> ChatSnapshotClient {
    guard let store = try? ChatSnapshotStore.live() else { return .noop }
    return .backed(by: store)
  }

  /// Deterministic in-memory store for previews and tests.
  static func inMemory() -> ChatSnapshotClient {
    guard let store = try? ChatSnapshotStore.inMemory() else { return .noop }
    return .backed(by: store)
  }

  /// A cache that quietly does nothing — used when the SQLite store is unavailable.
  static var noop: ChatSnapshotClient {
    ChatSnapshotClient(
      loadSnapshot: { _ in nil },
      saveSnapshot: { _, _ in },
      setTurnAnchor: { _, _ in },
      clearTurnAnchor: { _ in },
      turnAnchor: { _ in nil },
      deleteSnapshot: { _ in },
      storedProfile: { _, _ in nil },
      loadDraft: { _ in nil },
      saveDraft: { _, _, _ in },
      deleteDraft: { _ in },
      moveProfile: { _, _, _ in },
      deleteDrafts: { _, _ in },
      wipeServer: { _ in },
      wipeAll: {},
      wipeCount: { _ in 0 },
      unlessWiped: { _, _, write in write() }
    )
  }

  /// Internal (not private) so tests can back a client with a store file of their own.
  internal static func backed(by store: ChatSnapshotStore) -> ChatSnapshotClient {
    let wipes = LockIsolated(WipeCounts())
    return ChatSnapshotClient(
      loadSnapshot: { try? store.loadSnapshot($0) ?? nil },
      saveSnapshot: { try? store.saveSnapshot($0, $1) },
      setTurnAnchor: { try? store.setTurnAnchor($0, $1) },
      clearTurnAnchor: { try? store.clearTurnAnchor($0) },
      turnAnchor: { try? store.turnAnchor($0) ?? nil },
      deleteSnapshot: { try? store.deleteSnapshot($0) },
      storedProfile: { try? store.profile(on: $0, sessionID: $1) ?? nil },
      loadDraft: { try? store.loadDraft($0) ?? nil },
      saveDraft: { try? store.saveDraft($0, text: $1, updatedAt: $2) },
      deleteDraft: { try? store.deleteDraft($0) },
      moveProfile: { try? store.moveProfile(on: $0, from: $1, to: $2) },
      deleteDrafts: { try? store.deleteDrafts(on: $0, profile: $1) },
      wipeServer: { server in
        wipes.withValue { counts in
          counts.servers[server, default: 0] += 1
          try? store.wipe(server)
        }
      },
      wipeAll: {
        wipes.withValue { counts in
          counts.all += 1
          try? store.wipeAll()
        }
      },
      wipeCount: { wipes.value.count(for: $0) },
      unlessWiped: { server, since, write in
        wipes.withValue { counts in
          if counts.count(for: server) == since { write() }
        }
      }
    )
  }
}

private struct WipeCounts: Sendable {
  var all = 0
  var servers: [ServerID: Int] = [:]

  func count(for server: ServerID) -> Int { all + servers[server, default: 0] }
}

extension ChatSnapshotClient: DependencyKey {
  public static var liveValue: ChatSnapshotClient { .live() }
  public static var testValue: ChatSnapshotClient { .inMemory() }
}

public extension DependencyValues {
  var chatSnapshot: ChatSnapshotClient {
    get { self[ChatSnapshotClient.self] }
    set { self[ChatSnapshotClient.self] = newValue }
  }
}
