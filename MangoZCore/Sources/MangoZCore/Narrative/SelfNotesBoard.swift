import Foundation

/// 一条自记的展示卡（P11 叙事层「自记」页）：正文 + 类型 + 状态 + 时间；只读。
public struct SelfNoteCard: Equatable, Sendable {
    public var id: String
    /// `say | followup | look`
    public var kind: String
    /// 想说的话 / 回头聊 / 想先查
    public var kindLabel: String
    public var text: String
    /// 终态标签（open 为 nil；已说出 / 自己收起 / 已过期 …）
    public var statusLabel: String?
    /// `来源 seq 1773`
    public var sourceLabel: String?
    /// 记下时间（同日 `HH:mm`，跨日 `M月d日 HH:mm`）
    public var createdLabel: String?
    /// open 的过期时间（`HH:mm 过期` / `M月d日 HH:mm 过期`）
    public var expireLabel: String?

    public init(
        id: String, kind: String, kindLabel: String, text: String,
        statusLabel: String? = nil, sourceLabel: String? = nil,
        createdLabel: String? = nil, expireLabel: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.kindLabel = kindLabel
        self.text = text
        self.statusLabel = statusLabel
        self.sourceLabel = sourceLabel
        self.createdLabel = createdLabel
        self.expireLabel = expireLabel
    }

    /// 是否仍 open（未过期、未收起）。
    public var isOpen: Bool { statusLabel == nil }
}

/// 自记读模型（P11 叙事层「自记」页）：`self_notes` 表，分「留着的」（open 且未过期，按过期时间升序）
/// 与「最近收起」（终态或 open 但已过期，按 `updated_seq` 倒序，最多 `closedLimit` 条）。只读。
public struct SelfNotesBoard: Equatable, Sendable {
    public static let heading = "自记"
    public static let subtitle = "她自己留的念头 · 只读"
    public static let openHeading = "留着的"
    public static let closedHeading = "最近收起"
    public static let openEmpty = "现在没有留着的自记"
    public static let emptyNotice = "她还没给自己留过自记"
    public static let footer = "自记只她自己写、自己收起；这里只读。"
    public static let closedLimit = 10

    public var open: [SelfNoteCard]
    public var closed: [SelfNoteCard]

    public var isEmpty: Bool { open.isEmpty && closed.isEmpty }

    public init(open: [SelfNoteCard] = [], closed: [SelfNoteCard] = []) {
        self.open = open
        self.closed = closed
    }

    public static func build(
        projector: Projector, now: Date = Date(), timeZone: TimeZone = .current
    ) throws -> SelfNotesBoard {
        let notes = try projector.selfNotes()
        let events = try projector.events(seqs: Array(Set(notes.map(\.createdSeq))))
        let open = try projector.openSelfNotes(now: now).map { note in
            card(note, events: events, now: now, timeZone: timeZone, isOpen: true)
        }
        let closed = notes
            .filter { !$0.isActive(now: now) }
            .sorted { lhs, rhs in
                if lhs.updatedSeq != rhs.updatedSeq { return lhs.updatedSeq > rhs.updatedSeq }
                return lhs.id < rhs.id
            }
            .prefix(closedLimit)
            .map { note in
                card(note, events: events, now: now, timeZone: timeZone, isOpen: false)
            }
        return SelfNotesBoard(open: open, closed: closed)
    }

    public static func kindLabel(_ kind: String) -> String {
        switch kind {
        case "say": return "想说的话"
        case "followup": return "回头聊"
        case "look": return "想先查"
        default: return kind
        }
    }

    /// 终态标签：`status == "open"` 仍不在 open 列表 = 已过 `expire_at`（读模型判失效）。
    public static func statusLabel(note: ProjectedSelfNote) -> String {
        if note.status == "open" { return "已过期" }
        switch note.closeReason ?? "" {
        case "spoken": return "已说出"
        case "dropped": return "自己收起"
        case "expired": return "已过期"
        case "user": return "你收起"
        case "": return "已收起"
        default: return note.closeReason ?? "已收起"
        }
    }

    /// 时间标签（同日 `HH:mm`，跨日 `M月d日 HH:mm`；解析失败 nil）。
    public static func timeLabel(_ iso: String?, now: Date, timeZone: TimeZone) -> String? {
        guard let iso, let date = Timestamp.parse(iso) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    private static func card(
        _ note: ProjectedSelfNote, events: [Int64: ProjectedEvent],
        now: Date, timeZone: TimeZone, isOpen: Bool
    ) -> SelfNoteCard {
        let sourceLabel = note.sourceSeqs.isEmpty
            ? nil
            : "来源 seq \(note.sourceSeqs.map(String.init).joined(separator: ", "))"
        let expireLabel = isOpen
            ? timeLabel(note.expireAt, now: now, timeZone: timeZone).map { "\($0) 过期" }
            : nil
        return SelfNoteCard(
            id: note.id,
            kind: note.kind,
            kindLabel: kindLabel(note.kind),
            text: note.text,
            statusLabel: isOpen ? nil : statusLabel(note: note),
            sourceLabel: sourceLabel,
            createdLabel: timeLabel(events[note.createdSeq]?.ts, now: now, timeZone: timeZone),
            expireLabel: expireLabel
        )
    }
}
