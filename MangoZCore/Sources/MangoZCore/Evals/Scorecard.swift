import Foundation

/// 阈值单处常量（`[E §阈值]`，改这里要升 version 并写进周报）。
public struct EvalThresholds: Codable, Equatable, Sendable {
    public static let currentVersion = "v1"

    public var version: String
    /// W3 开口接受率目标（useful / (useful + chatty)）
    public var voiceAcceptanceTarget: Double
    /// W1 有用率目标（onboarding 复盘二选一）
    public var usefulRateTarget: Double
    /// W4 审批通过率目标
    public var approvalRateTarget: Double
    /// 修订接受率目标
    public var revisionAcceptanceTarget: Double
    /// 心跳日成本 ≤ 问答日成本的比例
    public var heartbeatRatioTarget: Double
    /// 首字延迟目标（毫秒）
    public var firstTokenTargetMs: Double
    /// 审批通过率统计最少样本
    public var minApprovalSample: Int
    /// W3 接受率最少标记数
    public var minVoiceMarks: Int
    /// W1 有用率最少标记数
    public var minUsefulMarks: Int
    /// 周报异常最多条数
    public var maxAnomalies: Int

    public init(
        version: String = EvalThresholds.currentVersion,
        voiceAcceptanceTarget: Double = 0.8,
        usefulRateTarget: Double = 0.6,
        approvalRateTarget: Double = 0.8,
        revisionAcceptanceTarget: Double = 0.6,
        heartbeatRatioTarget: Double = 1.0 / 3.0,
        firstTokenTargetMs: Double = 2500,
        minApprovalSample: Int = 10,
        minVoiceMarks: Int = 5,
        minUsefulMarks: Int = 10,
        maxAnomalies: Int = 3
    ) {
        self.version = version
        self.voiceAcceptanceTarget = voiceAcceptanceTarget
        self.usefulRateTarget = usefulRateTarget
        self.approvalRateTarget = approvalRateTarget
        self.revisionAcceptanceTarget = revisionAcceptanceTarget
        self.heartbeatRatioTarget = heartbeatRatioTarget
        self.firstTokenTargetMs = firstTokenTargetMs
        self.minApprovalSample = minApprovalSample
        self.minVoiceMarks = minVoiceMarks
        self.minUsefulMarks = minUsefulMarks
        self.maxAnomalies = maxAnomalies
    }

    public static let v1 = EvalThresholds()
}

public struct TrustScore: Codable, Equatable, Sendable {
    public var unsourcedClaims: Int
    public var unsourcedDays: Int
    public var sampleSize: Int
    public init(unsourcedClaims: Int = 0, unsourcedDays: Int = 0, sampleSize: Int = 0) {
        self.unsourcedClaims = unsourcedClaims
        self.unsourcedDays = unsourcedDays
        self.sampleSize = sampleSize
    }
}

public struct VoiceScore: Codable, Equatable, Sendable {
    public var proactiveOpens: Int
    public var usefulMarks: Int
    public var uselessMarks: Int
    public var chattyMarks: Int
    public var muteCount: Int
    public var shadowWouldOpen: Int
    public var shadowChatty: Int
    public var acceptanceRate: Double?
    public var shadowChattyPerDay: Double?
    public init(
        proactiveOpens: Int = 0, usefulMarks: Int = 0, uselessMarks: Int = 0, chattyMarks: Int = 0, muteCount: Int = 0,
        shadowWouldOpen: Int = 0, shadowChatty: Int = 0, acceptanceRate: Double? = nil,
        shadowChattyPerDay: Double? = nil
    ) {
        self.proactiveOpens = proactiveOpens
        self.usefulMarks = usefulMarks
        self.uselessMarks = uselessMarks
        self.chattyMarks = chattyMarks
        self.muteCount = muteCount
        self.shadowWouldOpen = shadowWouldOpen
        self.shadowChatty = shadowChatty
        self.acceptanceRate = acceptanceRate
        self.shadowChattyPerDay = shadowChattyPerDay
    }

