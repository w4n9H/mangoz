import Foundation

/// 三道门纯函数（P4 §5）：门 1 有事吗 / 门 2 能说吗 / 门 3 说得出处吗。
public enum WakeGate {
    // MARK: - 门 1 · 有事吗

    /// 证据必须非空且全部在账上；「只是想说两句」不算有事。
    /// `ownerKind == .selfNote`（P11 §6.3）：自记本身就是由头（创建时已校验 source 在账），
    /// 只要求 evidence 非空且全部在账；`merelyWantsToTalk` 只对非自记路径生效。
    public static func matter(
        evidenceSeqs: [Int64],
        existingSeqs: Set<Int64>,
        merelyWantsToTalk: Bool = false,
        ownerKind: WakeOwnerKind = .prospect
    ) -> WakeGateResult {
        if ownerKind == .selfNote {
            guard !evidenceSeqs.isEmpty,
                  evidenceSeqs.allSatisfy({ $0 > 0 && existingSeqs.contains($0) })
            else { return .silent(.noThing) }
            return .pass
        }
        guard !merelyWantsToTalk else { return .silent(.noThing) }
        guard !evidenceSeqs.isEmpty else { return .silent(.noThing) }
        guard evidenceSeqs.allSatisfy({ $0 > 0 && existingSeqs.contains($0) }) else {
            return .silent(.noThing)
        }
        return .pass
    }

    // MARK: - 门 2 · 能说吗

    /// 用户占用最先判；静默时段 / 刚聊过 / 预算 / 清晨简报依次判定。
    ///
    /// `recentChatExempt == true`：用户或她约好的定时事（`wake_schedule` 自醒 / 到期的前瞻承诺）到点就说，
    /// 不被「刚聊过 1h」挡住（否则聊完马上设 1 分钟后自醒 / 15:00 提醒会被推迟甚至过期）；
    /// 静默时段、userBusy、每日主动预算仍照常判。
    public static func canSpeak(
        now: Date,
        timeZone: TimeZone = .current,
        lastChatAt: Date? = nil,
        budget: WakeBudgetSnapshot = .empty,
        userBusy: Bool = false,
        isMorningBrief: Bool = false,
        preferences: RelationPreferences = .default,
        recentChatExempt: Bool = false,
        isShare: Bool = false
    ) -> WakeGateResult {
        if userBusy { return .deferred(.userBusy, until: nil) }

        if WakeSchedule.isQuiet(now: now, timeZone: timeZone, preferences: preferences) {
            return .deferred(
                .quiet, until: WakeSchedule.quietEnd(after: now, timeZone: timeZone, preferences: preferences)
            )
        }

        if !recentChatExempt, let lastChatAt, now.timeIntervalSince(lastChatAt) < WakeLimits.chatCooldown {
            return .deferred(.recentChat, until: lastChatAt.addingTimeInterval(WakeLimits.chatCooldown))
        }

        // P11.3 随口说：独立 share 额度（不与事务开口互挤）；暂停档（主动上限 0）一并停
        if isShare {
            if preferences.proactiveDailyLimit <= 0 || budget.shareUsed >= budget.shareLimit {
                return .deferred(
                    .budget, until: WakeSchedule.nextMorning(after: now, timeZone: timeZone, preferences: preferences)
                )
            }
            return .pass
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
