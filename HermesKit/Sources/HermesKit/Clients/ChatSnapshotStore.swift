import Foundation
import GRDB

/// The plain-data snapshot for one session — what the cache hands back to `ChatFeature`
/// for an *instant paint* before the authoritative `session.resume` lands. This is a
/// **non-authoritative** cache: it can only make the UI appear faster, never differ from
/// the server, so every field is optional and the server replaces it wholesale on hydrate.
public struct ChatSnapshot: Equatable, Sendable {
  public var model: String?
  public var reasoningEffort: String?
  public var usage: Usage?
  public var updatedAt: Date
  /// The capped tail of transcript rows (oldest → newest within the kept window).
  public var rows: [ChatRow]

  public init(
    model: String? = nil,
    reasoningEffort: String? = nil,
    usage: Usage? = nil,
    updatedAt: Date = Date(),
    rows: [ChatRow] = []
  ) {
    self.model = model
    self.reasoningEffort = reasoningEffort
    self.usage = usage
    self.updatedAt = updatedAt
    self.rows = rows
  }
}

/// GRDB-backed SQLite store for the chat snapshot cache. Owns a private `DatabaseQueue`
/// (file-backed for `live`, in-memory for `inMemory`) — it is **not** the app's shared
/// `defaultDatabase`, so tests stay isolated and there is no reactive observation. All
/// access goes through `ChatSnapshotClient`; this type is an implementation detail.
///
/// It also holds the unsent composer drafts (#183). Those are NOT a cache: the server never
/// sees them, so this table is the only copy.
struct ChatSnapshotStore {
  let queue: DatabaseQueue

  /// Hard caps so a runaway transcript can't bloat the cache. We persist only the tail of a
  /// session and only a bounded number of sessions (LRU by `updated_at`).
  static let maxRowsPerSession = 200
  static let maxSessions = 50
  /// Drafts have their own cap: the session eviction never touches them.
  static let maxDrafts = 200

