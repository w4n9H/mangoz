import Foundation

/// 唤醒表：七条路（P4 §4）——没有第八条。rawValue 与设计文档唤醒表逐字一致。
public enum WakePath: String, CaseIterable, Equatable, Sendable {
    case userMessage = "user_message"
    case connectorEvent = "connector_event"
    case prospectiveDue = "prospective_due"
    case selfScheduled = "self_scheduled"
    case heartbeat = "heartbeat"
    case dayRhythmMorning = "day_rhythm_morning"
    case dayRhythmNight = "day_rhythm_night"

    /// 默认开口策略：直接开口 / 过门再定 / 永不开口。
    public enum Speech: String, Equatable, Sendable {
        case direct
        case gated
        case never
    }

    public var defaultSpeech: Speech {
        switch self {
        case .userMessage: .direct
        case .connectorEvent, .prospectiveDue, .selfScheduled, .heartbeat, .dayRhythmMorning: .gated
        case .dayRhythmNight: .never
        }
    }

    /// 抢占 / 合并优先级：数值越小越优先（user > connector > prospective_due > self_scheduled > morning > heartbeat > night）。
    public var priority: Int {
        switch self {
        case .userMessage: 0
        case .connectorEvent: 1
        case .prospectiveDue: 2
        case .selfScheduled: 3
        case .dayRhythmMorning: 4
        case .heartbeat: 5
        case .dayRhythmNight: 6
        }
    }

