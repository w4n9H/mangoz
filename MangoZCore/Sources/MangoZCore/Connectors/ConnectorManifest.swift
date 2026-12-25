import Foundation

/// 连接器事件订阅 / 轮询总开关（P7.5）。
/// 当前**暂停**（`false`）：连接器只保留操作能力（读 / 写工具）——连接时不自动订阅、
/// 不轮询、不产生 connector_event、`connector_subscribe` 不对模型开放。
/// 订阅相关代码全部保留；后续恢复只需把这里改回 `true`。
public enum ConnectorEventSubscriptions {
    public static let isEnabled = false
}

/// P7.2 连接器 manifest（唯一事实：`[T §连接器]` 五件事：id / auth / scopes / tools / events）。
public enum ConnectorAuthKind: String, Codable, Equatable, Sendable {
    /// 系统权限：EventKit（日历，无应用凭证）
    case systemPermission = "system_permission"
    /// 应用专用密码（邮件 IMAP/SMTP，凭证只在钥匙串）
    case password
    /// 系统自动化 / 命令行（备忘录 AppleScript、快捷指令 CLI；首次使用由 macOS 弹授权）
    case automation
    /// 本机直接可用（无需系统权限 / 凭证：地图 URL scheme、公开天气接口）
    case local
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

/// 通用审批卡字段（声明式 preview）：把 `args[arg]` 按 `label：值` 填进卡面；`required` 缺了就不出卡。
public struct ConnectorPreviewField: Equatable, Sendable, Codable {
    public let arg: String
    public let label: String
    public let required: Bool

    public init(arg: String, label: String, required: Bool = true) {
        self.arg = arg
        self.label = label
        self.required = required
    }
}

/// 写动作的通用审批卡模板；新连接器在 manifest 里声明即可，无需改 `ConnectorPlan` 的 switch。
public struct ConnectorPreviewSpec: Equatable, Sendable, Codable {
    public let title: String
    public let fields: [ConnectorPreviewField]
    public let effect: String
    public let note: String

    public init(
        title: String, fields: [ConnectorPreviewField], effect: String, note: String
    ) {
        self.title = title
        self.fields = fields
        self.effect = effect
        self.note = note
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
    /// 参数提示（`connector_list` 原样交给模型；没有参数的工具留空）
    public let argsHint: String?
    /// 通用审批卡模板（可选；没有时 `ConnectorPlan.makePreview` 走内置特例或最简卡）
    public let preview: ConnectorPreviewSpec?

    public init(
        name: String, title: String, effect: Effect, scope: String,
        idempotent: Bool = false, irreversible: Bool = false,
        argsHint: String? = nil,
        preview: ConnectorPreviewSpec? = nil
    ) {
        self.name = name
        self.title = title
        self.effect = effect
        self.scope = scope
        self.idempotent = idempotent
        self.irreversible = irreversible
        self.argsHint = argsHint
        self.preview = preview
    }
}

/// 声明式轮询：新连接器在 manifest 里写清「拉哪个只读工具、怎么抽 id / 版本 / 标题」，
/// `ConnectorHub.pollIfDue` 不再按连接器 id 写分支。
public struct ConnectorPollSpec: Equatable, Sendable, Codable {
    /// 轮询用的只读工具名
    public let tool: String
    /// 轮询工具参数
    public let args: JSONValue
    /// 从条目里取外部 id 的候选字段（按顺序）
    public let idKeys: [String]
    /// 从条目里取版本号（etag）的候选字段；空 = 只用 id 去重
    public let etagKeys: [String]
    /// 写进 payload 的 id 字段名（`event_id` / `message_id` / `reminder_id` …）
    public let idField: String
    /// 事件标题模板（`{title}` / `{subject}` …）
    public let titleTemplate: String
    /// 事件摘要模板（`{time}` 取 start / due / date 格式化 HH:mm）
    public let summaryTemplate: String
    /// 批量折叠（>5 条或离线 >12h）时的标题模板，`{count}` 替换条数
    public let batchTemplate: String

    public init(
        tool: String, args: JSONValue, idKeys: [String], etagKeys: [String] = [],
        idField: String, titleTemplate: String, summaryTemplate: String, batchTemplate: String
    ) {
        self.tool = tool
        self.args = args
        self.idKeys = idKeys
        self.etagKeys = etagKeys
        self.idField = idField
        self.titleTemplate = titleTemplate
        self.summaryTemplate = summaryTemplate
        self.batchTemplate = batchTemplate
    }
}

/// 声明式清晨快照：工具 / 参数 / 格式（日程逐行、收件箱单行、普通清单逐行）。
public struct ConnectorSnapshotSpec: Equatable, Sendable, Codable {
    public enum Format: String, Codable, Equatable, Sendable {
        case schedule
        case inbox
        case list
    }

