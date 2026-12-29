import Foundation

/// `wake` 事件 payload（P4 §8.1）：只增不改、宽松解码。
/// `op`: `schedule | fire | done | cancel | expired | result`。
public struct WakePayload: Equatable, Sendable {
    public var op: String
    public var id: String
    public var prospectiveID: String?
    public var source: String?
    public var because: String?
    public var check: String?
    public var dueAt: String?
    public var expireAt: String?
    public var onReady: String?
    public var maxFires: Int?
    public var fires: Int?
    public var baseInterval: Int?
    public var result: String?
    public var evidence: [Int64]
    public var approvedOverflow: Bool?
    public var reason: String?
    /// P11：归属（`prospect` 缺省 / `self_note`）
    public var ownerKind: String?
    public var selfNoteID: String?

    public init(
        op: String,
        id: String,
        prospectiveID: String? = nil,
        source: String? = nil,
        because: String? = nil,
        check: String? = nil,
        dueAt: String? = nil,
        expireAt: String? = nil,
        onReady: String? = nil,
        maxFires: Int? = nil,
        fires: Int? = nil,
        baseInterval: Int? = nil,
        result: String? = nil,
        evidence: [Int64] = [],
        approvedOverflow: Bool? = nil,
        reason: String? = nil,
        ownerKind: String? = nil,
        selfNoteID: String? = nil
    ) {
        self.op = op
        self.id = id
        self.prospectiveID = prospectiveID
        self.source = source
        self.because = because
        self.check = check
        self.dueAt = dueAt
        self.expireAt = expireAt
        self.onReady = onReady
        self.maxFires = maxFires
        self.fires = fires
        self.baseInterval = baseInterval
        self.result = result
        self.evidence = evidence
        self.approvedOverflow = approvedOverflow
        self.reason = reason
        self.ownerKind = ownerKind
        self.selfNoteID = selfNoteID
    }

    public init(json: JSONValue) {
        op = json.string("op")
        id = json.string("id")
        prospectiveID = json.optionalString("prospective_id")
        source = json.optionalString("source")
        because = json.optionalString("because")
        check = json.optionalString("check")
        dueAt = json.optionalString("due_at")
        expireAt = json.optionalString("expire_at")
        onReady = json.optionalString("on_ready")
        maxFires = json.optionalInt("max_fires")
        fires = json.optionalInt("fires")
        baseInterval = json.optionalInt("base_interval")
        result = json.optionalString("result")
        evidence = json.int64Array("evidence")
        approvedOverflow = json["approved_overflow"]?.boolValue
        reason = json.optionalString("reason")
        ownerKind = json.optionalString("owner_kind")
        selfNoteID = json.optionalString("self_note_id")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "op": .string(op),
            "id": .string(id),
        ]
        if let prospectiveID { object["prospective_id"] = .string(prospectiveID) }
        if let source { object["source"] = .string(source) }
        if let because { object["because"] = .string(because) }
        if let check { object["check"] = .string(check) }
        if let dueAt { object["due_at"] = .string(dueAt) }
        if let expireAt { object["expire_at"] = .string(expireAt) }
        if let onReady { object["on_ready"] = .string(onReady) }
        if let maxFires { object["max_fires"] = .int(Int64(maxFires)) }
        if let fires { object["fires"] = .int(Int64(fires)) }
        if let baseInterval { object["base_interval"] = .int(Int64(baseInterval)) }
        if let result { object["result"] = .string(result) }
        object["evidence"] = .array(evidence.map { .int($0) })
        if let approvedOverflow { object["approved_overflow"] = .bool(approvedOverflow) }
        if let reason { object["reason"] = .string(reason) }
        if let ownerKind { object["owner_kind"] = .string(ownerKind) }
        if let selfNoteID { object["self_note_id"] = .string(selfNoteID) }
        return .object(object)
    }
}

/// `decision` 事件 payload（P4 §8.1）：只进 `events`，不建表。
/// `gate`: `matter | can_speak | evidence`。
public struct DecisionPayload: Equatable, Sendable {
    public var gate: String
    public var passed: Bool
    public var reason: String
    public var wakeID: String?
    public var evidence: [Int64]
    public var deferredUntil: String?

    public init(
        gate: String,
        passed: Bool,
        reason: String,
        wakeID: String? = nil,
        evidence: [Int64] = [],
        deferredUntil: String? = nil
    ) {
        self.gate = gate
        self.passed = passed
        self.reason = reason
        self.wakeID = wakeID
        self.evidence = evidence
        self.deferredUntil = deferredUntil
    }

    public init(json: JSONValue) {
        gate = json.string("gate")
        passed = json.bool("passed")
        reason = json.string("reason")
        wakeID = json.optionalString("wake_id")
        evidence = json.int64Array("evidence")
        deferredUntil = json.optionalString("deferred_until")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "gate": .string(gate),
            "passed": .bool(passed),
            "reason": .string(reason),
            "evidence": .array(evidence.map { .int($0) }),
        ]
        if let wakeID { object["wake_id"] = .string(wakeID) }
        if let deferredUntil { object["deferred_until"] = .string(deferredUntil) }
        return .object(object)
    }
}
