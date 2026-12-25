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
///
/// Every table is keyed by server + profile + session id (`ChatID`). Snapshots and anchors
/// written before that key existed carry the empty profile = "not known": a read falls back to
/// them, and the next write under the exact profile takes their place.
struct ChatSnapshotStore {
  let queue: DatabaseQueue

  /// Hard caps so a runaway transcript can't bloat the cache. We persist only the tail of a
  /// session and only a bounded number of sessions per server (LRU by `updated_at`).
  static let maxRowsPerSession = 200
  static let maxSessions = 50
  /// Drafts have their own cap per server: the session eviction never touches them.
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
    // Everything stored so far belongs to the one server of that time. The literal
    // `'migrated'` is `ServerID.migrated`, spelled out because a shipped migration must not
    // follow a constant that could change.
    migrator.registerMigration("v3: server and profile keys") { db in
      for table in ["sessions", "turn_anchors", "snapshot_rows", "drafts"] {
        try db.execute(sql: #"ALTER TABLE "\#(table)" RENAME TO "old_\#(table)""#)
      }
      try db.execute(sql: """
        CREATE TABLE "sessions" (
          "server_id" TEXT NOT NULL,
          "profile" TEXT NOT NULL,
          "session_id" TEXT NOT NULL,
          "model" TEXT,
          "reasoning_effort" TEXT,
          "usage_json" TEXT,
          "updated_at" REAL NOT NULL DEFAULT 0,
          PRIMARY KEY ("server_id", "profile", "session_id")
        ) STRICT
        """)
      try db.execute(sql: """
        INSERT INTO "sessions"
        SELECT 'migrated', '', "id", "model", "reasoning_effort", "usage_json", "updated_at"
        FROM "old_sessions"
        """)
      try db.execute(sql: """
        CREATE TABLE "turn_anchors" (
          "server_id" TEXT NOT NULL,
          "profile" TEXT NOT NULL,
          "session_id" TEXT NOT NULL,
          "started_at" REAL NOT NULL,
          PRIMARY KEY ("server_id", "profile", "session_id")
        ) STRICT
        """)
      try db.execute(sql: """
        INSERT INTO "turn_anchors"
        SELECT 'migrated', '', "session_id", "started_at" FROM "old_turn_anchors"
        """)
      try db.execute(sql: """
        CREATE TABLE "snapshot_rows" (
          "server_id" TEXT NOT NULL,
          "profile" TEXT NOT NULL,
          "session_id" TEXT NOT NULL,
          "idx" INTEGER NOT NULL,
          "row_json" TEXT NOT NULL,
          PRIMARY KEY ("server_id", "profile", "session_id", "idx")
        ) STRICT
        """)
      try db.execute(sql: """
        INSERT INTO "snapshot_rows"
        SELECT 'migrated', '', "session_id", "idx", "row_json" FROM "old_snapshot_rows"
        """)
      try db.execute(sql: """
        CREATE TABLE "drafts" (
          "server_id" TEXT NOT NULL,
          "profile" TEXT NOT NULL,
          "session_id" TEXT NOT NULL,
          "text" TEXT NOT NULL,
          "updated_at" REAL NOT NULL,
          PRIMARY KEY ("server_id", "profile", "session_id")
        ) STRICT
        """)
      // In rowid order: it breaks ties in the draft cap.
      try db.execute(sql: """
        INSERT INTO "drafts"
        SELECT 'migrated', "profile", "session_id", "text", "updated_at"
        FROM "old_drafts" ORDER BY "rowid"
        """)
      for table in ["sessions", "turn_anchors", "snapshot_rows", "drafts"] {
        try db.execute(sql: #"DROP TABLE "old_\#(table)""#)
      }
    }
    return migrator
  }

  // MARK: - Keys

  /// The stored profile; the empty string is "not known".
  private static func column(_ profile: ProfileKey) -> String { profile.name ?? "" }

  /// The rows `ChatID.matches` a chat: its exact key and the one with no known profile. For an
  /// id whose own profile is unknown, every profile.
  private static func matching(_ id: ChatID) -> (sql: String, arguments: StatementArguments) {
    let sql = #""server_id" = ? AND "session_id" = ?"#
    guard case let .named(profile) = id.profile else {
      return (sql, [id.serverID.rawValue, id.sessionID])
    }
    return (
      sql + #" AND "profile" IN (?, '')"#, [id.serverID.rawValue, id.sessionID, profile]
    )
  }

  /// The profile column under which `table` holds this chat, the exact one first.
  private static func storedProfile(
    of id: ChatID, in table: String, _ db: Database
  ) throws -> String? {
    let match = matching(id)
    return try String.fetchOne(
      db,
      sql: """
        SELECT "profile" FROM "\(table)" WHERE \(match.sql) ORDER BY "profile" = '' LIMIT 1
        """,
      arguments: match.arguments
    )
  }

  /// The profile this phone last saved a chat under, when only its server and session id are
  /// known. Drafts don't count: one can be typed before the server confirmed the chat's profile.
  func profile(on server: ServerID, sessionID: String) throws -> String? {
    try queue.read { db in
      try String.fetchOne(
        db,
        sql: """
          SELECT "profile" FROM (
            SELECT "profile", "updated_at" AS "at" FROM "sessions"
            WHERE "server_id" = :server AND "session_id" = :session
            UNION ALL
            SELECT "profile", "started_at" AS "at" FROM "turn_anchors"
            WHERE "server_id" = :server AND "session_id" = :session
          )
          WHERE "profile" <> '' ORDER BY "at" DESC LIMIT 1
          """,
        arguments: ["server": server.rawValue, "session": sessionID]
      )
    }
  }

  private static func delete(_ id: ChatID, from tables: [String], _ db: Database) throws {
    let match = matching(id)
    for table in tables {
      try db.execute(
        sql: #"DELETE FROM "\#(table)" WHERE \#(match.sql)"#, arguments: match.arguments
      )
    }
  }

  private static let snapshotTables = ["sessions", "snapshot_rows", "turn_anchors"]

  /// A write under a known profile gives the old data of the same chat its profile: move it to
  /// the exact key, unless that key already holds something.
  private static func resolveProfile(of id: ChatID, _ db: Database) throws {
    guard case let .named(profile) = id.profile else { return }
    let server = id.serverID.rawValue
    // An exact snapshot already there wins whole: never mix its rows with the old ones.
    let hasExact = try storedProfile(of: id, in: "sessions", db) == profile
    for table in snapshotTables {
      if table == "turn_anchors" || !hasExact {
        try db.execute(
          sql: """
            UPDATE OR IGNORE "\(table)" SET "profile" = ?
            WHERE "server_id" = ? AND "session_id" = ? AND "profile" = ''
            """,
          arguments: [profile, server, id.sessionID]
        )
      }
      try db.execute(
        sql: """
          DELETE FROM "\(table)" WHERE "server_id" = ? AND "session_id" = ? AND "profile" = ''
          """,
        arguments: [server, id.sessionID]
      )
    }
  }

  // MARK: - Codec

  private static let encoder = JSONEncoder()
  private static let decoder = JSONDecoder()

  // MARK: - Snapshot read/write

  func loadSnapshot(_ id: ChatID) throws -> ChatSnapshot? {
    try queue.read { db in
      guard let profile = try Self.storedProfile(of: id, in: "sessions", db) else { return nil }
      let key: StatementArguments = [id.serverID.rawValue, profile, id.sessionID]
      guard
        let row = try Row.fetchOne(
          db,
          sql: """
            SELECT "model", "reasoning_effort", "usage_json", "updated_at"
            FROM "sessions" WHERE "server_id" = ? AND "profile" = ? AND "session_id" = ?
            """,
          arguments: key
        )
      else { return nil }

      let usage: Usage? = (row["usage_json"] as String?)
        .flatMap { $0.data(using: .utf8) }
        .flatMap { try? Self.decoder.decode(Usage.self, from: $0) }

      let rowJSONs = try String.fetchAll(
        db,
        sql: """
          SELECT "row_json" FROM "snapshot_rows"
          WHERE "server_id" = ? AND "profile" = ? AND "session_id" = ? ORDER BY "idx" ASC
          """,
        arguments: key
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

  func saveSnapshot(_ id: ChatID, _ snapshot: ChatSnapshot) throws {
    // Cap the persisted tail to the most-recent rows.
    let tail = snapshot.rows.suffix(Self.maxRowsPerSession)
    let usageJSON = snapshot.usage
      .flatMap { try? Self.encoder.encode($0) }
      .flatMap { String(data: $0, encoding: .utf8) }
    let server = id.serverID.rawValue
    let profile = Self.column(id.profile)

    try queue.write { db in
      try Self.resolveProfile(of: id, db)
      try db.execute(
        sql: """
          INSERT INTO "sessions"
            ("server_id", "profile", "session_id",
             "model", "reasoning_effort", "usage_json", "updated_at")
          VALUES (?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT("server_id", "profile", "session_id") DO UPDATE SET
            "model" = excluded."model",
            "reasoning_effort" = excluded."reasoning_effort",
            "usage_json" = excluded."usage_json",
            "updated_at" = excluded."updated_at"
          """,
        arguments: [
          server, profile, id.sessionID, snapshot.model, snapshot.reasoningEffort, usageJSON,
          snapshot.updatedAt.timeIntervalSince1970,
        ]
      )

      try db.execute(
        sql: """
          DELETE FROM "snapshot_rows"
          WHERE "server_id" = ? AND "profile" = ? AND "session_id" = ?
          """,
        arguments: [server, profile, id.sessionID]
      )
      for (idx, chatRow) in tail.enumerated() {
        guard
          let data = try? Self.encoder.encode(chatRow),
          let json = String(data: data, encoding: .utf8)
        else { continue }
        try db.execute(
          sql: """
            INSERT INTO "snapshot_rows" ("server_id", "profile", "session_id", "idx", "row_json")
            VALUES (?, ?, ?, ?, ?)
            """,
          arguments: [server, profile, id.sessionID, idx, json]
        )
      }

      try Self.evictExcessSessions(of: server, db)
    }
  }

  /// Keep only the server's `maxSessions` most-recently-updated sessions; drop the rest (and
  /// their rows + anchors) so the cache stays bounded. Another server's are never touched.
  private static func evictExcessSessions(of server: String, _ db: Database) throws {
    let stale = try Row.fetchAll(
      db,
      sql: """
        SELECT "profile", "session_id" FROM "sessions" WHERE "server_id" = ?
        ORDER BY "updated_at" DESC
        LIMIT -1 OFFSET ?
        """,
      arguments: [server, maxSessions]
    )
    for row in stale {
      let key: StatementArguments = [
        server, row["profile"] as String, row["session_id"] as String,
      ]
      for table in snapshotTables {
        try db.execute(
          sql: """
            DELETE FROM "\(table)"
            WHERE "server_id" = ? AND "profile" = ? AND "session_id" = ?
            """,
          arguments: key
        )
      }
    }
  }

  // MARK: - Turn anchor

  func setTurnAnchor(_ id: ChatID, _ startedAt: Date) throws {
    try queue.write { db in
      try Self.resolveProfile(of: id, db)
      try db.execute(
        sql: """
          INSERT INTO "turn_anchors" ("server_id", "profile", "session_id", "started_at")
          VALUES (?, ?, ?, ?)
          ON CONFLICT("server_id", "profile", "session_id")
            DO UPDATE SET "started_at" = excluded."started_at"
          """,
        arguments: [
          id.serverID.rawValue, Self.column(id.profile), id.sessionID,
          startedAt.timeIntervalSince1970,
        ]
      )
    }
  }

  func clearTurnAnchor(_ id: ChatID) throws {
    try queue.write { db in try Self.delete(id, from: ["turn_anchors"], db) }
  }

  func turnAnchor(_ id: ChatID) throws -> Date? {
    let match = Self.matching(id)
    return try queue.read { db in
      let ts = try Double.fetchOne(
        db,
        sql: """
          SELECT "started_at" FROM "turn_anchors" WHERE \(match.sql)
          ORDER BY "profile" = '' LIMIT 1
          """,
        arguments: match.arguments
      )
      return ts.map { Date(timeIntervalSince1970: $0) }
    }
  }

  // MARK: - Composer drafts (#183)

  func loadDraft(_ id: ChatID) throws -> String? {
    let match = Self.matching(id)
    return try queue.read { db in
      try String.fetchOne(
        db,
        sql: """
          SELECT "text" FROM "drafts" WHERE \(match.sql) ORDER BY "profile" = '' LIMIT 1
          """,
        arguments: match.arguments
      )
    }
  }

  /// Save `text` exactly as typed; blank text removes the draft instead. Re-saving the same
  /// text writes nothing, so `updated_at` is when the text last changed.
  func saveDraft(_ id: ChatID, text: String, updatedAt: Date) throws {
    guard text.trimmedNonEmpty != nil else { return try deleteDraft(id) }
    let server = id.serverID.rawValue
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO "drafts" ("server_id", "profile", "session_id", "text", "updated_at")
          VALUES (?, ?, ?, ?, ?)
          ON CONFLICT("server_id", "profile", "session_id") DO UPDATE SET
            "text" = excluded."text",
            "updated_at" = excluded."updated_at"
          WHERE "text" <> excluded."text"
          """,
        arguments: [
          server, Self.column(id.profile), id.sessionID, text, updatedAt.timeIntervalSince1970,
        ]
      )
      try db.execute(
        sql: """
          DELETE FROM "drafts" WHERE "rowid" IN (
            SELECT "rowid" FROM "drafts" WHERE "server_id" = ?
            ORDER BY "updated_at" DESC, "rowid" DESC
            LIMIT -1 OFFSET ?
          )
          """,
        arguments: [server, Self.maxDrafts]
      )
    }
  }

  func deleteDraft(_ id: ChatID) throws {
    try queue.write { db in try Self.delete(id, from: ["drafts"], db) }
  }

  // MARK: - Profile rename and delete

  /// Move everything one server's profile `old` holds to `new` (a confirmed rename). When both
  /// names hold a draft for one session, the newer one stays; on a tie, the renamed profile's.
  /// Of two snapshots or anchors the renamed profile's stays (the server replaces them anyway).
  func moveProfile(on server: ServerID, from old: String?, to new: String?) throws {
    let old = Self.column(ProfileKey(old))
    let new = Self.column(ProfileKey(new))
    guard old != new else { return }
    try queue.write { db in
      try db.execute(
        sql: """
          DELETE FROM "drafts" WHERE "server_id" = ? AND "profile" = ? AND EXISTS (
            SELECT 1 FROM "drafts" AS "kept"
            WHERE "kept"."server_id" = "drafts"."server_id" AND "kept"."profile" = ?
              AND "kept"."session_id" = "drafts"."session_id"
              AND "kept"."updated_at" > "drafts"."updated_at"
          )
          """,
        arguments: [server.rawValue, old, new]
      )
      // A moved snapshot replaces the other one's rows as a whole, not index by index.
      try db.execute(
        sql: """
          DELETE FROM "snapshot_rows" WHERE "server_id" = ? AND "profile" = ?
            AND "session_id" IN (
              SELECT "session_id" FROM "sessions" WHERE "server_id" = ? AND "profile" = ?
            )
          """,
        arguments: [server.rawValue, new, server.rawValue, old]
      )
      for table in Self.snapshotTables + ["drafts"] {
        try db.execute(
          sql: """
            UPDATE OR REPLACE "\(table)" SET "profile" = ?
            WHERE "server_id" = ? AND "profile" = ?
            """,
          arguments: [new, server.rawValue, old]
        )
      }
    }
  }

  /// Remove every draft of one server's profile (a confirmed profile delete).
  func deleteDrafts(on server: ServerID, profile: String?) throws {
    try queue.write { db in
      try db.execute(
        sql: #"DELETE FROM "drafts" WHERE "server_id" = ? AND "profile" = ?"#,
        arguments: [server.rawValue, Self.column(ProfileKey(profile))]
      )
    }
  }

  // MARK: - Wipe

  /// Drop ONE session's cached snapshot, rows, and turn anchor (permanent session
  /// deletion — the cache must not repaint a session the server no longer has). The draft
  /// stays: this runs when a delete STARTS, and the delete may still fail.
  func deleteSnapshot(_ id: ChatID) throws {
    try queue.write { db in try Self.delete(id, from: Self.snapshotTables, db) }
  }

  /// Drop everything of one server.
  func wipe(_ server: ServerID) throws {
    try queue.write { db in
      for table in Self.snapshotTables + ["drafts"] {
        try db.execute(
          sql: #"DELETE FROM "\#(table)" WHERE "server_id" = ?"#, arguments: [server.rawValue]
        )
      }
    }
  }

  func wipeAll() throws {
    try queue.write { db in
      for table in Self.snapshotTables + ["drafts"] {
        try db.execute(sql: #"DELETE FROM "\#(table)""#)
      }
    }
  }
}
