import Foundation
import EventKit

/// 系统日历权限提示口径（纯函数，便于单测）：不再静默返回「没给」——
/// 已被拒 / 受限时直接告诉用户去系统设置打开，并提示回来点「重新连接」。
public enum CalendarPermissionCopy {
    public static let settingsHint = "去 系统设置 → 隐私与安全性 → 日历 打开 MangoZ，再回来点「重新连接」"
    public static let deniedMessage = "系统日历权限被关了：\(settingsHint)"
    public static let notGrantedMessage = "系统日历权限没给：\(settingsHint)"
    public static let failedPrefix = "系统日历权限被拒："

    /// 被拒 / 受限 → 返回提示文案（不再调系统申请 API）；已授权 / 未决定 / 仅写入 → nil（继续申请或放行）。
    public static func blockedMessage(for status: EKAuthorizationStatus) -> String? {
        switch status {
        case .denied, .restricted:
            return deniedMessage
        case .fullAccess, .notDetermined, .writeOnly:
            return nil
        @unknown default:
            return nil
        }
    }
}

/// 日历连接器适配器（P7.4）：EventKit 系统权限（无应用凭证）。
/// 读 `calendar.list_events`（未来 60 天，只读）；写 `calendar.create_event`（幂等键埋 notes）；
/// 删除 `calendar.delete_event`（不可逆，二次确认后才走到这里）；写后按 `eventIdentifier` 读回校验。
public final class CalendarAdapter: ConnectorAdapter, @unchecked Sendable {
    public let connectorID = "calendar"
    private let store: EKEventStore

    public init(store: EKEventStore = EKEventStore()) {
        self.store = store
    }

    public func connectProbe() async throws {
        let status = EKEventStore.authorizationStatus(for: .event)
        if let blocked = CalendarPermissionCopy.blockedMessage(for: status) {
            throw ConnectorAdapterError.authFailed(blocked)
        }
        let granted: Bool
        do {
            granted = try await store.requestFullAccessToEvents()
        } catch {
            throw ConnectorAdapterError.authFailed(
                "\(CalendarPermissionCopy.failedPrefix)\(error.localizedDescription)"
            )
        }
        if !granted {
            throw ConnectorAdapterError.authFailed(CalendarPermissionCopy.notGrantedMessage)
        }
    }

    public func perform(
        tool: String, args: JSONValue, idempotencyKey: String?
    ) async throws -> ConnectorAdapterOutput {
        switch tool {
        case "calendar.list_events":
            return try listEvents(args)
        case "calendar.create_event":
            return try createEvent(args, idempotencyKey: idempotencyKey)
        case "calendar.delete_event":
            return try deleteEvent(args)
        default:
            throw ConnectorAdapterError.unsupported("日历没有这个动作：\(tool)")
        }
    }

    public func verifyAfterWrite(
        tool: String, args: JSONValue, output: ConnectorAdapterOutput
    ) async throws -> Bool {
        guard let id = output.externalID, !id.isEmpty else { return false }
        let found = store.event(withIdentifier: id)
        switch tool {
        case "calendar.create_event":
            guard let found else { return false }
            if let title = args.optionalString("title"), found.title != title { return false }
            if let start = Self.parseDate(args.optionalString("start")), found.startDate != start { return false }
            return true
        case "calendar.delete_event":
            return found == nil
        default:
            return true
        }
    }

    // MARK: - 动作

