import Foundation

/// 折叠事流的一行（P5 §4.3）：`seq` 为 nil 表示来自侧账 ticks（无主账 seq）。
public struct FeedRow: Equatable, Sendable {
    public var seq: Int64?
    public var timeLabel: String
    public var kind: String
    public var text: String
    public var source: String?

    public init(seq: Int64?, timeLabel: String, kind: String, text: String, source: String?) {
        self.seq = seq
        self.timeLabel = timeLabel
        self.kind = kind
        self.text = text
        self.source = source
    }
}

/// 折叠事流的一组（心跳静默组 / 对话轮 / 单独后果行 / 周记 / 壳行）。
public struct FeedGroup: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case heartbeatRun
        case turn
        case event
        case weekly
        case redacted
    }

    public var id: String
    public var kind: Kind
    public var timeLabel: String
    public var headline: String
    /// 对应账本 seq 范围（ticks-only 组为 nil）
    public var seqRange: ClosedRange<Int64>?
    /// 展开后的原始行（UI 只控制显示，不重算）
    /// 折叠后的时间（用于「最近 N 小时」切片）
    public var date: Date?
    public var rows: [FeedRow]
    public var canExpand: Bool

    public init(
        id: String,
        kind: Kind,
        timeLabel: String,
        headline: String,
        seqRange: ClosedRange<Int64>?,
        rows: [FeedRow],
        canExpand: Bool,
        date: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.timeLabel = timeLabel
        self.headline = headline
        self.seqRange = seqRange
        self.rows = rows
        self.canExpand = canExpand
        self.date = date
    }
}

/// 折叠事流的一天（按本地日历日）。
public struct FeedDay: Equatable, Sendable {
    public var day: String
    public var label: String
    public var groups: [FeedGroup]

    public init(day: String, label: String, groups: [FeedGroup]) {
        self.day = day
        self.label = label
        self.groups = groups
    }
}

/// P5.1 回看：把事流折起来（`docs/P5-functional-design.md` §4）。
///
/// 纯函数：只吃账本事件 + 侧账 ticks，不写账、不写库、不做 I/O。
/// 折叠只是显示合并——展开任意行都能回到原始事件 `seq`；折叠不改账。
public enum LookbackFeed {
    /// 沉默心跳组的最大相邻间隔（30 分钟）。
    public static let heartbeatRunGap: TimeInterval = 30 * 60
    /// 摘要截断长度（字符）。
    public static let summaryLimit = 32
    /// 行内文本截断长度（字符）。
    public static let rowTextLimit = 200

