import Foundation

/// 节律 / 退避 / 时间窗 / 合盖补账纯计算（P4 §6 / §7）。不含定时器、不读系统时钟。
public enum WakeSchedule {
    // MARK: - 结果类型

    /// 退避后的有效间隔与实际是否被抬升。
    public struct Interval: Equatable, Sendable {
        public let interval: TimeInterval
        public let clamped: Bool

        public init(interval: TimeInterval, clamped: Bool) {
            self.interval = interval
            self.clamped = clamped
        }
    }

    /// 校验通过后的调度时间窗。
    public struct Window: Equatable, Sendable {
        public let dueAt: Date
        public let expireAt: Date

        public init(dueAt: Date, expireAt: Date) {
            self.dueAt = dueAt
            self.expireAt = expireAt
        }
    }

    public enum WindowError: Error, Equatable, Sendable {
        case dueInPast
        case expireNotAfterDue
        case dueBeyondHorizon
        case expireBeyondHorizon
    }

    /// 到期前瞻（补账输入）。
    public struct DueProspect: Equatable, Sendable {
        public let id: String
        public let dueAt: Date

        public init(id: String, dueAt: Date) {
            self.id = id
            self.dueAt = dueAt
        }
    }

    /// 自定唤醒（补账输入）。
    public struct SelfWake: Equatable, Sendable {
        public let id: String
        public let dueAt: Date
        public let expireAt: Date?

        public init(id: String, dueAt: Date, expireAt: Date?) {
            self.id = id
            self.dueAt = dueAt
            self.expireAt = expireAt
        }
    }

    /// 合盖补账输入：重开时从主账读出的未处理项。
    public struct CatchUpInput: Equatable, Sendable {
        public let now: Date
        public let missedHeartbeatCount: Int
        public let dueProspects: [DueProspect]
        public let selfWakes: [SelfWake]
        public let connectorEventIDs: [String]
        public let nightlyDue: Bool

        public init(
            now: Date,
            missedHeartbeatCount: Int,
            dueProspects: [DueProspect],
            selfWakes: [SelfWake],
            connectorEventIDs: [String],
            nightlyDue: Bool
        ) {
            self.now = now
            self.missedHeartbeatCount = missedHeartbeatCount
            self.dueProspects = dueProspects
            self.selfWakes = selfWakes
            self.connectorEventIDs = connectorEventIDs
            self.nightlyDue = nightlyDue
        }
    }

    /// 合盖补账计划：到期前瞻必补、错过的自定唤醒只追一次、心跳合并一次、夜间补跑一次。
    public struct CatchUpPlan: Equatable, Sendable {
        public let heartbeatSweep: Bool
        public let dueProspectIDs: [String]
        public let selfWakeIDs: [String]
        public let expiredSelfWakeIDs: [String]
        public let connectorEventIDs: [String]
        public let runNightlyCatchUp: Bool

        public init(
            heartbeatSweep: Bool,
            dueProspectIDs: [String],
            selfWakeIDs: [String],
            expiredSelfWakeIDs: [String],
            connectorEventIDs: [String],
            runNightlyCatchUp: Bool
        ) {
            self.heartbeatSweep = heartbeatSweep
            self.dueProspectIDs = dueProspectIDs
            self.selfWakeIDs = selfWakeIDs
            self.expiredSelfWakeIDs = expiredSelfWakeIDs
            self.connectorEventIDs = connectorEventIDs
            self.runNightlyCatchUp = runNightlyCatchUp
        }

        public var isEmpty: Bool {
            !heartbeatSweep && dueProspectIDs.isEmpty && selfWakeIDs.isEmpty
                && expiredSelfWakeIDs.isEmpty && connectorEventIDs.isEmpty && !runNightlyCatchUp
        }
    }

    // MARK: - 静默时段与清晨

    public static func isQuiet(
        now: Date, timeZone: TimeZone, preferences: RelationPreferences = .default
    ) -> Bool {
        let minutes = minuteOfDay(now, timeZone: timeZone)
        return preferences.isQuiet(minuteOfDay: minutes)
    }

    /// 静默结束时刻（下一个严格晚于 `after` 的本地静默结束时间；默认 08:00）。
    public static func quietEnd(
        after: Date, timeZone: TimeZone, preferences: RelationPreferences = .default
    ) -> Date {
        nextMorning(after: after, timeZone: timeZone, preferences: preferences)
    }

    /// 严格晚于 `after` 的下一个本地静默结束时刻（默认 08:00）。
    public static func nextMorning(
        after: Date, timeZone: TimeZone, preferences: RelationPreferences = .default
    ) -> Date {
        let calendar = gregorian(timeZone)
        let start = calendar.startOfDay(for: after)
        let candidate = start.addingTimeInterval(TimeInterval(preferences.quietEndMinute * 60))
        if candidate > after { return candidate }
        return calendar.date(byAdding: .day, value: 1, to: candidate)
            ?? candidate.addingTimeInterval(86_400)
    }

    // MARK: - 心跳格

    /// 某自然日 08:00–23:00 每 30 分钟一格，共 31 格（首格 08:00，末格 23:00）。
    public static func heartbeatSlots(day: Date, timeZone: TimeZone = .current) -> [Date] {
        let calendar = gregorian(timeZone)
        let start = morningOfDay(containing: day, calendar: calendar)
        let slotCount = (WakeLimits.heartbeatEndMinute - WakeLimits.heartbeatStartMinute)
            / Int(WakeLimits.heartbeatInterval / 60) + 1
        return (0..<slotCount).map {
            start.addingTimeInterval(TimeInterval($0) * WakeLimits.heartbeatInterval)
        }
    }

