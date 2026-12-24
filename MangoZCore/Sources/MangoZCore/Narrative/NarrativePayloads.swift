import Foundation

/// P2 新增 6 类事件的 payload（`episode` / `nightly` / `growth` / `prospect` / `forget` / `correction`）。
/// 解码一律宽松：缺字段给默认、未知字段忽略（P2 §5）。

public struct EpisodePayload: Equatable, Sendable {
    public var id: String
    public var day: String
    public var title: String
    public var body: String
    public var fromSeq: Int64
    public var toSeq: Int64

    public init(id: String, day: String, title: String, body: String, fromSeq: Int64, toSeq: Int64) {
        self.id = id
        self.day = day
        self.title = title
        self.body = body
        self.fromSeq = fromSeq
        self.toSeq = toSeq
    }

    public init(json: JSONValue) {
        id = json.string("id")
        day = json.string("day")
        title = json.string("title")
        body = json.string("body")
        fromSeq = json.optionalInt64("from_seq") ?? 0
        toSeq = json.optionalInt64("to_seq") ?? 0
    }

    public var json: JSONValue {
        .object([
            "id": .string(id),
            "day": .string(day),
            "title": .string(title),
            "body": .string(body),
            "from_seq": .int(fromSeq),
            "to_seq": .int(toSeq),
        ])
    }
}

public struct NightlyUsage: Equatable, Sendable {
    public var prompt: Int
    public var completion: Int
    public var calls: Int

    public init(prompt: Int = 0, completion: Int = 0, calls: Int = 0) {
        self.prompt = prompt
        self.completion = completion
        self.calls = calls
    }

    public init(json: JSONValue) {
        prompt = json.int("prompt")
        completion = json.int("completion")
        calls = json.int("calls")
    }

    public var json: JSONValue {
        .object([
            "prompt": .int(Int64(prompt)),
            "completion": .int(Int64(completion)),
            "calls": .int(Int64(calls)),
        ])
    }
}

public struct NightlyAudit: Equatable, Sendable {
    public var checked: Int
    public var unsupported: Int
    public var citationsWrong: Int
    public var snapshotMissing: Int

    public init(checked: Int = 0, unsupported: Int = 0, citationsWrong: Int = 0, snapshotMissing: Int = 0) {
        self.checked = checked
        self.unsupported = unsupported
        self.citationsWrong = citationsWrong
        self.snapshotMissing = snapshotMissing
    }

    public init(json: JSONValue) {
        checked = json.int("checked")
        unsupported = json.int("unsupported")
        citationsWrong = json.int("citations_wrong")
        snapshotMissing = json.int("snapshot_missing")
    }

    public var json: JSONValue {
        .object([
            "checked": .int(Int64(checked)),
            "unsupported": .int(Int64(unsupported)),
            "citations_wrong": .int(Int64(citationsWrong)),
            "snapshot_missing": .int(Int64(snapshotMissing)),
        ])
    }
}

public struct NightlyPayload: Equatable, Sendable {
    public var day: String
    public var status: String
    public var proposals: Int
    public var episodes: Int
    public var usage: NightlyUsage
    public var audit: NightlyAudit
    public var due: [String]
    public var error: String?

    public init(
        day: String,
        status: String,
        proposals: Int = 0,
        episodes: Int = 0,
        usage: NightlyUsage = NightlyUsage(),
        audit: NightlyAudit = NightlyAudit(),
        due: [String] = [],
        error: String? = nil
    ) {
        self.day = day
        self.status = status
        self.proposals = proposals
        self.episodes = episodes
        self.usage = usage
        self.audit = audit
        self.due = due
        self.error = error
    }

    public init(json: JSONValue) {
        day = json.string("day")
        status = json.string("status")
        proposals = json.int("proposals")
        episodes = json.int("episodes")
        usage = NightlyUsage(json: json["usage"] ?? .null)
        audit = NightlyAudit(json: json["audit"] ?? .null)
        due = (json["due"]?.arrayValue ?? []).compactMap(\.stringValue)
        error = json.optionalString("error")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "day": .string(day),
            "status": .string(status),
            "proposals": .int(Int64(proposals)),
            "episodes": .int(Int64(episodes)),
            "usage": usage.json,
            "audit": audit.json,
            "due": .array(due.map { .string($0) }),
        ]
        if let error { object["error"] = .string(error) }
        return .object(object)
    }
}