    public static func build(
        events: [LedgerEvent],
        ticks: [TickRecord],
        now: Date,
        timeZone: TimeZone = .current,
        pronoun: String = "她"
    ) -> [FeedDay] {
        let sortedEvents = events.sorted { $0.seq < $1.seq }

        // 可折叠的对话轮：同一 turn 里出现 user_message 才算「一轮对话」。
        var turnMembers: [String: [LedgerEvent]] = [:]
        for event in sortedEvents {
            guard let turn = event.turn, isTurnFoldableType(event.type) else { continue }
            turnMembers[turn, default: []].append(event)
        }
        let foldableTurns = turnMembers.filter { $0.value.contains { $0.type == .userMessage } }
        let foldedSeqs = Set(foldableTurns.values.flatMap { $0 }.map(\.seq))

        var buckets: [String: [TimedGroup]] = [:]

        // 1) 折叠对话轮
        for (_, members) in foldableTurns {
            let list = members.sorted { $0.seq < $1.seq }
            guard let first = list.first else { continue }
            let (day, date) = dayAndDate(of: first, timeZone: timeZone)
            buckets[day, default: []].append(TimedGroup(
                date: date, rank: 1, minSeq: first.seq, order: 0,
                group: buildTurnGroup(events: list, timeZone: timeZone, pronoun: pronoun)
            ))
        }

        // 2) 单独事件 / 周记 / 壳行
        var sawOnboarding = false
        for event in sortedEvents where !foldedSeqs.contains(event.seq) {
            let priorOnboarding = sawOnboarding
            if event.type == .system, SystemPayload(json: event.payload).op == "onboarding" {
                sawOnboarding = true
            }
            let stamp = eventStamp(event.ts, timeZone: timeZone)
            let day = stamp.day
            let date = stamp.date
            let clock = stamp.clock
            if event.type == .assistantMessage,
               AssistantMessagePayload(json: event.payload).kind == "weekly" {
                let payload = AssistantMessagePayload(json: event.payload)
                let group = FeedGroup(
                    id: "weekly-\(event.seq)",
                    kind: .weekly,
                    timeLabel: clock,
                    headline: "周记 · \(summarized(payload.text))",
                    seqRange: event.seq...event.seq,
                    rows: [FeedRow(
                        seq: event.seq, timeLabel: clock, kind: "weekly",
                        text: summarized(payload.text, limit: rowTextLimit),
                        source: event.source.rawValue
                    )],
                    canExpand: false,
                    date: date
                )
                // 周记组置顶
                buckets[day, default: []].append(TimedGroup(
                    date: date, rank: 0, minSeq: event.seq, order: 1, group: group
                ))
                continue
            }
            if isRedacted(event) {
                let group = FeedGroup(
                    id: "red-\(event.seq)",
                    kind: .redacted,
                    timeLabel: clock,
                    headline: "已抹除 · 原 seq \(event.seq)",
                    seqRange: event.seq...event.seq,
                    rows: [FeedRow(
                        seq: event.seq, timeLabel: clock, kind: "redacted",
                        text: "已抹除", source: "system"
                    )],
                    canExpand: false,
                    date: date
                )
                buckets[day, default: []].append(TimedGroup(
                    date: date, rank: 1, minSeq: event.seq, order: 1, group: group
                ))
                continue
            }
            if isHiddenStandalone(event) { continue }
            // P7.5：`system(eval shadow)` 归到「影子候选」折叠行，不抢事流
            if isShadowEvent(event) { continue }
            let headline = eventHeadline(event, priorOnboarding: priorOnboarding, pronoun: pronoun)
            let group = FeedGroup(
                id: "ev-\(event.seq)",
                kind: .event,
                timeLabel: clock,
                headline: headline,
                seqRange: event.seq...event.seq,
                rows: [FeedRow(
                    seq: event.seq, timeLabel: clock, kind: event.type.rawValue,
                    text: headline, source: event.source.rawValue
                )],
                canExpand: false,
                date: date
            )
            buckets[day, default: []].append(TimedGroup(
                date: date, rank: 1, minSeq: event.seq, order: 1, group: group
            ))
        }

        // 2b) 影子候选：当天影子事件合成一条折叠行（按日）
        var shadowByDay: [String: [LedgerEvent]] = [:]
        for event in sortedEvents where isShadowEvent(event) {
            let (day, _) = dayAndDate(of: event, timeZone: timeZone)
            shadowByDay[day, default: []].append(event)
        }
        for (day, list) in shadowByDay {
            let ordered = list.sorted { $0.seq < $1.seq }
            guard let first = ordered.first, let last = ordered.last else { continue }
            let (_, date) = dayAndDate(of: first, timeZone: timeZone)
            let firstClock = eventClock(first.ts, timeZone: timeZone)
            let rows = ordered.map { event -> FeedRow in
                FeedRow(
                    seq: event.seq, timeLabel: eventClock(event.ts, timeZone: timeZone),
                    kind: event.type.rawValue, text: shadowLine(event),
                    source: event.source.rawValue
                )
            }
            let group = FeedGroup(
                id: "shadow-\(first.seq)",
                kind: .event,
                timeLabel: firstClock,
                headline: "影子候选 ×\(ordered.count)",
                seqRange: first.seq...last.seq,
                rows: rows,
                canExpand: ordered.count > 1,
                date: date
            )
            buckets[day, default: []].append(TimedGroup(
                date: date, rank: 1, minSeq: first.seq, order: 2, group: group
            ))
        }

        // 3) 侧账 ticks：连续沉默心跳按 ≤30 min 合一组
        var tickByDay: [String: [(date: Date, record: TickRecord)]] = [:]
        for record in ticks where isSilentNoise(record) {
            guard let date = Timestamp.parse(record.ts) else { continue }
            let day = Timestamp.dayString(from: date, timeZone: timeZone)
            tickByDay[day, default: []].append((date, record))
        }
        for (day, list) in tickByDay {
            let ordered = list.sorted { $0.date < $1.date }
            var run: [(date: Date, record: TickRecord)] = []
            func flush(_ run: [(date: Date, record: TickRecord)]) {
                guard let first = run.first, let last = run.last else { return }
                let count = run.count
                let group = buildHeartbeatRun(
                    run.map(\.record), firstDate: first.date, lastDate: last.date, count: count, timeZone: timeZone
                )
                buckets[day, default: []].append(TimedGroup(
                    date: first.date, rank: 1, minSeq: 0, order: 2, group: group
                ))
            }
            for item in ordered {
                if let previous = run.last, item.date.timeIntervalSince(previous.date) > heartbeatRunGap {
                    flush(run)
                    run = []
                }
                run.append(item)
            }
            if !run.isEmpty { flush(run) }
        }

        // 4) 组装：日升序、组按时间升序（周记置顶）
        return buckets.keys.sorted().map { day in
            let ordered = (buckets[day] ?? []).sorted { lhs, rhs in
                if lhs.group.kind == .weekly || rhs.group.kind == .weekly {
                    if lhs.group.kind != rhs.group.kind { return lhs.group.kind == .weekly }
                    return lhs.minSeq < rhs.minSeq
                }
                if lhs.date != rhs.date { return lhs.date < rhs.date }
                if lhs.minSeq != rhs.minSeq { return lhs.minSeq < rhs.minSeq }
                return lhs.order < rhs.order
            }
            return FeedDay(
                day: day,
                label: dayLabel(day: day, now: now, timeZone: timeZone),
                groups: ordered.map(\.group)
            )
        }
    }

