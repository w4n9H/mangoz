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
}
