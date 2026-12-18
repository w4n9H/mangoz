import Foundation

/// `recall_fts` 的唯一落库实现 + 回表读（P2 §7 / §8.3）。
/// 写入方法与 Projector 共用（同一个连接 + 同一把锁），`plan` 交给 `RecallPlanner` 过滤重排。
public final class SQLiteRecallIndex: RecallIndex, @unchecked Sendable {
    struct Candidate {
        let kind: String
        let refID: String
        let seq: Int64
        let ts: String
        let rank: Double
    }

    struct MessageRow {
        let seq: Int64
        let role: String
        let text: String
        let ts: String
    }

    struct FactRow {
        let id: String
        let about: String
        let topic: String?
        let statement: String
        let origin: String
        let status: String
        let weight: Double
        let sourceSeq: Int64
        let observedAt: String
    }

    struct EpisodeRow {
        let id: String
        let title: String
        let body: String
        let createdSeq: Int64
        let status: String
    }

    struct ProcedureRow {
        let id: String
        let name: String
        let whenToUse: String
        let sourceSeq: Int64?
        let status: String
    }

    private let projector: Projector
    private let clock: Clock

    public init(projector: Projector, clock: Clock = SystemClock()) {
        self.projector = projector
        self.clock = clock
    }

    // MARK: - 写（index / unindex / optimize）

    public func index(kind: RecallKind, refID: String, seq: Int64, ts: String, toks: String) throws {
        try projector.writeLocked { box in
            try Self.index(box: box, kind: kind.rawValue, refID: refID, seq: seq, ts: ts, toks: toks)
        }
    }

    public func unindex(kind: RecallKind, refID: String) throws {
        try projector.writeLocked { box in
            try Self.unindex(box: box, kind: kind.rawValue, refID: refID)
        }
    }

    /// 夜间收尾（P2 §7）：只在 `NightlyOrganizer` 调，不在 rebuild 路径里做。
    public func optimize() throws {
        try projector.writeLocked { box in
            try box.execute("INSERT INTO recall_fts(recall_fts) VALUES('optimize');")
        }
    }

    static func index(box: SQLiteBox, kind: String, refID: String, seq: Int64, ts: String, toks: String) throws {
        try unindex(box: box, kind: kind, refID: refID)
        try box.run(
            "INSERT INTO recall_fts(toks, kind, ref_id, seq, ts) VALUES(?, ?, ?, ?, ?);",
            [.text(toks), .text(kind), .text(refID), .int(seq), .text(ts)]
        )
    }

    static func unindex(box: SQLiteBox, kind: String, refID: String) throws {
        try box.run(
            "DELETE FROM recall_fts WHERE kind = ? AND ref_id = ?;",
            [.text(kind), .text(refID)]
        )
    }

    // MARK: - RecallIndex

    public func plan(_ query: RecallQuery) async throws -> [RecallHit] {
        try await RecallPlanner(storage: self, clock: clock).plan(query)
    }

    // MARK: - 候选与回表（RecallPlanner 用）

    func candidates(expression: String) throws -> [Candidate] {
        try projector.readLocked { box in
            let rows = try box.rows("""
                SELECT kind, ref_id, seq, ts, bm25(recall_fts) AS rank
                FROM recall_fts WHERE recall_fts MATCH ?
                ORDER BY rank LIMIT 64;
                """, [.text(expression)])
            return rows.compactMap { row in
                guard let kind = row[0].stringValue, let refID = row[1].stringValue,
                      let seq = row[2].intValue, let ts = row[3].stringValue,
                      let rank = row[4].doubleValue else { return nil }
                return Candidate(kind: kind, refID: refID, seq: seq, ts: ts, rank: rank)
            }
        }
    }

    /// message → `messages WHERE seq = ref_id`（缺失返回 nil，即孤儿 FTS 行）。
    func message(seqText: String) throws -> MessageRow? {
        try projector.readLocked { box in
            let rows = try box.rows(
                "SELECT seq, role, text, ts FROM messages WHERE seq = ?;", [.text(seqText)]
            )
            guard let row = rows.first, let seq = row[0].intValue,
                  let role = row[1].stringValue, let text = row[2].stringValue,
                  let ts = row[3].stringValue else { return nil }
            return MessageRow(seq: seq, role: role, text: text, ts: ts)
        }
    }

    func fact(id: String) throws -> FactRow? {
        try projector.readLocked { box in
            let rows = try box.rows("""
                SELECT id, about, topic, statement, origin, status, weight, source_seq, observed_at
                FROM facts WHERE id = ?;
                """, [.text(id)])
            guard let row = rows.first, let id = row[0].stringValue,
                  let about = row[1].stringValue, let statement = row[3].stringValue,
                  let origin = row[4].stringValue, let status = row[5].stringValue,
                  let weight = row[6].doubleValue, let sourceSeq = row[7].intValue,
                  let observedAt = row[8].stringValue else { return nil }
            return FactRow(
                id: id, about: about, topic: row[2].stringValue, statement: statement,
                origin: origin, status: status, weight: weight,
                sourceSeq: sourceSeq, observedAt: observedAt
            )
        }
    }

    func episode(id: String) throws -> EpisodeRow? {
        try projector.readLocked { box in
            let rows = try box.rows(
                "SELECT id, title, body, created_seq, status FROM episodes WHERE id = ?;",
                [.text(id)]
            )
            guard let row = rows.first, let id = row[0].stringValue,
                  let title = row[1].stringValue, let body = row[2].stringValue,
                  let createdSeq = row[3].intValue, let status = row[4].stringValue else { return nil }
            return EpisodeRow(id: id, title: title, body: body, createdSeq: createdSeq, status: status)
        }
    }

    func procedure(id: String) throws -> ProcedureRow? {
        try projector.readLocked { box in
            let rows = try box.rows(
                "SELECT id, name, when_to_use, source_seq, status FROM procedures WHERE id = ?;",
                [.text(id)]
            )
            guard let row = rows.first, let id = row[0].stringValue,
                  let name = row[1].stringValue, let status = row[4].stringValue else { return nil }
            return ProcedureRow(
                id: id, name: name, whenToUse: row[2].stringValue ?? "",
                sourceSeq: row[3].intValue, status: status
            )
        }
    }

    /// 账本（events 镜像）里能查到该 seq 才算有效出处（孤儿 seq 绝不返回）。
    func eventExists(seq: Int64) throws -> Bool {
        guard seq > 0 else { return false }
        return try projector.readLocked { box in
            try box.scalar("SELECT 1 FROM events WHERE seq = ? LIMIT 1;", [.int(seq)]).intValue == 1
        }
    }
}