    // MARK: - 最近窗口切片（「今天」默认只看最近一段，避免一次铺出整天几百上千组）

    public struct RecentSlice: Equatable, Sendable {
        public let days: [FeedDay]
        public let shownGroups: Int
        public let totalGroups: Int
        public let hours: Int
        /// 窗口内组数少于 `minimumGroups` → 退回「最近 N 组」，不显示空页
        public let usedMinimum: Bool

        public init(
            days: [FeedDay], shownGroups: Int, totalGroups: Int, hours: Int, usedMinimum: Bool
        ) {
            self.days = days
            self.shownGroups = shownGroups
            self.totalGroups = totalGroups
            self.hours = hours
            self.usedMinimum = usedMinimum
        }
    }

    public static let recentWindowHours = 1
    public static let recentMinimumGroups = 8

    /// 按组时间取最近 `hours` 小时（含恰好 cutoff）；不足 `minimumGroups` 则至少保留最近这么多组。
    /// 保持日升序 / 组内顺序；无任何组时返回空。
    public static func recentSlice(
        days: [FeedDay],
        now: Date,
        hours: Int = recentWindowHours,
        minimumGroups: Int = recentMinimumGroups
    ) -> RecentSlice {
        let total = days.reduce(0) { $0 + $1.groups.count }
        let hours = max(1, hours)
        guard total > 0 else {
            return RecentSlice(days: [], shownGroups: 0, totalGroups: 0, hours: hours, usedMinimum: false)
        }
        let cutoff = now.addingTimeInterval(-TimeInterval(hours) * 3600)
        var flags: [Bool] = []
        flags.reserveCapacity(total)
        for day in days {
            for group in day.groups {
                if let date = group.date, date < cutoff {
                    flags.append(false)
                } else {
                    flags.append(true)
                }
            }
        }
        var usedMinimum = false
        if flags.filter({ $0 }).count < minimumGroups {
            flags = Array(repeating: false, count: total)
            let keep = max(1, minimumGroups)
            for index in max(0, total - keep)..<total { flags[index] = true }
            usedMinimum = true
        }
        var output: [FeedDay] = []
        var index = 0
        for day in days {
            var kept: [FeedGroup] = []
            for group in day.groups {
                if flags[index] { kept.append(group) }
                index += 1
            }
            if !kept.isEmpty {
                output.append(FeedDay(day: day.day, label: day.label, groups: kept))
            }
        }
        return RecentSlice(
            days: output,
            shownGroups: flags.filter { $0 }.count,
            totalGroups: total,
            hours: hours,
            usedMinimum: usedMinimum
        )
    }

    // MARK: - 内部类型 / 判定

    private struct TimedGroup {
        let date: Date
        let rank: Int
        let minSeq: Int64
        let order: Int
        let group: FeedGroup
    }

    private static func isTurnFoldableType(_ type: EventType) -> Bool {
        switch type {
        case .userMessage, .assistantMessage, .contextSnapshot, .toolCall, .toolResult, .approval, .decision:
            return true
        default:
            return false
        }
    }

