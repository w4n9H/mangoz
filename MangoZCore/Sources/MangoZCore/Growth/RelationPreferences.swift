import Foundation

/// 关系初始（L2）落到唤醒系统的偏好：静默时段 + 主动开口日上限。
/// 缺省 `.default` 与 P4 常量逐项相等（未 onboarding 的旧数据行为不变）。
public struct RelationPreferences: Equatable, Sendable {
    public var quietStartMinute: Int
    public var quietEndMinute: Int
    public var proactiveDailyLimit: Int

    public init(
        quietStartMinute: Int = WakeLimits.quietStartMinute,
        quietEndMinute: Int = WakeLimits.quietEndMinute,
        proactiveDailyLimit: Int = WakeLimits.proactiveSpeakDailyLimit
    ) {
        self.quietStartMinute = Self.isValidMinute(quietStartMinute)
            ? quietStartMinute : WakeLimits.quietStartMinute
        self.quietEndMinute = Self.isValidMinute(quietEndMinute)
            ? quietEndMinute : WakeLimits.quietEndMinute
        self.proactiveDailyLimit = max(0, proactiveDailyLimit)
    }

    /// P4 常量默认值（23:30–08:00、主动 3 次/天）。
    public static let `default` = RelationPreferences(
        quietStartMinute: WakeLimits.quietStartMinute,
        quietEndMinute: WakeLimits.quietEndMinute,
        proactiveDailyLimit: WakeLimits.proactiveSpeakDailyLimit
    )

    /// 从投影 meta.onboarding 现读（每 tick / 每次判定调用）；缺失 / 非法回落 `.default`。
    /// P7.3：再叠 `meta.eval.policy`（红线降级 / 手动恢复；policy > onboarding > 默认）。
    public static func current(projector: Projector, now: Date = Date()) -> RelationPreferences {
        let answers = try? projector.onboardingAnswers()
        let base = from(answers ?? nil)
        let policy = (try? projector.evalPolicy()) ?? .empty
        return policy.applying(to: base, now: now)
    }

    /// 从 onboarding 答案派生；`nil` / 非法值回落 `.default`。
    public static func from(_ answers: OnboardingAnswers?) -> RelationPreferences {
        guard let answers else { return .default }
        let start = parseMinuteOfDay(answers.quietStart) ?? WakeLimits.quietStartMinute
        let end = parseMinuteOfDay(answers.quietEnd) ?? WakeLimits.quietEndMinute
        let quietStart = start == end ? WakeLimits.quietStartMinute : start
        let quietEnd = start == end ? WakeLimits.quietEndMinute : end
        return RelationPreferences(
            quietStartMinute: quietStart,
            quietEndMinute: quietEnd,
            proactiveDailyLimit: answers.proactive.dailyProactiveLimit
        )
    }

    /// 该分钟是否落在静默窗口内：含起点、不含终点；支持跨午夜与非跨午夜；
    /// 起止相同视为无静默窗口。
    public func isQuiet(minuteOfDay: Int) -> Bool {
        if quietStartMinute == quietEndMinute { return false }
        if quietStartMinute > quietEndMinute {
            return minuteOfDay >= quietStartMinute || minuteOfDay < quietEndMinute
        }
        return minuteOfDay >= quietStartMinute && minuteOfDay < quietEndMinute
    }

    /// `22:00–07:00`
    public var quietWindowText: String {
        Self.formatMinute(quietStartMinute) + "–" + Self.formatMinute(quietEndMinute)
    }

    /// 严格 `HH:mm`（两位时、两位分，00:00–23:59）→ 分钟数；其余 nil。
    public static func parseMinuteOfDay(_ text: String) -> Int? {
        let bytes = Array(text.utf8)
        guard bytes.count == 5, bytes[2] == UInt8(ascii: ":") else { return nil }
        let digits = [bytes[0], bytes[1], bytes[3], bytes[4]]
        guard digits.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else {
            return nil
        }
        let hour = Int(bytes[0] - UInt8(ascii: "0")) * 10 + Int(bytes[1] - UInt8(ascii: "0"))
        let minute = Int(bytes[3] - UInt8(ascii: "0")) * 10 + Int(bytes[4] - UInt8(ascii: "0"))
        guard (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return hour * 60 + minute
    }

    public static func formatMinute(_ minute: Int) -> String {
        String(format: "%02d:%02d", minute / 60, minute % 60)
    }

    private static func isValidMinute(_ minute: Int) -> Bool {
        (0..<1440).contains(minute)
    }
}
