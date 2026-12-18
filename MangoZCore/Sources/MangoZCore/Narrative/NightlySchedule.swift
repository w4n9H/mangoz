import Foundation

/// 夜间触发判定（P2 §8.5，无定时器）：boot / 回合后调用。
public enum NightlySchedule {
    public static let hour = 23
    public static let minute = 30

    /// 本地 23:30 之后（含）→ 候选「今天」；之前 → 候选「昨天」。
    /// 该天已有 `nightly(ok)` → nil（幂等）；已有 `nightly(failed)` → nil（自动路径不重试）；
    /// 该天没有任何业务事件（除 `system` / `nightly`）→ nil（不写空账）。
    public static func dueDay(
        now: Date,
        events: [LedgerEvent],
        timeZone: TimeZone = .current
    ) -> String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.hour, .minute], from: now)
        let minutesOfDay = (components.hour ?? 0) * 60 + (components.minute ?? 0)

        let todayStart = calendar.startOfDay(for: now)
        let candidateStart: Date
        if minutesOfDay >= hour * 60 + minute {
            candidateStart = todayStart
        } else {
            candidateStart = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        }
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: candidateStart)
            ?? candidateStart.addingTimeInterval(86_400)
        let day = Timestamp.dayString(from: candidateStart, timeZone: timeZone)

        let nightlyOfDay = events.filter {
            $0.type == .nightly && NightlyPayload(json: $0.payload).day == day
        }
        if nightlyOfDay.contains(where: { NightlyPayload(json: $0.payload).status == "ok" }) { return nil }
        if nightlyOfDay.contains(where: { NightlyPayload(json: $0.payload).status == "failed" }) { return nil }

        let hasBusiness = events.contains { event in
            guard event.type != .system, event.type != .nightly else { return false }
            guard let date = Timestamp.parse(event.ts) else { return false }
            return date >= candidateStart && date < dayEnd
        }
        return hasBusiness ? day : nil
    }

    /// 当前本地日历日（手动重跑未指定 day 时的默认值）。
    public static func today(now: Date, timeZone: TimeZone = .current) -> String {
        Timestamp.dayString(from: now, timeZone: timeZone)
    }
}
