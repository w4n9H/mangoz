import Foundation

/// 三道门纯函数（P4 §5）：门 1 有事吗 / 门 2 能说吗 / 门 3 说得出处吗。
public enum WakeGate {
    // MARK: - 门 1 · 有事吗

    /// 证据必须非空且全部在账上；「只是想说两句」不算有事。
    public static func matter(
        evidenceSeqs: [Int64],
        existingSeqs: Set<Int64>,
        merelyWantsToTalk: Bool = false
    ) -> WakeGateResult {
        guard !merelyWantsToTalk else { return .silent(.noThing) }
        guard !evidenceSeqs.isEmpty else { return .silent(.noThing) }
        guard evidenceSeqs.allSatisfy({ $0 > 0 && existingSeqs.contains($0) }) else {
            return .silent(.noThing)
        }
        return .pass
    }

    // MARK: - 门 2 · 能说吗

    /// 用户占用最先判；静默时段 / 刚聊过 / 预算 / 清晨简报依次判定。
    public static func canSpeak(
        now: Date,
        timeZone: TimeZone = .current,
        lastChatAt: Date? = nil,
        budget: WakeBudgetSnapshot = .empty,
        userBusy: Bool = false,
        isMorningBrief: Bool = false,
        preferences: RelationPreferences = .default
    ) -> WakeGateResult {
        if userBusy { return .deferred(.userBusy, until: nil) }

        if WakeSchedule.isQuiet(now: now, timeZone: timeZone, preferences: preferences) {
            return .deferred(
                .quiet, until: WakeSchedule.quietEnd(after: now, timeZone: timeZone, preferences: preferences)
            )
        }

        if let lastChatAt, now.timeIntervalSince(lastChatAt) < WakeLimits.chatCooldown {
            return .deferred(.recentChat, until: lastChatAt.addingTimeInterval(WakeLimits.chatCooldown))
        }

        if isMorningBrief, budget.morningBriefUsed >= WakeLimits.morningBriefDailyLimit {
            return .silent(.briefUsed)
        }

        if budget.proactiveSpeakUsed >= preferences.proactiveDailyLimit {
            return .deferred(
                .budget, until: WakeSchedule.nextMorning(after: now, timeZone: timeZone, preferences: preferences)
            )
        }

        return .pass
    }

    /// 静默时段紧急到期例外：仅「紧急到期 + 当日该通道未用」放行（且仍不豁免开口预算与冷却）。
    public static func urgentExceptionAllowed(isUrgentExpiring: Bool, urgentReminderUsed: Int) -> Bool {
        isUrgentExpiring && urgentReminderUsed < WakeLimits.urgentReminderDailyLimit
    }

    // MARK: - 门 3 · 说得出处吗

    /// 主动开口必须有出处：evidence 非空且每条都在允许集合（账本已有 / 本轮候选 / 本轮工具结果）。
    public static func evidence(
        evidenceSeqs: [Int64],
        allowedSeqs: Set<Int64>
    ) -> WakeGateResult {
        guard !evidenceSeqs.isEmpty else { return .silent(.noSource) }
        guard evidenceSeqs.allSatisfy({ $0 > 0 && allowedSeqs.contains($0) }) else {
            return .silent(.noSource)
        }
        return .pass
    }
}