    public let tool: String
    public let args: JSONValue
    /// 需要这个 scope 才拉快照
    public let scope: String
    /// 段头（`今日 24h 日历` / `未读邮件` / `待办提醒`）
    public let header: String
    /// 空的时候冒号后的文案（`没有日程` / `0 封`）
    public let emptyText: String
    public let format: Format
    /// 条目模板（`{time} {title}` / `{from}《{subject}》` / `{title}`）
    public let itemTemplate: String
    public let limit: Int
    /// inbox 格式的计数单位（默认「条」）
    public let countUnit: String?

    public init(
        tool: String, args: JSONValue, scope: String, header: String, emptyText: String,
        format: Format, itemTemplate: String, limit: Int, countUnit: String? = nil
    ) {
        self.tool = tool
        self.args = args
        self.scope = scope
        self.header = header
        self.emptyText = emptyText
        self.format = format
        self.itemTemplate = itemTemplate
        self.limit = limit
        self.countUnit = countUnit
    }
}

public struct ConnectorEventSpec: Equatable, Sendable, Codable {
    public let id: String
    public let title: String
    /// 轮询周期（分钟）：日历 5 / 邮件 10
    public let pollMinutes: Int
    /// 声明式轮询（nil = 不轮询）
    public let poll: ConnectorPollSpec?
    /// 订阅审批卡标题（缺省「订阅\(title)」）
    public let subscribeTitle: String?
    /// 订阅完成摘要（缺省「订阅了\(title)」）
    public let subscribeSummary: String?

    public init(
        id: String, title: String, pollMinutes: Int, poll: ConnectorPollSpec? = nil,
        subscribeTitle: String? = nil, subscribeSummary: String? = nil
    ) {
        self.id = id
        self.title = title
        self.pollMinutes = pollMinutes
        self.poll = poll
        self.subscribeTitle = subscribeTitle
        self.subscribeSummary = subscribeSummary
    }
}

/// 错误码（`connector_call` 写回 `tool_result(error_kind: tool_failed, message)` 内用 JSON 码；文案稳定）。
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
        case .connectorUnknown: return "没有这个连接器。"
        case .connectorNotConnected: return "还没连接这个连接器，先在设置 → 连接器页签里连上。"
        case .connectorExpired: return "连接器授权过期了，重新连一下；在此之前不会假装还能查。"
        case .scopeDenied: return "还没有这个操作的授权 scope，重新连接一下连接器即可恢复读权限。"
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
    /// 清晨简报快照（nil = 不进简报）
    public let snapshot: ConnectorSnapshotSpec?

    public init(
        id: String, name: String, auth: ConnectorAuthKind,
        scopes: [ConnectorScope], tools: [ConnectorToolSpec],
        events: [ConnectorEventSpec], snapshot: ConnectorSnapshotSpec? = nil
    ) {
        self.id = id
        self.name = name
        self.auth = auth
        self.scopes = scopes
        self.tools = tools
        self.events = events
        self.snapshot = snapshot
    }

    public func scope(_ id: String) -> ConnectorScope? {
        scopes.first { $0.id == id }
    }

    public func tool(_ name: String) -> ConnectorToolSpec? {
        tools.first { $0.name == name }
    }

