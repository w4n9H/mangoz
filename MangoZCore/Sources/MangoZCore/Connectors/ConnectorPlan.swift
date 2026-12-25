import Foundation
import CryptoKit

/// P7.2 连接器计划纯函数：动态 effect / scope 检查 / 幂等键 / preview / 读回断言。
public enum ConnectorPlan {
    /// manifest 工具档位（未知工具 → nil）；`connector_call` 静态上限 `.external`，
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
        manifest: ConnectorManifest, tool: String, args: JSONValue,
        now: Date, timeZone: TimeZone = .current
    ) -> ApprovalPreview? {
        guard let spec = manifest.tool(tool) else { return nil }
        // 新连接器：manifest 里声明的通用审批卡（按字段取 args，必填缺了 → nil）
        if let template = spec.preview {
            var lines: [String] = []
            for field in template.fields {
                switch previewFieldValue(args, field.arg) {
                case .absent:
                    if field.required { return nil }
                    continue
                case .invalid:
                    return nil
                case .text(let value):
                    let display = value.count > 160 ? String(value.prefix(160)) + "…" : value
                    lines.append("\(field.label)：\(display)")
                }
            }
            return ApprovalPreview(
                title: template.title,
                lines: lines,
                effect: template.effect,
                note: template.note
            )
        }
        switch spec.name {
        case "calendar.create_event":
            guard let title = trimmed(args, "title"), let start = trimmed(args, "start"),
                  let end = trimmed(args, "end"), end > start
            else { return nil }
            let timeLine = TimeText.readableRange(from: start, to: end, now: now, timeZone: timeZone)
            var lines = ["标题：\(title)", "时间：\(timeLine)"]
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
            if let start = trimmed(args, "start") {
                lines.append("时间：\(TimeText.readable(start, now: now, timeZone: timeZone))")
            }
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

    private enum PreviewFieldValue {
        case absent
        case text(String)
        case invalid
    }

    /// 声明式审批卡字段取值：字符串原样；数组逐项展示（歌单加歌这类批量参数，元素可写歌名
    /// 或 `{query, artist}`）；字段存在但格式不对 → invalid（不出卡）。
    private static func previewFieldValue(_ args: JSONValue, _ key: String) -> PreviewFieldValue {
        guard let raw = args[key], raw != .null else { return .absent }
        if let string = raw.stringValue {
            let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? .absent : .text(text)
        }
        if let array = raw.arrayValue {
            guard !array.isEmpty else { return .absent }
            var parts: [String] = []
            for item in array {
                if let string = item.stringValue {
                    let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return .invalid }
                    parts.append(text)
                } else if let object = item.objectValue {
                    let query = trimmed(item, "query") ?? trimmed(item, "title") ?? trimmed(item, "name")
                    guard let query else { return .invalid }
                    let artistRaw = object["artist"]?.stringValue ?? ""
                    let artist = artistRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                    parts.append(artist.isEmpty ? query : "\(artist) - \(query)")
                } else {
                    return .invalid
                }
            }
            return .text(parts.joined(separator: "、"))
        }
        return .invalid
    }

    // MARK: - 读结果组装（P7.4）

    /// 适配器读内容（JSON 文本）→ `{connector, tool, items:[...], pointers:[...], observed_at}`。
    /// `items`：JSON 数组原样 / 对象里的 `events` / `messages` 数组 / 单对象当一项 / 非 JSON → 空数组。
    public static func readItems(from content: String) -> [JSONValue] {
        guard let data = content.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return [] }
        if let array = parsed.arrayValue { return array }
        if let object = parsed.objectValue {
            if let events = object["events"]?.arrayValue { return events }
            if let messages = object["messages"]?.arrayValue { return messages }
            return [parsed]
        }
        return []
    }

    /// 每条带外部 id + 版本（`event_id` / `message_id` / `id` + `etag` / `message_id`）的项生成一个连接器指针。
    public static func pointers(
        connector: String, items: [JSONValue], epoch: Int
    ) -> [ConnectorPointer] {
        var out: [ConnectorPointer] = []
        var seen = Set<String>()
        for item in items {
            let external = trimmed(item, "event_id") ?? trimmed(item, "message_id")
                ?? trimmed(item, "note_id")
                ?? trimmed(item, "id")
            let etag = trimmed(item, "etag") ?? trimmed(item, "message_id")
            guard let external, let etag else { continue }
            let id = pointerID(connector: connector, externalID: external)
            guard !seen.contains(id) else { continue }
            seen.insert(id)
            out.append(ConnectorPointer(
                id: id, connector: connector, etag: etag, epoch: epoch,
                url: trimmed(item, "url")
            ))
        }
        return out
    }

    /// 指针 id：`cp_` + sha256(`<connector>:<externalID>`) 前 12 位（稳定、≤40 字符）。
    public static func pointerID(connector: String, externalID: String) -> String {
        let digest = SHA256.hash(data: Data("\(connector):\(externalID)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "cp_" + hex.prefix(12)
    }

    /// 指针在 `pointers` 表里的 `ref`：`connector:<id>:<epoch>:<pointerID>`（不升 schema 也能存连接器 / epoch）。
    public static func pointerRef(connector: String, epoch: Int, pointerID: String) -> String {
        "connector:\(connector):\(epoch):\(pointerID)"
    }

    /// 解析 `pointerRef`。
    public static func parsePointerRef(_ ref: String) -> (connector: String, epoch: Int, id: String)? {
        let parts = ref.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == "connector", !parts[1].isEmpty,
              let epoch = Int(parts[2]), !parts[3].isEmpty
        else { return nil }
        return (parts[1], epoch, parts[3])
    }

    /// 存进 `tool_result.pointer` / `pointers` 表的连接器指针 JSON（含 `ref/hash/at` 供投影入库）。
    public static func storedPointerJSON(_ pointer: ConnectorPointer, at: String) -> JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(pointer.id),
            "connector": .string(pointer.connector),
            "etag": .string(pointer.etag),
            "epoch": .int(Int64(pointer.epoch)),
            "ref": .string(pointerRef(
                connector: pointer.connector, epoch: pointer.epoch, pointerID: pointer.id
            )),
            "hash": .string(pointer.etag),
            "at": .string(at),
        ]
        if let url = pointer.url { object["url"] = .string(url) }
        return .object(object)
    }

    /// 从 `pointers` 表一行反解连接器指针（非连接器指针的 `ref` → nil）。
    public static func storedConnectorPointer(id: String, ref: String, hash: String) -> ConnectorPointer? {
        guard let parsed = parsePointerRef(ref) else { return nil }
        return ConnectorPointer(
            id: id, connector: parsed.connector, etag: hash, epoch: parsed.epoch
        )
    }
}