    private static func isRedacted(_ event: LedgerEvent) -> Bool {
        guard event.type == .system else { return false }
        let op = SystemPayload(json: event.payload).op
        return op == "scrub" || op == "redacted"
    }

    private static func isHiddenStandalone(_ event: LedgerEvent) -> Bool {
        switch event.type {
        case .contextSnapshot, .decision:
            return true
        case .system:
            let op = SystemPayload(json: event.payload).op
            return op == "start" || op == "stop"
        default:
            return false
        }
    }

    private static func isSilentNoise(_ record: TickRecord) -> Bool {
        // 有后果 / 已处理的格（开口 / 夜间）不算沉默心跳噪声，即便 why 带 `gate.` 前缀
        if record.decision == .acted || record.decision == .open || record.decision == .nightly {
            return false
        }
        if record.decision == .silent || record.decision == .deferred || record.decision == .expired {
            return true
        }
        if record.why.hasPrefix("gate.") || record.why == "backoff" || record.why == "catchup_merged" {
            return true
        }
        return false
    }

    // MARK: - 组构建

    private static func buildHeartbeatRun(
        _ records: [TickRecord],
        firstDate: Date,
        lastDate: Date,
        count: Int,
        timeZone: TimeZone
    ) -> FeedGroup {
        let firstLabel = clockString(firstDate, timeZone: timeZone)
        let lastLabel = clockString(lastDate, timeZone: timeZone)
        let rows = records.map { record -> FeedRow in
            let label: String
            if let parsed = Timestamp.parse(record.ts) {
                label = clockString(parsed, timeZone: timeZone)
            } else {
                label = TimeText.hhmm(fromISO: record.ts)
            }
            let text: String
            if record.decision == .silent {
                text = "heartbeat no-op 静默"
            } else {
                let why = record.why.isEmpty ? "" : " \(record.why)"
                text = "heartbeat \(record.decision.rawValue)\(why)"
            }
            return FeedRow(seq: record.ledgerSeq, timeLabel: label, kind: "tick", text: text, source: "tick")
        }
        let timeLabel = count > 1 ? "\(firstLabel)–\(lastLabel)" : firstLabel
        let headline = count > 1 ? "心跳 ×\(count) · 全部静默" : "心跳 · 静默"
        return FeedGroup(
            id: "hb-\(records.first?.ts ?? "")-\(count)",
            kind: .heartbeatRun,
            timeLabel: timeLabel,
            headline: headline,
            seqRange: nil,
            rows: rows,
            canExpand: count > 1,
            date: firstDate
        )
    }

    private static func buildTurnGroup(
        events: [LedgerEvent],
        timeZone: TimeZone,
        pronoun: String
    ) -> FeedGroup {
        let first = events[0]
        let last = events[events.count - 1]
        let rows = events.map { event in
            FeedRow(
                seq: event.seq,
                timeLabel: eventClock(event.ts, timeZone: timeZone),
                kind: event.type.rawValue,
                text: rowText(event, pronoun: pronoun),
                source: event.source.rawValue
            )
        }
        let userText: String
        if let userEvent = events.first(where: { $0.type == .userMessage }) {
            userText = displayText(UserMessagePayload(json: userEvent.payload))
        } else {
            userText = "（空）"
        }
        let assistantText: String? = events.last(where: { $0.type == .assistantMessage }).flatMap { event in
            let payload = AssistantMessagePayload(json: event.payload)
            let text = summarized(payload.text)
            return text.isEmpty ? nil : text
        }
        let toolCount = events.filter { $0.type == .toolResult }.count
        let assistantPart: String
        if let assistantText {
            assistantPart = "\(pronoun)回 \"\(assistantText)\""
        } else if toolCount > 0 {
            assistantPart = "\(pronoun)查了 \(toolCount) 步"
        } else {
            assistantPart = "\(pronoun)还没回"
        }
        return FeedGroup(
            id: "turn-\(first.seq)",
            kind: .turn,
            timeLabel: eventClock(first.ts, timeZone: timeZone),
            headline: "你问 \"\(userText)\" → \(assistantPart)",
            seqRange: first.seq...last.seq,
            rows: rows,
            canExpand: rows.count > 1,
            date: Timestamp.parse(first.ts)
        )
    }

    // MARK: - 行 / 标题文案

    private static func displayText(_ payload: UserMessagePayload) -> String {
        let text = summarized(payload.text)
        if !text.isEmpty { return text }
        if payload.blob != nil { return "（发了一张图）" }
        return "（空）"
    }

