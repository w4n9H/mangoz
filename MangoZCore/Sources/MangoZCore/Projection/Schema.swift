import Foundation

/// SQLite 投影的 v2 结构：九张表 + 一张 FTS5（v2 = P2a 给 `messages` 加 `blob` 列；P2 的九表/FTS 不变）。
public enum Schema {
    public static let currentVersion: Int32 = 2

    /// 普通表（可 DELETE / 可整库重放）
    static let baseTables = [
        "meta", "events", "messages", "episodes", "facts",
        "people", "procedures", "prospects", "growth_proposals",
    ]

    /// 全部可查询对象（含全文索引表）
    static let allTables = baseTables + ["recall_fts"]

    /// Migration v1 · schema（DDL 与 raw §04 逐字一致）
    public static let v1DDL = """
    CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);

    CREATE TABLE events (
      seq INTEGER PRIMARY KEY, ts TEXT NOT NULL, type TEXT NOT NULL,
      turn TEXT, source TEXT, origin_seq INTEGER, payload TEXT NOT NULL);
    CREATE INDEX idx_events_type_ts ON events(type, ts);
    CREATE INDEX idx_events_turn ON events(turn);

    CREATE TABLE messages (
      seq INTEGER PRIMARY KEY, turn TEXT, role TEXT NOT NULL,
      kind TEXT NOT NULL DEFAULT 'chat', text TEXT NOT NULL,
      ts TEXT NOT NULL, ctx_hash TEXT);
    CREATE INDEX idx_messages_turn ON messages(turn);

    CREATE TABLE episodes (
      id TEXT PRIMARY KEY, day TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL,
      from_seq INTEGER NOT NULL, to_seq INTEGER NOT NULL, created_seq INTEGER NOT NULL,
      status TEXT NOT NULL DEFAULT 'active');

    CREATE TABLE facts (
      id TEXT PRIMARY KEY, about TEXT NOT NULL DEFAULT 'self', topic TEXT,
      statement TEXT NOT NULL, origin TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'active',
      weight REAL NOT NULL DEFAULT 1.0, source_seq INTEGER NOT NULL,
      observed_at TEXT NOT NULL, superseded_by INTEGER, updated_seq INTEGER NOT NULL);

    CREATE TABLE people (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, rel TEXT,
      privacy TEXT NOT NULL DEFAULT 'normal',
      created_seq INTEGER NOT NULL, updated_seq INTEGER NOT NULL);

    CREATE TABLE procedures (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, when_to_use TEXT,
      steps TEXT NOT NULL,
      source_seq INTEGER, status TEXT NOT NULL DEFAULT 'active', updated_seq INTEGER NOT NULL);

    CREATE TABLE prospects (
      id TEXT PRIMARY KEY, kind TEXT NOT NULL,
      title TEXT NOT NULL, due_at TEXT, expire_at TEXT,
      status TEXT NOT NULL DEFAULT 'open',
      remind_count INTEGER NOT NULL DEFAULT 0, source_seq INTEGER NOT NULL,
      created_seq INTEGER NOT NULL, closed_seq INTEGER, updated_seq INTEGER NOT NULL);
    CREATE INDEX idx_prospects_due ON prospects(status, due_at);

    CREATE TABLE growth_proposals (
      id TEXT PRIMARY KEY, tool TEXT NOT NULL, args TEXT NOT NULL, evidence TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'proposed',
      created_seq INTEGER NOT NULL, decided_seq INTEGER);

    CREATE VIRTUAL TABLE recall_fts USING fts5(
      toks, kind UNINDEXED, ref_id UNINDEXED, seq UNINDEXED, ts UNINDEXED,
      tokenize = 'unicode61');
    """

    /// 按 `PRAGMA user_version` 迁移；只升级不降级（库比代码新 → 报错，不猜）。
    static func migrate(_ box: SQLiteBox) throws {
        let version = Int32(try box.scalar("PRAGMA user_version;").intValue ?? 0)
        if version > currentVersion {
            throw ProjectionError.schemaTooNew(found: version, supported: currentVersion)
        }
        if version < currentVersion {
            try box.transaction {
                var v = version
                if v < 1 {
                    try box.execute(v1DDL)
                    v = 1
                    try box.execute("PRAGMA user_version = 1;")
                }
                if v < 2 {
                    try box.execute("ALTER TABLE messages ADD COLUMN blob TEXT;")
                    try box.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', '2');")
                    v = 2
                    try box.execute("PRAGMA user_version = 2;")
                }
            }
        }
    }
}

public enum ProjectionError: Error, Equatable, CustomStringConvertible {
    case schemaTooNew(found: Int32, supported: Int32)

    public var description: String {
        switch self {
        case .schemaTooNew(let found, let supported):
            return "投影库版本 \(found) 比代码支持的 \(supported) 新，拒绝打开"
        }
    }
}