  /// File-backed store under Application Support. Throwing on disk failure is fine — the
  /// caller falls back to a no-op cache so persistence problems never break the app.
  static func live() throws -> ChatSnapshotStore {
    let dir = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    )
    let url = dir.appendingPathComponent("hermes-chat-snapshots.sqlite")
    return try ChatSnapshotStore(path: url.path)
  }

  /// In-memory store for previews and tests (each instance is isolated).
  static func inMemory() throws -> ChatSnapshotStore {
    try ChatSnapshotStore(path: nil)
  }

  /// `path` nil = in-memory. Internal so tests can open (and reopen) a file of their own.
  init(path: String?) throws {
    if let path {
      queue = try DatabaseQueue(path: path)
    } else {
      queue = try DatabaseQueue()
    }
    try Self.migrator.migrate(queue)
  }

  // MARK: - Migrations

  /// Versioned schema. New migrations append; shipped ones are never edited.
  static var migrator: DatabaseMigrator {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("v1: snapshot tables") { db in
      try db.execute(sql: """
        CREATE TABLE "sessions" (
          "id" TEXT PRIMARY KEY NOT NULL,
          "model" TEXT,
          "reasoning_effort" TEXT,
          "usage_json" TEXT,
          "updated_at" REAL NOT NULL DEFAULT 0
        ) STRICT
        """)
      try db.execute(sql: """
        CREATE TABLE "turn_anchors" (
          "session_id" TEXT PRIMARY KEY NOT NULL,
          "started_at" REAL NOT NULL
        ) STRICT
        """)
      try db.execute(sql: """
        CREATE TABLE "snapshot_rows" (
          "session_id" TEXT NOT NULL,
          "idx" INTEGER NOT NULL,
          "row_json" TEXT NOT NULL,
          PRIMARY KEY ("session_id", "idx")
        ) STRICT
        """)
      try db.execute(sql: """
        CREATE INDEX "index_snapshot_rows_on_session_id"
          ON "snapshot_rows"("session_id")
        """)
    }
    migrator.registerMigration("v2: composer drafts") { db in
      try db.execute(sql: """
        CREATE TABLE "drafts" (
          "profile" TEXT NOT NULL,
          "session_id" TEXT NOT NULL,
          "text" TEXT NOT NULL,
          "updated_at" REAL NOT NULL,
          PRIMARY KEY ("profile", "session_id")
        ) STRICT
        """)
    }
    return migrator
  }

  // MARK: - Codec

  private static let encoder = JSONEncoder()
  private static let decoder = JSONDecoder()

  // MARK: - Snapshot read/write

  func loadSnapshot(_ sessionID: String) throws -> ChatSnapshot? {
    try queue.read { db in
      guard
        let row = try Row.fetchOne(
          db,
          sql: """
            SELECT "model", "reasoning_effort", "usage_json", "updated_at"
            FROM "sessions" WHERE "id" = ?
            """,
          arguments: [sessionID]
        )
      else { return nil }

      let usage: Usage? = (row["usage_json"] as String?)
        .flatMap { $0.data(using: .utf8) }
        .flatMap { try? Self.decoder.decode(Usage.self, from: $0) }

      let rowJSONs = try String.fetchAll(
        db,
        sql: """
          SELECT "row_json" FROM "snapshot_rows"
          WHERE "session_id" = ? ORDER BY "idx" ASC
          """,
        arguments: [sessionID]
      )
      let rows: [ChatRow] = rowJSONs.compactMap { json in
        json.data(using: .utf8).flatMap { try? Self.decoder.decode(ChatRow.self, from: $0) }
      }

      return ChatSnapshot(
        model: row["model"],
        reasoningEffort: row["reasoning_effort"],
        usage: usage,
        updatedAt: Date(timeIntervalSince1970: row["updated_at"]),
        rows: rows
      )
    }
  }

  func saveSnapshot(_ sessionID: String, _ snapshot: ChatSnapshot) throws {
    // Cap the persisted tail to the most-recent rows.
    let tail = snapshot.rows.suffix(Self.maxRowsPerSession)
    let usageJSON = snapshot.usage
      .flatMap { try? Self.encoder.encode($0) }
      .flatMap { String(data: $0, encoding: .utf8) }

    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO "sessions"
            ("id", "model", "reasoning_effort", "usage_json", "updated_at")
          VALUES (?, ?, ?, ?, ?)
          ON CONFLICT("id") DO UPDATE SET
            "model" = excluded."model",
            "reasoning_effort" = excluded."reasoning_effort",
            "usage_json" = excluded."usage_json",
            "updated_at" = excluded."updated_at"
          """,
        arguments: [
          sessionID, snapshot.model, snapshot.reasoningEffort, usageJSON,
          snapshot.updatedAt.timeIntervalSince1970,
        ]
      )

      try db.execute(
        sql: #"DELETE FROM "snapshot_rows" WHERE "session_id" = ?"#,
        arguments: [sessionID]
      )
      for (idx, chatRow) in tail.enumerated() {
        guard
          let data = try? Self.encoder.encode(chatRow),
          let json = String(data: data, encoding: .utf8)
        else { continue }
        try db.execute(
          sql: """
            INSERT INTO "snapshot_rows" ("session_id", "idx", "row_json")
            VALUES (?, ?, ?)
            """,
          arguments: [sessionID, idx, json]
        )
      }

      try Self.evictExcessSessions(db)
    }
  }

  /// Keep only the `maxSessions` most-recently-updated sessions; drop the rest (and their
  /// rows + anchors) so the cache stays bounded.
  private static func evictExcessSessions(_ db: Database) throws {
    let count = try Int.fetchOne(db, sql: #"SELECT COUNT(*) FROM "sessions""#) ?? 0
    guard count > maxSessions else { return }
    let stale = try String.fetchAll(
      db,
      sql: """
        SELECT "id" FROM "sessions"
        ORDER BY "updated_at" DESC
        LIMIT -1 OFFSET ?
        """,
      arguments: [maxSessions]
    )
    for id in stale {
      try db.execute(sql: #"DELETE FROM "sessions" WHERE "id" = ?"#, arguments: [id])
      try db.execute(sql: #"DELETE FROM "snapshot_rows" WHERE "session_id" = ?"#, arguments: [id])
      try db.execute(sql: #"DELETE FROM "turn_anchors" WHERE "session_id" = ?"#, arguments: [id])
    }
  }

  // MARK: - Turn anchor

  func setTurnAnchor(_ sessionID: String, _ startedAt: Date) throws {
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO "turn_anchors" ("session_id", "started_at") VALUES (?, ?)
          ON CONFLICT("session_id") DO UPDATE SET "started_at" = excluded."started_at"
          """,
        arguments: [sessionID, startedAt.timeIntervalSince1970]
      )
    }
  }

  func clearTurnAnchor(_ sessionID: String) throws {
    try queue.write { db in
      try db.execute(
        sql: #"DELETE FROM "turn_anchors" WHERE "session_id" = ?"#,
        arguments: [sessionID]
      )
    }
  }

  func turnAnchor(_ sessionID: String) throws -> Date? {
    try queue.read { db in
      let ts = try Double.fetchOne(
        db,
        sql: #"SELECT "started_at" FROM "turn_anchors" WHERE "session_id" = ?"#,
        arguments: [sessionID]
      )
      return ts.map { Date(timeIntervalSince1970: $0) }
    }
  }

  // MARK: - Composer drafts (#183)

  /// The stored profile key: an omitted profile and the literal `default` are the same one
  /// (the rule of `AppFeature.isSameProfile`).
  private static func draftProfile(_ name: String?) -> String {
    name ?? SessionListFeature.State.defaultProfileName
  }

  func loadDraft(_ sessionID: String, profile: String?) throws -> String? {
    try queue.read { db in
      try String.fetchOne(
        db,
        sql: #"SELECT "text" FROM "drafts" WHERE "profile" = ? AND "session_id" = ?"#,
        arguments: [Self.draftProfile(profile), sessionID]
      )
    }
  }

  /// Save `text` exactly as typed; blank text removes the draft instead. Re-saving the same
  /// text writes nothing, so `updated_at` is when the text last changed.
  func saveDraft(
    _ sessionID: String, profile: String?, text: String, updatedAt: Date
  ) throws {
    guard text.trimmedNonEmpty != nil else { return try deleteDraft(sessionID, profile: profile) }
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO "drafts" ("profile", "session_id", "text", "updated_at")
          VALUES (?, ?, ?, ?)
          ON CONFLICT("profile", "session_id") DO UPDATE SET
            "text" = excluded."text",
            "updated_at" = excluded."updated_at"
          WHERE "text" <> excluded."text"
          """,
        arguments: [
          Self.draftProfile(profile), sessionID, text, updatedAt.timeIntervalSince1970,
        ]
      )
      try db.execute(
        sql: """
          DELETE FROM "drafts" WHERE "rowid" IN (
            SELECT "rowid" FROM "drafts"
            ORDER BY "updated_at" DESC, "rowid" DESC
            LIMIT -1 OFFSET ?
          )
          """,
        arguments: [Self.maxDrafts]
      )
    }
  }

  func deleteDraft(_ sessionID: String, profile: String?) throws {
    try queue.write { db in
      try db.execute(
        sql: #"DELETE FROM "drafts" WHERE "profile" = ? AND "session_id" = ?"#,
        arguments: [Self.draftProfile(profile), sessionID]
      )
    }
  }

  /// Move every draft of `old` to `new` (a confirmed profile rename). When both names hold a
  /// draft for one session, the newer one stays; on a tie, the renamed profile's.
  func moveDrafts(from old: String?, to new: String?) throws {
    let old = Self.draftProfile(old)
    let new = Self.draftProfile(new)
    guard old != new else { return }
    try queue.write { db in
      try db.execute(
        sql: """
          DELETE FROM "drafts" WHERE "profile" = ? AND EXISTS (
            SELECT 1 FROM "drafts" AS "kept"
            WHERE "kept"."profile" = ? AND "kept"."session_id" = "drafts"."session_id"
              AND "kept"."updated_at" > "drafts"."updated_at"
          )
          """,
        arguments: [old, new]
      )
      try db.execute(
        sql: #"UPDATE OR REPLACE "drafts" SET "profile" = ? WHERE "profile" = ?"#,
        arguments: [new, old]
      )
    }
  }

  /// Remove every draft of one profile (a confirmed profile delete).
  func deleteDrafts(profile: String?) throws {
    try queue.write { db in
      try db.execute(
        sql: #"DELETE FROM "drafts" WHERE "profile" = ?"#,
        arguments: [Self.draftProfile(profile)]
      )
    }
  }

  // MARK: - Wipe

  /// Drop ONE session's cached snapshot, rows, and turn anchor (permanent session
  /// deletion — the cache must not repaint a session the server no longer has). The draft
  /// stays: this runs when a delete STARTS, and the delete may still fail.
  func deleteSnapshot(_ sessionID: String) throws {
    try queue.write { db in
      try db.execute(sql: #"DELETE FROM "sessions" WHERE "id" = ?"#, arguments: [sessionID])
      try db.execute(
        sql: #"DELETE FROM "snapshot_rows" WHERE "session_id" = ?"#, arguments: [sessionID]
      )
      try db.execute(
        sql: #"DELETE FROM "turn_anchors" WHERE "session_id" = ?"#, arguments: [sessionID]
      )
    }
  }

  func wipeAll() throws {
    try queue.write { db in
      try db.execute(sql: #"DELETE FROM "sessions""#)
      try db.execute(sql: #"DELETE FROM "snapshot_rows""#)
      try db.execute(sql: #"DELETE FROM "turn_anchors""#)
      try db.execute(sql: #"DELETE FROM "drafts""#)
    }
  }
}