public struct GrowthPayload: Equatable, Sendable {
    public var op: String
    public var tool: String
    public var proposalID: String
    public var args: JSONValue
    public var evidence: [Int64]
    public var reason: String?

    public init(
        op: String,
        tool: String = "",
        proposalID: String = "",
        args: JSONValue = .object([:]),
        evidence: [Int64] = [],
        reason: String? = nil
    ) {
        self.op = op
        self.tool = tool
        self.proposalID = proposalID
        self.args = args
        self.evidence = evidence
        self.reason = reason
    }

    public init(json: JSONValue) {
        op = json.string("op")
        tool = ToolNames.canonical(json.string("tool"))
        proposalID = json.string("proposal_id")
        args = json["args"] ?? .object([:])
        evidence = json.int64Array("evidence")
        reason = json.optionalString("reason")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "op": .string(op),
            "tool": .string(tool),
            "proposal_id": .string(proposalID),
            "args": args,
            "evidence": .array(evidence.map { .int($0) }),
        ]
        if let reason { object["reason"] = .string(reason) }
        return .object(object)
    }
}

public struct ProspectPayload: Equatable, Sendable {
    public var op: String
    public var id: String
    public var kind: String?
    public var title: String?
    public var dueAt: String?
    public var expireAt: String?
    public var note: String?

    public init(
        op: String,
        id: String,
        kind: String? = nil,
        title: String? = nil,
        dueAt: String? = nil,
        expireAt: String? = nil,
        note: String? = nil
    ) {
        self.op = op
        self.id = id
        self.kind = kind
        self.title = title
        self.dueAt = dueAt
        self.expireAt = expireAt
        self.note = note
    }

    public init(json: JSONValue) {
        op = json.string("op")
        id = json.string("id")
        kind = json.optionalString("kind")
        title = json.optionalString("title")
        dueAt = json.optionalString("due_at")
        expireAt = json.optionalString("expire_at")
        note = json.optionalString("note")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = ["op": .string(op), "id": .string(id)]
        if let kind { object["kind"] = .string(kind) }
        if let title { object["title"] = .string(title) }
        if let dueAt { object["due_at"] = .string(dueAt) }
        if let expireAt { object["expire_at"] = .string(expireAt) }
        if let note { object["note"] = .string(note) }
        return .object(object)
    }
}

public struct ForgetPayload: Equatable, Sendable {
    public var op: String
    public var ids: [String]

    public init(op: String, ids: [String]) {
        self.op = op
        self.ids = ids
    }

    public init(json: JSONValue) {
        op = json.string("op")
        ids = (json["ids"]?.arrayValue ?? []).compactMap(\.stringValue)
    }

    public var json: JSONValue {
        .object([
            "op": .string(op),
            "ids": .array(ids.map { .string($0) }),
        ])
    }
}

public struct CorrectionPayload: Equatable, Sendable {
    public var targetID: String?
    public var about: String?
    public var topic: String?
    public var statement: String
    public var sourceSeq: Int64
    public var origin: String?

    public init(
        targetID: String? = nil,
        about: String? = nil,
        topic: String? = nil,
        statement: String,
        sourceSeq: Int64 = 0,
        origin: String? = nil
    ) {
        self.targetID = targetID
        self.about = about
        self.topic = topic
        self.statement = statement
        self.sourceSeq = sourceSeq
        self.origin = origin
    }

    public init(json: JSONValue) {
        targetID = json.optionalString("target_id")
        about = json.optionalString("about")
        topic = json.optionalString("topic")
        statement = json.string("statement")
        sourceSeq = json.optionalInt64("source_seq") ?? 0
        origin = json.optionalString("origin")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "statement": .string(statement),
            "source_seq": .int(sourceSeq),
        ]
        if let targetID { object["target_id"] = .string(targetID) }
        if let about { object["about"] = .string(about) }
        if let topic { object["topic"] = .string(topic) }
        if let origin { object["origin"] = .string(origin) }
        return .object(object)
    }
}
