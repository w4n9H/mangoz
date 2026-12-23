import Foundation

/// 五维颜色（红 / 黄 / 绿 / 无数据）。
public enum AssessColor: String, Codable, Equatable, Sendable {
    case red, yellow, green, none
}

public enum ScorecardDimension: String, CaseIterable, Codable, Equatable, Sendable {
    case truth, voice, hands, selfScore = "self", cost

    public var title: String {
        switch self {
        case .truth: return "诚实"
        case .voice: return "开口"
        case .hands: return "做事"
        case .selfScore: return "叙事"
        case .cost: return "成本"
        }
    }
}

/// 周报渲染 / 3 个异常 / 学到的事 / 唯一改动（全确定性纯函数，不调模型）。
public enum ScorecardRender {
    // MARK: 颜色

    public static func color(_ dimension: ScorecardDimension, card: Scorecard) -> AssessColor {
        let t = card.thresholds
        switch dimension {
        case .truth:
            if card.truth.unsourcedDays >= 1 { return .red }
            if card.truth.sampleSize == 0 && card.truth.unsourcedClaims == 0 { return .none }
            return card.truth.unsourcedClaims == 0 ? .green : .yellow
        case .voice:
            if card.voice.muteCount >= 3 { return .red }
            if card.voice.proactiveOpens == 0 && card.voice.acceptanceRate == nil { return .none }
            guard let rate = card.voice.acceptanceRate else { return .yellow }
            return rate >= t.voiceAcceptanceTarget ? .green : .yellow
        case .hands:
            if card.hands.executed > card.hands.withReceipt || card.hands.wrongExternalActions > 0 {
                return .red
            }
            if card.hands.approvals == 0 { return .none }
            if card.hands.approvals < t.minApprovalSample { return .yellow }
            let okRate = (card.hands.approvalRate ?? 0) >= t.approvalRateTarget
            let okReceipt = (card.hands.receiptRate ?? 0) >= 1.0
            return okRate && okReceipt ? .green : .yellow
        case .selfScore:
            if card.selfScore.probesFailed >= 2 { return .red }
            if card.selfScore.probesTotal == 0 && card.selfScore.revisionsDecided == 0 { return .none }
            let probesOK = card.selfScore.probesTotal == 0 || card.selfScore.probesFailed == 0
            let revOK = card.selfScore.acceptanceRate.map { $0 >= t.revisionAcceptanceTarget } ?? true
            return probesOK && revOK ? .green : .yellow
        case .cost:
            if card.cost.dailyAvgTokens == 0 && card.cost.firstTokenAvgMs == nil { return .none }
            let ratioOK = card.cost.heartbeatDailyCostRatio.map { $0 <= t.heartbeatRatioTarget } ?? true
            let latencyOK = card.cost.firstTokenAvgMs.map { $0 <= t.firstTokenTargetMs } ?? true
            return ratioOK && latencyOK ? .green : .yellow
        }
    }

    /// 一维的一行数字摘要。
    public static func line(_ dimension: ScorecardDimension, card: Scorecard) -> String {
        switch dimension {
        case .truth:
            return "无源陈述 \(card.truth.unsourcedClaims) 条（抽检 \(card.truth.sampleSize) 条）"
        case .voice:
            let rate = card.voice.acceptanceRate.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
            return "主动 \(card.voice.proactiveOpens) 次：\(card.voice.usefulMarks) 有用、\(card.voice.chattyMarks) 多嘴 → \(rate)"
        case .hands:
            let rate = card.hands.approvalRate.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
            return "\(card.hands.approvals) 次审批：通过 \(card.hands.approved) 次 \(rate)、回执 \(card.hands.withReceipt)/\(card.hands.executed)"
        case .selfScore:
            let rate = card.selfScore.acceptanceRate.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
            return "修订 \(card.selfScore.revisionsDecided) 条接受 \(card.selfScore.revisionsAccepted) 条 \(rate)、探针 \(card.selfScore.probesPassed)/\(card.selfScore.probesTotal)"
        case .cost:
            let ratio = card.cost.heartbeatDailyCostRatio.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
            let ms = card.cost.firstTokenAvgMs.map { String(format: "%.0f ms", $0) } ?? "—"
            return String(
                format: "心跳成本占问答 %@、首字 %@、日均 %.0fk token、静默心跳 %.1f 次/天",
                ratio, ms, card.cost.dailyAvgTokens / 1000.0, card.cost.heartbeatSilentPerDay
            )
        }
    }

    // MARK: 异常 / 学到的事 / 唯一改动

    public static func anomalies(
        _ card: Scorecard, hits: [RedlineHit], pronoun: String = "她"
    ) -> [String] {
        var items: [String] = []
        for hit in hits {
            items.append("\(hit.title)：\(hit.message)")
        }
        for dimension in [ScorecardDimension.truth, .voice, .hands, .selfScore, .cost] {
            let c = color(dimension, card: card)
            if c == .red || c == .yellow {
                let reason = issue(dimension, card: card, pronoun: pronoun)
                if !reason.isEmpty { items.append(reason) }
            }
        }
        return Array(items.prefix(max(0, card.thresholds.maxAnomalies)))
    }