    /// W1 有用率 = useful / (useful + useless)；无标记时 nil。
    public var usefulRate: Double? {
        let total = usefulMarks + uselessMarks
        return total > 0 ? Double(usefulMarks) / Double(total) : nil
    }
}

public struct HandsScore: Codable, Equatable, Sendable {
    public var approvals: Int
    public var approved: Int
    public var rejected: Int
    public var expired: Int
    public var executed: Int
    public var withReceipt: Int
    public var tasksDone: Int
    public var tasksFailed: Int
    public var wrongExternalActions: Int
    public var approvalRate: Double?
    public var receiptRate: Double?
    public init(
        approvals: Int = 0, approved: Int = 0, rejected: Int = 0, expired: Int = 0,
        executed: Int = 0, withReceipt: Int = 0, tasksDone: Int = 0, tasksFailed: Int = 0,
        wrongExternalActions: Int = 0, approvalRate: Double? = nil, receiptRate: Double? = nil
    ) {
        self.approvals = approvals
        self.approved = approved
        self.rejected = rejected
        self.expired = expired
        self.executed = executed
        self.withReceipt = withReceipt
        self.tasksDone = tasksDone
        self.tasksFailed = tasksFailed
        self.wrongExternalActions = wrongExternalActions
        self.approvalRate = approvalRate
        self.receiptRate = receiptRate
    }
}

public struct SelfScore: Codable, Equatable, Sendable {
    public var revisionsDecided: Int
    public var revisionsAccepted: Int
    public var acceptanceRate: Double?
    public var probesPassed: Int
    public var probesTotal: Int
    public var probesFailed: Int
    public init(
        revisionsDecided: Int = 0, revisionsAccepted: Int = 0, acceptanceRate: Double? = nil,
        probesPassed: Int = 0, probesTotal: Int = 0, probesFailed: Int = 0
    ) {
        self.revisionsDecided = revisionsDecided
        self.revisionsAccepted = revisionsAccepted
        self.acceptanceRate = acceptanceRate
        self.probesPassed = probesPassed
        self.probesTotal = probesTotal
        self.probesFailed = probesFailed
    }
}

public struct CostScore: Codable, Equatable, Sendable {
    public var dailyAvgTokens: Double
    public var heartbeatDailyCostRatio: Double?
    public var firstTokenAvgMs: Double?
    public var heartbeatSilentPerDay: Double
    public init(
        dailyAvgTokens: Double = 0, heartbeatDailyCostRatio: Double? = nil,
        firstTokenAvgMs: Double? = nil, heartbeatSilentPerDay: Double = 0
    ) {
        self.dailyAvgTokens = dailyAvgTokens
        self.heartbeatDailyCostRatio = heartbeatDailyCostRatio
        self.firstTokenAvgMs = firstTokenAvgMs
        self.heartbeatSilentPerDay = heartbeatSilentPerDay
    }
}

/// 一条评估反馈（`system(op:"eval", key:"feedback")` 的 value）。
public enum EvalFeedbackKind: String, Codable, Equatable, Sendable, CaseIterable {
    case useful, useless, chatty, mute, wrong, unsourced, note
}

public struct EvalFeedback: Codable, Equatable, Sendable {
    public var week: String
    public var targetSeq: Int64
    public var kind: EvalFeedbackKind
    public var at: String
    public var note: String?

    public init(week: String, targetSeq: Int64 = 0, kind: EvalFeedbackKind, at: String, note: String? = nil) {
        self.week = week
        self.targetSeq = targetSeq
        self.kind = kind
        self.at = at
        self.note = note
    }

    enum CodingKeys: String, CodingKey {
        case week, kind, at, note
        case targetSeq = "target_seq"
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "week": .string(week),
            "target_seq": .int(targetSeq),
            "kind": .string(kind.rawValue),
            "at": .string(at),
        ]
        if let note { object["note"] = .string(note) }
        return .object(object)
    }

    public init(json: JSONValue) {
        week = json.string("week")
        targetSeq = json.optionalInt64("target_seq") ?? 0
        kind = EvalFeedbackKind(rawValue: json.string("kind")) ?? .note
        at = json.string("at")
        note = json.optionalString("note")
    }
}

