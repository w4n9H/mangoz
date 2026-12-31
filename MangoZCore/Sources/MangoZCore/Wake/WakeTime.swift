import Foundation

/// `wake_schedule` 的时间入参解析（P4 §6）：`after` 支持 `30m` / `2h` / `90s`（5 s–24 h，最小 1 min 生效）；
/// `at` 支持 ISO8601 或本地 `HH:MM`（下一次到来的该时刻）。
public enum WakeTime {
    /// 解析 `after` 文本为秒；不合法 / 超范围返回 nil。
    public static func parseAfter(_ text: String) -> TimeInterval? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count >= 2 else { return nil }
        let units: [(String, TimeInterval)] = [
            ("min", 60), ("sec", 1), ("hr", 3600),
            ("m", 60), ("h", 3600), ("s", 1),
        ]
        for (suffix, multiplier) in units where trimmed.hasSuffix(suffix) {
            let numberText = String(trimmed.dropLast(suffix.count))
                .trimmingCharacters(in: .whitespaces)
            guard let value = Double(numberText), value > 0 else { continue }
            let seconds = value * multiplier
            guard seconds >= 5, seconds <= 24 * 3600 else { return nil }
            return seconds
        }
        return nil
    }

    /// `after` 生效间隔：至少 1 分钟（5 s–59 s 抬到 60 s）。
    public static func effectiveAfter(_ seconds: TimeInterval) -> TimeInterval {
        max(60, seconds)
    }

    /// 解析带时区 ISO8601 或本地日期时间（`YYYY-MM-DD HH:mm[:ss]` / `YYYY-MM-DDTHH:mm[:ss]`，无时区按 `timeZone`）。
    public static func parseDateTime(_ text: String, timeZone: TimeZone) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let iso = Timestamp.parse(trimmed) {
            return iso
        }
        return parseLocalDateTime(trimmed, timeZone: timeZone)
    }

    /// 本地日期时间 `yyyy-MM-dd HH:mm[:ss]` / `yyyy-MM-ddTHH:mm[:ss]`（无时区，按 `timeZone`）；非法返回 nil。
    public static func parseLocalDateTime(_ text: String, timeZone: TimeZone) -> Date? {
        let normalized = text.replacingOccurrences(of: "T", with: " ")
        let halves = normalized.split(separator: " ", omittingEmptySubsequences: true)
        guard halves.count == 2 else { return nil }
        let dateParts = halves[0].split(separator: "-")
        let timeParts = halves[1].split(separator: ":")
        guard dateParts.count == 3, timeParts.count == 2 || timeParts.count == 3,
              let year = Int(dateParts[0]), let month = Int(dateParts[1]), let day = Int(dateParts[2]),
              let hour = Int(timeParts[0]), let minute = Int(timeParts[1])
        else { return nil }
        let second = timeParts.count == 3 ? Int(timeParts[2]) : 0
        guard let second,
              (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second)
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        guard let date = calendar.date(from: comps) else { return nil }
        // 拒绝 02-31 之类被自动进位的日期
        let back = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard back.year == year, back.month == month, back.day == day,
              back.hour == hour, back.minute == minute, back.second == second
        else { return nil }
        return date
    }

    /// 解析 `at`：ISO8601 / 本地日期时间直接取绝对时刻；`HH:MM` 取本地「下一次到来的该时刻」。
    public static func parseAt(_ text: String, now: Date, timeZone: TimeZone) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let absolute = parseDateTime(trimmed, timeZone: timeZone) {
            return absolute
        }
        let parts = trimmed.split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute)
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: now)
        guard let today = calendar.date(
            byAdding: .minute, value: hour * 60 + minute, to: start
        ) else { return nil }
        if today > now { return today }
        return calendar.date(byAdding: .day, value: 1, to: today)
    }
}