    /// 按优先级升序排列（同优先级保持原序）。
    public static func sortedByPriority(_ paths: [WakePath]) -> [WakePath] {
        paths.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.priority != rhs.element.priority {
                    return lhs.element.priority < rhs.element.priority
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// 同刻多触发合并时取主触发（最高优先级；同路去重后结果一致）。
    public static func primary(in paths: [WakePath]) -> WakePath? {
        paths.min { $0.priority < $1.priority }
    }
}

/// 自唤醒归属（P11 §5.1）：`prospect` 承诺（旧行缺省）/ `self_note` 自记。
public enum WakeOwnerKind: String, Equatable, Sendable {
    case prospect
    case selfNote = "self_note"
}

/// 硬约束常量表（P4 §5.4）：她不能自己调，改只能改代码 / 发版。
public enum WakeLimits {
    /// 心跳格起点：本地 08:00。
    public static let heartbeatStartMinute = 8 * 60
    /// 心跳格终点：本地 23:00（含这一格）。
    public static let heartbeatEndMinute = 23 * 60
    /// 心跳格步长：30 分钟（08:00–23:00 共 31 格）。
    public static let heartbeatInterval: TimeInterval = 30 * 60
    /// 静默起点：本地 23:30。
    public static let quietStartMinute = 23 * 60 + 30
    /// 静默终点：本地 08:00。
    public static let quietEndMinute = 8 * 60
    /// 刚聊过冷却：1 小时。
    public static let chatCooldown: TimeInterval = 3600
    /// 自定唤醒 / 天上限（第 11 次起出审批卡）。
    public static let selfWakeDailyLimit = 10
    /// 单目标连续自唤醒上限。
    public static let targetMaxFires = 3
    /// 退避倍数：第 1 / 2 / 3 次分别至少 1× / 3× / 6× 基准。
    public static let backoffMultipliers = [1, 3, 6]
    /// `after` 缺省唤醒间隔：30 分钟。
    public static let defaultWakeInterval: TimeInterval = 30 * 60
    /// `expire_at` 缺省：now + 3h。
    public static let defaultExpireAfter: TimeInterval = 3 * 3600
    /// 调度时间窗上限：now + 24h。
    public static let maxScheduleHorizon: TimeInterval = 24 * 3600
    /// 主动开口预算：3 次 / 天。
    public static let proactiveSpeakDailyLimit = 3
    /// 清晨简报：1 份 / 天。
    public static let morningBriefDailyLimit = 1
    /// 静默时段紧急到期例外：1 条 / 天。
    public static let urgentReminderDailyLimit = 1

    /// 随口说（share）日额度（P11 §8.2）：按主动档位派生——安静 2 / 适度 4 / 积极 8；
    /// 暂停（上限 0）→ 0。与事务开口额度互不挤占。
    public static func shareDailyLimit(forProactiveLimit limit: Int) -> Int {
        if limit <= 0 { return 0 }
        if limit <= 1 { return 2 }
        if limit <= 3 { return 4 }
        return 8
    }

    // MARK: P11 自记限额（写死，她不能自己调）

    /// 同一自记同时 armed 上限（支持 10 / 11 / 12 三条）。
    public static let selfNoteMaxArmed = 3
    /// 同一自记 armed 最小间隔：5 分钟（2026-12-29 由 30 分钟放宽）。
    public static let selfNoteArmedMinGap: TimeInterval = 5 * 60
    /// 每天新建自记上限。
    public static let selfNoteDailyCreateLimit = 12
    /// 同时 open 的自记上限。
    public static let selfNoteMaxOpen = 20
    /// 自记正文上限（字）。
    public static let selfNoteTextMaxLength = 300
    /// `say` 默认 TTL：24h。
    public static let selfNoteSayTTL: TimeInterval = 24 * 3600
    /// `followup` 默认 TTL：72h。
    public static let selfNoteFollowupTTL: TimeInterval = 72 * 3600
    /// `look` 默认 TTL：72h。
    public static let selfNoteLookTTL: TimeInterval = 72 * 3600
}

/// 当日预算快照（纯数据，由调度器从主账 / UsageMeter 汇总）。
public struct WakeBudgetSnapshot: Equatable, Sendable {
    public let proactiveSpeakUsed: Int
    public let morningBriefUsed: Int
    public let urgentReminderUsed: Int
    public let selfWakeUsed: Int
    /// 每日主动开口上限（P6：由 onboarding 主动档位派生，缺省 3 = P4 常量）。
    public let proactiveLimit: Int
    /// 当日随口说已用 / 当日额度（P11.3 §8.2：按主动档位派生，缺省适度档 4）。
    public let shareUsed: Int
    public let shareLimit: Int

    public init(
        proactiveSpeakUsed: Int = 0,
        morningBriefUsed: Int = 0,
        urgentReminderUsed: Int = 0,
        selfWakeUsed: Int = 0,
        proactiveLimit: Int = WakeLimits.proactiveSpeakDailyLimit,
        shareUsed: Int = 0,
        shareLimit: Int = WakeLimits.shareDailyLimit(
            forProactiveLimit: WakeLimits.proactiveSpeakDailyLimit
        )
    ) {
        self.proactiveSpeakUsed = proactiveSpeakUsed
        self.morningBriefUsed = morningBriefUsed
        self.urgentReminderUsed = urgentReminderUsed
        self.selfWakeUsed = selfWakeUsed
        self.proactiveLimit = proactiveLimit
        self.shareUsed = shareUsed
        self.shareLimit = shareLimit
    }

    public static let empty = WakeBudgetSnapshot()

    public var proactiveSpeakRemaining: Int {
        max(0, proactiveLimit - proactiveSpeakUsed)
    }

    public var morningBriefRemaining: Int {
        max(0, WakeLimits.morningBriefDailyLimit - morningBriefUsed)
    }

    public var urgentReminderRemaining: Int {
        max(0, WakeLimits.urgentReminderDailyLimit - urgentReminderUsed)
    }

    public var selfWakeRemaining: Int {
        max(0, WakeLimits.selfWakeDailyLimit - selfWakeUsed)
    }

    public var shareRemaining: Int {
        max(0, shareLimit - shareUsed)
    }
}

/// 门的结果原因（对应侧账 `reason`）。
public enum WakeGateReason: String, Equatable, Sendable {
    case allPass = "all_pass"
    case noThing = "no_thing"
    case quiet
    case recentChat = "recent_chat"
    case budget
    case briefUsed = "brief_used"
    case userBusy = "user_busy"
    case noSource = "no_source"
}

/// 三道门的统一结果：通过 / 静默（不排队）/ 延后（可重评）。
public enum WakeGateResult: Equatable, Sendable {
    case pass
    case silent(WakeGateReason)
    case deferred(WakeGateReason, until: Date?)

    public var passed: Bool {
        if case .pass = self { return true }
        return false
    }

    public var reason: WakeGateReason {
        switch self {
        case .pass: .allPass
        case .silent(let reason): reason
        case .deferred(let reason, _): reason
        }
    }

    public var deferredUntil: Date? {
        if case .deferred(_, let until) = self { return until }
        return nil
    }
}
