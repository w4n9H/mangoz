import Foundation

/// 承诺卡（P5 §5.1）：一张前瞻的全部展示字段（都从投影读出，带来源 seq）。
public struct CommitmentCard: Equatable, Sendable {
    public var id: String
    /// 原 kind：`promise | todo | 其它`
    public var kind: String
    /// 展示标签：`promise` →「她/他许给你」、`todo` →「你许给自己」、其它原样
    public var kindLabel: String
    public var title: String
    /// 投影状态：`open | done | dropped | expired`
    public var status: String
    public var dueAt: String?
    /// `MM-dd HH:mm`（本地时区；无 due 为 nil）
    public var dueLabel: String?
    /// 仅 open 且 `due_at < now`
    public var isOverdue: Bool
    public var remindCount: Int
    /// `已提醒 N 次`
    public var remindLabel: String
    /// 该前瞻最早一条 armed wake 的 due_at（无则 nil）
    public var nextWakeAt: String?
    /// `下次自醒 HH:mm`
    public var nextWakeLabel: String?
    public var sourceSeq: Int64
    /// `来源 seq N`
    public var sourceLabel: String
    public var createdSeq: Int64
    /// 创建日 `MM-dd`（created_seq 对应事件的本地日）
    public var createdDay: String?
    public var closedSeq: Int64?
    /// 已兑现：`回执 seq N · 用时 X 分钟`；已放弃 / 过期：`回执 seq N`
    public var closedLabel: String?
    public var durationMinutes: Int?
    /// `prospect.dropped` 的 note（有才显示）
    public var note: String?

    public init(
        id: String, kind: String, kindLabel: String, title: String, status: String,
        dueAt: String? = nil, dueLabel: String? = nil, isOverdue: Bool = false,
        remindCount: Int, remindLabel: String, nextWakeAt: String? = nil,
        nextWakeLabel: String? = nil, sourceSeq: Int64, sourceLabel: String,
        createdSeq: Int64, createdDay: String? = nil, closedSeq: Int64? = nil,
        closedLabel: String? = nil, durationMinutes: Int? = nil, note: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.kindLabel = kindLabel
        self.title = title
        self.status = status
        self.dueAt = dueAt
        self.dueLabel = dueLabel
        self.isOverdue = isOverdue
        self.remindCount = remindCount
        self.remindLabel = remindLabel
        self.nextWakeAt = nextWakeAt
        self.nextWakeLabel = nextWakeLabel
        self.sourceSeq = sourceSeq
        self.sourceLabel = sourceLabel
        self.createdSeq = createdSeq
        self.createdDay = createdDay
        self.closedSeq = closedSeq
        self.closedLabel = closedLabel
        self.durationMinutes = durationMinutes
        self.note = note
    }
}

/// 承诺墙读模型（P5 §5.1）：三组（挂着的 / 已兑现 / 已放弃·已过期）。
///
/// 只读投影（`prospects` + `wakes` + `events` 行时间 / 备注），不写账、不另存缓存表。
public struct CommitmentBoard: Equatable, Sendable {
    /// 挂着的（`status == open`）：`due_at` 升序（nil 最后；同 due 按 `created_seq`、`id` 升序）
    public var open: [CommitmentCard]
    /// 已兑现（`done`）：`closed_seq` 降序
    public var done: [CommitmentCard]
    /// 已放弃 / 已过期（`dropped` / `expired`）：`closed_seq` 降序
    public var dropped: [CommitmentCard]

    public var isEmpty: Bool { open.isEmpty && done.isEmpty && dropped.isEmpty }

    public init(open: [CommitmentCard] = [], done: [CommitmentCard] = [], dropped: [CommitmentCard] = []) {
        self.open = open
        self.done = done
        self.dropped = dropped
    }

    /// 从投影建承诺墙（`now` / `timeZone` 注入，确定性）。
    public static func build(
        projector: Projector,
        now: Date,
        timeZone: TimeZone = .current
    ) throws -> CommitmentBoard {
        let prospects = try projector.prospects()
        let wakes = try projector.wakes()
        let events = try projector.events()
        var eventBySeq: [Int64: ProjectedEvent] = [:]
        for event in events { eventBySeq[event.seq] = event }
        let pronoun = SelfProfileConfig.load(projector: projector).pronoun
        return build(
            prospects: prospects, wakes: wakes, events: eventBySeq,
            now: now, timeZone: timeZone, pronoun: pronoun
        )
    }

