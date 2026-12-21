import Foundation

/// `wake.schedule` 的时间入参解析（P4 §6）：`after` 支持 `30m` / `2h` / `90s`（5 s–24 h，最小 1 min 生效）；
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

    /// 解析 `at`：ISO8601 直接取绝对时刻；`HH:MM` 取本地「下一次到来的该时刻」。
    public static func parseAt(_ text: String, now: Date, timeZone: TimeZone) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let iso = Timestamp.parse(trimmed) {
            return iso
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
