import Foundation

/// 投影里的消息读模型（`messages` 表一行）。
public struct ProjectedMessage: Equatable, Sendable {
    public let seq: Int64
    public let turn: String?
    public let role: String
    public let kind: String
    public let text: String
    public let ts: String
    public let ctxHash: String?
}

/// SQLite 投影：**可以随时丢掉重建的派生数据**（真相在 JSONL 账本）。
///
/// P1 只折 `events`（账本镜像）、`messages`（对话读模型）、`meta`（schema_version / last_seq / rebuilt_at）；
/// 其余七张表建空。所有写操作在一个事务里：`apply` 只吃事件、不读别的状态（技术方案① §04/§05）。
public final class Projector: @unchecked Sendable {
    let box: SQLiteBox
    public let databaseURL: URL
    /// 打开时库里是否已经有 `meta.last_seq`（区分「库坏了缺 meta」与「全新库」）。
    public let hadLastSeqAtOpen: Bool
    private let lock = NSRecursiveLock()

    public init(databaseURL: URL) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        self.databaseURL = databaseURL
        let box = try SQLiteBox(path: databaseURL.path)
        self.box = box
        let previous = try? box.scalar("SELECT value FROM meta WHERE key = 'last_seq';").stringValue
        self.hadLastSeqAtOpen = previous != nil
        try Schema.migrate(box)
        lock.lock()
        defer { lock.unlock() }
        try box.run("INSERT OR IGNORE INTO meta(key, value) VALUES('schema_version', ?);",
                    [.text(String(Schema.currentVersion))])
        try box.run("INSERT OR IGNORE INTO meta(key, value) VALUES('last_seq', '0');")
    }

    deinit {
        box.close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        box.close()
    }

    // MARK: - 写

    /// 增量折一条事件：一个事务里写 events（+ messages）并推进 `meta.last_seq`。
    public func apply(_ event: LedgerEvent) throws {
        try apply([event])
    }

    /// 增量折一批事件（同一批 = 一个事务）。
    public func apply(_ events: [LedgerEvent]) throws {
        guard !events.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        try box.transaction {
            var last = try lastSeqLocked() ?? 0
            for event in events {
                try upsert(event)
                if event.seq > last { last = event.seq }
            }
            try setMetaLocked("last_seq", String(last))
        }
    }

    /// 整库重放：清空九张表 + FTS，按 seq 顺序逐条折叠，写 `last_seq` 与 `rebuilt_at`。
    public func rebuild(from events: [LedgerEvent], clock: Clock = SystemClock()) throws {
        lock.lock()
        defer { lock.unlock() }
        let sorted = events.sorted { $0.seq < $1.seq }
        try box.transaction {
            for table in Schema.baseTables {
                try box.run("DELETE FROM \(table);")
            }
            try box.run("DELETE FROM recall_fts;")
            for event in sorted {
                try upsert(event)
            }
            try setMetaLocked("schema_version", String(Schema.currentVersion))
            try setMetaLocked("last_seq", String(sorted.last?.seq ?? 0))
            try setMetaLocked("rebuilt_at", Timestamp.string(from: clock.now()))
        }
    }

    // MARK: - 读

    public func lastSeq() throws -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return try lastSeqLocked()
    }

    public func metaValue(_ key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return try box.scalar("SELECT value FROM meta WHERE key = ?;", [.text(key)]).stringValue
    }

    /// `messages` 全量，按 seq 升序（界面 / 上下文组装只读它，不读账本原文）。
    public func messages() throws -> [ProjectedMessage] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows(
            "SELECT seq, turn, role, kind, text, ts, ctx_hash FROM messages ORDER BY seq;"
        ).compactMap { row in
            guard let seq = row[0].intValue, let role = row[2].stringValue else { return nil }
            return ProjectedMessage(
                seq: seq,
                turn: row[1].stringValue,
                role: role,
                kind: row[3].stringValue ?? "chat",
                text: row[4].stringValue ?? "",
                ts: row[5].stringValue ?? "",
                ctxHash: row[6].stringValue
            )
        }
    }

    // MARK: - 内部

    private func lastSeqLocked() throws -> Int64? {
        try box.scalar("SELECT value FROM meta WHERE key = 'last_seq';").intValue
    }

    private func setMetaLocked(_ key: String, _ value: String) throws {
        try box.run(
            "INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?);",
            [.text(key), .text(value)]
        )
    }

    private func upsert(_ event: LedgerEvent) throws {
        let payloadText = try LedgerCodec.encodePayloadText(event.payload)
        try box.run("""
            INSERT OR REPLACE INTO events(seq, ts, type, turn, source, origin_seq, payload)
            VALUES(?, ?, ?, ?, ?, ?, ?);
            """, [
            .int(event.seq),
            .text(event.ts),
            .text(event.type.rawValue),
            event.turn.map { .text($0) } ?? .null,
            .text(event.source.rawValue),
            event.originSeq.map { .int($0) } ?? .null,
            .text(payloadText),
        ])

        switch event.type {
        case .userMessage:
            let payload = UserMessagePayload(json: event.payload)
            try upsertMessage(
                seq: event.seq, turn: event.turn, role: "user", kind: "chat",
                text: payload.text, ts: event.ts, ctxHash: nil
            )
        case .assistantMessage:
            let payload = AssistantMessagePayload(json: event.payload)
            try upsertMessage(
                seq: event.seq, turn: event.turn, role: "assistant", kind: payload.kind,
                text: payload.text, ts: event.ts,
                ctxHash: payload.ctxHash.isEmpty ? nil : payload.ctxHash
            )
        default:
            break
        }
    }

    private func upsertMessage(
        seq: Int64, turn: String?, role: String, kind: String,
        text: String, ts: String, ctxHash: String?
    ) throws {
        try box.run("""
            INSERT OR REPLACE INTO messages(seq, turn, role, kind, text, ts, ctx_hash)
            VALUES(?, ?, ?, ?, ?, ?, ?);
            """, [
            .int(seq),
            turn.map { .text($0) } ?? .null,
            .text(role),
            .text(kind),
            .text(text),
            .text(ts),
            ctxHash.map { .text($0) } ?? .null,
        ])
    }

    // MARK: - 测试支撑（@testable）

    /// 逐表整行快照（按 rowid 序），GoldenTests 用它逐表逐行比对。
    func tableDump() throws -> [String: [[SQLValue]]] {
        lock.lock()
        defer { lock.unlock() }
        var dump: [String: [[SQLValue]]] = [:]
        for table in Schema.allTables {
            dump[table] = try box.rows("SELECT * FROM \(table) ORDER BY rowid;")
        }
        return dump
    }
}