    private static func rowText(_ event: LedgerEvent, pronoun: String) -> String {
        switch event.type {
        case .userMessage:
            return "你：\(displayText(UserMessagePayload(json: event.payload)))"
        case .assistantMessage:
            let payload = AssistantMessagePayload(json: event.payload)
            let text = summarized(payload.text)
            return "\(pronoun)：\(text.isEmpty ? "（空）" : text)"
        case .toolCall:
            return "工具调用 · \(ToolCallPayload(json: event.payload).tool)"
        case .toolResult:
            let payload = ToolResultPayload(json: event.payload)
            return "工具结果 · \(payload.tool) · \(payload.status.rawValue)"
        case .approval:
            let payload = ApprovalPayload(json: event.payload)
            return "审批 · \(payload.tool) · \(payload.status.rawValue)"
        case .contextSnapshot:
            return "上下文快照"
        case .decision:
            let payload = DecisionPayload(json: event.payload)
            return "判定 · \(payload.gate) · \(payload.passed ? "过" : "拦")"
        default:
            return eventHeadline(event, pronoun: pronoun)
        }
    }

    private static func eventHeadline(
        _ event: LedgerEvent,
        priorOnboarding: Bool = false,
        pronoun: String = "她"
    ) -> String {
        switch event.type {
        case .userMessage:
            return "你 · \(displayText(UserMessagePayload(json: event.payload)))"
        case .assistantMessage:
            let payload = AssistantMessagePayload(json: event.payload)
            let text = summarized(payload.text)
            switch payload.kind {
            case "proactive":
                return "\(pronoun)主动开口 · \(text)"
            case "brief":
                return "清晨简报 · \(text)"
            case "share":
                return "随口说 · \(text)"
            default:
                return "\(pronoun) · \(text)"
            }
        case .prospect:
            let payload = ProspectPayload(json: event.payload)
            let label = (payload.title?.isEmpty == false) ? payload.title! : payload.id
            switch payload.op {
            case "add":
                return "记下承诺 · \(label)"
            case "remind":
                return "到期承诺 · \(label) → 提醒你一次"
            case "done":
                return "承诺完成 · \(label)"
            case "dropped":
                let note = (payload.note?.isEmpty == false) ? payload.note! : label
                return "承诺放弃 · \(note)"
            case "reschedule":
                let due = payload.dueAt.map { " → \($0)" } ?? ""
                return "承诺改期 · \(label)\(due)"
            case "expire":
                return "承诺过期 · \(label)"
            default:
                return "承诺 · \(payload.op)"
            }
        case .wake:
            let payload = WakePayload(json: event.payload)
            let noun = payload.ownerKind == WakeOwnerKind.selfNote.rawValue ? "自唤醒" : "自定唤醒"
            switch payload.op {
            case "schedule":
                let because = summarized(payload.because ?? "")
                return because.isEmpty ? "约了\(noun)" : "约了\(noun) · \(because)"
            case "fire":
                return "\(noun)触发"
            case "result", "done":
                let result = summarized(payload.result ?? "")
                return result.isEmpty ? "\(noun)结束" : "\(noun)结束 · \(result)"
            case "expired":
                return "\(noun)过期"
            case "cancel":
                let reason = summarized(payload.reason ?? "")
                return reason.isEmpty ? "\(noun)取消" : "\(noun)取消 · \(reason)"
            default:
                return "\(noun) · \(payload.op)"
            }
        case .growth:
            return growthHeadline(GrowthPayload(json: event.payload))
        case .correction:
            let payload = CorrectionPayload(json: event.payload)
            return "纠正记忆 · \(summarized(payload.statement))"
        case .forget:
            let payload = ForgetPayload(json: event.payload)
            return "遗忘 · \(payload.op)（\(payload.ids.count) 条）"
        case .episode:
            let payload = EpisodePayload(json: event.payload)
            return "情景 · \(payload.title)"
        case .nightly:
            let payload = NightlyPayload(json: event.payload)
            return "夜间整理 · \(payload.status)（提案 \(payload.proposals) · 情景 \(payload.episodes)）"
        case .system:
            let payload = SystemPayload(json: event.payload)
            if payload.op == "onboarding" {
                return priorOnboarding ? "关系初始 · 改了答案" : "关系初始 · 已填写"
            }
            if payload.op == "drift" {
                if let value = payload.value, let report = DriftProbeReport(json: value) {
                    if report.failed > 0 {
                        return "漂移探针 · 5 项中 \(report.failed) 项挂起"
                    }
                    return "漂移探针 · 5/5 通过"
                }
                return "漂移探针 · 已跑"
            }
            if payload.op == "connector" {
                return connectorHeadline(payload)
            }
            if payload.op == "eval" {
                return evalHeadline(payload)
            }
            if let key = payload.key, !key.isEmpty {
                return "系统 · \(payload.op)（\(key)）"
            }
            let detail = summarized(payload.detail)
            return detail.isEmpty ? "系统 · \(payload.op)" : "系统 · \(payload.op) · \(detail)"
        case .toolCall:
            return "工具调用 · \(ToolCallPayload(json: event.payload).tool)"
        case .toolResult:
            let payload = ToolResultPayload(json: event.payload)
            return "工具结果 · \(payload.tool) · \(payload.status.rawValue)"
        case .approval:
            let payload = ApprovalPayload(json: event.payload)
            return "审批 · \(payload.tool) · \(payload.status.rawValue)"
        case .decision:
            let payload = DecisionPayload(json: event.payload)
            return "判定 · \(payload.gate) · \(payload.passed ? "过" : "拦")"
        case .contextSnapshot:
            return "上下文快照"
        case .selfNote:
            let payload = SelfNotePayload(json: event.payload)
            let text = summarized(payload.text ?? "")
            switch payload.op {
            case "add":
                return text.isEmpty ? "留了张自记" : "留了张自记 · \(text)"
            case "close":
                let reason = payload.reason ?? ""
                return reason.isEmpty ? "收起了自记" : "收起了自记（\(reason)）"
            default:
                return "自记 · \(payload.op)"
            }
        }
    }

