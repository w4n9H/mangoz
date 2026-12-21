import Foundation

/// ISO 周辅助（本地时区，周一起）：周键 `YYYY-Www`、本周窗口、上一完整周窗口。
/// P6 漂移探针 / 自动修订周预算 / `UsageMeter` 周桶共用同一口径。
public enum ISOWeek {
    /// `2026-W52`（ISO 周年 + 两位周号，周一起算）。
    public static func key(for date: Date, timeZone: TimeZone = .current) -> String {
        let calendar = isoCalendar(timeZone)
        let year = calendar.component(.yearForWeekOfYear, from: date)
        let week = calendar.component(.weekOfYear, from: date)
        return String(format: "%04d-W%02d", year, week)
    }

    /// 该时刻所在 ISO 周的窗口 `[周一 00:00, 下周一 00:00)`。
    public static func window(containing date: Date, timeZone: TimeZone = .current) -> (start: Date, end: Date) {
        let calendar = isoCalendar(timeZone)
        let start = calendar.dateInterval(of: .weekOfYear, for: date)?.start
            ?? calendar.startOfDay(for: date)
        let end = calendar.date(byAdding: .day, value: 7, to: start)
            ?? start.addingTimeInterval(7 * 86_400)
        return (start, end)
    }

    /// 上一个完整 ISO 周窗口（漂移探针评估窗口）：`[上周一 00:00, 本周一 00:00)`。
    public static func previousWeekWindow(
        containing date: Date, timeZone: TimeZone = .current
    ) -> (start: Date, end: Date) {
        let current = window(containing: date, timeZone: timeZone)
        let start = isoCalendar(timeZone).date(byAdding: .day, value: -7, to: current.start)
            ?? current.start.addingTimeInterval(-7 * 86_400)
        return (start, current.start)
    }

    private static func isoCalendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        return calendar
    }
}