    private func listEvents(_ args: JSONValue) throws -> ConnectorAdapterOutput {
        let now = Date()
        let end = now.addingTimeInterval(60 * 24 * 3600)
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
        let events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }
        let limit = min(max(args.optionalInt("limit") ?? 40, 1), 60)
        let rows: [JSONValue] = events.prefix(limit).map(Self.eventJSON)
        let json: JSONValue = .object(["events": .array(rows)])
        let text = (try? LedgerCodec.encodePayloadText(json)) ?? "{\"events\":[]}"
        return ConnectorAdapterOutput(
            content: text,
            summary: "查了日历 · \(rows.count) 条日程"
        )
    }

    private func createEvent(_ args: JSONValue, idempotencyKey: String?) throws -> ConnectorAdapterOutput {
        guard let title = args.optionalString("title")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty,
              let start = Self.parseDate(args.optionalString("start")),
              let end = Self.parseDate(args.optionalString("end")), end > start
        else { throw ConnectorAdapterError.argsInvalid("建日程需要 title / start / end（end 晚于 start）") }

        // 幂等：同幂等键已经建过 → 返回原事件（不重复建）
        if let key = idempotencyKey, let existing = existingEvent(idempotencyKey: key) {
            return ConnectorAdapterOutput(
                content: Self.resultJSON(
                    externalID: existing.eventIdentifier ?? "", etag: Self.etag(existing),
                    verified: "readback"
                ),
                summary: "改日历：新建日程（幂等命中）",
                externalID: existing.eventIdentifier,
                etag: Self.etag(existing),
                verified: "readback",
                needsReadback: true
            )
        }

        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = start
        event.endDate = end
        event.calendar = Self.calendar(named: args.optionalString("calendar"), store: store)
            ?? store.defaultCalendarForNewEvents
        guard event.calendar != nil else {
            throw ConnectorAdapterError.failed("没有可写的日历（系统日历未配置默认日历）")
        }
        var notes = args.optionalString("notes") ?? ""
        if let key = idempotencyKey {
            if !notes.isEmpty { notes += "\n" }
            notes += "[mangoz:\(key)]"
            event.notes = notes
        } else if !notes.isEmpty {
            event.notes = notes
        }
        try store.save(event, span: .thisEvent, commit: true)
        guard let eventID = event.eventIdentifier else {
            throw ConnectorAdapterError.failed("日历没返回事件 id")
        }
        return ConnectorAdapterOutput(
            content: Self.resultJSON(externalID: eventID, etag: Self.etag(event), verified: "readback"),
            summary: "改日历：新建日程 \(title)",
            externalID: eventID,
            etag: Self.etag(event),
            verified: nil,
            needsReadback: true
        )
    }

    private func deleteEvent(_ args: JSONValue) throws -> ConnectorAdapterOutput {
        guard let id = args.optionalString("event_id")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("删日程需要 event_id")
        }
        guard let event = store.event(withIdentifier: id) else {
            // 已经不在 = 目标达成（幂等删除）
            return ConnectorAdapterOutput(
                content: Self.resultJSON(externalID: id, etag: nil, verified: "gone"),
                summary: "删了日程（已不存在）",
                externalID: id,
                verified: "gone",
                needsReadback: false
            )
        }
        try store.remove(event, span: .thisEvent, commit: true)
        return ConnectorAdapterOutput(
            content: Self.resultJSON(externalID: id, etag: nil, verified: "gone"),
            summary: "删了日程",
            externalID: id,
            verified: nil,
            needsReadback: true
        )
    }

    // MARK: - 辅助

    private func existingEvent(idempotencyKey: String) -> EKEvent? {
        let now = Date()
        let predicate = store.predicateForEvents(
            withStart: now.addingTimeInterval(-90 * 24 * 3600),
            end: now.addingTimeInterval(90 * 24 * 3600),
            calendars: nil
        )
        let marker = "[mangoz:\(idempotencyKey)]"
        return store.events(matching: predicate).first { ($0.notes ?? "").contains(marker) }
    }

    private static func calendar(named name: String?, store: EKEventStore) -> EKCalendar? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        return store.calendars(for: .event).first { $0.title == name }
    }

    private static func etag(_ event: EKEvent) -> String {
        let stamped = event.lastModifiedDate ?? event.startDate ?? Date()
        return String(Int(stamped.timeIntervalSince1970 * 1000))
    }

    private static func parseDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let parsed = Timestamp.parse(raw) { return parsed }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = formatter.date(from: raw) { return parsed }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    private static func eventJSON(_ event: EKEvent) -> JSONValue {
        var object: [String: JSONValue] = [
            "event_id": .string(event.eventIdentifier ?? ""),
            "title": .string(event.title ?? ""),
            "start": .string(Timestamp.string(from: event.startDate)),
            "end": .string(Timestamp.string(from: event.endDate)),
        ]
        if let calendar = event.calendar?.title, !calendar.isEmpty {
            object["calendar"] = .string(calendar)
        }
        if let notes = event.notes, !notes.isEmpty { object["notes"] = .string(notes) }
        if let etag = Optional(etag(event)), !etag.isEmpty { object["etag"] = .string(etag) }
        return .object(object)
    }

    private static func resultJSON(externalID: String, etag: String?, verified: String) -> String {
        var object: [String: JSONValue] = [
            "external_id": .string(externalID),
            "verified": .string(verified),
        ]
        if let etag, !etag.isEmpty { object["etag"] = .string(etag) }
        return (try? LedgerCodec.encodePayloadText(.object(object))) ?? "{}"
    }
}
