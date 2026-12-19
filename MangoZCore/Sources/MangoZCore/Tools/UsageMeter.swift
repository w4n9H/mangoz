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
/// 自醒 5 次/天（P4）、修订 3 次/周（P6）到时往 `policies` 里加即可。
/// 未登记 policy 的 kind：照常计数（`used` 可读）但不设上限（`remaining == nil`）。
public actor UsageMeter {
    public static let askDailyLimit = 2
    public static let askPolicy = UsagePolicy(limit: askDailyLimit, period: .day)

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
        policies: [String: UsagePolicy] = ["ask": UsageMeter.askPolicy]
    ) {
        self.clock = clock
        self.timeZone = timeZone
        self.policies = policies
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

    /// 记一笔人民币花费（按自然日累加；不设上限）。
    public func recordSpend(_ kind: String, cny: Double) {
        let key = bucketKey(period: .day, at: clock.now())
        spendCNY[kind, default: [:]][key, default: 0] += cny
    }

    /// 当前自然日已记的人民币花费（未记过为 0）。
    public func spent(_ kind: String) -> Double {
        spendCNY[kind]?[bucketKey(period: .day, at: clock.now())] ?? 0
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