/// 声明式模板渲染（轮询事件标题 / 摘要、清晨快照条目）：`{key}` 取条目字段，
/// `{time}` 取 start / due / date 格式化成 HH:mm，`{due}` 同理但缺省为空。
public enum ConnectorTemplate {
    public static func render(
        _ template: String, item: JSONValue, timeZone: TimeZone = .current
    ) -> String {
        guard template.contains("{") else { return template }
        let pattern = "\\{([a-zA-Z0-9_]+)\\}"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return template }
        let ns = template as NSString
        let matches = regex.matches(in: template, range: NSRange(location: 0, length: ns.length))
        var out = template
        for match in matches.reversed() {
            guard match.numberOfRanges == 2 else { continue }
            let key = ns.substring(with: match.range(at: 1))
            let value: String
            switch key {
            case "time":
                value = clockLabel(
                    item.optionalString("start") ?? item.optionalString("due")
                        ?? item.optionalString("date"),
                    timeZone: timeZone
                )
            case "due":
                value = item.optionalString("due").map { clockLabel($0, timeZone: timeZone) } ?? ""
            default:
                value = item.optionalString(key) ?? ""
            }
            out = (out as NSString).replacingCharacters(in: match.range, with: value)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func clockLabel(_ raw: String?, timeZone: TimeZone) -> String {
        guard let raw, let date = Timestamp.parse(raw) else { return raw ?? "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

/// 一次连接器读的结构化结果（P7.4）：`{connector, tool, items, pointers, observed_at}`。
public struct ConnectorReadResult: Equatable, Sendable {
    public let connector: String
    public let tool: String
    public let items: [JSONValue]
    public let pointers: [ConnectorPointer]
    public let observedAt: String

    public init(
        connector: String, tool: String, items: [JSONValue],
        pointers: [ConnectorPointer], observedAt: String
    ) {
        self.connector = connector
        self.tool = tool
        self.items = items
        self.pointers = pointers
        self.observedAt = observedAt
    }

    public var json: JSONValue {
        .object([
            "connector": .string(connector),
            "tool": .string(tool),
            "items": .array(items),
            "pointers": .array(pointers.map(\.json)),
            "observed_at": .string(observedAt),
        ])
    }

    public var text: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? "{}"
    }

    /// 入库形态（带 `ref/hash/at`；供 `pointers` 表与 `pointer verify`）。
    public var storedPointers: [JSONValue] {
        pointers.map { ConnectorPlan.storedPointerJSON($0, at: observedAt) }
    }
}

public extension ConnectorPlan {
    /// `ConnectorAdapterOutput` → 读结果（`observed_at` 取当前时刻）。
    static func assembleRead(
        connector: String, tool: String, content: String,
        state: ConnectorState, now: Date
    ) -> ConnectorReadResult {
        let items = readItems(from: content)
        let pointers = pointers(connector: connector, items: items, epoch: state.epoch)
        return ConnectorReadResult(
            connector: connector, tool: tool, items: items,
            pointers: pointers, observedAt: Timestamp.string(from: now)
        )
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
