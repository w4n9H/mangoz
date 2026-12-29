import Foundation

/// SQLite 投影的 v5 结构：十三张表 + 一张 FTS5。
/// v2 = P2a 给 `messages` 加 `blob` 列；**v3 = P3（工具 / 审批 / 指针）加 `approvals` / `pointers` 两表**（旧表不动）；
/// **v4 = P4 加 `wakes` 表**（自定唤醒，旧表不动）；**v5 = P11 加 `self_notes` 表 + `wakes` 的 owner 两列**。
public enum Schema {
    public static let currentVersion: Int32 = 5

    /// 普通表（可 DELETE / 可整库重放）
    static let baseTables = [
        "meta", "events", "messages", "episodes", "facts",
        "people", "procedures", "prospects", "growth_proposals",
        "approvals", "pointers", "wakes", "self_notes",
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

    /// Migration v3 · 审批 / 指针两表（`P3 §7.3`）
    public static let v3DDL = """
    CREATE TABLE approvals (
      id TEXT PRIMARY KEY, tool TEXT NOT NULL, call_seq INTEGER NOT NULL,
      status TEXT NOT NULL DEFAULT 'requested', preview TEXT NOT NULL,
      expires_at TEXT NOT NULL, requested_seq INTEGER NOT NULL, decided_seq INTEGER,
      receipt_id TEXT);

    CREATE TABLE pointers (
      id TEXT PRIMARY KEY, ref TEXT NOT NULL, hash TEXT NOT NULL,
      at TEXT NOT NULL, created_seq INTEGER NOT NULL, updated_seq INTEGER NOT NULL);
    """

    /// Migration v4 · 自定唤醒表（P4 §8.2）
    public static let v4DDL = """
    CREATE TABLE wakes (
      id TEXT PRIMARY KEY,
      prospective_id TEXT NOT NULL,
      because TEXT NOT NULL DEFAULT '',
      check_text TEXT NOT NULL DEFAULT '',
      due_at TEXT NOT NULL,
      expire_at TEXT,
      on_ready TEXT NOT NULL DEFAULT 'speak',
      max_fires INTEGER NOT NULL DEFAULT 3,
      fires INTEGER NOT NULL DEFAULT 0,
      base_interval INTEGER NOT NULL DEFAULT 1800,
      status TEXT NOT NULL DEFAULT 'armed',
      created_seq INTEGER NOT NULL,
      fired_seq INTEGER,
      result TEXT,
      updated_seq INTEGER NOT NULL
    );
    CREATE INDEX idx_wakes_due ON wakes(status, due_at);
    """

    /// Migration v5 · 自记表 + 唤醒归属两列（P11 §4.3 / §10）
    public static let v5DDL = """
    CREATE TABLE self_notes (
      id TEXT PRIMARY KEY,
      kind TEXT NOT NULL,
      text TEXT NOT NULL,
      source_seqs TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'open',
      close_reason TEXT,
      expire_at TEXT,
      created_seq INTEGER NOT NULL,
      closed_seq INTEGER,
      updated_seq INTEGER NOT NULL
    );
    CREATE INDEX idx_self_notes_open ON self_notes(status, expire_at);
    ALTER TABLE wakes ADD COLUMN owner_kind TEXT NOT NULL DEFAULT 'prospect';
    ALTER TABLE wakes ADD COLUMN self_note_id TEXT;
    CREATE INDEX idx_wakes_owner ON wakes(owner_kind, self_note_id);
    """

    /// P10.5 热路径加速索引（按 `julianday(ts)` 范围扫；派生索引，不占 schema 版本，打开时幂等补建）。
    public static let jdIndexDDL = """
    CREATE INDEX IF NOT EXISTS idx_events_jd ON events(julianday(ts));
    CREATE INDEX IF NOT EXISTS idx_messages_jd ON messages(julianday(ts));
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
                if v < 3 {
                    try box.execute(v3DDL)
                    try box.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', '3');")
                    v = 3
                    try box.execute("PRAGMA user_version = 3;")
                }
                if v < 4 {
                    try box.execute(v4DDL)
                    try box.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', '4');")
                    v = 4
                    try box.execute("PRAGMA user_version = 4;")
                }
                if v < 5 {
                    try box.execute(v5DDL)
                    try box.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', '5');")
                    v = 5
                    try box.execute("PRAGMA user_version = 5;")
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
