import Foundation

/// 自记 kind（P11 §4.2）：动作类型，不是场景分类。
/// `say` 想说出来的一句话 / `followup` 回头聊的话头 / `look` 想先查再看的事。
public enum SelfNoteKind: String, CaseIterable, Equatable, Sendable {
    case say
    case followup
    case look

    /// 默认过期时长（P11 §5.2）。
    public var defaultTTL: TimeInterval {
        switch self {
        case .say: WakeLimits.selfNoteSayTTL
        case .followup: WakeLimits.selfNoteFollowupTTL
        case .look: WakeLimits.selfNoteLookTTL
        }
    }
}

/// `self_note` 事件 payload（P11 §10）：只增不改、宽松解码。
/// `op`: `add | close`；`add` 带 kind / text / source_seqs / expire_at；`close` 只带 id / reason。
public struct SelfNotePayload: Equatable, Sendable {
    public var op: String
    public var id: String
    public var kind: String?
    public var text: String?
    public var sourceSeqs: [Int64]
    public var expireAt: String?
    public var reason: String?

    public init(
        op: String,
        id: String,
        kind: String? = nil,
        text: String? = nil,
        sourceSeqs: [Int64] = [],
        expireAt: String? = nil,
        reason: String? = nil
    ) {
        self.op = op
        self.id = id
        self.kind = kind
        self.text = text
        self.sourceSeqs = sourceSeqs
        self.expireAt = expireAt
        self.reason = reason
    }

    public init(json: JSONValue) {
        op = json.string("op")
        id = json.string("id")
        kind = json.optionalString("kind")
        text = json.optionalString("text")
        sourceSeqs = json.int64Array("source_seqs")
        expireAt = json.optionalString("expire_at")
        reason = json.optionalString("reason")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = ["op": .string(op), "id": .string(id)]
        if let kind { object["kind"] = .string(kind) }
        if let text { object["text"] = .string(text) }
        if !sourceSeqs.isEmpty {
            object["source_seqs"] = .array(sourceSeqs.map { .int($0) })
        }
        if let expireAt { object["expire_at"] = .string(expireAt) }
        if let reason { object["reason"] = .string(reason) }
        return .object(object)
    }
}
