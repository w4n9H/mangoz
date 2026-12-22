import Foundation

/// UI 时间文案（S / M）：只做展示，不改时间真相。
public enum TimeText {
    /// `2026-12-18T09:31:22.418+08:00` → `09:31`（不足 16 位返回空串）
    public static func hhmm(fromISO ts: String) -> String {
        let chars = Array(ts)
        guard chars.count >= 16 else { return "" }
        return String(chars[11..<16])
    }

    /// 日期分隔行：`12月18日 · 周五`；有 ts 用 ts 的日期，没有用 now。
    public static func dayLine(fromISO ts: String?, now: Date = Date(), timeZone: TimeZone = .current) -> String {
        let out = DateFormatter()
        out.locale = Locale(identifier: "zh_CN")
        out.calendar = Calendar(identifier: .gregorian)
        out.timeZone = timeZone
        out.dateFormat = "M月d日 · EEE"
        if let ts, ts.count >= 10 {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.calendar = Calendar(identifier: .gregorian)
            parser.timeZone = timeZone
            parser.dateFormat = "yyyy-MM-dd"
            if let date = parser.date(from: String(ts.prefix(10))) {
                return out.string(from: date)
            }
        }
        return out.string(from: now)
    }

    /// 审批卡 / 预览里的口语时间：`明天 15:00`（今天 / 明天 / 后天 / 昨天；更远 `12月25日`，跨年 `2027年1月3日`）。
    /// 解析不了原样返回（不吞数据）；空串返回空串。
    public static func readable(_ raw: String, now: Date, timeZone: TimeZone = .current) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard let date = parseLoose(trimmed, timeZone: timeZone) else { return trimmed }
        return "\(friendlyDay(date, now: now, timeZone: timeZone)) \(clockTime(date, timeZone: timeZone))"
    }

    /// 口语区间：同日 `明天 15:00–16:00`；跨日 `明天 23:30 ~ 后天 00:30`；任一端解析不了保留原串。
    public static func readableRange(
        from start: String, to end: String, now: Date, timeZone: TimeZone = .current
    ) -> String {
        let rawStart = start.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawEnd = end.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let startDate = parseLoose(rawStart, timeZone: timeZone),
              let endDate = parseLoose(rawEnd, timeZone: timeZone)
        else {
            return "\(rawStart) ~ \(rawEnd)"
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let startDay = friendlyDay(startDate, now: now, timeZone: timeZone)
        let startTime = clockTime(startDate, timeZone: timeZone)
        let endTime = clockTime(endDate, timeZone: timeZone)
        if calendar.isDate(startDate, inSameDayAs: endDate) {
            return "\(startDay) \(startTime)–\(endTime)"
        }
        return "\(startDay) \(startTime) ~ \(friendlyDay(endDate, now: now, timeZone: timeZone)) \(endTime)"
    }

    /// 解析 ISO8601；模型偶尔给不带时区的本地时间（`2026-12-24T10:00:00` / `2026-12-24 10:00`），
    /// 按传入时区当本地时间解析（不改变 `Timestamp.parse` 对账本事件的严格口径）。
    private static func parseLoose(_ raw: String, timeZone: TimeZone) -> Date? {
        if let date = Timestamp.parse(raw) { return date }
        let formats = [
            "yyyy-MM-dd'T'HH:mm:ss.SSS",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm",
        ]
        for format in formats {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.calendar = Calendar(identifier: .gregorian)
            parser.timeZone = timeZone
            parser.dateFormat = format
            parser.isLenient = false
            if let date = parser.date(from: raw) { return date }
        }
        return nil
    }

    private static func friendlyDay(_ date: Date, now: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)
        ).day ?? 0
        switch days {
        case 0: return "今天"
        case 1: return "明天"
        case 2: return "后天"
        case -1: return "昨天"
        default:
            let comps = calendar.dateComponents([.year, .month, .day], from: date)
            let nowYear = calendar.component(.year, from: now)
            if comps.year == nowYear {
                return "\(comps.month ?? 0)月\(comps.day ?? 0)日"
            }
            return "\(comps.year ?? 0)年\(comps.month ?? 0)月\(comps.day ?? 0)日"
        }
    }

    private static func clockTime(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
