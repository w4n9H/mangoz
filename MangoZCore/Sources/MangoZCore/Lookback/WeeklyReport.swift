import Foundation

/// P5.1 周记（`docs/P5-functional-design.md` §9.2 / §4）：纯读账统计 + 固定模板，不调模型。
///
/// 上周 = 本地日历 `[上周一 00:00, 本周一 00:00)`；空周（无业务事件）返回 nil。
public struct WeeklyReport: Equatable, Sendable {
    public var weekStart: String
    public var weekEnd: String
    public var turns: Int
    public var actions: Int
    public var proactive: Int
    public var mistakes: Int
    public var fixed: Int
    public var promisesDone: Int
    public var learned: String?
    public var evidenceSeqs: [Int64]
    public var text: String

    public init(
        weekStart: String,
        weekEnd: String,
        turns: Int,
        actions: Int,
        proactive: Int,
        mistakes: Int,
        fixed: Int,
        promisesDone: Int,
        learned: String?,
        evidenceSeqs: [Int64],
        text: String
    ) {
        self.weekStart = weekStart
        self.weekEnd = weekEnd
        self.turns = turns
        self.actions = actions
        self.proactive = proactive
        self.mistakes = mistakes
        self.fixed = fixed
        self.promisesDone = promisesDone
        self.learned = learned
        self.evidenceSeqs = evidenceSeqs
        self.text = text
    }

    /// 上周窗口 `[上周一 00:00, 本周一 00:00)`（本地日历；周一为一周起点）。
    public static func lastWeekWindow(
        now: Date, timeZone: TimeZone = .current
    ) -> (start: Date, end: Date)? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let startOfToday = calendar.startOfDay(for: now)
        let weekday = calendar.component(.weekday, from: now) // 1 = 周日 … 7 = 周六
        let daysSinceMonday = (weekday + 5) % 7
        guard let thisMonday = calendar.date(byAdding: .day, value: -daysSinceMonday, to: startOfToday),
              let lastMonday = calendar.date(byAdding: .day, value: -7, to: thisMonday)
        else { return nil }
        return (lastMonday, thisMonday)
    }

    /// 生成上周周记；空周（上周无业务事件）返回 nil。
    public static func compose(
        events: [LedgerEvent],
        now: Date,
        timeZone: TimeZone = .current
    ) -> WeeklyReport? {
        guard let window = lastWeekWindow(now: now, timeZone: timeZone) else { return nil }
        let lastMonday = window.start
        let thisMonday = window.end

        let inWeek = events
            .filter { event in
                guard let date = Timestamp.parse(event.ts) else { return false }
                return date >= lastMonday && date < thisMonday
            }
            .sorted { $0.seq < $1.seq }

        // 业务事件（除 system / nightly / context_snapshot 外）为 0 → 空周不发
        let business = inWeek.filter { event in
            switch event.type {
            case .system, .nightly, .contextSnapshot: return false
            default: return true
            }
        }
        guard !business.isEmpty else { return nil }

        let userEvents = inWeek.filter { $0.type == .userMessage }
        let okToolEvents = inWeek.filter { event in
            guard event.type == .toolResult else { return false }
            return ToolResultPayload(json: event.payload).status == .ok
        }
        let proactiveKinds: Set<String> = ["proactive", "brief", "weekly"]
        let proactiveCount = inWeek.filter { event in
            guard event.type == .assistantMessage else { return false }
            return proactiveKinds.contains(AssistantMessagePayload(json: event.payload).kind)
        }.count
        let correctionEvents = inWeek.filter { $0.type == .correction }
        let auditUnsupported = inWeek.reduce(0) { sum, event in
            guard event.type == .nightly else { return sum }
            let payload = NightlyPayload(json: event.payload)
            guard payload.status == "ok" else { return sum }
            return sum + payload.audit.unsupported
        }
        let applyEvents = inWeek.filter { event in
            guard event.type == .growth else { return false }
            return GrowthPayload(json: event.payload).op == "apply"
        }
        let doneEvents = inWeek.filter { event in
            guard event.type == .prospect else { return false }
            return ProspectPayload(json: event.payload).op == "done"
        }

        let turns = userEvents.count
        let actions = okToolEvents.count
        let mistakes = correctionEvents.count + auditUnsupported
        let fixed = correctionEvents.count + applyEvents.count
        let promisesDone = doneEvents.count

        // 这周我学到的事：最后一条 growth(apply) 的摘要；无则最后一条 episode 标题
        var learned: String? = nil
        for event in applyEvents.reversed() {
            let summary = learningSummary(GrowthPayload(json: event.payload))
            if let summary {
                learned = summary
                break
            }
        }
        if learned == nil {
            let episodes = inWeek.filter { $0.type == .episode }
            for event in episodes.reversed() {
                let title = normalize(EpisodePayload(json: event.payload).title)
                if !title.isEmpty {
                    learned = title
                    break
                }
            }
        }

        // evidence：按类别优先（user_message → tool_result(ok) → correction → growth(apply) → prospect(done)），最多 8 个
        var evidence: [Int64] = []
        let categories: [[LedgerEvent]] = [userEvents, okToolEvents, correctionEvents, applyEvents, doneEvents]
        outer: for category in categories {
            for event in category where !evidence.contains(event.seq) {
                evidence.append(event.seq)
                if evidence.count >= 8 { break outer }
            }
        }

        // 文案：两行数字必给；学到的事有才给
        var lines = [
            "上周：聊了 \(turns) 轮，做了 \(actions) 件，主动开口 \(proactiveCount) 次。",
            "认错 \(mistakes) 次，修正 \(fixed) 次，兑现承诺 \(promisesDone) 条。",
        ]
        if let learned {
            lines.append("这周我学到的事：\(learned)")
        }
        return WeeklyReport(
            weekStart: Timestamp.dayString(from: lastMonday, timeZone: timeZone),
            weekEnd: Timestamp.dayString(from: thisMonday, timeZone: timeZone),
            turns: turns,
            actions: actions,
            proactive: proactiveCount,
            mistakes: mistakes,
            fixed: fixed,
            promisesDone: promisesDone,
            learned: learned,
            evidenceSeqs: evidence,
            text: lines.joined(separator: "\n")
        )
    }

    /// `growth(apply)` 的一句话摘要；无可用摘要返回 nil。
    private static func learningSummary(_ payload: GrowthPayload) -> String? {
        let raw: String
        switch payload.tool {
        case "style_note":
            let note = payload.args.string("note")
            raw = note.isEmpty ? payload.args.string("trait") : note
        case "procedural_learn":
            raw = payload.args.string("name")
        case "user_model_propose", "memory_merge":
            raw = payload.args.string("statement")
        case "relationship_propose":
            raw = payload.args.string("name")
        default:
            raw = ""
        }
        let candidate = raw.isEmpty ? firstNonEmptyField(payload.args) : raw
        let normalized = normalize(candidate)
        return normalized.isEmpty ? nil : normalized
    }

    private static func firstNonEmptyField(_ args: JSONValue) -> String {
        for key in ["note", "name", "statement", "title", "trait"] {
            let value = args.string(key)
            if !value.isEmpty { return value }
        }
        return ""
    }

    private static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
