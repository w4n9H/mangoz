import Foundation

/// 访问模式（M 输入条底部「普通模式 / 完全访问」；`system(config, key:"access")` → `meta.access`）。
/// - `.normal`：默认，四档 effect 闸门照旧（read 自动 / write 工作区内自动、出区确认 / external 确认卡 / irreversible 双确认）。
/// - `.fullAccess`：持久化的免确认卡模式——写 / 删 / 命令 / 后台任务 / 生图 / 连接器写与删 / 成长确认修订 / wake 溢出全部
///   直接执行不再出卡（不可逆动作也免卡），醒来回合也放开只读闸；仍保留参数校验、PathGate 硬边界
///   （`sudo`/`doas`、受保护目录、敏感文件、工作区外读）、成长冻结门与计费记录。
public enum AccessMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case normal
    case fullAccess = "full_access"

    public var title: String {
        switch self {
        case .normal: return "普通模式"
        case .fullAccess: return "完全访问"
        }
    }

    /// 下拉菜单项文案（常驻按钮只显示 `title`，菜单里带一句行为说明）。
    public var menuTitle: String {
        switch self {
        case .normal: return "普通模式 · 动手前先问"
        case .fullAccess: return "完全访问 · 不弹确认卡直接做"
        }
    }

    public var detail: String {
        switch self {
        case .normal: return "写文件、删东西、跑命令、发邮件、记成长都会先出确认卡，等你点头。"
        case .fullAccess:
            return "不再弹确认卡，直接执行，删除 / 强制推送 / 后台唤醒也一样；sudo、受保护目录、工作区外读仍会被拒。"
        }
    }
}

/// `meta.access` 配置（缺省 / 坏值回落 `.normal`）。
public struct AccessConfig: Equatable, Sendable {
    public var mode: AccessMode

    public init(mode: AccessMode = .normal) {
        self.mode = mode
    }

    public init?(json: JSONValue) {
        guard let raw = json["mode"]?.stringValue,
              let mode = AccessMode(rawValue: raw)
        else { return nil }
        self.mode = mode
    }

    public var json: JSONValue {
        .object(["mode": .string(mode.rawValue)])
    }

    public var canonicalText: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? #"{"mode":"normal"}"#
    }

    public static func load(projector: Projector) -> AccessConfig {
        guard let text = try? projector.metaValue("access"),
              let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let config = AccessConfig(json: json)
        else { return AccessConfig() }
        return config
    }
}