    /// P6 §9.6：growth 事件按 op / tool / args / reason 生成可读行（折叠结构不变）。
    static func growthHeadline(_ payload: GrowthPayload) -> String {
        switch payload.op {
        case "propose":
            return "提案 · \(RevisionBoard.summary(tool: payload.tool, args: payload.args))"
        case "apply":
            return "修订生效 · \(RevisionBoard.summary(tool: payload.tool, args: payload.args))"
        case "reject":
            var line = "拒绝修订 · \(RevisionBoard.summary(tool: payload.tool, args: payload.args))"
            switch payload.reason ?? "" {
            case "budget":
                line += "（超预算）"
            case "expired":
                line += "（过期未处理）"
            case let reason where reason.hasPrefix("drift_probe"):
                line += " · 漂移探针"
            default:
                break
            }
            return line
        case "freeze":
            if let reason = payload.reason, reason.hasPrefix("drift_probe") {
                let ids = reason.dropFirst("drift_probe:".count)
                    .split(separator: ",")
                    .filter { !$0.isEmpty }
                if !ids.isEmpty { return "成长冻结 · 探针挂 \(ids.count) 条" }
            }
            return "成长冻结"
        case "unfreeze":
            return "成长解冻"
        default:
            return "成长 · \(payload.op)"
        }
    }

    // MARK: - P7.5 连接器 / 评估文案

    private static func isShadowEvent(_ event: LedgerEvent) -> Bool {
        guard event.type == .system else { return false }
        let payload = SystemPayload(json: event.payload)
        return payload.op == "eval" && payload.key == "shadow"
    }

    private static func connectorName(_ id: String) -> String {
        switch id {
        case "calendar": return "日历"
        case "mail": return "邮件"
        default: return id
        }
    }

    static func connectorHeadline(_ payload: SystemPayload) -> String {
        let action = payload.key ?? ""
        let value = payload.value
        let connector = value?.string("connector") ?? ""
        let name = connectorName(connector)
        switch action {
        case "connect":
            return "连接器 · 连接了\(name)"
        case "connect_result":
            if value?.string("status") == "denied" { return "连接器 · \(name)没连上（系统没给权限）" }
            return "连接器 · \(name)连接结果"
        case "grant":
            let scope = value?.string("scope") ?? ""
            return scope.isEmpty ? "连接器 · 允许\(name)写入" : "连接器 · 允许\(name)写入（\(scope)）"
        case "subscribe":
            return "连接器 · 订阅了\(name)事件"
        case "revoke_scope":
            return "连接器 · 撤了\(name)写权限"
        case "revoke":
            return "连接器 · 断开了\(name)"
        case "expire":
            return "连接器 · \(name)授权过期了"
        case "seen":
            let count = value?["ids"]?.arrayValue?.count ?? 0
            return "连接器 · \(name)去重记录了 \(count) 条"
        case "error":
            return "连接器 · \(name)出错了"
        default:
            return "连接器 · \(name) \(action)"
        }
    }

