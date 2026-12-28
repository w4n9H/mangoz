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
    /// 共享格式化器缓存：`DateFormatter` / `ISO8601DateFormatter` 构造很贵（每次 ~0.1 ms），
    /// 叙事层读模型对上千事件逐条格式化时按次新建会到秒级；这里统一缓存并加锁复用。
    private static let lock = NSLock()
    private static let isoFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    private static var formatterCache: [String: DateFormatter] = [:]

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

    /// 只显示时刻：`09:31`（叙事层事流 / 信任面共用一份缓存）。
    public static func hhmm(from date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "HH:mm", timeZone: timeZone)
    }

    /// `日` 的本地 00:00（解析失败返回 nil）。
    public static func startOfDay(_ day: String, timeZone: TimeZone = .current) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        let parser = formatterLocked(pattern: "yyyy-MM-dd", timeZone: timeZone)
        return parser.date(from: day)
    }

    /// 解析事件 / 过滤条件的 ISO8601 时间戳（带毫秒优先，退回不带毫秒）。
    public static func parse(_ ts: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        if let date = isoFraction.date(from: ts) { return date }
        return isoPlain.date(from: ts)
    }

    /// 自定义模式格式化（走同一份缓存；读模型按 `MM-dd` 等模式显示时用）。
    public static func format(_ date: Date, pattern: String, timeZone: TimeZone = .current) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatterLocked(pattern: pattern, timeZone: timeZone).string(from: date)
    }

    /// 调用方必须已持 `lock`。
    private static func formatterLocked(pattern: String, timeZone: TimeZone) -> DateFormatter {
        let key = "\(pattern)|\(timeZone.identifier)"
        if let cached = formatterCache[key] { return cached }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        formatterCache[key] = formatter
        return formatter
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
