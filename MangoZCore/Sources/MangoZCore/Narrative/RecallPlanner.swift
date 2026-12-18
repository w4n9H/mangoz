import Foundation
import MangoZKit

/// 召回规划（P2 §8.3）：查询表达式 → 候选 64 → 回表过滤（状态 / 证据 / 孤儿 / since-until）
/// → 重排（relevance × weight × recency）→ 取 `limit`（默认 8）→ quote 截 240。
public struct RecallPlanner: Sendable {
    public static let quoteLimit = 240

    private let storage: SQLiteRecallIndex
    private let clock: Clock

    public init(storage: SQLiteRecallIndex, clock: Clock = SystemClock()) {
        self.storage = storage
        self.clock = clock
    }

    public func plan(_ query: RecallQuery) async throws -> [RecallHit] {
        let text = query.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, query.limit > 0 else { return [] }
        let expression = Bigram.queryExpression(text)
        guard !expression.isEmpty else { return [] }

        let candidates = try storage.candidates(expression: expression)
        let sinceDate = query.since.flatMap { Timestamp.parse($0) }
        let untilDate = query.until.flatMap { Timestamp.parse($0) }
        let now = clock.now()

        var resolved: [(hit: RecallHit, rel: Double)] = []
        for candidate in candidates {
            guard let hit = try resolve(candidate, query: query) else { continue }
            if let sinceDate, let date = Timestamp.parse(hit.ts), date < sinceDate { continue }
            if let untilDate, let date = Timestamp.parse(hit.ts), date > untilDate { continue }
            resolved.append((hit, -candidate.rank))
        }
        guard !resolved.isEmpty else { return [] }

        let maxRel = resolved.map(\.rel).max() ?? 0
        let scored = resolved.map { item -> (hit: RecallHit, score: Double) in
            let relevance = maxRel > 0 ? max(item.rel, 0) / maxRel : 0
            let recency = Self.recency(ts: item.hit.ts, now: now)
            return (item.hit, relevance * item.hit.weight * recency)
        }
        let ordered = scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.hit.seq != rhs.hit.seq { return lhs.hit.seq > rhs.hit.seq }
            return lhs.hit.refID < rhs.hit.refID
        }
        return ordered.prefix(query.limit).map { item in
            var hit = item.hit
            hit.quote = Self.truncate(hit.quote)
            return hit
        }
    }

    public func plan(
        query: String,
        kinds: Set<RecallKind>? = nil,
        person: String? = nil,
        since: String? = nil,
        until: String? = nil,
        limit: Int = 8
    ) async throws -> [RecallHit] {
        try await plan(RecallQuery(
            query: query, kinds: kinds, person: person, since: since, until: until, limit: limit
        ))
    }

    // MARK: - 内部

    private func resolve(_ candidate: SQLiteRecallIndex.Candidate, query: RecallQuery) throws -> RecallHit? {
        guard let storedKind = RecallKind(rawValue: candidate.kind) else { return nil }
        switch storedKind {
        case .message:
            guard query.kinds == nil || query.kinds!.contains(.message) else { return nil }
            guard let row = try storage.message(seqText: candidate.refID) else { return nil }
            let origin: RecallOrigin
            let weight: Double
            let evidence: Bool
            if row.role == "user" {
                origin = .userSaid
                weight = 1.0
                evidence = true
            } else if row.role == "assistant" {
                origin = .assistantSaid
                weight = 0.6
                evidence = false
            } else {
                return nil
            }
            guard try storage.eventExists(seq: row.seq) else { return nil }
            return RecallHit(
                kind: .message, refID: candidate.refID, seq: row.seq, ts: row.ts,
                quote: row.text, origin: origin, weight: weight, evidence: evidence
            )
        case .fact, .personFact:
            guard let row = try storage.fact(id: candidate.refID), row.status == "active" else { return nil }
            let kind: RecallKind = row.about == "self" ? .fact : .personFact
            guard query.kinds == nil || query.kinds!.contains(kind) else { return nil }
            if let person = query.person, !person.isEmpty, row.about != person { return nil }
            let origin = RecallOrigin(rawValue: row.origin) ?? .inference
            let weight = origin == .inference ? min(row.weight, 0.4) : row.weight
            let evidence = origin == .userSaid || origin == .toolOutput
            guard try storage.eventExists(seq: row.sourceSeq) else { return nil }
            return RecallHit(
                kind: kind, refID: row.id, seq: row.sourceSeq, ts: row.observedAt,
                quote: row.statement, origin: origin, weight: weight, evidence: evidence
            )
        case .episode:
            guard query.kinds == nil || query.kinds!.contains(.episode) else { return nil }
            guard let row = try storage.episode(id: candidate.refID), row.status == "active" else { return nil }
            guard try storage.eventExists(seq: row.createdSeq) else { return nil }
            return RecallHit(
                kind: .episode, refID: row.id, seq: row.createdSeq, ts: candidate.ts,
                quote: row.body, origin: .episode, weight: 1.0, evidence: false
            )
        case .procedure:
            guard query.kinds == nil || query.kinds!.contains(.procedure) else { return nil }
            guard let row = try storage.procedure(id: candidate.refID), row.status == "active",
                  let seq = row.sourceSeq, seq > 0 else { return nil }
            guard try storage.eventExists(seq: seq) else { return nil }
            let quote = row.whenToUse.isEmpty ? row.name : "\(row.name)：\(row.whenToUse)"
            return RecallHit(
                kind: .procedure, refID: row.id, seq: seq, ts: candidate.ts,
                quote: quote, origin: .procedure, weight: 1.0, evidence: false
            )
        }
    }

    static func recency(ts: String, now: Date) -> Double {
        guard let date = Timestamp.parse(ts) else { return 1.0 }
        let age = max(0, now.timeIntervalSince(date))
        return pow(0.5, age / (30.0 * 24 * 3600))
    }

    static func truncate(_ quote: String) -> String {
        guard quote.count > quoteLimit else { return quote }
        return String(quote.prefix(quoteLimit - 1)) + "…"
    }
}