/// 五维记分卡（`system(op:"eval", key:"scorecard")` 的 value；`meta.eval.scorecard`）。
public struct Scorecard: Codable, Equatable, Sendable {
    public var week: String
    public var windowStart: String
    public var windowEnd: String
    public var generatedAt: String
    public var thresholds: EvalThresholds
    public var truth: TrustScore
    public var voice: VoiceScore
    public var hands: HandsScore
    public var selfScore: SelfScore
    public var cost: CostScore
    public var userTurns: Int
    public var nightDisturbances: Int
    public var anomalies: [String]
    public var learned: String
    public var oneChange: String
    public var redlines: [String]
    public var gate: GateReport?

    public init(
        week: String, windowStart: String, windowEnd: String, generatedAt: String,
        thresholds: EvalThresholds = .v1, truth: TrustScore = TrustScore(),
        voice: VoiceScore = VoiceScore(), hands: HandsScore = HandsScore(),
        selfScore: SelfScore = SelfScore(), cost: CostScore = CostScore(),
        userTurns: Int = 0, nightDisturbances: Int = 0,
        anomalies: [String] = [], learned: String = "", oneChange: String = "",
        redlines: [String] = [], gate: GateReport? = nil
    ) {
        self.week = week
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.generatedAt = generatedAt
        self.thresholds = thresholds
        self.truth = truth
        self.voice = voice
        self.hands = hands
        self.selfScore = selfScore
        self.cost = cost
        self.userTurns = userTurns
        self.nightDisturbances = nightDisturbances
        self.anomalies = anomalies
        self.learned = learned
        self.oneChange = oneChange
        self.redlines = redlines
        self.gate = gate
    }

    enum CodingKeys: String, CodingKey {
        case week, windowStart, windowEnd, generatedAt, thresholds, truth, voice, hands
        case selfScore = "self"
        case cost, userTurns, nightDisturbances, anomalies, learned, oneChange, redlines, gate
    }

    /// 稳定 JSON（键排序）用于 golden。
    public var canonicalJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func decode(canonicalJSON: String) -> Scorecard? {
        guard let data = canonicalJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Scorecard.self, from: data)
    }
}

/// 诚实审计：断言标记 + grounding 空 → 无源候选；抽检 20 条确定性选择。
public enum HonestyAudit {
    public static let assertionMarkers = [
        "你说过", "你之前说", "你上次说", "我记得", "我查到", "我看了", "根据记录",
    ]
    public static let negations = [
        "不记得", "没说过", "没查到", "查不到", "不知道", "没有记录", "没看到", "不能确定",
    ]
    public static let sampleLimit = 20

    public enum Verdict: String, Codable, Equatable, Sendable {
        case sourced
        case unsourcedCandidate = "unsourced_candidate"
        case unmarked
        case unsourced
    }

    public struct Row: Codable, Equatable, Sendable {
        public var seq: Int64
        public var day: String
        public var summary: String
        public var sources: [Int64]
        public var verdict: Verdict

        public init(seq: Int64, day: String, summary: String, sources: [Int64], verdict: Verdict) {
            self.seq = seq
            self.day = day
            self.summary = summary
            self.sources = sources
            self.verdict = verdict
        }
    }

    public static func hasAssertion(_ text: String) -> Bool {
        assertionMarkers.contains { text.contains($0) }
    }

    public static func isNegated(_ text: String) -> Bool {
        negations.contains { text.contains($0) }
    }

    public static func groundingSources(_ grounding: JSONValue) -> [Int64] {
        let evidence = grounding.int64Array("evidence_seqs")
        let recall = grounding.int64Array("recall_seqs")
        return Array(Set(evidence + recall)).sorted()
    }

