import Foundation

/// 事件类型：15 类一次定全（技术方案① §03）。P1 只写其中 4 类，其余解码器先有、暂无写入者。
/// P11：新增第 16 类 `self_note`（自记，旧 15 个 rawValue 不变）。
public enum EventType: String, CaseIterable, Codable, Sendable {
    case userMessage = "user_message"
    case assistantMessage = "assistant_message"
    case contextSnapshot = "context_snapshot"
    case wake
    case decision
    case toolCall = "tool_call"
    case toolResult = "tool_result"
    case approval
    case prospect
    case growth
    case correction
    case forget
    case episode
    case nightly
    case system
    case selfNote = "self_note"
}

/// 事件来源：谁发起的（技术方案① §03）。
public enum EventSource: String, CaseIterable, Codable, Sendable {
    case user
    case assistant
    case tool
    case timer
    case connector
    case heartbeat
    case rhythm
    case nightly
    case system
    /// P4：到期前瞻 / 自定唤醒（编码与新 raw 值固定，旧 9 个值不变）
    case prospectiveDue = "prospective_due"
    case selfScheduled = "self_scheduled"
    /// P6：关系初始答案（只用于 `system(op:"onboarding")`，首启 / 编辑）
    case onboarding
}

/// 事件信封：固定 8 字段（`v`, `seq`, `ts`, `turn`, `type`, `source`, `origin_seq`, `payload`）。
/// 一行一个 JSON + `\n`，旧行永不改（技术方案① §03）。
public struct LedgerEvent: Equatable, Sendable, Codable {
    public static let currentVersion = 1

    public var v: Int
    public var seq: Int64
    public var ts: String
    public var turn: String?
    public var type: EventType
    public var source: EventSource
    public var originSeq: Int64?
    public var payload: JSONValue

    public init(
        v: Int = LedgerEvent.currentVersion,
        seq: Int64,
        ts: String,
        turn: String? = nil,
        type: EventType,
        source: EventSource,
        originSeq: Int64? = nil,
        payload: JSONValue = .object([:])
    ) {
        self.v = v
        self.seq = seq
        self.ts = ts
        self.turn = turn
        self.type = type
        self.source = source
        self.originSeq = originSeq
        self.payload = payload
    }

    private enum CodingKeys: String, CodingKey {
        case v, seq, ts, turn, type, source
        case originSeq = "origin_seq"
        case payload
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        seq = try c.decode(Int64.self, forKey: .seq)
        ts = try c.decode(String.self, forKey: .ts)
        turn = try c.decodeIfPresent(String.self, forKey: .turn)
        let typeRaw = try c.decode(String.self, forKey: .type)
        guard let decodedType = EventType(rawValue: typeRaw) else {
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "未知事件类型 \(typeRaw)"
            )
        }
        type = decodedType
        let sourceRaw = try c.decode(String.self, forKey: .source)
        guard let decodedSource = EventSource(rawValue: sourceRaw) else {
            throw DecodingError.dataCorruptedError(
                forKey: .source, in: c, debugDescription: "未知事件来源 \(sourceRaw)"
            )
        }
        source = decodedSource
        originSeq = try c.decodeIfPresent(Int64.self, forKey: .originSeq)
        payload = try c.decode(JSONValue.self, forKey: .payload)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
        try c.encode(seq, forKey: .seq)
        try c.encode(ts, forKey: .ts)
        try c.encode(turn, forKey: .turn)
        try c.encode(type, forKey: .type)
        try c.encode(source, forKey: .source)
        try c.encode(originSeq, forKey: .originSeq)
        try c.encode(payload, forKey: .payload)
    }
}

/// 一行 JSON ↔ `LedgerEvent`（不 pretty、键序固定，一行内不含换行）。
public enum LedgerCodec {
    public static func encodeLine(_ event: LedgerEvent) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(event)
    }

    public static func decodeLine(_ line: Data) throws -> LedgerEvent {
        try JSONDecoder().decode(LedgerEvent.self, from: line)
    }

    /// 尾行校验用：能解出完整信封才算合法。
    public static func isValidLine(_ line: Data) -> Bool {
        (try? decodeLine(line)) != nil
    }

    /// payload 落 `events.payload` 列用的确定性 JSON 文本（键序固定，便于 Golden 对比）。
    public static func encodePayloadText(_ payload: JSONValue) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(payload), as: UTF8.self)
    }
}
