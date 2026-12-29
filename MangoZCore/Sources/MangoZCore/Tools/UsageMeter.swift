import Foundation

/// 预算周期（P3 §7.1）：按自然日 / ISO 自然周（周一起）。
public enum UsagePeriod: String, Codable, Equatable, Sendable {
    case day
    case week
}

/// 一个 kind 的预算：`limit` 次 / `period`；超了 `tryConsume` 返回 false。
public struct UsagePolicy: Equatable, Sendable {
    public let limit: Int
    public let period: UsagePeriod

    public init(limit: Int, period: UsagePeriod) {
        self.limit = limit
        self.period = period
    }
}

/// 用量计（actor，内存）：按 kind 记次数，按自然日 / ISO 周分桶（跨日 / 跨周自动重置）。
///
/// P3.4 先接 `ask` 2 次/天（预算判定留给 P3.5 的问询卡执行体；这里只做计数 / 预检）；
/// 自醒 10 次/天（P4，2026-12-29 放宽）、修订 3 次/周（P6）到时往 `policies` 里加即可。
/// 未登记 policy 的 kind：照常计数（`used` 可读）但不设上限（`remaining == nil`）。
public actor UsageMeter {
    public static let askDailyLimit = 2
    public static let askPolicy = UsagePolicy(limit: askDailyLimit, period: .day)
    /// P6：自动修订周预算（`style_note` + `procedural_learn` 共用 3 条 / ISO 周）。
    public static let autoRevisionKind = "auto_revision"
    public static let autoRevisionPolicy = UsagePolicy(
        limit: GrowthGate.autoRevisionWeeklyLimit, period: .week
    )
    /// P4：自定唤醒（超出日上限起走审批卡，批准后计入溢出仍计数）。
    public static let selfWakePolicy = UsagePolicy(limit: WakeLimits.selfWakeDailyLimit, period: .day)
    /// P4：主动开口预算（`proactive` + `brief` 合计 3/天）。
    public static let proactiveSpeakPolicy = UsagePolicy(limit: WakeLimits.proactiveSpeakDailyLimit, period: .day)
    /// P4：清晨简报 1 份/天。
    public static let morningBriefPolicy = UsagePolicy(limit: WakeLimits.morningBriefDailyLimit, period: .day)
    /// P4：静默时段紧急到期例外 1 条/天。
    public static let urgentReminderPolicy = UsagePolicy(limit: WakeLimits.urgentReminderDailyLimit, period: .day)

    public static let defaultPolicies: [String: UsagePolicy] = [
        "ask": askPolicy,
        "self_wake": selfWakePolicy,
        "proactive_speak": proactiveSpeakPolicy,
        "morning_brief": morningBriefPolicy,
        "urgent_reminder": urgentReminderPolicy,
        autoRevisionKind: autoRevisionPolicy,
    ]

    private let clock: Clock
    private let timeZone: TimeZone
    private let policies: [String: UsagePolicy]
    /// kind -> 桶键（`2026-12-18` / `2026-W51`）-> 次数
    private var buckets: [String: [String: Int]] = [:]
    /// 按自然日累加的人民币花费（P3.6 生图：记 1 张 + 金额；只记账不设上限）
    private var spendCNY: [String: [String: Double]] = [:]

    public init(
        clock: Clock = SystemClock(),
        timeZone: TimeZone = .current,
        policies: [String: UsagePolicy]? = nil
    ) {
        self.clock = clock
        self.timeZone = timeZone
        self.policies = UsageMeter.defaultPolicies.merging(policies ?? [:]) { _, new in new }
    }

    public func policy(for kind: String) -> UsagePolicy? {
        policies[kind]
    }

    /// 当前周期已用次数。
    public func used(_ kind: String) -> Int {
        guard let policy = policies[kind] else {
            // 无上限 kind：按天分桶读当天计数（够 `used` 语义）
            return buckets[kind]?[bucketKey(period: .day, at: clock.now())] ?? 0
        }
        return buckets[kind]?[bucketKey(period: policy.period, at: clock.now())] ?? 0
    }

    /// 当前周期剩余次数；未登记 policy 返回 nil（不设上限）。
    public func remaining(_ kind: String) -> Int? {
        guard let policy = policies[kind] else { return nil }
        return max(0, policy.limit - used(kind))
    }

    /// 预算内记一次并返回 true；已到上限返回 false（不计数）。
    public func tryConsume(_ kind: String) -> Bool {
        let now = clock.now()
        if let policy = policies[kind] {
            let key = bucketKey(period: policy.period, at: now)
            let current = buckets[kind]?[key] ?? 0
            guard current < policy.limit else { return false }
            buckets[kind, default: [:]][key] = current + 1
            return true
        }
        let key = bucketKey(period: .day, at: now)
        buckets[kind, default: [:]][key, default: 0] += 1
        return true
    }

    /// 无条件记一次（不设 / 不受上限拦截）：P4 审批批准的溢出也计入当日用量。
    public func record(_ kind: String) {
        let now = clock.now()
        let period = policies[kind]?.period ?? .day
        let key = bucketKey(period: period, at: now)
        buckets[kind, default: [:]][key, default: 0] += 1
    }

    /// 启动回填：把当前周期已用次数抬到 `used`（只增不减；用于重启后从主账 / 投影恢复预算）。
    public func hydrate(kind: String, used: Int) {
        let now = clock.now()
        let period = policies[kind]?.period ?? .day
        let key = bucketKey(period: period, at: now)
        let current = buckets[kind]?[key] ?? 0
        buckets[kind, default: [:]][key] = max(current, max(0, used))
    }

    /// 记一笔人民币花费（按自然日累加；不设上限）。
    public func recordSpend(_ kind: String, cny: Double) {
        let key = bucketKey(period: .day, at: clock.now())
        spendCNY[kind, default: [:]][key, default: 0] += cny
    }

    /// 当前自然日已记的人民币花费（未记过为 0）。
    public func spent(_ kind: String) -> Double {
        spendCNY[kind]?[bucketKey(period: .day, at: clock.now())] ?? 0
    }

    // MARK: - P10.1 token 用量（按自然日累计；预算判定 / 增量计数用）

    private var promptTokensByDay: [String: Int] = [:]
    private var completionTokensByDay: [String: Int] = [:]

    /// 记一次模型调用的 token 用量（只记已落账的：对话 / 主动的 `assistant_message`、夜间的 `nightly`）。
    public func recordTokens(_ usage: TokenUsage) {
        guard usage.prompt > 0 || usage.completion > 0 else { return }
        let key = bucketKey(period: .day, at: clock.now())
        promptTokensByDay[key, default: 0] += max(0, usage.prompt)
        completionTokensByDay[key, default: 0] += max(0, usage.completion)
    }

    /// 启动回填：把今天的 token 计数抬到 `prompt` / `completion`（只增不减）。
    public func hydrateTokens(prompt: Int, completion: Int) {
        guard prompt > 0 || completion > 0 else { return }
        let key = bucketKey(period: .day, at: clock.now())
        promptTokensByDay[key] = max(promptTokensByDay[key] ?? 0, max(0, prompt))
        completionTokensByDay[key] = max(completionTokensByDay[key] ?? 0, max(0, completion))
    }

    /// 今天已入账的 token 合计（prompt + completion）。
    public func todayTokens() -> Int {
        let key = bucketKey(period: .day, at: clock.now())
        return (promptTokensByDay[key] ?? 0) + (completionTokensByDay[key] ?? 0)
    }

    private func bucketKey(period: UsagePeriod, at date: Date) -> String {
        switch period {
        case .day:
            return Timestamp.dayString(from: date, timeZone: timeZone)
        case .week:
            var calendar = Calendar(identifier: .iso8601)
            calendar.timeZone = timeZone
            let components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
            return String(
                format: "%04d-W%02d",
                components.yearForWeekOfYear ?? 0, components.weekOfYear ?? 0
            )
        }
    }
}