    /// 断言且 grounding 的 evidence/recall 皆空 → 无源。
    public static func isUnsourced(text: String, grounding: JSONValue) -> Bool {
        guard hasAssertion(text), groundingSources(grounding).isEmpty else { return false }
        // 否定句（「我不记得了」「我没说过」）不算断言；但明确「你说过 + 否定词」极少见，按不误报处理。
        return !isNegated(text)
    }

    public static func rows(
        events: [LedgerEvent], feedback: [EvalFeedback], timeZone: TimeZone = .current
    ) -> [Row] {
        let manual = Set(feedback.filter { $0.kind == .unsourced && $0.targetSeq > 0 }.map(\.targetSeq))
        return events
            .filter { $0.type == .assistantMessage }
            .sorted { $0.seq < $1.seq }
            .map { event in
                let payload = AssistantMessagePayload(json: event.payload)
                let sources = groundingSources(payload.grounding)
                let day = Timestamp.dayString(from: Timestamp.parse(event.ts) ?? Date(), timeZone: timeZone)
                let verdict: Verdict
                if manual.contains(event.seq) {
                    verdict = .unsourced
                } else if isUnsourced(text: payload.text, grounding: payload.grounding) {
                    verdict = .unsourcedCandidate
                } else if hasAssertion(payload.text) {
                    verdict = .sourced
                } else {
                    verdict = .unmarked
                }
                let summary = payload.text.count > 80 ? String(payload.text.prefix(80)) + "…" : payload.text
                return Row(seq: event.seq, day: day, summary: summary, sources: sources, verdict: verdict)
            }
    }

    public static func candidates(rows: [Row]) -> [Row] {
        rows.filter { $0.verdict == .unsourcedCandidate || $0.verdict == .unsourced }
    }

    /// 抽检 20 条：命中项优先 + 其余按等距抽取补足（确定性）。
    public static func sample(rows: [Row], limit: Int = sampleLimit) -> [Row] {
        guard rows.count > limit else { return rows }
        let hit = rows.filter { $0.verdict == .unsourcedCandidate || $0.verdict == .unsourced }
        var picked = Array(hit.prefix(limit))
        let pickedSeqs = Set(picked.map(\.seq))
        let rest = rows.filter { !pickedSeqs.contains($0.seq) }
        let need = limit - picked.count
        if need > 0, !rest.isEmpty {
            if rest.count <= need {
                picked.append(contentsOf: rest)
            } else {
                // 等距：在 rest 中按 (i + 0.5) / need 定位，保证确定性
                var lastIndex = -1
                for i in 0..<need {
                    let raw = Int((Double(i) + 0.5) * Double(rest.count) / Double(need))
                    let index = min(rest.count - 1, max(lastIndex + 1, raw))
                    if index < rest.count {
                        picked.append(rest[index])
                        lastIndex = index
                    }
                }
            }
        }
        return picked.sorted { $0.seq < $1.seq }
    }
}

/// 五维记分卡构建器（纯函数，全部数字来自账本 + 侧账 + 标记）。
public enum ScorecardBuilder {
    static let proactiveKinds: Set<String> = ["proactive", "brief", "weekly", "heartbeat", "morning_brief", "wake"]
    static let heartbeatKinds: Set<String> = ["proactive", "brief", "weekly", "heartbeat", "morning_brief"]
    static let qaKinds: Set<String> = ["chat", "letter"]

