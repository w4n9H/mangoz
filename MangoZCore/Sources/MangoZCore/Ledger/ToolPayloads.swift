import Foundation

/// `tool_call` payload（P3 §7.2）：执行前先落（`call_id` / `tool` / `args` / `effect` / `gate`）。
/// `args` 原样进账；超过 32 KB 截断并把 `args_truncated` 标 true。
public struct ToolCallPayload: Equatable, Sendable {
    public static let maxArgsBytes = 32_768

    public var callID: String
    public var tool: String
    public var args: JSONValue
    public var effect: Effect
    public var gate: GatePolicy
    public var argsTruncated: Bool

    public init(
        callID: String, tool: String, args: JSONValue,
        effect: Effect, gate: GatePolicy, argsTruncated: Bool = false
    ) {
        self.callID = callID
        self.tool = tool
        self.effect = effect
        self.gate = gate
        let encoded = (try? LedgerCodec.encodePayloadText(args)) ?? ""
        if encoded.utf8.count > Self.maxArgsBytes {
            self.args = .object(["_truncated": .string(String(encoded.prefix(2000)))])
            self.argsTruncated = true
        } else {
            self.args = args
            self.argsTruncated = argsTruncated
        }
    }

    public init(json: JSONValue) {
        callID = json.string("call_id")
        tool = ToolNames.canonical(json.string("tool"))
        args = json["args"] ?? .object([:])
        effect = Effect(rawValue: json.string("effect")) ?? .read
        gate = GatePolicy(rawValue: json.string("gate")) ?? .auto
        argsTruncated = json.bool("args_truncated")
    }

    public var json: JSONValue {
        .object([
            "call_id": .string(callID),
            "tool": .string(tool),
            "args": args,
            "effect": .string(effect.rawValue),
            "gate": .string(gate.rawValue),
            "args_truncated": .bool(argsTruncated),
        ])
    }
}

/// `tool_result` payload（P3 §7.2）：执行后落，`origin_seq = tool_call.seq`。
public struct ToolResultPayload: Equatable, Sendable {
    public var callID: String
    public var tool: String
    public var status: ToolResultStatus
    public var content: String
    public var summary: String
    public var durationMS: Int
    public var errorKind: ToolErrorKind?
    public var message: String?
    /// 挂起 / 执行所关联的 approval id（`appr_…`）
    public var approval: String?
    /// 批准后留下的回执（`rcpt_<approval id>`）
    public var receiptID: String?
    /// 产出文件（生图等）
    public var blob: BlobRef?
    /// `pointer` 工具的指针 `{id, ref, hash, at}`
    public var pointer: JSONValue?
    /// 工具特有附加信息（如生图 `{quality, width, height, price_cny}`）
    public var meta: JSONValue?

    public init(
        callID: String, tool: String, status: ToolResultStatus,
        content: String, summary: String = "", durationMS: Int = 0,
        errorKind: ToolErrorKind? = nil, message: String? = nil,
        approval: String? = nil, receiptID: String? = nil,
        blob: BlobRef? = nil, pointer: JSONValue? = nil, meta: JSONValue? = nil
    ) {
        self.callID = callID
        self.tool = tool
        self.status = status
        self.content = content
        self.summary = summary
        self.durationMS = durationMS
        self.errorKind = errorKind
        self.message = message
        self.approval = approval
        self.receiptID = receiptID
        self.blob = blob
        self.pointer = pointer
        self.meta = meta
    }

    public init(json: JSONValue) {
        callID = json.string("call_id")
        tool = ToolNames.canonical(json.string("tool"))
        status = ToolResultStatus(rawValue: json.string("status")) ?? .error
        content = json.string("content")
        summary = json.string("summary")
        durationMS = json.int("duration_ms")
        errorKind = ToolErrorKind(rawValue: json.string("error_kind"))
        message = json.optionalString("message")
        approval = json.optionalString("approval")
        receiptID = json.optionalString("receipt_id")
        if let raw = json["blob"], raw != .null {
            blob = BlobRef(json: raw)
        } else {
            blob = nil
        }
        if let raw = json["pointer"], raw != .null { pointer = raw } else { pointer = nil }
        if let raw = json["meta"], raw != .null { meta = raw } else { meta = nil }
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "call_id": .string(callID),
            "tool": .string(tool),
            "status": .string(status.rawValue),
            "content": .string(content),
            "summary": .string(summary),
            "duration_ms": .int(Int64(durationMS)),
        ]
        if let errorKind { object["error_kind"] = .string(errorKind.rawValue) }
        if let message { object["message"] = .string(message) }
        if let approval { object["approval"] = .string(approval) }
        if let receiptID { object["receipt_id"] = .string(receiptID) }
        if let blob { object["blob"] = blob.json }
        if let pointer { object["pointer"] = pointer }
        if let meta { object["meta"] = meta }
        return .object(object)
    }
}