    /// 按本地日字符串 `yyyy-MM-dd` 取心跳格；解析失败返回空。
    public static func heartbeatSlots(day: String, timeZone: TimeZone = .current) -> [Date] {
        guard let startOfDay = Timestamp.startOfDay(day, timeZone: timeZone) else { return [] }
        return heartbeatSlots(day: startOfDay, timeZone: timeZone)
    }

    /// 连续静默退避：0 → 30 min、1 → 1 h、≥2 → 2 h。
    public static func heartbeatInterval(consecutiveSilent: Int) -> TimeInterval {
        switch consecutiveSilent {
        case ..<1: WakeLimits.heartbeatInterval
        case 1: 3600
        default: 7200
        }
    }

    /// 下一次心跳格：从 `after` 起按退避间隔后推；落到清醒窗（08:00–23:00）之外 → 下一个 08:00。
    public static func nextHeartbeat(
        after: Date,
        consecutiveSilent: Int,
        timeZone: TimeZone = .current
    ) -> Date {
        let interval = heartbeatInterval(consecutiveSilent: consecutiveSilent)
        let candidate = after.addingTimeInterval(interval)
        let calendar = gregorian(timeZone)
        let morning = morningOfDay(containing: after, calendar: calendar)
        let windowEnd = morning.addingTimeInterval(
            TimeInterval((WakeLimits.heartbeatEndMinute - WakeLimits.heartbeatStartMinute) * 60)
        )
        if candidate < morning { return morning }
        if candidate > windowEnd { return nextMorning(after: after, timeZone: timeZone) }
        return candidate
    }

    // MARK: - 自定唤醒退避与次数

    /// 同一目标连续自唤醒上限：< 3 次可继续，≥ 3 次拒绝。
    public static func canScheduleMoreFires(previousFires: Int) -> Bool {
        previousFires < WakeLimits.targetMaxFires
    }

    /// 第 1 次按请求间隔（至少 1× 基准）、第 2 次至少 3×、第 3 次至少 6×；
    /// 请求更短 → 抬到最小并标 `clamped`；同目标第 4 次 / 非法基准或次数 → nil。
    public static func effectiveScheduleInterval(
        requested: TimeInterval,
        baseInterval: TimeInterval,
        previousFires: Int
    ) -> Interval? {
        guard baseInterval > 0, previousFires >= 0, canScheduleMoreFires(previousFires: previousFires) else {
            return nil
        }
        let multiplier = WakeLimits.backoffMultipliers[
            min(previousFires, WakeLimits.backoffMultipliers.count - 1)
        ]
        let minimum = baseInterval * TimeInterval(multiplier)
        let actual = max(requested, minimum)
        return Interval(interval: actual, clamped: actual > requested)
    }

    // MARK: - 时间窗

    /// 缺省 `expire_at`：now + 3h。
    public static func defaultExpireAt(now: Date, timeZone: TimeZone = .current) -> Date {
        now.addingTimeInterval(WakeLimits.defaultExpireAfter)
    }

    /// 校验时间窗：due 必须在未来且 < now + 24h；expire 必须 > due 且 ≤ now + 24h。
    public static func validateWindow(
        dueAt: Date,
        expireAt: Date?,
        now: Date,
        timeZone: TimeZone = .current
    ) -> Result<Window, WindowError> {
        let expire = expireAt ?? defaultExpireAt(now: now, timeZone: timeZone)
        let horizon = now.addingTimeInterval(WakeLimits.maxScheduleHorizon)
        if dueAt <= now { return .failure(.dueInPast) }
        if expire <= dueAt { return .failure(.expireNotAfterDue) }
        if dueAt > horizon { return .failure(.dueBeyondHorizon) }
        if expire > horizon { return .failure(.expireBeyondHorizon) }
        return .success(Window(dueAt: dueAt, expireAt: expire))
    }

    // MARK: - 合盖补账计划

    public static func catchUpPlan(_ input: CatchUpInput) -> CatchUpPlan {
        let prospects = input.dueProspects.sorted { lhs, rhs in
            if lhs.dueAt != rhs.dueAt { return lhs.dueAt < rhs.dueAt }
            return lhs.id < rhs.id
        }
        let sortedWakes = input.selfWakes.sorted { lhs, rhs in
            if lhs.dueAt != rhs.dueAt { return lhs.dueAt < rhs.dueAt }
            return lhs.id < rhs.id
        }
        var live: [String] = []
        var expired: [String] = []
        for wake in sortedWakes {
            if let expireAt = wake.expireAt, expireAt <= input.now {
                expired.append(wake.id)
            } else {
                live.append(wake.id)
            }
        }
        return CatchUpPlan(
            heartbeatSweep: input.missedHeartbeatCount > 0,
            dueProspectIDs: prospects.map(\.id),
            selfWakeIDs: live,
            expiredSelfWakeIDs: expired,
            connectorEventIDs: input.connectorEventIDs,
            runNightlyCatchUp: input.nightlyDue
        )
    }

    // MARK: - 内部

    private static func gregorian(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private static func minuteOfDay(_ date: Date, timeZone: TimeZone) -> Int {
        let components = gregorian(timeZone).dateComponents([.hour, .minute], from: date)
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }

    /// 该时刻所在本地日的 08:00。
    private static func morningOfDay(containing date: Date, calendar: Calendar) -> Date {
        let start = calendar.startOfDay(for: date)
        return start.addingTimeInterval(TimeInterval(WakeLimits.quietEndMinute * 60))
    }
}