    public var readScopes: [String] { scopes.filter { !$0.isWrite }.map(\.id) }
    public var writeScopes: [String] { scopes.filter { $0.isWrite }.map(\.id) }
    /// 连接时默认授予的 scope：读写全部（不再分只读默认 + 首次写升级卡）。
    public var defaultScopes: [String] { scopes.map(\.id) }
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
            ConnectorEventSpec(
                id: "calendar.event_near", title: "日程临近或变动", pollMinutes: 5,
                poll: ConnectorPollSpec(
                    tool: "calendar.list_events", args: .object(["days": .int(1)]),
                    idKeys: ["event_id", "id"], etagKeys: ["etag"], idField: "event_id",
                    titleTemplate: "日历：{title}", summaryTemplate: "{time} {title}",
                    batchTemplate: "离开期间日历有 {count} 条变动"
                ),
                subscribeTitle: "订阅日历事件", subscribeSummary: "订阅了日历事件"
            ),
        ],
        snapshot: ConnectorSnapshotSpec(
            tool: "calendar.list_events", args: .object(["days": .int(1)]),
            scope: "calendar.read", header: "今日 24h 日历", emptyText: "没有日程",
            format: .schedule, itemTemplate: "{time} {title}", limit: 5
        )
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
            ConnectorEventSpec(
                id: "mail.new_message", title: "新邮件", pollMinutes: 10,
                poll: ConnectorPollSpec(
                    tool: "mail.list_unread", args: .object(["limit": .int(20)]),
                    idKeys: ["message_id", "id"], etagKeys: [], idField: "message_id",
                    titleTemplate: "新邮件：{subject}", summaryTemplate: "{from}：{subject}",
                    batchTemplate: "离开期间新邮件 {count} 封"
                ),
                subscribeTitle: "订阅新邮件", subscribeSummary: "订阅了新邮件"
            ),
        ],
        snapshot: ConnectorSnapshotSpec(
            tool: "mail.list_unread", args: .object(["limit": .int(20)]),
            scope: "mail.read", header: "未读邮件", emptyText: "0 封",
            format: .inbox, itemTemplate: "{from}《{subject}》", limit: 3, countUnit: "封"
        )
    )

    public static let notes = ConnectorManifest(
        id: "notes",
        name: "备忘录",
        auth: .automation,
        scopes: [
            ConnectorScope(
                id: "notes.read",
                title: "搜索和读取你的备忘录（只读：不新建、不修改、不删除）",
                detail: "不能新建、修改、删除备忘录",
                isWrite: false
            ),
            ConnectorScope(
                id: "notes.write",
                title: "新建备忘录（每次都要你确认）",
                detail: "每次写都要你先点批准",
                isWrite: true
            ),
        ],
        tools: [
            ConnectorToolSpec(
                name: "notes.search", title: "搜备忘录",
                effect: .read, scope: "notes.read"
            ),
            ConnectorToolSpec(
                name: "notes.read", title: "读备忘录",
                effect: .read, scope: "notes.read"
            ),
            ConnectorToolSpec(
                name: "notes.create", title: "新建备忘录",
                effect: .external, scope: "notes.write", idempotent: true,
                preview: ConnectorPreviewSpec(
                    title: "改备忘录：新建备忘录",
                    fields: [
                        ConnectorPreviewField(arg: "title", label: "标题"),
                        ConnectorPreviewField(arg: "body", label: "正文", required: false),
                        ConnectorPreviewField(arg: "folder", label: "文件夹", required: false),
                    ],
                    effect: "会写进你的备忘录",
                    note: "批准后执行一次，30 分钟内有效"
                )
            ),
        ],
        events: []
    )

    public static let music = ConnectorManifest(
        id: "music",
        name: "音乐",
        auth: .automation,
        scopes: [
            ConnectorScope(
                id: "music.read",
                title: "查看音乐正在播放、搜歌、歌单与歌单曲目（只读：不控制播放、不改歌单）",
                detail: "不能切歌、不能调音量、不能新建或修改歌单",
                isWrite: false
            ),
            ConnectorScope(
                id: "music.control",
                title: "控制音乐播放 / 切歌 / 点歌 / 管理歌单（每次都要你确认；删歌单要确认两次）",
                detail: "每次控制或改歌单都要你先点批准；删歌单要两次确认",
                isWrite: true
            ),
        ],
        tools: [
            ConnectorToolSpec(
                name: "music.now_playing", title: "正在播放",
                effect: .read, scope: "music.read"
            ),
            ConnectorToolSpec(
                name: "music.search", title: "搜歌",
                effect: .read, scope: "music.read",
                argsHint: "query 歌名 / 歌手 / 专辑关键词（必填）；可选 limit（1-10，默认 5）"
            ),
            ConnectorToolSpec(
                name: "music.playlists", title: "列歌单",
                effect: .read, scope: "music.read",
                argsHint: "可选 limit（1-100，默认 50）"
            ),
            ConnectorToolSpec(
                name: "music.playlist_tracks", title: "看歌单曲目",
                effect: .read, scope: "music.read",
                argsHint: "playlist 歌单名（必填）；可选 limit（1-50，默认 20）"
            ),
            ConnectorToolSpec(
                name: "music.play", title: "点歌播放",
                effect: .external, scope: "music.control",
                argsHint: "query 歌名 / 关键词（必填）；可选 artist 歌手",
                preview: ConnectorPreviewSpec(
                    title: "控制音乐：点歌播放",
                    fields: [
                        ConnectorPreviewField(arg: "query", label: "歌名 / 关键词"),
                        ConnectorPreviewField(arg: "artist", label: "歌手", required: false),
                    ],
                    effect: "会切到这首歌并开始播放",
                    note: "批准后执行一次，30 分钟内有效"
                )
            ),
            ConnectorToolSpec(
                name: "music.playpause", title: "播放 / 暂停",
                effect: .external, scope: "music.control",
                preview: ConnectorPreviewSpec(
                    title: "控制音乐：播放 / 暂停",
                    fields: [],
                    effect: "会切换音乐播放状态",
                    note: "批准后执行一次，30 分钟内有效"
                )
            ),
            ConnectorToolSpec(
                name: "music.next", title: "下一首",
                effect: .external, scope: "music.control",
                preview: ConnectorPreviewSpec(
                    title: "控制音乐：下一首",
                    fields: [],
                    effect: "会切到下一首",
                    note: "批准后执行一次，30 分钟内有效"
                )
            ),
            ConnectorToolSpec(
                name: "music.previous", title: "上一首",
                effect: .external, scope: "music.control",
                preview: ConnectorPreviewSpec(
                    title: "控制音乐：上一首",
                    fields: [],
                    effect: "会切回上一首",
                    note: "批准后执行一次，30 分钟内有效"
                )
            ),
            ConnectorToolSpec(
                name: "music.create_playlist", title: "新建歌单",
                effect: .external, scope: "music.control",
                argsHint: "name 歌单名（必填）；可选 songs 歌曲数组（每项写歌名，或 {query, artist}）",
                preview: ConnectorPreviewSpec(
                    title: "音乐歌单：新建歌单",
                    fields: [
                        ConnectorPreviewField(arg: "name", label: "歌单名"),
                        ConnectorPreviewField(arg: "songs", label: "要加的歌", required: false),
                    ],
                    effect: "会在「音乐」里新建歌单；带了歌曲会一并加进去",
                    note: "批准后执行一次，30 分钟内有效"
                )
            ),
            ConnectorToolSpec(
                name: "music.add_to_playlist", title: "往歌单加歌",
                effect: .external, scope: "music.control",
                argsHint: "playlist 歌单名（必填）；songs 歌曲数组（必填，每项写歌名，或 {query, artist}）",
                preview: ConnectorPreviewSpec(
                    title: "音乐歌单：往歌单加歌",
                    fields: [
                        ConnectorPreviewField(arg: "playlist", label: "歌单"),
                        ConnectorPreviewField(arg: "songs", label: "要加的歌"),
                    ],
                    effect: "会从曲库里找这些歌加进歌单（已在歌单里的跳过）",
                    note: "批准后执行一次，30 分钟内有效"
                )
            ),
            ConnectorToolSpec(
                name: "music.remove_from_playlist", title: "从歌单移除歌曲",
                effect: .external, scope: "music.control",
                argsHint: "playlist 歌单名（必填）；songs 歌曲数组（必填，每项写歌名，或 {query, artist}）",
                preview: ConnectorPreviewSpec(
                    title: "音乐歌单：从歌单移除歌曲",
                    fields: [
                        ConnectorPreviewField(arg: "playlist", label: "歌单"),
                        ConnectorPreviewField(arg: "songs", label: "要移除的歌"),
                    ],
                    effect: "会把这些歌从歌单移出（曲库里的歌不会删）",
                    note: "批准后执行一次，30 分钟内有效"
                )
            ),
            ConnectorToolSpec(
                name: "music.delete_playlist", title: "删歌单",
                effect: .irreversible, scope: "music.control", irreversible: true,
                argsHint: "playlist 歌单名（必填）",
                preview: ConnectorPreviewSpec(
                    title: "音乐歌单：删除歌单",
                    fields: [
                        ConnectorPreviewField(arg: "playlist", label: "歌单"),
                    ],
                    effect: "会删掉这个歌单（歌单里的歌不会从曲库删除）",
                    note: "第一次确认后还会再问一次，第二次批准才删除"
                )
            ),
        ],
        events: []
    )

    public static let shortcuts = ConnectorManifest(
        id: "shortcuts",
        name: "快捷指令",
        auth: .automation,
        scopes: [
            ConnectorScope(
                id: "shortcuts.read",
                title: "查看你装好的快捷指令（只读：不运行）",
                detail: "不能运行快捷指令",
                isWrite: false
            ),
            ConnectorScope(
                id: "shortcuts.write",
                title: "运行快捷指令（每次都要你确认）",
                detail: "每次运行都要你先点批准",
                isWrite: true
            ),
        ],
        tools: [
            ConnectorToolSpec(
                name: "shortcuts.list", title: "列快捷指令",
                effect: .read, scope: "shortcuts.read"
            ),
            ConnectorToolSpec(
                name: "shortcuts.run", title: "运行快捷指令",
                effect: .external, scope: "shortcuts.write",
                preview: ConnectorPreviewSpec(
                    title: "运行快捷指令",
                    fields: [
                        ConnectorPreviewField(arg: "name", label: "快捷指令"),
                    ],
                    effect: "会运行这个快捷指令，做什么由快捷指令自己决定",
                    note: "批准后运行一次，30 分钟内有效"
                )
            ),
        ],
        events: []
    )

    public static let safari = ConnectorManifest(
        id: "safari",
        name: "Safari",
        auth: .automation,
        scopes: [
            ConnectorScope(
                id: "safari.read",
                title: "查看 Safari 打开的标签页和当前网页文字（只读：不点按钮、不填表单、不跑 JavaScript）",
                detail: "不能点击页面按钮、不能填表、不能运行 JavaScript、不能修改网页",
                isWrite: false
            ),
            ConnectorScope(
                id: "safari.write",
                title: "在 Safari 里打开网页（每次都要你确认）",
                detail: "每次打开网页都要你先点批准",
                isWrite: true
            ),
        ],
        tools: [
            ConnectorToolSpec(
                name: "safari.list_tabs", title: "看打开的标签页",
                effect: .read, scope: "safari.read"
            ),
            ConnectorToolSpec(
                name: "safari.current_page", title: "读当前网页",
                effect: .read, scope: "safari.read"
            ),
            ConnectorToolSpec(
                name: "safari.open_url", title: "打开网页",
                effect: .external, scope: "safari.write",
                preview: ConnectorPreviewSpec(
                    title: "在 Safari 打开网页",
                    fields: [
                        ConnectorPreviewField(arg: "url", label: "网址"),
                    ],
                    effect: "会在 Safari 里打开这个网页",
                    note: "批准后打开一次，30 分钟内有效"
                )
            ),
        ],
        events: []
    )

    public static let maps = ConnectorManifest(
        id: "maps",
        name: "地图",
        auth: .local,
        scopes: [
            ConnectorScope(
                id: "maps.open",
                title: "在 Apple 地图里搜索地点 / 规划路线（每次都要你确认；不读你的位置）",
                detail: "只把搜索词或起终点交给地图 App，不读你的位置、不读地图历史",
                isWrite: true
            ),
        ],
        tools: [
            ConnectorToolSpec(
                name: "maps.search", title: "在地图搜地点",
                effect: .external, scope: "maps.open",
                preview: ConnectorPreviewSpec(
                    title: "在地图搜地点",
                    fields: [
                        ConnectorPreviewField(arg: "query", label: "搜什么"),
                    ],
                    effect: "会打开地图 App 搜索这个地点",
                    note: "批准后打开一次，30 分钟内有效"
                )
            ),
            ConnectorToolSpec(
                name: "maps.directions", title: "规划路线",
                effect: .external, scope: "maps.open",
                preview: ConnectorPreviewSpec(
                    title: "在地图规划路线",
                    fields: [
                        ConnectorPreviewField(arg: "from", label: "起点", required: false),
                        ConnectorPreviewField(arg: "to", label: "终点"),
                        ConnectorPreviewField(arg: "mode", label: "方式", required: false),
                    ],
                    effect: "会打开地图 App 规划这条路线",
                    note: "批准后打开一次，30 分钟内有效"
                )
            ),
        ],
        events: []
    )

    public static let weather = ConnectorManifest(
        id: "weather",
        name: "天气",
        auth: .local,
        scopes: [
            ConnectorScope(
                id: "weather.read",
                title: "查指定城市的当前天气和短期预报（只读：不读你的位置；联网查公开天气数据）",
                detail: "不能改任何设置、不读你的位置；只把城市名发给公开天气接口",
                isWrite: false
            ),
        ],
        tools: [
            ConnectorToolSpec(
                name: "weather.current", title: "现在天气",
                effect: .read, scope: "weather.read"
            ),
            ConnectorToolSpec(
                name: "weather.forecast", title: "查天气预报",
                effect: .read, scope: "weather.read"
            ),
        ],
        events: []
    )

    public static let all: [ConnectorManifest] = [
        calendar, mail, notes, music, shortcuts, safari, maps, weather,
    ]

    public static func manifest(id: String) -> ConnectorManifest? {
        all.first { $0.id == id }
    }
}
