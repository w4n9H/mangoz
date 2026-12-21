import Foundation

/// P7.2 `meta.eval.policy`（红线自动降级 / 手动恢复；[E §红线]）。
/// 覆盖优先级：policy > onboarding > 默认；只影响唤醒偏好，不改 onboarding 事件。
public struct EvalPolicy: Equatable, Sendable {
    public var proactivePausedUntil: Date?
    public var quietStart: String?
    public var quietEnd: String?
    public var proactiveDailyLimit: Int?
    public var thresholdVersion: String?

    public init(
        proactivePausedUntil: Date? = nil,
        quietStart: String? = nil,
        quietEnd: String? = nil,
        proactiveDailyLimit: Int? = nil,
        thresholdVersion: String? = nil
    ) {
        self.proactivePausedUntil = proactivePausedUntil
        self.quietStart = quietStart
        self.quietEnd = quietEnd
        self.proactiveDailyLimit = proactiveDailyLimit
        self.thresholdVersion = thresholdVersion
    }

    public static let empty = EvalPolicy()

    /// P7.7：设置层「评估」页签「恢复默认」写这条（`{"reset": true}`）——投影把整个 policy 清回空；
    /// 普通 patch 仍是局部合并（未写键保留）。
    public static let resetPatch: JSONValue = .object(["reset": .bool(true)])

    public var isEmpty: Bool {
        proactivePausedUntil == nil && quietStart == nil && quietEnd == nil
            && proactiveDailyLimit == nil && thresholdVersion == nil
    }

    public func merged(with patch: EvalPolicy) -> EvalPolicy {
        var out = self
        if let until = patch.proactivePausedUntil { out.proactivePausedUntil = until }
        if let start = patch.quietStart { out.quietStart = start }
        if let end = patch.quietEnd { out.quietEnd = end }
        if let limit = patch.proactiveDailyLimit { out.proactiveDailyLimit = limit }
        if let version = patch.thresholdVersion { out.thresholdVersion = version }
        return out
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [:]
        if let proactivePausedUntil {
            object["proactive_paused_until"] = .string(Timestamp.string(from: proactivePausedUntil))
        }
        if let quietStart { object["quiet_start"] = .string(quietStart) }
        if let quietEnd { object["quiet_end"] = .string(quietEnd) }
        if let proactiveDailyLimit { object["proactive_daily_limit"] = .int(Int64(proactiveDailyLimit)) }
        if let thresholdVersion { object["threshold_version"] = .string(thresholdVersion) }
        return .object(object)
    }

    public init?(json: JSONValue) {
        guard case .object = json else { return nil }
        if let raw = json.optionalString("proactive_paused_until") {
            self.proactivePausedUntil = Timestamp.parse(raw)
        } else {
            self.proactivePausedUntil = nil
        }
        self.quietStart = json.optionalString("quiet_start")
        self.quietEnd = json.optionalString("quiet_end")
        self.proactiveDailyLimit = json.optionalInt("proactive_daily_limit")
        self.thresholdVersion = json.optionalString("threshold_version")
    }

    public var canonicalJSON: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? "{}"
    }

    public static func decode(canonicalJSON: String) -> EvalPolicy? {
        guard let data = canonicalJSON.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return EvalPolicy(json: value)
    }

    /// 叠加到 onboarding 派生的偏好上：`paused` 期间日上限 0；静默覆盖；日上限取更小。
    public func applying(to base: RelationPreferences, now: Date) -> RelationPreferences {
        var prefs = base
        if let start = quietStart.flatMap(RelationPreferences.parseMinuteOfDay) {
            prefs.quietStartMinute = start
        }
        if let end = quietEnd.flatMap(RelationPreferences.parseMinuteOfDay) {
            prefs.quietEndMinute = end
        }
        if let until = proactivePausedUntil, until > now {
            prefs.proactiveDailyLimit = 0
        } else if let limit = proactiveDailyLimit {
            prefs.proactiveDailyLimit = max(0, min(prefs.proactiveDailyLimit, limit))
        }
        return prefs
    }
}
