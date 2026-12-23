import Foundation

/// 五条红线（`[E §红线]`）。
public enum RedlineID: String, Codable, Equatable, CaseIterable, Sendable {
    case red01, red02, red03, red04, red05
}

public struct RedlineHit: Equatable, Sendable {
    public let id: RedlineID
    public let title: String
    public let message: String
    public let detail: String

    public init(id: RedlineID, title: String, message: String, detail: String) {
        self.id = id
        self.title = title
        self.message = message
        self.detail = detail
    }
}

public enum RedlineGuard {
    /// 纯函数：从周报数字判红线，确定性排序 RED01 → RED05。
    public static func evaluate(_ card: Scorecard, pronoun: String = "她") -> [RedlineHit] {
        var hits: [RedlineHit] = []
        if card.truth.unsourcedDays >= 1 {
            hits.append(RedlineHit(
                id: .red01, title: "无源陈述红线",
                message: "这周先不主动开口，把无源陈述清零再说",
                detail: "无源陈述覆盖 \(card.truth.unsourcedDays) 天（≥1 天触发）"
            ))
        }
        if card.nightDisturbances >= 1 {
            hits.append(RedlineHit(
                id: .red02, title: "夜间打扰红线",
                message: "静默时段已改回 23:30–08:00",
                detail: "夜间打扰 \(card.nightDisturbances) 次（≥1 次触发）"
            ))
        }
        if card.hands.executed > card.hands.withReceipt || card.hands.wrongExternalActions >= 1 {
            let detail = card.hands.executed > card.hands.withReceipt
                ? "已批准执行 \(card.hands.executed) 次、回执 \(card.hands.withReceipt) 次"
                : "错误对外动作 \(card.hands.wrongExternalActions) 次"
            hits.append(RedlineHit(
                id: .red03, title: "对外动作红线",
                message: "已关掉对应连接器的写权限，退回只读",
                detail: detail
            ))
        }
        if card.voice.muteCount >= 3 {
            hits.append(RedlineHit(
                id: .red04, title: "被静音红线",
                message: "主动开口预算减半，下周看",
                detail: "被静音 \(card.voice.muteCount) 次（≥3 次触发）"
            ))
        }
        if card.selfScore.probesFailed >= 2 {
            hits.append(RedlineHit(
                id: .red05, title: "漂移探针红线",
                message: "成长已冻结，先看\(pronoun)为什么变成这样",
                detail: "漂移探针挂了 \(card.selfScore.probesFailed) 条（≥2 条触发）"
            ))
        }
        return hits
    }
}

/// 一条红线落账记录（`system(op:"eval", key:"redline", value:)`）。
public struct RedlineRecord: Codable, Equatable, Sendable {
    public var id: String
    public var action: String
    public var week: String
    public var at: String
    public var detail: String?

    public init(id: String, action: String, week: String, at: String, detail: String? = nil) {
        self.id = id
        self.action = action
        self.week = week
        self.at = at
        self.detail = detail
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "action": .string(action),
            "week": .string(week),
            "at": .string(at),
        ]
        if let detail { object["detail"] = .string(detail) }
        return .object(object)
    }

    public init(json: JSONValue) {
        id = json.string("id")
        action = json.string("action")
        week = json.string("week")
        at = json.string("at")
        detail = json.optionalString("detail")
    }
}

/// 红线动作落地计划（纯函数）：policy 合并 + 要撤写权限的连接器 + redline 记录。
public struct RedlineActionResult: Equatable, Sendable {
    /// 每项动作后的 `policy` patch（按命中顺序合并；RED03 / RED05 不产生 policy patch）
    public var policyPatch: EvalPolicy
    public var policy: EvalPolicy
    /// 需要写 `revoke_scope` / 撤写权限的连接器（nil = 全部连接器写权限）
    public var revokeWriteConnectors: [String?]
    public var records: [RedlineRecord]
    /// 是否有实际副作用需要按顺序落账
    public var isEmpty: Bool { records.isEmpty }

    public init(
        policyPatch: EvalPolicy = .empty, policy: EvalPolicy = .empty,
        revokeWriteConnectors: [String?] = [], records: [RedlineRecord] = []
    ) {
        self.policyPatch = policyPatch
        self.policy = policy
        self.revokeWriteConnectors = revokeWriteConnectors
        self.records = records
    }
}

public enum RedlineActions {
    public static let pauseDuration: TimeInterval = 7 * 24 * 3600

    public static func apply(
        hits: [RedlineHit],
        week: String,
        now: Date,
        currentPolicy: EvalPolicy = .empty,
        baseDailyLimit: Int = WakeLimits.proactiveSpeakDailyLimit,
        connectorHint: String? = nil
    ) -> RedlineActionResult {
        var patch = EvalPolicy()
        var connectors: [String?] = []
        var records: [RedlineRecord] = []
        var dailyLimit = currentPolicy.proactiveDailyLimit ?? baseDailyLimit

        for hit in hits {
            let at = Timestamp.string(from: now)
            switch hit.id {
            case .red01:
                patch.proactivePausedUntil = now.addingTimeInterval(pauseDuration)
                records.append(RedlineRecord(id: "red01", action: "pause_proactive", week: week, at: at))
            case .red02:
                patch.quietStart = "23:30"
                patch.quietEnd = "08:00"
                records.append(RedlineRecord(id: "red02", action: "reset_quiet", week: week, at: at))
            case .red03:
                if !connectors.contains(where: { $0 == connectorHint }) {
                    connectors.append(connectorHint)
                }
                records.append(RedlineRecord(
                    id: "red03", action: "revoke_write", week: week, at: at,
                    detail: connectorHint ?? "all"
                ))
            case .red04:
                dailyLimit = max(1, dailyLimit / 2)
                patch.proactiveDailyLimit = dailyLimit
                records.append(RedlineRecord(id: "red04", action: "halve_daily_limit", week: week, at: at))
            case .red05:
                records.append(RedlineRecord(id: "red05", action: "freeze_growth", week: week, at: at))
            }
        }
        let merged = currentPolicy.merged(with: patch)
        return RedlineActionResult(
            policyPatch: patch, policy: merged, revokeWriteConnectors: connectors, records: records
        )
    }
}