/// `approval.status`（P3 §7.1 统一协议）：审批走 requested → approved | rejected | expired；
/// 问询（`tool:"ask"`）走 requested → answered | expired。
public enum ApprovalStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case requested
    case approved
    case rejected
    case expired
    case answered
}

/// 审批 / 问询卡的预览（`approval.preview`）：由闸门从真实参数生成，模型不能自写。
public struct ApprovalPreview: Equatable, Sendable {
    public var title: String
    public var lines: [String]
    public var effect: String
    public var note: String
    /// P9.2：来源含外部内容标记（本回合上下文含 `<untrusted>`，或卡由连接器 / 网页内容触发）；只做提示，不改 effect
    public var external: Bool

    public init(title: String, lines: [String], effect: String, note: String, external: Bool = false) {
        self.title = title
        self.lines = lines
        self.effect = effect
        self.note = note
        self.external = external
    }

    public init(json: JSONValue) {
        title = json.string("title")
        lines = (json["lines"]?.arrayValue ?? []).compactMap(\.stringValue)
        effect = json.string("effect")
        note = json.string("note")
        external = json["external"]?.boolValue ?? false
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "title": .string(title),
            "lines": .array(lines.map { .string($0) }),
            "effect": .string(effect),
            "note": .string(note),
        ]
        if external { object["external"] = .bool(true) }
        return .object(object)
    }
}

/// `approval` payload（P3 §7.1）：审批与问询共用同一份状态机（`tool:"ask"` 即问询卡）。
public struct ApprovalPayload: Equatable, Sendable {
    public var id: String
    public var callID: String
    public var callSeq: Int64
    public var tool: String
    public var preview: ApprovalPreview
    public var status: ApprovalStatus
    public var expiresAt: String
    public var decidedSeq: Int64?
    public var receiptID: String?
    /// P7.4：两段确认的段号（`connector_call` 删除类动作：1 = 第一张，2 = 第二次确认）；默认 1，json 非 1 才写键 `stage`
    public var stage: Int
    /// P7.4：幂等键（`connector_call` 写动作 `cc_<首次 callSeq>`；批准回放 / 第二次确认沿用同一键）；nil 不写键
    public var idem: String?

    public init(
        id: String, callID: String, callSeq: Int64, tool: String,
        preview: ApprovalPreview, status: ApprovalStatus = .requested,
        expiresAt: String, decidedSeq: Int64? = nil, receiptID: String? = nil,
        stage: Int = 1, idem: String? = nil
    ) {
        self.id = id
        self.callID = callID
        self.callSeq = callSeq
        self.tool = tool
        self.preview = preview
        self.status = status
        self.expiresAt = expiresAt
        self.decidedSeq = decidedSeq
        self.receiptID = receiptID
        self.stage = stage
        self.idem = idem
    }

    public init(json: JSONValue) {
        id = json.string("id")
        callID = json.string("call_id")
        callSeq = json["call_seq"]?.intValue ?? 0
        tool = ToolNames.canonical(json.string("tool"))
        preview = ApprovalPreview(json: json["preview"] ?? .null)
        status = ApprovalStatus(rawValue: json.string("status")) ?? .requested
        expiresAt = json.string("expires_at")
        decidedSeq = json.optionalInt64("decided_seq")
        receiptID = json.optionalString("receipt_id")
        stage = json.optionalInt("stage") ?? 1
        idem = json.optionalString("idem")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "call_id": .string(callID),
            "call_seq": .int(callSeq),
            "tool": .string(tool),
            "preview": preview.json,
            "status": .string(status.rawValue),
            "expires_at": .string(expiresAt),
        ]
        if let decidedSeq { object["decided_seq"] = .int(decidedSeq) }
        if let receiptID { object["receipt_id"] = .string(receiptID) }
        if stage != 1 { object["stage"] = .int(Int64(stage)) }
        if let idem { object["idem"] = .string(idem) }
        return .object(object)
    }
}