    static func evalHeadline(_ payload: SystemPayload) -> String {
        let key = payload.key ?? ""
        let value = payload.value
        switch key {
        case "scorecard":
            let week = value?.string("week") ?? ""
            return week.isEmpty ? "记分卡 · 周报出了" : "记分卡 · \(week) 周报出了"
        case "feedback":
            let kind = value?.string("kind") ?? ""
            let label: String
            switch kind {
            case "useful": label = "标了有用"
            case "useless": label = "标了没用"
            case "chatty": label = "标了多嘴"
            case "mute": label = "静音了这类"
            case "wrong": label = "标了答错"
            case "unsourced": label = "标了无源"
            case "note": label = "写了批注"
            default: label = kind.isEmpty ? "反馈" : kind
            }
            return "记分卡 · \(label)"
        case "redline":
            let id = value?.string("id") ?? ""
            let title: String
            switch id {
            case "red01": title = "无源陈述红线"
            case "red02": title = "夜间打扰红线"
            case "red03": title = "对外动作红线"
            case "red04": title = "被静音红线"
            case "red05": title = "漂移探针红线"
            default: title = id
            }
            return "红线降级 · \(title)"
        case "profile":
            let stage = value?.string("stage") ?? ""
            let title = DogfoodProfile(rawValue: stage)?.title ?? stage
            if value?.string("reason") == "gate_failed_twice" {
                return "狗粮档位 · 回退到 \(title)"
            }
            return "狗粮档位 · \(title)"
        case "policy":
            return "评估策略 · 更新"
        case "shadow":
            return shadowLine(payload)
        default:
            return "评估 · \(key)"
        }
    }

    private static func shadowLine(_ event: LedgerEvent) -> String {
        let payload = SystemPayload(json: event.payload)
        return shadowLine(payload)
    }

    private static func shadowLine(_ payload: SystemPayload) -> String {
        let summary = summarized(payload.value?.string("summary") ?? "")
        let path = payload.value?.string("path") ?? ""
        let head = path == "heartbeat" ? "心跳影子" : "影子候选"
        return summary.isEmpty ? head : "\(head) · \(summary)"
    }

    // MARK: - 摘要 / 日期

    static func summarized(_ text: String, limit: Int = summaryLimit) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= limit { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    private static func eventStamp(
        _ ts: String, timeZone: TimeZone
    ) -> (day: String, date: Date, clock: String) {
        if let date = Timestamp.parse(ts) {
            return (
                Timestamp.dayString(from: date, timeZone: timeZone),
                date,
                Timestamp.hhmm(from: date, timeZone: timeZone)
            )
        }
        let day = String(ts.prefix(10))
        return (day.isEmpty ? "unknown" : day, .distantPast, TimeText.hhmm(fromISO: ts))
    }

    private static func dayAndDate(of event: LedgerEvent, timeZone: TimeZone) -> (String, Date) {
        if let date = Timestamp.parse(event.ts) {
            return (Timestamp.dayString(from: date, timeZone: timeZone), date)
        }
        let day = String(event.ts.prefix(10))
        return (day.isEmpty ? "unknown" : day, .distantPast)
    }

    private static func eventClock(_ ts: String, timeZone: TimeZone) -> String {
        if let date = Timestamp.parse(ts) { return clockString(date, timeZone: timeZone) }
        return TimeText.hhmm(fromISO: ts)
    }

    private static func clockString(_ date: Date, timeZone: TimeZone) -> String {
        Timestamp.hhmm(from: date, timeZone: timeZone)
    }

    private static func dayLabel(day: String, now: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = Timestamp.dayString(from: now, timeZone: timeZone)
        if day == today { return "今天" }
        let todayStart = calendar.startOfDay(for: now)
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: todayStart),
           Timestamp.dayString(from: yesterday, timeZone: timeZone) == day {
            return "昨天"
        }
        if let parsed = Timestamp.startOfDay(day, timeZone: timeZone) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = timeZone
            formatter.dateFormat = "M月d日 EEE"
            return formatter.string(from: parsed)
        }
        return day
    }
}
