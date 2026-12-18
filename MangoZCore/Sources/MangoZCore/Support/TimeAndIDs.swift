import Foundation

/// 时间来源：核心不直接 `Date()`，一律从这里取（测试 / 回放可拨表）。
public protocol Clock: Sendable {
    func now() -> Date
}

public struct SystemClock: Clock {
    public init() {}
    public func now() -> Date { Date() }
}

/// 测试 / 回放用：固定在某一刻。
public struct FixedClock: Clock {
    public let instant: Date
    public init(_ instant: Date) { self.instant = instant }
    public func now() -> Date { instant }
}

/// ISO8601 时间戳：带毫秒和时区，例如 `2026-12-18T09:31:22.418+08:00`（技术方案① §03）。
public enum Timestamp {
    /// `2026-12-18T09:31:22.418+08:00`
    public static func string(from date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX", timeZone: timeZone)
    }

    /// 文件名用：`20261218-093122-418`（无冒号，可排序）。
    public static func fileStamp(from date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "yyyyMMdd-HHmmss-SSS", timeZone: timeZone)
    }

    /// 提示词用：`2026-12-18 09:31`（分钟精度，不带时区后缀）。
    public static func minuteString(from date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "yyyy-MM-dd HH:mm", timeZone: timeZone)
    }

    /// 本地日历日：`2026-12-18`。
    public static func dayString(from date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "yyyy-MM-dd", timeZone: timeZone)
    }

    /// `日` 的本地 00:00（解析失败返回 nil）。
    public static func startOfDay(_ day: String, timeZone: TimeZone = .current) -> Date? {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.calendar = Calendar(identifier: .gregorian)
        parser.timeZone = timeZone
        parser.dateFormat = "yyyy-MM-dd"
        return parser.date(from: day)
    }

    /// 解析事件 / 过滤条件的 ISO8601 时间戳（带毫秒优先，退回不带毫秒）。
    public static func parse(_ ts: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: ts) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: ts)
    }

    private static func format(_ date: Date, pattern: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

/// 回合短 id：`t_` + 4 位十六进制（如 `t_7f3a`）；实体 id（`ep_` / `gp_` / `pr_` / `p_`）由同一来源生成。测试可注入固定实现。
public struct IDGen: Sendable {
    private let makeTurn: @Sendable () -> String
    private let makeEntity: @Sendable (String) -> String

    public init(
        turn: @escaping @Sendable () -> String = { IDGen.randomTurnID() },
        entity: @escaping @Sendable (String) -> String = { IDGen.randomEntityID(prefix: $0) }
    ) {
        self.makeTurn = turn
        self.makeEntity = entity
    }

    public func turnID() -> String { makeTurn() }

    /// `prefix` 为 `ep_` / `gp_` / `pr_` / `p_`（P2 §5）。
    public func entityID(prefix: String) -> String { makeEntity(prefix) }

    public static func randomTurnID() -> String {
        "t_" + String(format: "%04x", UInt16.random(in: UInt16.min...UInt16.max))
    }

    public static func randomEntityID(prefix: String) -> String {
        prefix + String(format: "%08x", UInt32.random(in: UInt32.min...UInt32.max))
    }
}
