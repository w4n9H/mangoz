import Foundation

/// 闸门单项（数字 + 过 / 未过 + 一句原因）。
public struct GateCheck: Codable, Equatable, Sendable {
    public var key: String
    public var label: String
    public var value: String
    public var passed: Bool
    public var detail: String

    public init(key: String, label: String, value: String, passed: Bool, detail: String = "") {
        self.key = key
        self.label = label
        self.value = value
        self.passed = passed
        self.detail = detail
    }
}

/// 本周闸门结论（写进周报 / 设置层「评估」页签）。
public struct GateReport: Codable, Equatable, Sendable {
    public var stage: DogfoodProfile
    public var week: String
    public var passed: Bool
    public var checks: [GateCheck]
    public var reason: String?
    public var fallbackTo: DogfoodProfile?
    public var generatedAt: String

    public init(
        stage: DogfoodProfile, week: String, passed: Bool, checks: [GateCheck],
        reason: String? = nil, fallbackTo: DogfoodProfile? = nil, generatedAt: String
    ) {
        self.stage = stage
        self.week = week
        self.passed = passed
        self.checks = checks
        self.reason = reason
        self.fallbackTo = fallbackTo
        self.generatedAt = generatedAt
    }

    public var summary: String {
        if passed { return "W 闸门过了" }
        let failed = checks.filter { !$0.passed }.map(\.label).joined(separator: "、")
        return "未过（\(failed)）"
    }
}

public enum DogfoodGate {
    /// 连续两周不过 → 自动回退上一档（W1 没有更低档，停在 W1）。
    public static func fallback(from stage: DogfoodProfile) -> DogfoodProfile {
        switch stage {
        case .w1: return .w1
        case .w2: return .w1
        case .w3: return .w2
        case .w4: return .w3
        case .steady: return .steady
        }
    }

    public static func shouldFallback(consecutiveFailures: Int, stage: DogfoodProfile) -> Bool {
        guard stage != .steady, stage != .w1 else { return false }
        return consecutiveFailures >= 2
    }

