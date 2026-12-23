import Foundation

/// 设置层「允许锁屏运行」三档（`system(config, key:"power")` → `meta.power`）。
/// - `.off`：不保持唤醒，设备按系统设置正常休眠（只防 App Nap，不阻止空闲睡眠 / 熄屏）。
/// - `.keepAwake`：屏幕正常熄灭，禁止系统空闲睡眠（后台心跳 / 夜间整理照常跑，较省电）。
/// - `.keepDisplayOn`：同时禁止屏幕熄灭与系统空闲睡眠（保持屏幕常亮，较耗电）。
/// 合盖睡眠无法靠应用活动阻止；完全退出应用也不会后台运行。
public enum LockScreenRunMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case off
    case keepAwake = "keep_awake"
    case keepDisplayOn = "keep_display_on"

    public var title: String {
        switch self {
        case .off: return "关闭"
        case .keepAwake: return "熄屏后保持唤醒"
        case .keepDisplayOn: return "保持屏幕常亮"
        }
    }

    public var detail: String {
        switch self {
        case .off: return "不保持唤醒，设备按系统设置正常休眠。"
        case .keepAwake: return "屏幕会正常熄灭，后台心跳与夜间整理照常执行，较省电。"
        case .keepDisplayOn: return "屏幕不会熄灭，可随时查看任务，较耗电。"
        }
    }
}

public struct LockScreenRunConfig: Equatable, Sendable {
    public var mode: LockScreenRunMode

    public init(mode: LockScreenRunMode = .keepAwake) {
        self.mode = mode
    }

    public init?(json: JSONValue) {
        guard let raw = json["mode"]?.stringValue,
              let mode = LockScreenRunMode(rawValue: raw)
        else { return nil }
        self.mode = mode
    }

    public var json: JSONValue {
        .object(["mode": .string(mode.rawValue)])
    }

    public var canonicalText: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? #"{"mode":"keep_awake"}"#
    }

    public static func load(projector: Projector) -> LockScreenRunConfig {
        guard let text = try? projector.metaValue("power"),
              let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let config = LockScreenRunConfig(json: json)
        else { return LockScreenRunConfig() }
        return config
    }
}
