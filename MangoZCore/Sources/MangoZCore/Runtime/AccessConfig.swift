import Foundation

/// 访问档位（M 输入条底部「普通模式 / 时间盒 30 分钟 / 完全访问」；`system(config, key:"access")` → `meta.access`）。
/// - `.normal`：默认，四档 effect 闸门照旧（read 自动 / write 工作区内自动、出区确认 / external 确认卡 / irreversible 确认）。
/// - `.timeBoxed`：时间盒（30 分钟）——有效期内写 / 外部动作免确认卡，到期自动回落 `.normal`；不可逆动作仍至少确认一次；
///   醒来回合只读闸视同放开（仅有效期内）；`sudo` / `PathGate` 硬边界 / 预算 / 连接器 scope 不随档位放开。
/// - `.fullAccess`：持久化的免确认卡模式——写 / 删 / 命令 / 后台任务 / 生图 / 连接器写 / 成长确认修订 / wake 溢出
///   直接执行不再出卡；**不可逆动作仍至少确认一次**（P9.2 起）；醒来回合放开只读闸；仍保留参数校验、
///   `PathGate` 硬边界（`sudo`/`doas`、受保护目录、敏感文件、工作区外读）、成长冻结门与计费记录。
public enum AccessMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case normal
    case timeBoxed = "time_boxed"
    case fullAccess = "full_access"

    public var title: String {
        switch self {
        case .normal: return "普通模式"
        case .timeBoxed: return "时间盒"
        case .fullAccess: return "完全访问"
        }
    }

    /// 下拉菜单项文案（常驻按钮只显示 `title`，菜单里带一句行为说明）。
    public var menuTitle: String {
        switch self {
        case .normal: return "普通模式 · 动手前先问"
        case .timeBoxed: return "时间盒 30 分钟 · 暂时免确认卡"
        case .fullAccess: return "完全访问 · 不弹确认卡直接做"
        }
    }

    public var detail: String {
        switch self {
        case .normal: return "写文件、删东西、跑命令、发邮件、记成长都会先出确认卡，等你点头。"
        case .timeBoxed:
            return "30 分钟内写文件、删东西、跑命令、发邮件不再弹确认卡，到点自动回到普通模式；删除 / 不可逆动作仍会问一次，sudo、受保护目录、工作区外读仍会被拒。"
        case .fullAccess:
            return "不再弹确认卡，直接执行，后台唤醒也一样；删除 / 强制推送等不可逆动作仍会问一次；sudo、受保护目录、工作区外读仍会被拒。"
        }
    }
}

/// `meta.access` 配置（缺省 / 坏值回落 `.normal`）。
///
/// JSON 形状（schema 不变，仍走 `system(config, key:"access")`）：
/// - 普通 / 完全访问：`{"mode":"normal"}` / `{"mode":"full_access"}`（旧值原样兼容）；
/// - 时间盒：`{"mode":"time_boxed","expires_at":"<ISO8601>"}`；
/// - 到期回落留痕：`{"mode":"normal","expired_from":"time_boxed"}`（`expired_from` 只展示不参与判定）。
public struct AccessConfig: Equatable, Sendable {
    public var mode: AccessMode
    /// 时间盒到期时刻（仅 `mode == .timeBoxed` 时有值）。
    public var expiresAt: Date?
    /// 到期回落留痕字段（`"time_boxed"`）；只展示 / 审计，不参与档位判定。
    public var expiredFrom: String?

    /// 时间盒时长：30 分钟。
    public static let timeBoxDuration: TimeInterval = 1_800

    public init(mode: AccessMode = .normal, expiresAt: Date? = nil, expiredFrom: String? = nil) {
        self.mode = mode
        self.expiresAt = expiresAt
        self.expiredFrom = expiredFrom
    }

    /// 新开一个 30 分钟时间盒（`now` 起算）。
    public static func timeBox(now: Date, duration: TimeInterval = timeBoxDuration) -> AccessConfig {
        AccessConfig(mode: .timeBoxed, expiresAt: now.addingTimeInterval(duration))
    }

    /// 到期回落留痕配置（`mode` 仍是 `normal`，`expired_from` 记一笔）。
    public static var expiredTrace: AccessConfig {
        AccessConfig(mode: .normal, expiredFrom: AccessMode.timeBoxed.rawValue)
    }

