import Foundation

/// 夜间触发判定（P2 §8.5，无定时器）：boot / 回合后调用。
public enum NightlySchedule {
    public static let hour = 23
    public static let minute = 30

    /// 本地 23:30 之后（含）→ 候选「今天」；之前 → 候选「昨天」。
    /// 夜间补跑窗口：应用关掉 / 合盖几天后回来，最多倒着补这么多天（不含已 ok / failed 的天）。
    public static let backfillDays = 7

    /// 该天已有 `nightly(ok)` → 跳过（幂等）；已有 `nightly(failed)` → 跳过（自动路径不重试）；
    /// 该天没有任何业务事件（除 `system` / `nightly`）→ 跳过（不写空账）。
    ///
    /// 返回最近一个可补的候选日（23:30 后含今天、之前取昨天）；保持旧口径供单日判定用。
    public static func dueDay(
        now: Date,
        events: [LedgerEvent],
        timeZone: TimeZone = .current
    ) -> String? {
        dueDays(now: now, events: events, timeZone: timeZone, maxDays: 1).last
    }

    /// 所有漏掉且仍该补的夜间日（旧 → 新）。
    /// 候选最后一天：本地 23:30 后含今天，之前取昨天；再倒着看 `maxDays` 天。
    /// 这样关屏 / 退应用几天、或次日 23:30 之后才打开，也不会只补昨天而漏掉更早的业务日。
    public static func dueDays(
        now: Date,
        events: [LedgerEvent],
        timeZone: TimeZone = .current,
        maxDays: Int = backfillDays
    ) -> [String] {
        guard maxDays > 0 else { return [] }
        let candidates = candidateDays(now: now, timeZone: timeZone, maxDays: maxDays)
        var doneDays = Set<String>()
        var failedDays = Set<String>()
        for event in events where event.type == .nightly {
            let payload = NightlyPayload(json: event.payload)
            if payload.status == "ok" { doneDays.insert(payload.day) }
            if payload.status == "failed" { failedDays.insert(payload.day) }
        }

        var due: [String] = []
        for candidate in candidates {
            if doneDays.contains(candidate.day) || failedDays.contains(candidate.day) { continue }
            let hasBusiness = events.contains { event in
                guard event.type != .system, event.type != .nightly else { return false }
                guard let date = Timestamp.parse(event.ts) else { return false }
                return date >= candidate.start && date < candidate.end
            }
            if hasBusiness { due.append(candidate.day) }
        }
        return due
    }

    /// 投影版（P10.5 热路径）：nightly 走类型查询、业务日存在性一次 SQL 窗口扫描，不读全账本。
    public static func dueDays(
        now: Date,
        projector: Projector,
        timeZone: TimeZone = .current,
        maxDays: Int = backfillDays
    ) -> [String] {
        guard maxDays > 0 else { return [] }
        let candidates = candidateDays(now: now, timeZone: timeZone, maxDays: maxDays)
        guard !candidates.isEmpty else { return [] }
        let nightlyEvents = (try? projector.events(type: .nightly)) ?? []
        var doneDays = Set<String>()
        var failedDays = Set<String>()
        for event in nightlyEvents {
            let payload = NightlyPayload(json: event.payload)
            if payload.status == "ok" { doneDays.insert(payload.day) }
            if payload.status == "failed" { failedDays.insert(payload.day) }
        }
        let pending = candidates.filter {
            !doneDays.contains($0.day) && !failedDays.contains($0.day)
        }
        guard !pending.isEmpty else { return [] }
        let windows = pending.map { DateInterval(start: $0.start, end: $0.end) }
        let flags = (try? projector.windowsContainEvents(
            windows, excludingTypes: [.system, .nightly]
        )) ?? []
        var due: [String] = []
        for (index, candidate) in pending.enumerated() where index < flags.count && flags[index] {
            due.append(candidate.day)
        }
        return due
    }

    private struct CandidateDay {
        let day: String
        let start: Date
        let end: Date
    }

    private static func candidateDays(
        now: Date, timeZone: TimeZone, maxDays: Int
    ) -> [CandidateDay] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.hour, .minute], from: now)
        let minutesOfDay = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        let todayStart = calendar.startOfDay(for: now)
        let lastCandidateStart: Date
        if minutesOfDay >= hour * 60 + minute {
            lastCandidateStart = todayStart
        } else {
            lastCandidateStart = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        }

        var out: [CandidateDay] = []
        for offset in stride(from: maxDays - 1, through: 0, by: -1) {
            guard let dayStart = calendar.date(byAdding: .day, value: -offset, to: lastCandidateStart)
            else { continue }
            let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart)
                ?? dayStart.addingTimeInterval(86_400)
            let day = Timestamp.dayString(from: dayStart, timeZone: timeZone)
            out.append(CandidateDay(day: day, start: dayStart, end: dayEnd))
        }
        return out
    }

    /// 当前本地日历日（手动重跑未指定 day 时的默认值）。
    public static func today(now: Date, timeZone: TimeZone = .current) -> String {
        Timestamp.dayString(from: now, timeZone: timeZone)
    }
}
