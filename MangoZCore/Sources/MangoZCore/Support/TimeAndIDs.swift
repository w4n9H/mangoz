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
    /// 常规固定格式走手写快路径（避免 `ISO8601DateFormatter` 每次 ~35 µs）；其余仍交系统解析兜底。
    public static func parse(_ ts: String) -> Date? {
        var fast: Date?
        ts.utf8.withContiguousStorageIfAvailable { buffer in
            fast = parseFast(buffer)
        }
        if let fast { return fast }
        lock.lock()
        defer { lock.unlock() }
        if let date = isoFraction.date(from: ts) { return date }
        return isoPlain.date(from: ts)
    }

    /// 手写解析 `yyyy-MM-dd'T'HH:mm:ss[.SSS](Z|±HH:MM)`；格式 / 数值不合法返回 nil（交系统解析兜底）。
    private static func parseFast(_ b: UnsafeBufferPointer<UInt8>) -> Date? {
        func digit(_ i: Int) -> Int? {
            guard i < b.count else { return nil }
            let c = Int(b[i]) - 48
            return (0...9).contains(c) ? c : nil
        }
        func number(_ i: Int, _ length: Int) -> Int? {
            var value = 0
            for offset in 0..<length {
                guard let d = digit(i + offset) else { return nil }
                value = value * 10 + d
            }
            return value
        }
        guard b.count >= 20, b[4] == 45, b[7] == 45, b[10] == 84, b[13] == 58, b[16] == 58 else {
            return nil
        }
        guard let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
              let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2)
        else { return nil }
        var index = 19
        var fraction = 0.0
        if b[index] == 46 {
            index += 1
            // 常规是 3 位毫秒；其它位数交系统解析（避免与 ISO8601DateFormatter 的舍入口径不一致）
            guard index + 3 <= b.count,
                  let fractionMS = number(index, 3) else { return nil }
            index += 3
            fraction = Double(fractionMS) / 1000.0
        }
        guard index < b.count else { return nil }
        var offsetSeconds = 0
        let suffix = b[index]
        if suffix == 90 || suffix == 122 {
            index += 1
        } else if suffix == 43 || suffix == 45 {
            guard b.count == index + 6, b[index + 3] == 58,
                  let offsetHour = number(index + 1, 2),
                  let offsetMinute = number(index + 4, 2),
                  offsetHour <= 23, offsetMinute <= 59
            else { return nil }
            let sign = suffix == 43 ? 1 : -1
            offsetSeconds = sign * (offsetHour * 3600 + offsetMinute * 60)
            index += 6
        } else {
            return nil
        }
        guard index == b.count else { return nil }
        guard month >= 1, month <= 12, day >= 1, day <= daysInMonth(year: year, month: month),
              hour <= 23, minute <= 59, second <= 59
        else { return nil }
        let days = daysFromCivil(year: year, month: month, day: day)
        let seconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second - offsetSeconds)
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        default:
            let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            return leap ? 29 : 28
        }
    }

    /// 公历日期 → 1970-01-01 起的整天数（Howard Hinnant 算法）。
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(month <= 2 ? year - 1 : year)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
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
