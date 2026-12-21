import Foundation

/// P7.2 连接器 manifest（唯一事实：`[T §连接器]` 五件事：id / auth / scopes / tools / events）。
public enum ConnectorAuthKind: String, Codable, Equatable, Sendable {
    /// 系统权限：EventKit（日历，无应用凭证）
    case systemPermission = "system_permission"
    /// 应用专用密码（邮件 IMAP/SMTP，凭证只在钥匙串）
    case password
}

public struct ConnectorScope: Equatable, Sendable, Codable {
    public let id: String
    /// 中文「能做什么」（逐字，设置层「连接器」页签与授权卡共用）
    public let title: String
    /// 「不能做什么」
    public let detail: String
    public let isWrite: Bool

    public init(id: String, title: String, detail: String, isWrite: Bool) {
        self.id = id
        self.title = title
        self.detail = detail
        self.isWrite = isWrite
    }
}

public struct ConnectorToolSpec: Equatable, Sendable, Codable {
    public let name: String
    public let title: String
    public let effect: Effect
    /// 所需 scope id（`calendar.read` / `calendar.write` …）
    public let scope: String
    public let idempotent: Bool
    public let irreversible: Bool

    public init(
        name: String, title: String, effect: Effect, scope: String,
        idempotent: Bool = false, irreversible: Bool = false
    ) {
        self.name = name
        self.title = title
        self.effect = effect
        self.scope = scope
        self.idempotent = idempotent
        self.irreversible = irreversible
    }
}

public struct ConnectorEventSpec: Equatable, Sendable, Codable {
    public let id: String
    public let title: String
    /// 轮询周期（分钟）：日历 5 / 邮件 10
    public let pollMinutes: Int

    public init(id: String, title: String, pollMinutes: Int) {
        self.id = id
        self.title = title
        self.pollMinutes = pollMinutes
    }
}

/// 错误码（`connector.call` 写回 `tool_result(error_kind: tool_failed, message)` 内用 JSON 码；文案稳定）。
public enum ConnectorErrorCode: String, Error, Equatable, Sendable, CaseIterable, Codable {
    case connectorUnknown = "connector_unknown"
    case connectorNotConnected = "connector_not_connected"
    case connectorExpired = "connector_expired"
    case scopeDenied = "scope_denied"
    case argsInvalid = "args_invalid"
    case unknownTool = "unknown_tool"
    case connectorWriteFailed = "connector_write_failed"
    case writeUnverified = "write_unverified"
    case capabilityDisabled = "capability_disabled"
    case connectorTimeout = "connector_timeout"
    /// 外部内容不得触发写 / 订阅
    case untrustedBlocked = "untrusted_blocked"

    public var message: String {
        switch self {
        case .connectorUnknown: return "没有这个连接器（只支持日历 / 邮件）。"
        case .connectorNotConnected: return "还没连接这个连接器，先在设置 → 连接器页签里连上。"
        case .connectorExpired: return "连接器授权过期了，重新连一下；在此之前不会假装还能查。"
        case .scopeDenied: return "还没有这个操作的授权 scope，先在设置 → 连接器页签里开启。"
        case .argsInvalid: return "参数不对，没有执行。"
        case .unknownTool: return "这个连接器没有这个动作。"
        case .connectorWriteFailed: return "连接器写失败，没有留下副作用。"
        case .writeUnverified: return "写后读回没对上，已留回执待查。"
        case .capabilityDisabled: return "这一周这项还关着（狗粮阶段）。"
        case .connectorTimeout: return "连接器超时了。"
        case .untrustedBlocked: return "外部内容不能触发这个动作。"
        }
    }
}

public struct ConnectorManifest: Equatable, Sendable, Codable {
    public let id: String
    public let name: String
    public let auth: ConnectorAuthKind
    public let scopes: [ConnectorScope]
    public let tools: [ConnectorToolSpec]
    public let events: [ConnectorEventSpec]
    public let defaultReadScopes: [String]

    public init(
        id: String, name: String, auth: ConnectorAuthKind,
        scopes: [ConnectorScope], tools: [ConnectorToolSpec],
        events: [ConnectorEventSpec], defaultReadScopes: [String]
    ) {
        self.id = id
        self.name = name
        self.auth = auth
        self.scopes = scopes
        self.tools = tools
        self.events = events
        self.defaultReadScopes = defaultReadScopes
    }

    public func scope(_ id: String) -> ConnectorScope? {
        scopes.first { $0.id == id }
    }

    public func tool(_ name: String) -> ConnectorToolSpec? {
        tools.first { $0.name == name }
    }

    public var readScopes: [String] { scopes.filter { !$0.isWrite }.map(\.id) }
    public var writeScopes: [String] { scopes.filter { $0.isWrite }.map(\.id) }
}

public enum ConnectorManifests {
    public static let calendar = ConnectorManifest(
        id: "calendar",
        name: "日历",
        auth: .systemPermission,
        scopes: [
            ConnectorScope(
                id: "calendar.read",
                title: "查看你未来 60 天日程（只读：不新建、不修改、不删除）",
                detail: "不能新建、修改、删除日程",
                isWrite: false
            ),
            ConnectorScope(
                id: "calendar.write",
                title: "创建 / 删除日程（每次都要你确认；删除要确认两次）",
                detail: "每次写都要你先点批准；删除要两次确认",
                isWrite: true
            ),
        ],
        tools: [
            ConnectorToolSpec(
                name: "calendar.list_events", title: "查日程",
                effect: .read, scope: "calendar.read"
            ),
            ConnectorToolSpec(
                name: "calendar.create_event", title: "新建日程",
                effect: .external, scope: "calendar.write", idempotent: true
            ),
            ConnectorToolSpec(
                name: "calendar.delete_event", title: "删日程",
                effect: .irreversible, scope: "calendar.write", irreversible: true
            ),
        ],
        events: [
            ConnectorEventSpec(id: "calendar.event_near", title: "日程临近或变动", pollMinutes: 5),
        ],
        defaultReadScopes: ["calendar.read"]
    )

    public static let mail = ConnectorManifest(
        id: "mail",
        name: "邮件",
        auth: .password,
        scopes: [
            ConnectorScope(
                id: "mail.read",
                title: "读取收件箱里最近的邮件（只读：不发信、不删除、不点链接）",
                detail: "不能发信、不能删除、不点邮件里的链接",
                isWrite: false
            ),
            ConnectorScope(
                id: "mail.write",
                title: "代你发邮件（每次都要你确认，发完给回执）",
                detail: "每次发信都要你先点批准",
                isWrite: true
            ),
        ],
        tools: [
            ConnectorToolSpec(
                name: "mail.list_unread", title: "看未读邮件",
                effect: .read, scope: "mail.read"
            ),
            ConnectorToolSpec(
                name: "mail.search", title: "搜邮件",
                effect: .read, scope: "mail.read"
            ),
            ConnectorToolSpec(
                name: "mail.read", title: "读邮件正文",
                effect: .read, scope: "mail.read"
            ),
            ConnectorToolSpec(
                name: "mail.send", title: "发邮件",
                effect: .external, scope: "mail.write", idempotent: true
            ),
        ],
        events: [
            ConnectorEventSpec(id: "mail.new_message", title: "新邮件", pollMinutes: 10),
        ],
        defaultReadScopes: ["mail.read"]
    )

    public static let all: [ConnectorManifest] = [calendar, mail]

    public static func manifest(id: String) -> ConnectorManifest? {
        all.first { $0.id == id }
    }
}