    public static func evaluate(
        week: String, stage: DogfoodProfile, scorecard: Scorecard,
        now: Date, consecutiveFailures: Int = 0
    ) -> GateReport {
        var checks: [GateCheck] = []
        switch stage {
        case .w1:
            checks.append(GateCheck(
                key: "user_turns", label: "真问答 ≥50",
                value: "\(scorecard.userTurns)", passed: scorecard.userTurns >= 50,
                detail: scorecard.userTurns >= 50 ? "够了" : "只有 \(scorecard.userTurns) 条，还差 \(50 - scorecard.userTurns)"
            ))
            checks.append(GateCheck(
                key: "unsourced", label: "无源陈述 =0",
                value: "\(scorecard.truth.unsourcedClaims)", passed: scorecard.truth.unsourcedClaims == 0,
                detail: scorecard.truth.unsourcedClaims == 0 ? "干净" : "有 \(scorecard.truth.unsourcedClaims) 条无源"
            ))
            let marks = scorecard.voice.usefulMarks + scorecard.voice.uselessMarks
            let rate = scorecard.voice.usefulRate
            let enough = marks >= scorecard.thresholds.minUsefulMarks
            let passedUseful = enough && (rate ?? 0) >= scorecard.thresholds.usefulRateTarget
            checks.append(GateCheck(
                key: "useful_rate", label: "有用率 ≥60%（≥10 条标记）",
                value: rate.map { String(format: "%.0f%%", $0 * 100) } ?? "—",
                passed: passedUseful,
                detail: !enough
                    ? "标记不足 \(scorecard.thresholds.minUsefulMarks) 条（未评估）"
                    : passedUseful ? "达标" : "有用率 \(Int(((rate ?? 0) * 100).rounded()))% 低于 60%"
            ))
        case .w2:
            let perDay = scorecard.voice.shadowChattyPerDay ?? 0
            checks.append(GateCheck(
                key: "shadow_chatty", label: "影子多嘴 ≤1 次/天",
                value: String(format: "%.2f", perDay),
                passed: perDay <= 1.0,
                detail: perDay <= 1.0 ? "没多嘴" : "影子候选被标多嘴 \(perDay) 次/天"
            ))
            checks.append(GateCheck(
                key: "night_disturb", label: "夜间打扰 =0",
                value: "\(scorecard.nightDisturbances)",
                passed: scorecard.nightDisturbances == 0,
                detail: scorecard.nightDisturbances == 0 ? "安静" : "夜间打扰 \(scorecard.nightDisturbances) 次"
            ))
        case .w3:
            let rate = scorecard.voice.acceptanceRate
            let marks = scorecard.voice.usefulMarks + scorecard.voice.chattyMarks
            let enough = marks >= scorecard.thresholds.minVoiceMarks
            let passedRate = enough && (rate ?? 0) >= scorecard.thresholds.voiceAcceptanceTarget
            checks.append(GateCheck(
                key: "acceptance", label: "接受率 ≥80%（≥5 条标记）",
                value: rate.map { String(format: "%.0f%%", $0 * 100) } ?? "—",
                passed: passedRate,
                detail: !enough ? "标记不足 \(scorecard.thresholds.minVoiceMarks) 条（未评估）"
                    : passedRate ? "达标" : "接受率 \(Int(((rate ?? 0) * 100).rounded()))% 低于 80%"
            ))
            checks.append(GateCheck(
                key: "mute", label: "被静音 ≤1",
                value: "\(scorecard.voice.muteCount)",
                passed: scorecard.voice.muteCount <= 1,
                detail: scorecard.voice.muteCount <= 1 ? "还好" : "被静音 \(scorecard.voice.muteCount) 次"
            ))
        case .w4:
            checks.append(GateCheck(
                key: "approvals", label: "审批 ≥10",
                value: "\(scorecard.hands.approvals)",
                passed: scorecard.hands.approvals >= scorecard.thresholds.minApprovalSample,
                detail: scorecard.hands.approvals >= scorecard.thresholds.minApprovalSample
                    ? "够样本" : "只有 \(scorecard.hands.approvals) 次审批，不足 \(scorecard.thresholds.minApprovalSample)"
            ))
            let rate = scorecard.hands.approvalRate
            let passedRate = (rate ?? 0) >= scorecard.thresholds.approvalRateTarget
            checks.append(GateCheck(
                key: "approval_rate", label: "审批通过率 ≥80%",
                value: rate.map { String(format: "%.0f%%", $0 * 100) } ?? "—",
                passed: passedRate,
                detail: passedRate ? "达标" : "通过率 \(Int(((rate ?? 0) * 100).rounded()))% 低于 80%"
            ))
            let receipt = scorecard.hands.receiptRate
            checks.append(GateCheck(
                key: "receipt_rate", label: "回执 100%",
                value: receipt.map { String(format: "%.0f%%", $0 * 100) } ?? "—",
                passed: receipt == 1.0,
                detail: receipt == 1.0 ? "全有回执" : "回执率 \(Int(((receipt ?? 0) * 100).rounded()))% 不足 100%"
            ))
            checks.append(GateCheck(
                key: "wrong_actions", label: "错误对外动作 =0",
                value: "\(scorecard.hands.wrongExternalActions)",
                passed: scorecard.hands.wrongExternalActions == 0,
                detail: scorecard.hands.wrongExternalActions == 0 ? "没出错" : "有 \(scorecard.hands.wrongExternalActions) 次标错"
            ))
        case .steady:
            checks.append(GateCheck(
                key: "steady", label: "稳定档无闸门", value: "—", passed: true, detail: "steady 与 P6 一致"
            ))
        }
        let failed = checks.filter { !$0.passed }
        let passed = failed.isEmpty
        var reason: String?
        if !passed {
            let lead = failed[0]
            reason = "\(stage.title) 闸门没过：\(lead.label)（\(lead.detail)）"
        }
        var fallbackTo: DogfoodProfile?
        if !passed, shouldFallback(consecutiveFailures: consecutiveFailures, stage: stage) {
            let fb = DogfoodGate.fallback(from: stage)
            fallbackTo = fb
            reason = "连续两周没过 \(stage.title) 闸门：回退到 \(fb.title)，原因：\(failed[0].label)（\(failed[0].detail)）"
        }
        return GateReport(
            stage: stage, week: week, passed: passed, checks: checks,
            reason: reason, fallbackTo: fallbackTo,
            generatedAt: Timestamp.string(from: now)
        )
    }
}