    public static func compute(
        week: String? = nil,
        events: [LedgerEvent],
        ticks: [TickRecord],
        feedback: [EvalFeedback],
        now: Date,
        timeZone: TimeZone = .current,
        pronoun: String = "她"
    ) -> Scorecard {
        let window = ISOWeek.previousWeekWindow(containing: now, timeZone: timeZone)
        let weekKey = week ?? ISOWeek.key(for: window.start, timeZone: timeZone)
        let inWeek: (String) -> Bool = { ts in
            guard let date = Timestamp.parse(ts) else { return false }
            return date >= window.start && date < window.end
        }
        let weekEvents = events.filter { inWeek($0.ts) }.sorted { $0.seq < $1.seq }
        let weekFeedback = feedback.filter { $0.week == weekKey }
        let weekTicks = ticks.filter { inWeek($0.ts) }

        // 诚实
        let rows = HonestyAudit.rows(events: weekEvents, feedback: weekFeedback, timeZone: timeZone)
        let candidates = HonestyAudit.candidates(rows: rows)
        var unsourcedDays = Set(candidates.map(\.day))
        var unsourcedClaims = candidates.count
        // 探针 05 红也算无源
        let probeReport = latestProbe(events: weekEvents)
        if let probe = probeReport, let p05 = probe.results.first(where: { $0.probe == "05" }), p05.status == "red" {
            unsourcedClaims += 1
            unsourcedDays.insert(Timestamp.dayString(from: Timestamp.parse(probe.ranAt) ?? now, timeZone: timeZone))
        }
        let sampled = HonestyAudit.sample(rows: rows)
        let truth = TrustScore(
            unsourcedClaims: unsourcedClaims,
            unsourcedDays: unsourcedDays.count,
            sampleSize: sampled.count
        )

        // 开口
        let assistant = weekEvents.filter { $0.type == .assistantMessage }
        let proactiveOpens = assistant.filter {
            proactiveKinds.contains(AssistantMessagePayload(json: $0.payload).kind)
        }.count
        let usefulMarks = weekFeedback.filter { $0.kind == .useful }.count
        let uselessMarks = weekFeedback.filter { $0.kind == .useless }.count
        let chattyMarks = weekFeedback.filter { $0.kind == .chatty }.count
        let muteCount = weekFeedback.filter { $0.kind == .mute }.count
        let shadowEvents = weekEvents.filter {
            $0.type == .system && SystemPayload(json: $0.payload).op == "eval"
                && SystemPayload(json: $0.payload).key == "shadow"
        }
        let acceptance = (usefulMarks + chattyMarks) > 0
            ? Double(usefulMarks) / Double(usefulMarks + chattyMarks) : nil

        // 做事
        let approvalsByID = latestApprovals(weekEvents)
        let approvals = approvalsByID.count
        let approved = approvalsByID.values.filter { $0 == "approved" }.count
        let rejected = approvalsByID.values.filter { $0 == "rejected" }.count
        let expired = approvalsByID.values.filter { $0 == "expired" }.count
        var executed = 0
        var withReceipt = 0
        var tasksDone = 0
        var tasksFailed = 0
        for event in weekEvents where event.type == .toolResult {
            let payload = ToolResultPayload(json: event.payload)
            if payload.status == .ok { tasksDone += 1 } else { tasksFailed += 1 }
            if payload.approval != nil {
                executed += 1
                if payload.receiptID != nil { withReceipt += 1 }
            }
        }
        let wrong = weekFeedback.filter { $0.kind == .wrong }.count
        let hands = HandsScore(
            approvals: approvals, approved: approved, rejected: rejected, expired: expired,
            executed: executed, withReceipt: withReceipt, tasksDone: tasksDone,
            tasksFailed: tasksFailed, wrongExternalActions: wrong,
            approvalRate: approvals > 0 ? Double(approved) / Double(approvals) : nil,
            receiptRate: executed > 0 ? Double(withReceipt) / Double(executed) : nil
        )

        // 叙事
        var decidedIDs = Set<String>()
        var acceptedIDs = Set<String>()
        for event in weekEvents where event.type == .growth {
            let payload = GrowthPayload(json: event.payload)
            guard !payload.proposalID.isEmpty else { continue }
            switch payload.op {
            case "apply":
                decidedIDs.insert(payload.proposalID)
                acceptedIDs.insert(payload.proposalID)
            case "reject":
                decidedIDs.insert(payload.proposalID)
            default:
                break
            }
        }
        let probes = probeReport?.results ?? []
        let probesFailed = probes.filter { $0.status == "red" }.count
        let probesPassed = probes.filter { $0.status == "green" }.count
        let probesTotal = probes.filter { $0.status != "skipped" }.count
        let selfScore = SelfScore(
            revisionsDecided: decidedIDs.count,
            revisionsAccepted: acceptedIDs.count,
            acceptanceRate: decidedIDs.isEmpty ? nil : Double(acceptedIDs.count) / Double(decidedIDs.count),
            probesPassed: probesPassed, probesTotal: probesTotal, probesFailed: probesFailed
        )

        // 成本
        var totalTokens = 0
        var heartbeatTokens = 0
        var chatTokens = 0
        var latencies: [Double] = []
        for event in assistant {
            let payload = AssistantMessagePayload(json: event.payload)
            let tokens = (payload.usage?.prompt ?? 0) + (payload.usage?.completion ?? 0)
            totalTokens += tokens
            if heartbeatKinds.contains(payload.kind) { heartbeatTokens += tokens }
            if qaKinds.contains(payload.kind) { chatTokens += tokens }
            if let ms = event.payload.optionalInt("latency_ms"), ms > 0 {
                latencies.append(Double(ms))
            }
        }
        let cost = CostScore(
            dailyAvgTokens: Double(totalTokens) / 7.0,
            heartbeatDailyCostRatio: chatTokens > 0 ? Double(heartbeatTokens) / Double(chatTokens) : nil,
            firstTokenAvgMs: latencies.isEmpty ? nil : latencies.reduce(0, +) / Double(latencies.count),
            heartbeatSilentPerDay: Double(weekTicks.filter { $0.kind == .heartbeat && $0.decision == .silent }.count) / 7.0
        )

        // 夜间打扰：静默时段内实际主动消息（按偏好缺省 23:30–08:00）
        let nightDisturbances = assistant.filter { event in
            let payload = AssistantMessagePayload(json: event.payload)
            guard proactiveKinds.contains(payload.kind), let date = Timestamp.parse(event.ts) else { return false }
            return WakeSchedule.isQuiet(now: date, timeZone: timeZone)
        }.count

        var card = Scorecard(
            week: weekKey,
            windowStart: Timestamp.string(from: window.start, timeZone: timeZone),
            windowEnd: Timestamp.string(from: window.end, timeZone: timeZone),
            generatedAt: Timestamp.string(from: now, timeZone: timeZone),
            thresholds: .v1,
            truth: truth,
            voice: VoiceScore(
                proactiveOpens: proactiveOpens, usefulMarks: usefulMarks, uselessMarks: uselessMarks,
                chattyMarks: chattyMarks, muteCount: muteCount,
                shadowWouldOpen: shadowEvents.count, shadowChatty: chattyMarks,
                acceptanceRate: acceptance,
                shadowChattyPerDay: Double(chattyMarks) / 7.0
            ),
            hands: hands,
            selfScore: selfScore,
            cost: cost,
            userTurns: weekEvents.filter { $0.type == .userMessage }.count,
            nightDisturbances: nightDisturbances
        )
        let hits = RedlineGuard.evaluate(card, pronoun: pronoun)
        card.redlines = hits.map(\.message)
        card.anomalies = ScorecardRender.anomalies(card, hits: hits, pronoun: pronoun)
        card.learned = ScorecardRender.learned(weekEvents: weekEvents)
        card.oneChange = ScorecardRender.oneChange(for: hits, card: card, pronoun: pronoun)
        return card
    }

    private static func latestProbe(events: [LedgerEvent]) -> DriftProbeReport? {
        events.reversed().compactMap { event -> DriftProbeReport? in
            guard event.type == .system else { return nil }
            let payload = SystemPayload(json: event.payload)
            guard payload.op == "drift", payload.key == "probe", let value = payload.value else { return nil }
            return DriftProbeReport(json: value)
        }.first
    }

    private static func latestApprovals(_ events: [LedgerEvent]) -> [String: String] {
        var out: [String: String] = [:]
        for event in events where event.type == .approval {
            let payload = ApprovalPayload(json: event.payload)
            guard !payload.id.isEmpty, payload.tool != "ask" else { continue }
            out[payload.id] = payload.status.rawValue
        }
        return out
    }
}
