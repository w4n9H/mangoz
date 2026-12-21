import Foundation

/// P7.2 连接器计划纯函数：动态 effect / scope 检查 / 幂等键 / preview / 读回断言。
public enum ConnectorPlan {
    /// manifest 工具档位（未知工具 → nil）；`connector.call` 静态上限 `.external`，
    /// 实际取「manifest 档位与静态上限的较严者」：read 仍 read、external 仍 external、irreversible 仍不可逆。
    public static func resolveEffect(manifest: ConnectorManifest, tool: String) -> Effect? {
        manifest.tool(tool)?.effect
    }

    public static func idempotencyKey(callSeq: Int64) -> String {
        "cc_\(callSeq)"
    }

    /// 所需 scope 检查：返回缺的 scope（nil = 已够）。
    public static func missingScope(
        manifest: ConnectorManifest, tool: String, state: ConnectorState
    ) -> String? {
        guard let spec = manifest.tool(tool) else { return nil }
        return state.hasScope(spec.scope) ? nil : spec.scope
    }

    /// 从真实 args 生成审批卡预览（不是模型写的）；参数非法 → nil。
    public static func makePreview(
        manifest: ConnectorManifest, tool: String, args: JSONValue
    ) -> ApprovalPreview? {
        guard let spec = manifest.tool(tool) else { return nil }
        switch spec.name {
        case "calendar.create_event":
            guard let title = trimmed(args, "title"), let start = trimmed(args, "start"),
                  let end = trimmed(args, "end"), end > start
            else { return nil }
            var lines = ["标题：\(title)", "时间：\(start) ~ \(end)"]
            if let calendar = trimmed(args, "calendar") { lines.append("日历：\(calendar)") }
            if let notes = trimmed(args, "notes") { lines.append("备注：\(notes)") }
            return ApprovalPreview(
                title: "改日历：新建日程",
                lines: lines,
                effect: "会写进你的日历",
                note: "批准后执行一次，30 分钟内有效"
            )
        case "calendar.delete_event":
            guard let id = trimmed(args, "event_id") else { return nil }
            var lines = ["日程：\(trimmed(args, "title") ?? id)"]
            if let start = trimmed(args, "start") { lines.append("时间：\(start)") }
            lines.append("删除后不可撤回")
            return ApprovalPreview(
                title: "改日历：删除日程",
                lines: lines,
                effect: "删掉就回不来了（要确认两次）",
                note: "第一次确认后还会再问一次，第二次批准才删除"
            )
        case "mail.send":
            guard let to = trimmed(args, "to"), let subject = trimmed(args, "subject"),
                  let body = trimmed(args, "body"), to.contains("@")
            else { return nil }
            let excerpt = body.count > 120 ? String(body.prefix(120)) + "…" : body
            return ApprovalPreview(
                title: "发邮件",
                lines: ["收件人：\(to)", "主题：\(subject)", "正文：\(excerpt)"],
                effect: "发出去收不回",
                note: "批准后发送一次，30 分钟内有效"
            )
        default:
            return ApprovalPreview(
                title: spec.title,
                lines: [],
                effect: spec.effect == .read ? "只读" : "外部动作",
                note: "30 分钟内有效"
            )
        }
    }

    /// 写后读回校验：日历按 `event_id` 读回，字段与预期一致 → true。
    public static func readbackMatches(
        expected: JSONValue, actual: JSONValue
    ) -> Bool {
        guard let expectedID = trimmed(expected, "event_id"),
              let actualID = trimmed(actual, "event_id"),
              expectedID == actualID
        else { return false }
        if let expectedTitle = trimmed(expected, "title"),
           let actualTitle = trimmed(actual, "title"), expectedTitle != actualTitle {
            return false
        }
        if let expectedStart = trimmed(expected, "start"),
           let actualStart = trimmed(actual, "start"), expectedStart != actualStart {
            return false
        }
        return true
    }

    /// 删除后读回：确认不存在 → true（读回里 `exists == false` 或为空）。
    public static func readbackGone(_ actual: JSONValue?) -> Bool {
        guard let actual else { return true }
        if let exists = actual["exists"]?.boolValue { return !exists }
        return actual.objectValue?.isEmpty ?? true
    }

    private static func trimmed(_ value: JSONValue, _ key: String) -> String? {
        guard let raw = value.optionalString(key) else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// 连接器指针（P7.2，`{id, etag, url?, connector, epoch}`）；撤销 / 过期后按 epoch 判 revoked。
public struct ConnectorPointer: Equatable, Sendable, Codable {
    public enum VerifyResult: String, Equatable, Sendable {
        case ok
        case stale
        case revoked
    }

    public let id: String
    public let connector: String
    public let etag: String
    public let epoch: Int
    public let url: String?

    public init(id: String, connector: String, etag: String, epoch: Int, url: String? = nil) {
        self.id = id
        self.connector = connector
        self.etag = etag
        self.epoch = epoch
        self.url = url
    }

    public init?(json: JSONValue) {
        guard let id = json.optionalString("id"), !id.isEmpty,
              let connector = json.optionalString("connector"), !connector.isEmpty,
              let etag = json.optionalString("etag"),
              let epoch = json.optionalInt("epoch")
        else { return nil }
        self.id = id
        self.connector = connector
        self.etag = etag
        self.epoch = epoch
        self.url = json.optionalString("url")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "connector": .string(connector),
            "etag": .string(etag),
            "epoch": .int(Int64(epoch)),
        ]
        if let url { object["url"] = .string(url) }
        return .object(object)
    }

    /// 同 epoch → 比 etag（ok / stale）；epoch 不同或连接器已非 connected → revoked。
    public func verify(epoch currentEpoch: Int, currentEtag: String?) -> VerifyResult {
        guard epoch == currentEpoch else { return .revoked }
        guard let currentEtag, currentEtag == etag else { return .stale }
        return .ok
    }

    public func verify(state: ConnectorState?, currentEtag: String?) -> VerifyResult {
        guard let state, state.status == .connected else { return .revoked }
        return verify(epoch: state.epoch, currentEtag: currentEtag)
    }
}
