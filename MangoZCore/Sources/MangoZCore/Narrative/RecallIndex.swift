import Foundation

/// 召回内容的种类（对应 `recall_fts.kind`）。
public enum RecallKind: String, CaseIterable, Sendable {
    case episode
    case fact
    case message
    case procedure
    case personFact = "person_fact"
}

/// 一条召回结果的来源分级（P2 §8.4）。`evidence == true` 仅 `user_said` / `tool_output`。
public enum RecallOrigin: String, Sendable {
    case userSaid = "user_said"
    case toolOutput = "tool_output"
    case inference
    case assistantSaid = "assistant_said"
    case episode
    case procedure
}

public struct RecallQuery: Equatable, Sendable {
    public var query: String
    public var kinds: Set<RecallKind>?
    public var person: String?
    public var since: String?
    public var until: String?
    public var limit: Int

    public init(
        query: String,
        kinds: Set<RecallKind>? = nil,
        person: String? = nil,
        since: String? = nil,
        until: String? = nil,
        limit: Int = 8
    ) {
        self.query = query
        self.kinds = kinds
        self.person = person
        self.since = since
        self.until = until
        self.limit = limit
    }
}

public struct RecallHit: Equatable, Sendable {
    public var kind: RecallKind
    public var refID: String
    public var seq: Int64
    public var ts: String
    public var quote: String
    public var origin: RecallOrigin
    public var weight: Double
    public var evidence: Bool

    public init(
        kind: RecallKind, refID: String, seq: Int64, ts: String, quote: String,
        origin: RecallOrigin, weight: Double, evidence: Bool
    ) {
        self.kind = kind
        self.refID = refID
        self.seq = seq
        self.ts = ts
        self.quote = quote
        self.origin = origin
        self.weight = weight
        self.evidence = evidence
    }
}

/// 召回入口（P2 用 bigram + FTS5 bm25；v2 换语义召回不动调用方）。
public protocol RecallIndex: Sendable {
    func plan(_ query: RecallQuery) async throws -> [RecallHit]
}