    /// 纯函数部分（测试 / 复用）：投影读模型 + 事件行 → 三组卡片。
    public static func build(
        prospects: [ProjectedProspect],
        wakes: [ProjectedWake],
        events: [Int64: ProjectedEvent],
        now: Date,
        timeZone: TimeZone = .current,
        pronoun: String = "她"
    ) -> CommitmentBoard {
        var armedByProspect: [String: [ProjectedWake]] = [:]
        for wake in wakes where wake.status == "armed" {
            armedByProspect[wake.prospectiveID, default: []].append(wake)
        }

        var open: [CommitmentCard] = []
        var done: [CommitmentCard] = []
        var dropped: [CommitmentCard] = []

        for prospect in prospects {
            let armed = armedByProspect[prospect.id] ?? []
            let nextWake = armed.min { lhs, rhs in
                let l = Timestamp.parse(lhs.dueAt) ?? .distantFuture
                let r = Timestamp.parse(rhs.dueAt) ?? .distantFuture
                if l != r { return l < r }
                return lhs.id < rhs.id
            }
            let card = makeCard(
                prospect: prospect,
                nextWake: nextWake,
                events: events,
                now: now,
                timeZone: timeZone,
                pronoun: pronoun
            )
            switch prospect.status {
            case "open":
                open.append(card)
            case "done":
                done.append(card)
            case "dropped", "expired":
                dropped.append(card)
            default:
                break
            }
        }

        return CommitmentBoard(
            open: open.sorted(by: openOrder),
            done: done.sorted(by: closedOrder),
            dropped: dropped.sorted(by: closedOrder)
        )
    }

    // MARK: - 卡片

    private static func makeCard(
        prospect: ProjectedProspect,
        nextWake: ProjectedWake?,
        events: [Int64: ProjectedEvent],
        now: Date,
        timeZone: TimeZone,
        pronoun: String
    ) -> CommitmentCard {
        let dueDate = prospect.dueAt.flatMap(Timestamp.parse)
        let dueLabel = prospect.dueAt.map { raw in
            guard let date = dueDate else { return raw }
            return format(date, pattern: "MM-dd HH:mm", timeZone: timeZone)
        }
        let overdue = prospect.status == "open" && dueDate.map { $0 < now } == true

        let nextWakeAt = nextWake?.dueAt
        let nextWakeLabel: String? = nextWakeAt.map { raw in
            guard let date = Timestamp.parse(raw) else { return "下次自醒 \(raw)" }
            return "下次自醒 \(format(date, pattern: "HH:mm", timeZone: timeZone))"
        }

        let createdEvent = events[prospect.createdSeq]
        let createdDate = createdEvent.flatMap { Timestamp.parse($0.ts) }
        let createdDay = createdDate.map { format($0, pattern: "MM-dd", timeZone: timeZone) }

        var durationMinutes: Int?
        let closedEvent = prospect.closedSeq.flatMap { events[$0] }
        let closedDate = closedEvent.flatMap { Timestamp.parse($0.ts) }
        if prospect.status == "done", let createdDate, let closedDate {
            durationMinutes = max(0, Int((closedDate.timeIntervalSince(createdDate) / 60).rounded()))
        }

        var closedLabel: String?
        if let closedSeq = prospect.closedSeq {
            if prospect.status == "done", let durationMinutes {
                closedLabel = "回执 seq \(closedSeq) · 用时 \(durationMinutes) 分钟"
            } else {
                closedLabel = "回执 seq \(closedSeq)"
            }
        }

        var note: String?
        if prospect.status == "dropped",
           let closedSeq = prospect.closedSeq,
           let raw = events[closedSeq]?.payload["note"]?.stringValue,
           !raw.isEmpty {
            note = raw
        }

        return CommitmentCard(
            id: prospect.id,
            kind: prospect.kind,
            kindLabel: kindLabel(prospect.kind, pronoun: pronoun),
            title: prospect.title,
            status: prospect.status,
            dueAt: prospect.dueAt,
            dueLabel: dueLabel,
            isOverdue: overdue,
            remindCount: prospect.remindCount,
            remindLabel: "已提醒 \(prospect.remindCount) 次",
            nextWakeAt: nextWakeAt,
            nextWakeLabel: nextWakeLabel,
            sourceSeq: prospect.sourceSeq,
            sourceLabel: "来源 seq \(prospect.sourceSeq)",
            createdSeq: prospect.createdSeq,
            createdDay: createdDay,
            closedSeq: prospect.closedSeq,
            closedLabel: closedLabel,
            durationMinutes: durationMinutes,
            note: note
        )
    }

    /// kind 标签：`promise` →「她/他许给你」、`todo` →「你许给自己」、其它原样。
    public static func kindLabel(_ kind: String, pronoun: String = "她") -> String {
        switch kind {
        case "promise": return "\(pronoun)许给你"
        case "todo": return "你许给自己"
        default: return kind
        }
    }

    // MARK: - 排序与格式化

    private static func openOrder(_ a: CommitmentCard, _ b: CommitmentCard) -> Bool {
        let da = a.dueAt.flatMap(Timestamp.parse)
        let db = b.dueAt.flatMap(Timestamp.parse)
        switch (da, db) {
        case let (x?, y?) where x != y:
            return x < y
        case (nil, _?):
            return false
        case (_?, nil):
            return true
        default:
            break
        }
        if a.createdSeq != b.createdSeq { return a.createdSeq < b.createdSeq }
        return a.id < b.id
    }

    private static func closedOrder(_ a: CommitmentCard, _ b: CommitmentCard) -> Bool {
        let ca = a.closedSeq ?? Int64.min
        let cb = b.closedSeq ?? Int64.min
        if ca != cb { return ca > cb }
        return a.id < b.id
    }

    private static func format(_ date: Date, pattern: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