    public init?(json: JSONValue) {
        guard let raw = json["mode"]?.stringValue,
              let mode = AccessMode(rawValue: raw)
        else { return nil }
        switch mode {
        case .timeBoxed:
            // `expires_at` 缺失 / 非法 → 回落普通模式（不留一个永不生效的时间盒）
            guard let text = json["expires_at"]?.stringValue,
                  let expires = Timestamp.parse(text)
            else {
                self.mode = .normal
                self.expiresAt = nil
                self.expiredFrom = AccessMode.timeBoxed.rawValue
                return
            }
            self.mode = .timeBoxed
            self.expiresAt = expires
            self.expiredFrom = json["expired_from"]?.stringValue
        case .normal, .fullAccess:
            self.mode = mode
            self.expiresAt = nil
            self.expiredFrom = json["expired_from"]?.stringValue
        }
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = ["mode": .string(mode.rawValue)]
        if mode == .timeBoxed, let expiresAt {
            object["expires_at"] = .string(Timestamp.string(from: expiresAt))
        }
        if let expiredFrom {
            object["expired_from"] = .string(expiredFrom)
        }
        return .object(object)
    }

    public var canonicalText: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? #"{"mode":"normal"}"#
    }

    // MARK: - 档位判定（纯函数）

    /// 时间盒在 `now` 是否仍有效（`expiresAt` 未到）。
    public func isTimeBoxActive(now: Date) -> Bool {
        guard mode == .timeBoxed, let expiresAt else { return false }
        return now < expiresAt
    }

    /// 实际生效档位：过期 / 缺到期时间的时间盒按普通模式算。
    public func effectiveMode(now: Date) -> AccessMode {
        switch mode {
        case .normal, .fullAccess:
            return mode
        case .timeBoxed:
            return isTimeBoxActive(now: now) ? .timeBoxed : .normal
        }
    }

    /// 是否处于「免确认卡」档位（完全访问，或时间盒有效期内）。
    public func isElevated(now: Date) -> Bool {
        let effective = effectiveMode(now: now)
        return effective == .timeBoxed || effective == .fullAccess
    }

    /// 是否需要写一条到期回落留痕（meta 仍是 `time_boxed` 且已到期）。
    public func needsExpiryTrace(now: Date) -> Bool {
        mode == .timeBoxed && !isTimeBoxActive(now: now)
    }

    // MARK: - 读投影

    /// 原始 `meta.access`（不做到期折算；留痕判定 / 读模型用）。
    public static func rawLoad(projector: Projector) -> AccessConfig {
        guard let text = try? projector.metaValue("access"),
              let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let config = AccessConfig(json: json)
        else { return AccessConfig() }
        return config
    }

    /// 生效配置：过期的时间盒直接视为 `.normal`（投影不可写；留痕由 `AccessExpiry` 写）。
    public static func load(projector: Projector, now: Date = Date()) -> AccessConfig {
        let raw = rawLoad(projector: projector)
        guard raw.mode == .timeBoxed, !raw.isTimeBoxActive(now: now) else { return raw }
        return AccessConfig(mode: .normal)
    }
}

/// 时间盒到期回落留痕（P9.2）：读到已过期的 `time_boxed` 时写一条
/// `system(config, key:"access", value:{mode:"normal", expired_from:"time_boxed"})`；幂等只写一次
/// （`meta.access` 落成 normal 后再查 `needsExpiryTrace` 即为 false；actor 串行防并发重复写）。
public actor AccessExpiry {
    public static let shared = AccessExpiry()

    public init() {}

    /// 已过期且尚未留痕 → 写一次回落事件并折库；返回是否写了。
    @discardableResult
    public func expireIfNeeded(
        projector: Projector,
        writer: LedgerWriter,
        now: Date = Date()
    ) async throws -> Bool {
        let raw = AccessConfig.rawLoad(projector: projector)
        guard raw.needsExpiryTrace(now: now) else { return false }
        let event = try await writer.appendSystemConfig(
            key: "access", value: AccessConfig.expiredTrace.json
        )
        try projector.apply(event)
        return true
    }
}