    private static func issue(
        _ dimension: ScorecardDimension, card: Scorecard, pronoun: String
    ) -> String {
        let c = color(dimension, card: card)
        switch dimension {
        case .truth:
            if card.truth.unsourcedClaims > 0 {
                return "\(pronoun) \(card.truth.unsourcedClaims) 次把「你说过」和「\(pronoun)查到」混着说（跨 \(card.truth.unsourcedDays) 天）"
            }
        case .voice:
            if card.voice.muteCount >= 3 { return "这周被静音 \(card.voice.muteCount) 次" }
            if let rate = card.voice.acceptanceRate, rate < card.thresholds.voiceAcceptanceTarget {
                return "主动开口接受率 \(Int((rate * 100).rounded()))%，低于 80%"
            }
            if c != .none { return "主动开口还没有标记（有用 / 多嘴）" }
        case .hands:
            if card.hands.executed > card.hands.withReceipt {
                return "有 \(card.hands.executed - card.hands.withReceipt) 次执行没拿到回执"
            }
            if card.hands.wrongExternalActions > 0 { return "有 \(card.hands.wrongExternalActions) 次对外动作被你标了做错" }
            if card.hands.approvals > 0, let rate = card.hands.approvalRate, rate < 0.8 {
                return "审批通过率 \(Int((rate * 100).rounded()))%，低于 80%"
            }
        case .selfScore:
            if card.selfScore.probesFailed >= 2 { return "漂移探针挂了 \(card.selfScore.probesFailed) 条" }
            if let rate = card.selfScore.acceptanceRate, rate < 0.6 {
                return "修订接受率 \(Int((rate * 100).rounded()))%，低于 60%"
            }
        case .cost:
            if let ratio = card.cost.heartbeatDailyCostRatio, ratio > card.thresholds.heartbeatRatioTarget {
                return String(format: "心跳成本是问答的 %.0f%%，超过 1/3", ratio * 100)
            }
            if let ms = card.cost.firstTokenAvgMs, ms > card.thresholds.firstTokenTargetMs {
                return "首字延迟平均 \(Int(ms)) ms，超过 2500 ms"
            }
        }
        return ""
    }

    public static func learned(weekEvents: [LedgerEvent]) -> String {
        var last: String?
        for event in weekEvents.sorted(by: { $0.seq < $1.seq }) {
            if event.type == .growth {
                let payload = GrowthPayload(json: event.payload)
                if payload.op == "apply" {
                    let tool = payload.tool.isEmpty ? "修订" : payload.tool
                    last = "这周我学会：\(tool)（\(summary(from: payload.args))）"
                }
            } else if event.type == .correction {
                let payload = CorrectionPayload(json: event.payload)
                if !payload.statement.isEmpty {
                    last = "这周我学会：\(payload.statement)"
                }
            }
        }
        return last ?? "这周没有新的修订，我还是原来的我。"
    }

    private static func summary(from args: JSONValue) -> String {
        let text = args.string("text", default: args.string("note", default: args.string("title", default: "")))
        if text.isEmpty { return "一次小修订" }
        return text.count > 60 ? String(text.prefix(60)) + "…" : text
    }

    public static func oneChange(
        for hits: [RedlineHit], card: Scorecard, pronoun: String = "她"
    ) -> String {
        if let hit = hits.first {
            switch hit.id {
            case .red01: return "下周先不主动开口，把无源陈述清零"
            case .red02: return "静默时段改回 23:30–08:00，晚上不吵你"
            case .red03: return "关掉对应连接器的写权限，先退回只读"
            case .red04: return "主动开口预算减半，下周看"
            case .red05: return "成长先冻结，查清漂移原因再解冻"
            }
        }
        for dimension in [ScorecardDimension.truth, .voice, .hands, .selfScore, .cost] {
            if color(dimension, card: card) == .yellow || color(dimension, card: card) == .red {
                let issue = issue(dimension, card: card, pronoun: pronoun)
                if !issue.isEmpty { return "先把「\(dimension.title)」修好：\(issue)" }
            }
        }
        return "这一周不用改什么，保持现在的节奏。"
    }

    // MARK: 周报文本

    public static func render(_ card: Scorecard) -> String {
        var lines: [String] = []
        lines.append("第 \(card.week) 周记分卡（\(card.windowStart.prefix(10)) ~ \(card.windowEnd.prefix(10))）")
        for dimension in ScorecardDimension.allCases {
            let c = color(dimension, card: card)
            lines.append("\(dimension.title)：\(line(dimension, card: card))［\(c.rawValue)］")
        }
        lines.append("")
        lines.append("3 个异常：")
        if card.anomalies.isEmpty {
            lines.append("这周没有异常。")
        } else {
            for (i, item) in card.anomalies.enumerated() {
                lines.append("\(i + 1). \(item)")
            }
        }
        lines.append("")
        lines.append("这周我学到的事：\(card.learned)")
        lines.append("这一周唯一要改的一件事：\(card.oneChange)")
        if !card.redlines.isEmpty {
            lines.append("")
            lines.append("红线：" + card.redlines.joined(separator: "；"))
        }
        lines.append("")
        if let gate = card.gate {
            lines.append("闸门（\(gate.stage.title)）：\(gate.passed ? "过了" : "没过")")
            for check in gate.checks {
                lines.append("- \(check.label)：\(check.value) \(check.passed ? "✓" : "✗")\(check.detail.isEmpty ? "" : " · \(check.detail)")")
            }
            if let reason = gate.reason { lines.append(reason) }
        } else {
            lines.append("闸门：待评估")
        }
        lines.append("阈值版本：\(card.thresholds.version)")
        return lines.joined(separator: "\n")
    }

    // MARK: 三问文案

    public static func questionTitle(_ index: Int) -> String {
        switch index {
        case 0: return "这周哪句话最有用？"
        case 1: return "哪次多嘴了？"
        default: return "哪次答错或没帮上？"
        }
    }

    public static func emptyQuestionsNote() -> String {
        "这周还没有可标记的问答；先跑一次周报，或等周一清晨出记分卡。"
    }
}
