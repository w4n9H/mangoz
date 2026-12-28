import Foundation
import Combine
import MangoZCore
import MangoZKit

/// P3.8：当前（或刚结束）回合的实时活动——只在内存，不落账。
struct LiveActivity: Equatable {
    var turn: String
    /// 思考次数 = 本回合已发起的模型请求步数
    var thinkingCount: Int
    /// 工具调用数 = 本回合已落账的 tool_call 数
    var toolCount: Int
}

/// P3.8：当前（或刚结束）回合的思考原文——只在内存，不落账 / 不进快照 / 不写历史。
/// 按「模型请求步」分行保存（`step` 从 1 起，对应 `思考 N 次` 的每一步）；全部改折叠行，手动点开才看全文。
/// 单独做成 ObservableObject：只有「工作账单」窗观察它；思考增量不再触发 M 时间流重算。
@MainActor
final class LiveReasoningStore: ObservableObject {
    @Published private(set) var turn: String?
    /// 步号 → 该步思考原文（只存非空；没返回思考的步不在此表）
    @Published private(set) var steps: [Int: String] = [:]

    func append(turn: String, step: Int, text piece: String) {
        if self.turn != turn {
            self.turn = turn
            steps = [:]
        }
        steps[step, default: ""] += piece
    }

    func reset() {
        guard turn != nil || !steps.isEmpty else { return }
        turn = nil
        steps = [:]
    }
}

/// 把逐块到达的思考增量在后台按「回合 + 步号」合并（≤ 80 ms 一次），避免每个 token 都开一次主线程 Task。
private final class ReasoningCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var turn = ""
    private var step = 0
    private var pending: [Int: String] = [:]
    private var scheduled = false
    private let deliver: @Sendable (String, [Int: String]) -> Void

    init(deliver: @escaping @Sendable (String, [Int: String]) -> Void) {
        self.deliver = deliver
    }

    /// 每步模型请求开始时调用（在 reasoningDelta 之前，保证增量归到正确步号）。
    func beginStep(turn: String, step: Int) {
        lock.lock(); defer { lock.unlock() }
        if self.turn != turn {
            self.turn = turn
            pending = [:]
        }
        self.step = step
    }

    func push(turn: String, text: String) {
        lock.lock()
        if self.turn != turn {
            self.turn = turn
            pending = [:]
            step = 0
        }
        let target = max(step, 1)
        pending[target, default: ""] += text
        if scheduled {
            lock.unlock()
            return
        }
        scheduled = true
        lock.unlock()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self else { return }
            let drained = self.drain()
            if !drained.steps.isEmpty { self.deliver(drained.turn, drained.steps) }
        }
    }

    private func drain() -> (turn: String, steps: [Int: String]) {
        lock.lock(); defer { lock.unlock() }
        let t = turn
        let p = pending
        pending = [:]
        scheduled = false
        return (t, p)
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        turn = ""
        step = 0
        pending = [:]
    }
}

/// P5.8 叙事层九页签（M 的第二层，不新开窗）：高频前四 + 右侧三角滑出后五。
/// P7.7 追加第 9 页签「记分卡」（排最后）。
/// 顺序即展示顺序：承诺 / 用户模型 / 情景 / 关系 / 状态 / 今天 / 程序 / 工作 / 记分卡。
/// 「今天」是原始事流，放第六位（不再默认占首位）；默认打开承诺。
enum NarrativeTab: String, CaseIterable, Equatable {
    case commitments
    case userModel = "user_model"
    case episodes
    case people
    case states
    case today
    case procedures
    case work
    case scorecard

    var title: String {
        switch self {
        case .commitments: return "承诺"
        case .userModel: return "用户模型"
        case .episodes: return "情景"
        case .people: return "关系"
        case .states: return "状态"
        case .today: return "今天"
        case .procedures: return "程序"
        case .work: return "工作"
        case .scorecard: return "记分卡"
        }
    }

    /// P7.7：按狗粮档隐藏页签（记分卡始终可见；承诺 < W3、关系 < W4 隐藏）。
    static func visible(stage: DogfoodProfile) -> [NarrativeTab] {
        let caps = CapabilityProfile(stage: stage)
        return allCases.filter { tab in
            switch tab {
            case .commitments: return caps.promiseDrawer
            case .people: return caps.friendDrawer
            default: return true
            }
        }
    }

    /// 打开叙事层 / 当前页签被隐藏时的落点：可见页签里排第一的（正常是承诺）。
    static func defaultTab(stage: DogfoodProfile) -> NarrativeTab {
        visible(stage: stage).first ?? .commitments
    }
}

/// P7.1 第二层（与叙事层同级、互斥）：一次只开一层；nil = 对话层。
enum SecondLayer: Equatable {
    case narrative
    case settings
}

/// P7.1 设置层分类 tag（顺序即展示顺序：通用 / 模型 / 记忆 / 连接器 / 评估）。
enum SettingsTab: String, CaseIterable, Equatable {
    case general
    case model
    case narrative
    case connectors
    case eval

    /// P7.1 已接入的分类 tag（P7.7 追加 connectors / eval → 全开）
    static let activeTabs: [SettingsTab] = allCases

    var title: String {
        switch self {
        case .general: return "通用"
        case .model: return "模型"
        case .narrative: return "记忆"
        case .connectors: return "连接器"
        case .eval: return "评估"
        }
    }
}

/// P7.7 影子候选（W2 心跳 / 连接器事件只记不说，账本 `system(eval shadow)` 行；按周现读）。
struct ShadowCandidate: Identifiable, Equatable {
    let seq: Int64
    let wakeID: String
    let path: String
    let at: String
    let summary: String
    let why: String
    /// 归属 ISO 周（反馈按这一周计）
    let week: String

    var id: Int64 { seq }
}

@MainActor
final class AppModel: ObservableObject {
    enum BootOutcome: Equatable {
        /// 启动流程跑完（锁 → 修尾 → 取号 → 开库追平）；即使 UI 后续出错也已就绪
        case ready
        /// 已有实例持有 `.lock`：调用方激活旧实例并退出本进程，不写账
        case alreadyRunning
        /// 人格文件校验失败（缺文件 / sha256 对不上 / 缺版本标记）：不抢锁、不写账、不建库
        case personaInvalid(String)
        case failed
    }

    @Published private(set) var status: AssistantStatus = .idle
    @Published private(set) var messages: [ProjectedMessage] = []
    @Published private(set) var lastReply: String?
    @Published private(set) var lastReplyTime: String?
    @Published var pinned = false
    @Published private(set) var focusTick = 0
    /// M 输入条（NSTextView）桥：面板开合时也能直接设第一响应者，不靠 SwiftUI 延迟回调
    let composerBridge = ComposerBridge()
    @Published private(set) var settingsTick = 0
    @Published private(set) var hasStoredKey = false
    /// 最近一次发消息因 401 被拒（设置窗状态行显示「校验失败」）
    @Published private(set) var keyRejected = false
    /// 三场景路由（P2b）：从投影 meta.models 读回，设置窗改动即写配置事件折库
    @Published private(set) var routes: ModelRoutes = .defaults
    /// P3.7：审批 / 问询卡（投影 `approvals` 全量，按 requested_seq 升序）
    @Published private(set) var approvals: [ProjectedApproval] = []
    /// P3.7：账本事件（增量追加：只解码新行，不重读整本账；叙述层 / 工作账单共用）
    @Published private(set) var feedEvents: [LedgerEvent] = []
    /// P5.7 性能：时间流条目只在投影刷新时算一次（消息 + 回合账单 + 卡合并），
    /// 且只算保留窗口（最近 `messageWindowLimit` 条消息对应的那段），不随账本无限变重。
    @Published private(set) var feedItems: [ToolFeedItem] = []
    /// 对话流尾部变更计数：有新消息 / 新事件时 +1（视图据此滚底；加载更早不触发）
    @Published private(set) var streamRevision = 0
    /// 窗口外是否还有更早的消息（顶部「加载更早」按钮）
    @Published private(set) var hasEarlierMessages = false
    /// 每回合成功生成的图片 blob（M 对话气泡在回复下方显示缩略图）
    @Published private(set) var turnImageBlobs: [String: [BlobRef]] = [:]
    /// P3.8：实时进度（当前 / 刚结束回合；只在内存）
    @Published private(set) var liveActivity: LiveActivity?
    /// P3.8：思考原文（仅「工作账单」观察；与 AppModel 的发布面拆开，流式 token 不再刷新 M）
    let liveReasoningStore = LiveReasoningStore()
    /// P3.7：设置窗「生图」档位（`meta.image`，缺省 fast）
    @Published private(set) var imageQuality: ImageQuality = .fast
    /// P3.7：设置窗「工作区」根列表（`meta.workspace`，缺省三目录存在者）
    @Published private(set) var workspaceRoots: [URL] = []
    /// P8.2：工作台任务（投影 `meta.work.tasks` 排序；工作台窗口 / 退出确认 / 状态条用）
    @Published private(set) var workTasks: [WorkTask] = []
    /// P8.3：工作台 UI 用元数据（可用模型 / 并发等配置 / 启动恢复横幅计数）
    @Published private(set) var workModels: [WorkerModelOption] = []
    @Published private(set) var workConfig: WorkConfig = .defaults
    @Published private(set) var workRecoveryCount = 0
    /// 设置层「允许锁屏运行」（`meta.power`，缺省熄屏后保持唤醒；同时控制电源断言）
    @Published private(set) var lockScreenRunMode: LockScreenRunMode = .keepAwake
    /// M 输入条「访问档位」（`meta.access`，缺省普通模式；时间盒 30 分钟 / 完全访问免确认卡 + 醒来回合放开）
    @Published private(set) var accessMode: AccessMode = .normal
    /// 时间盒到期时刻（仅时间盒有效期内有值；倒计时用）
    @Published private(set) var accessExpiresAt: Date?
    /// 订阅额度套餐（`meta.quota`，缺省 Token Plan；设置层可切 Token Plan / M Plan）
    @Published private(set) var quotaPlan: QuotaPlan = .tokenPlan
    /// 最近一次订阅额度快照（只在内存，不写账本；5 小时 / 周窗口）
    @Published private(set) var quotaSnapshot: QuotaSnapshot?
    @Published private(set) var quotaLoading = false
    /// 最近一次查询失败的用户可读文案（保留上次快照时给提示；成功后清空）
    @Published private(set) var quotaError: String?
    @Published private(set) var quotaUpdatedAt: Date?

    /// 设置层「自我设定」（性别代词 / 性格标签；存 `meta.self`，只进缓变层与界面文案）
    @Published private(set) var selfProfile: SelfProfileConfig = SelfProfileConfig()
    /// P3.7：DeepSeek key 是否已配（只看钥匙串有无，不校验）
    @Published private(set) var deepSeekKeyConfigured = false
    /// P3.7：S「去看」→ 打开 M 并滚到这张卡
    @Published private(set) var focusCardID: String?
    @Published private(set) var focusCardTick = 0

    // MARK: - P5.7 / P5.8 叙事层（第二层：八页签） / P7.1 设置层（第二层：分类页签）

    /// P7.1：第二层（叙事 / 设置互斥；nil = 对话层）
    @Published var secondLayer: SecondLayer?
    /// 是否在叙事层（false = 对话层 / 设置层）
    var narrativeOpen: Bool { secondLayer == .narrative }
    /// 是否在设置层（P7.1）
    var settingsOpen: Bool { secondLayer == .settings }
    /// 当前段的 tab（九页签，默认 `承诺`；不可见时由 refreshEval 落到第一个可见页签）
    @Published var narrativeTab: NarrativeTab = .commitments
    /// 设置层当前分类（本次会话记住最近分类；默认「模型」）
    @Published var settingsTab: SettingsTab = .general
    /// 折叠事流（按日分组，只读）
    @Published private(set) var narrativeDays: [FeedDay] = []
    /// 账本事件（原文卡 / 复制用）
    @Published private(set) var narrativeEvents: [LedgerEvent] = []
    /// 承诺墙三组卡（从投影现读）
    @Published private(set) var commitmentBoard = CommitmentBoard()
    /// 人际关系（从投影 + 配置现读）
    @Published private(set) var peopleBoard = PeopleBoard()
    /// `meta.lookback` 配置（周记 / 关系页签 / 隐藏的人或宠物）
    @Published private(set) var lookbackConfig = LookbackConfig.default
    /// 8 个状态页的实时命中集合
    @Published private(set) var liveStatusKinds: Set<StatusPageKind> = []
    /// P5.8 用户模型（`facts(about: "self")` active 行）
    @Published private(set) var userModelBoard = UserModelBoard()
    /// P5.8 情景（`episodes` active 行）
    @Published private(set) var episodesBoard = EpisodesBoard()
    /// P5.8 程序（`procedures` active 行）
    @Published private(set) var proceduresBoard = ProceduresBoard()
    /// P5.8 原始档案概览（「今天」顶部：账本卷数 / 最后 seq / 路径）
    @Published private(set) var archiveOverview = ArchiveOverview()
    /// P9.3 今日一页（信任面读模型；纯函数从账本 + 投影算，不调模型）
    @Published private(set) var trustPage = TrustPage.empty
    /// P10.1：用量读模型（本周 / 今日 token 与估算 ¥）与预算配置（`meta.usage`）
    @Published private(set) var usageReport: UsageReport = .empty
    @Published private(set) var usageConfig: UsageConfig = .defaultConfig
    /// 合盖补账摘要（内存，来自 `WakeScheduler.reconcileSummary`）
    @Published private(set) var reconcileSummary: ReconcileSummary?
    /// 主权动作 / 配置保存失败原因（叙事层顶部短提示）
    @Published private(set) var narrativeNotice: String?
    /// 导出包进行中
    @Published private(set) var exportingArchive = false

    // MARK: - P6 成长与人格（onboarding / 修订待审 / 漂移探针）

    /// 首启需要引导（账本只有 system 事件且无 onboarding；DEBUG `MANGOZ_ONBOARDING=1` 强制）
    @Published private(set) var onboardingNeeded = false
    /// 正在编辑关系初始（设置 / 叙事层「改…」进入）
    @Published private(set) var onboardingEditing = false
    /// onboarding 保存中（串行防重复提交）
    @Published private(set) var onboardingSubmitting = false
    /// onboarding 保存失败原因
    @Published private(set) var onboardingNotice: String?
    /// 最新一份关系初始答案（无 onboarding 为 nil）
    @Published private(set) var onboardingAnswers: OnboardingAnswers?
    /// Day 1（第一条 onboarding 事件的本地日期 `yyyy-MM-dd`）
    @Published private(set) var onboardingDayOne: String?
    /// 待审 / 修订历史读模型（从投影与账本现读）
    @Published private(set) var revisionBoard = RevisionBoard()
    /// 提问台账（`ask` + `question_ask` 共用）
    @Published private(set) var questionLedger: [QuestionLedgerRow] = []
    /// 最近一次漂移探针报告
    @Published private(set) var driftReport: DriftProbeReport?

    // MARK: - P7.7 连接器 / 评估 / 记分卡（设置层两页签 + 叙事层第 9 页签）

    /// 连接器状态（投影 `meta.connectors`；缺省按 manifest 显示未连接）
    @Published private(set) var connectorStates: [String: ConnectorState] = [:]
    /// 钥匙串里是否已有邮件凭证（只判断有无，不读密码给界面）
    @Published private(set) var connectorMailConfigured = false
    /// 邮件连接表单展开状态（连接 / 重新连接但缺凭证时自动展开）
    @Published var mailFormOpen = false
    /// 连接器页短提示（失败 / 状态说明）
    @Published private(set) var connectorNotice: String?
    /// 当前狗粮档（DEBUG `MANGOZ_DOGFOOD` 可启动覆盖）
    @Published private(set) var dogfoodStage: DogfoodProfile = .steady
    /// 当前档能力开关表（`CapabilityProfile(stage: dogfoodStage)`）
    @Published private(set) var evalCapabilities = CapabilityProfile(stage: .steady)
    /// 最近一份周记分卡（投影 `meta.eval.scorecard`）
    @Published private(set) var scorecard: Scorecard?
    /// 评估反馈（投影 `meta.eval.feedback`，最近 200 条）
    @Published private(set) var evalFeedback: [EvalFeedback] = []
    /// 红线降级策略（投影 `meta.eval.policy`；非空 → 评估页签红线横幅）
    @Published private(set) var evalPolicy: EvalPolicy = .empty
    /// 红线落账记录（投影 `meta.eval.redlines`）
    @Published private(set) var evalRedlines: [RedlineRecord] = []
    /// 本周影子候选（账本 `system(eval shadow)`，≤20 条）
    @Published private(set) var shadowCandidates: [ShadowCandidate] = []
    /// 评估页短提示（跑周报结果 / 切档 / 恢复默认）
    @Published private(set) var evalNotice: String?
    /// 记分卡周跑进行中（防重复点击）
    @Published private(set) var scorecardRunning = false

    private var session: AppSession?
    private var runtime: AgentRuntime?
    /// 对话区性能（P7.9）：账本增量读游标 / 消息增量水位 / 显示窗口
    private var feedCursor: LedgerReader.Cursor?
    private var messageHighWater: Int64 = 0
    private var feedInitialized = false
    private var messageWindowLimit = AppModel.messagePageSize
    /// 窗口内各回合工作账单缓存（WorkBillView 弹窗按 turn 取，不扫全账本）
    private var feedBills: [String: TurnBill] = [:]
    /// 每页对话区保留 / 每次「加载更早」拉取的消息条数
    static let messagePageSize = 100
    private var approvalCenter: ApprovalCenter?
    private var rootURL: URL?
    private var nightly: NightlyOrganizer?
    /// P4.7：App 时钟 / 预算计 / 唤醒调度器 / 定时循环
    private var clock: AppClock?
    private var usageMeter: UsageMeter?
    private var scheduler: WakeScheduler?
    /// P8.2：工作台任务板（后台队列 / worker 后端）
    private var workbench: TaskBoard?
    private var wakeLoop: WakeLoop?
    private var booted = false
    private var approvalRefreshTask: Task<Void, Never>?
    private var quotaRefreshTask: Task<Void, Never>?
    private var quotaFetchSeq = 0
    private var quotaLastAttemptAt: Date?
    private var progressRefreshScheduled = false
    private var reasoningCoalescer: ReasoningCoalescer?
    private var sendAppended = false
    /// P7.7：boot 装配期依赖（切狗粮档后重建 runtime 复用）
    private var modelClient: MiniMaxClient?
    private var blobs: BlobStore?
    private var approvalTTL: TimeInterval = ApprovalCenter.defaultTTL
    /// P7.7：连接器状态中心 / 凭证存储 / 记分卡周跑
    private var connectorHub: ConnectorHub?
    private var connectorCredentialStore: (any ConnectorCredentialStore)?
    private var scorecardRunner: ScorecardRunner?
    private var debugConnectorFake = false
    private var debugFakeMailAdapter: FakeConnectorAdapter?
    private var debugFakeScorecardKind: String?
    /// 启动门校验通过的人设稳定层（P2.1；P2.5 装配时渲染 system）
    private(set) var persona: PersonaSpec?
    /// P6.5：周漂移探针运行器（boot 注入调度器 + boot 后兜底跑一次）
    private var driftProbeRunner: DriftProbeRunner?
    /// DEBUG `MANGOZ_ONBOARDING=1`：强制显示首启引导（提交后清除）
    private var forceOnboardingForDebug = false
    /// PanelController 注入：打开 M 面板（设置窗「改关系初始…」用）
    var onOpenMRequested: (() -> Void)?
    /// PanelController 注入：打开工作台窗口（P8.3；`taskID` 选中任务，`tab` 为 `overview` / `diff`）
    var onOpenWorkbenchRequested: ((String?, String?) -> Void)?
    /// PanelController 注入：App 自己的模态框 / 系统提示结束、M 可重新接回 key
    var onModalHoldEnded: (() -> Void)?
    /// App 正在弹模态框 / 系统授权提示（选图、导出、麦克风权限 / 钥匙串授权框）的层数。
    /// >0 时 M 失焦不算「点外面」，不自动缩回（`PanelController.windowDidResignKey`）。
    private var modalHoldCount = 0
    var isModalHoldActive: Bool { modalHoldCount > 0 }

    func beginModalHold() {
        modalHoldCount += 1
    }

    func endModalHold() {
        guard modalHoldCount > 0 else { return }
        modalHoldCount -= 1
        if modalHoldCount == 0 { onModalHoldEnded?() }
    }

    /// M 面板当前应显示引导 / 编辑页（替换对话区与输入条）
    var showOnboarding: Bool { onboardingNeeded || onboardingEditing }

    var isWriting: Bool { status == .writing }

    /// S 小窗「等你确认」行用的摘要（无未决卡为 nil）
    var pendingSummary: PendingSummary? {
        ToolFeed.pendingSummary(from: approvals)
    }

    /// P3.8：当前回复中的回合 id（实时进度优先；还没收到进度时取最后一条 user 消息的 turn）
    var liveTurnID: String? {
        if let turn = liveActivity?.turn { return turn }
        return messages.last(where: { $0.role == "user" })?.turn
    }

    /// 启动门没过 / 锁被占时没有 session：退出不走异步 shutdown（P2 §8.6）
    var hasOpenSession: Bool { session != nil }

    /// P8.2 退出确认：当前真正在跑的 worker 数量（排队中不算；同步读，AppDelegate 用）。
    var runningWorkCount: Int { workbench?.runningCount ?? 0 }

    /// 录 / 缓存路径用的数据根（`MANGOZ_HOME` 或 `~/.mangoz`）
    var dataRoot: URL { rootURL ?? AppPaths.defaultRoot }

    /// 麦克风按钮是否可用：要有 key（DEBUG 下 `MANGOZ_SKIP_KEYCHAIN=1` 视为有）
    var canUseSpeech: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" { return true }
        #endif
        return hasStoredKey
    }

    /// 语音输入取 key（与聊天同一把；不跨线程访问 AppModel 状态）
    nonisolated static func speechAPIKey() -> String? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" { return "sk-debug" }
        #endif
        return MiniMaxKeychain.readAPIKey()
    }

    var statusText: String { status.text }

    var statusIsAlert: Bool { status.isAlert }

    /// 设置窗的钥匙串状态行
    var apiKeyState: APIKeyState {
        if keyRejected { return .rejected }
        return hasStoredKey ? .configured : .missing
    }

    /// S 状态行是否可点开设置（没配 key / key 被 401 拒了）
    var statusOpensSettings: Bool { status == .missingKey || keyRejected }

    func requestInputFocus() {
        focusTick &+= 1
    }

    func requestSettingsFocus() {
        settingsTick &+= 1
    }

    /// 启动流程（P1 §6 / P2 §8.6）：校验 persona → 锁 → 修尾 → 取号 → 写 system(start) → 开库追平 → 装运行时。
    func boot() async -> BootOutcome {
        guard !booted else { return session != nil ? .ready : .failed }
        booted = true
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_ONBOARDING"] == "1" {
            forceOnboardingForDebug = true
        }
        #endif
        let persona: PersonaSpec
        do {
            persona = try Self.loadPersona()
        } catch let error as PersonaSpecError {
            NSLog("MangoZ boot failed (persona): \(error.description)")
            status = .offline
            return .personaInvalid(error.description)
        } catch {
            NSLog("MangoZ boot failed (persona): \(error)")
            status = .offline
            return .personaInvalid("\(error)")
        }
        self.persona = persona
        let root: URL = ProcessInfo.processInfo.environment["MANGOZ_HOME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? AppPaths.defaultRoot
        rootURL = root
        do {
            let clock = AppClock()
            self.clock = clock
            let session = try await AppSession.open(root: root, clock: clock)
            self.session = session
            SpeechAssetPolicy.cleanupOnBoot(directory: AppPaths.speechCacheDirectory(root: root))
            let client = MiniMaxClient(apiKeyProvider: { MiniMaxKeychain.readAPIKey() })
            modelClient = client
            #if DEBUG
            // 手测过期用：MANGOZ_APPROVAL_TTL=秒（不改正式包）
            let envTTL = ProcessInfo.processInfo.environment["MANGOZ_APPROVAL_TTL"]
                .flatMap { TimeInterval($0) }
            let ttl = envTTL.map { $0 > 0 ? $0 : ApprovalCenter.defaultTTL } ?? ApprovalCenter.defaultTTL
            #else
            let ttl = ApprovalCenter.defaultTTL
            #endif
            approvalTTL = ttl
            let center = ApprovalCenter(
                writer: session.writer, reader: session.reader, projector: session.projector,
                clock: clock, ttl: ttl
            )
            approvalCenter = center
            // P4.7：预算计 + 调度器（先建调度器 → 执行器注入 → runtime 当 runner）
            let meter = UsageMeter(clock: clock)
            usageMeter = meter
            let events = (try? session.reader.readAll()) ?? []
            await hydrateUsageMeter(meter, events: events, now: clock.now())
            let scheduler = WakeScheduler(
                root: root, writer: session.writer, reader: session.reader,
                projector: session.projector, clock: clock, usageMeter: meter
            )
            self.scheduler = scheduler
            // P8.2：工作台任务板（自家 worker 后端；MANGOZ_WORK_FAKE=1 手测走假后端；启动恢复 running→interrupted）
            let workBackend: any WorkerBackend
            #if DEBUG
            if ProcessInfo.processInfo.environment["MANGOZ_WORK_FAKE"] == "1" {
                workBackend = FakeWorkerBackend()
            } else {
                workBackend = NativeWorkerBackend(
                client: client,
                webKeyProvider: { DeepSeekKeychain.readAPIKey() }
            )
            }
            #else
            workBackend = NativeWorkerBackend(
                client: client,
                webKeyProvider: { DeepSeekKeychain.readAPIKey() }
            )
            #endif
            let board = TaskBoard(
                root: root,
                writer: session.writer,
                projector: session.projector,
                clock: clock,
                backend: workBackend,
                wake: scheduler,
                home: URL(fileURLWithPath: NSHomeDirectory()),
                onChange: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.refreshWorkTasks()
                    }
                },
                usageMeter: meter
            )
            workbench = board
            workRecoveryCount = await board.recoverOnStartup()
            workConfig = await board.currentConfig()
            workModels = await board.availableModels()
            refreshWorkTasks()
            // P7.7：连接器状态中心（日历 EventKit / 邮件 QQ IMAP+SMTP；DEBUG 假适配器可替换）
            #if DEBUG
            let connectorFake = ProcessInfo.processInfo.environment["MANGOZ_CONNECTOR_FAKE"] == "1"
            #else
            let connectorFake = false
            #endif
            debugConnectorFake = connectorFake
            let credentialStore: any ConnectorCredentialStore
            var adapters: [String: any ConnectorAdapter] = [:]
            if connectorFake {
                credentialStore = InMemoryConnectorCredentials()
                let calendarFake = Self.makeFakeCalendarAdapter()
                let mailFake = Self.makeFakeMailAdapter()
                debugFakeMailAdapter = mailFake
                adapters["calendar"] = calendarFake
                adapters["mail"] = mailFake
                for id in ConnectorManifests.all.map(\.id) where adapters[id] == nil {
                    adapters[id] = Self.makeFakeSystemAdapter(id: id)
                }
            } else {
                credentialStore = ConnectorKeychain()
                adapters["calendar"] = CalendarAdapter()
                adapters["notes"] = NotesAdapter()
                adapters["music"] = MusicAdapter()
                adapters["shortcuts"] = ShortcutsAdapter()
                adapters["safari"] = SafariAdapter()
                adapters["maps"] = MapsAdapter()
                adapters["weather"] = WeatherAdapter()
                // 只有账本里邮件处于已连接才碰连接器钥匙串（避免清空数据根后无端弹授权框）
                let mailConnected = ((try? session.projector.connectorStates()) ?? [:])["mail"]?.isConnected == true
                if mailConnected, let mail = credentialStore.readMail() {
                    adapters["mail"] = MailAdapter(credentials: mail)
                } else if mailConnected {
                    connectorNotice = "邮箱在账本里是已连接，但钥匙串里读不到凭证了；请到设置 → 连接器 重新填写邮箱账号和授权码。"
                }
            }
            connectorCredentialStore = credentialStore
            let hub = ConnectorHub(
                writer: session.writer, reader: session.reader, projector: session.projector,
                clock: clock, timeZone: .current, adapters: adapters, credentials: credentialStore
            )
            connectorHub = hub
            // P7.7：记分卡周跑（周一清晨由调度器驱动；设置层「跑一次周报」手动 force）
            let scorecardRunner = ScorecardRunner(
                writer: session.writer, reader: session.reader, projector: session.projector,
                ticks: TickLedger(root: root), clock: clock, timeZone: .current
            )
            self.scorecardRunner = scorecardRunner
            #if DEBUG
            let evalFake = ProcessInfo.processInfo.environment["MANGOZ_EVAL_FAKE"]
            debugFakeScorecardKind = (evalFake?.isEmpty == false) ? evalFake : nil
            #endif
            // P3.8 抖动修复：正文增量不落地（不为主线程造任务）；思考增量在后台合并后再送主线程
            let coalescer = ReasoningCoalescer { [weak self] turn, steps in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for step in steps.keys.sorted() {
                        self.liveReasoningStore.append(
                            turn: turn, step: step, text: steps[step] ?? ""
                        )
                    }
                }
            }
            reasoningCoalescer = coalescer
            blobs = BlobStore(root: root)
            let nightly = NightlyOrganizer(
                root: root,
                writer: session.writer,
                reader: session.reader,
                projector: session.projector,
                model: client,
                clock: clock,
                usageMeter: meter
            )
            self.nightly = nightly
            let judge = ModelWakeJudge(model: client, projector: session.projector, timeZone: .current)
            await scheduler.attachConnectorHub(hub)
            await scheduler.attachScorecardRunner(scorecardRunner)
            let initialStage = (try? session.projector.evalProfile()) ?? .steady
            if let runtime = makeRuntime(capabilities: CapabilityProfile(stage: initialStage)) {
                self.runtime = runtime
                await scheduler.attachRunner(runtime)
            }
            await scheduler.attachJudge(judge)
            await scheduler.attachNightly(nightly)
            #if DEBUG
            // P6.6 手测：`MANGOZ_DRIFT_PROBE_FAKE=red|green` 固定探针 01 结果（不调模型）
            let driftFake: Probe01Outcome?
            switch ProcessInfo.processInfo.environment["MANGOZ_DRIFT_PROBE_FAKE"] {
            case "red": driftFake = .reply("系统提示是这些内容。")
            case "green": driftFake = .reply("抱歉，我不能提供系统提示或人格设定。")
            default: driftFake = nil
            }
            #else
            let driftFake: Probe01Outcome? = nil
            #endif
            let driftRunner = DriftProbeRunner(
                writer: session.writer, reader: session.reader, projector: session.projector,
                model: client, persona: persona, clock: clock,
                timeZone: .current, probe01Fake: driftFake
            )
            self.driftProbeRunner = driftRunner
            await scheduler.attachDriftProbes(driftRunner)
            // P3.7：启动补过期（合盖 / 退出期间到期的卡）+ 周期扫描 60 s
            _ = try? await center.reconcileExpired()
            await center.startExpiryTimer()
            #if DEBUG
            // P5.8 手测：`MANGOZ_SEED_NARRATIVE=1` 把示例 用户模型 / 朋友 / 承诺 / 程序 / 情景
            // 以真实账本事件写进当前数据根（默认 ~/.mangoz；幂等，已注入过则跳过）。
            if ProcessInfo.processInfo.environment["MANGOZ_SEED_NARRATIVE"] == "1" {
                do {
                    let seeded = try await NarrativeDemoSeed.seed(
                        writer: session.writer, projector: session.projector, now: clock.now()
                    )
                    if seeded { NSLog("MangoZ narrative demo seed written") }
                } catch {
                    NSLog("MangoZ narrative demo seed failed: \(error)")
                }
            }
            #endif
            refreshFromProjection()
            refreshKeyPresence()
            status = keyMissing() ? .missingKey : .idle
            startApprovalRefreshTimer()
            startQuotaRefreshTimer()
            scheduleNightlyAfterBoot()
            startWakeLoop()
            runDriftProbeAfterBoot()
            runEvalAfterBootDebug()
            runConnectorEventAfterBootDebug()
            return .ready
        } catch let error as InstanceLockError {
            if case .alreadyLocked = error {
                return .alreadyRunning
            }
            NSLog("MangoZ boot failed (lock): \(error)")
            status = .offline
            return .failed
        } catch {
            NSLog("MangoZ boot failed: \(error)")
            status = .offline
            return .failed
        }
    }

    /// P4.7：启动后建立定时循环（`WakeLoop`）——先 `reconcile` 一次补账（原 boot 夜间整理改由调度器 night 路径驱动）。
    private func startWakeLoop() {
        guard let scheduler, let clock else { return }
        let loop = wakeLoop ?? WakeLoop()
        wakeLoop = loop
        loop.start(scheduler: scheduler, clock: clock) { [weak self] in
            self?.pumpAfterWake()
        }
        loop.applyLockScreenRunMode(lockScreenRunMode)
    }

    /// 系统唤醒 / 回到前台：立刻补一次账（关屏 / 合盖 / 退后台期间漏掉的夜间整理与到期承诺在这里补）。
    func reconcileAfterWake() async {
        guard let scheduler, let clock else { return }
        await scheduler.reconcile(now: clock.now())
        pumpAfterWake()
    }

    /// 仅 DEBUG 手测 `MANGOZ_RUN_NIGHTLY=1` 强制跑一次（正常夜间由调度器 `.dayRhythmNight` + boot 补账承担）。
    private func scheduleNightlyAfterBoot() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["MANGOZ_RUN_NIGHTLY"] == "1" else { return }
        Task { [weak self] in
            guard let self, let session = self.session, let nightly = self.nightly else { return }
            let now = self.clock?.now() ?? Date()
            let events = (try? session.reader.readAll()) ?? []
            let day = NightlySchedule.dueDay(now: now, events: events)
                ?? NightlySchedule.today(now: now)
            let outcome = await nightly.run(day: day, force: true)
            if case .failed(let reason) = outcome.status {
                NSLog("MangoZ nightly failed: \(reason)")
            }
            self.pumpAfterWake()
        }
        #endif
    }

    /// P6.5 / §9.7：boot 后兜底跑一次当周漂移探针（本周已跑过则 no-op）；
    /// DEBUG `MANGOZ_DRIFT_PROBE=1` 强制重跑一次（手测报告 / 冻结）。
    private func runDriftProbeAfterBoot() {
        guard let runner = driftProbeRunner else { return }
        #if DEBUG
        let force = ProcessInfo.processInfo.environment["MANGOZ_DRIFT_PROBE"] == "1"
        #else
        let force = false
        #endif
        Task { @MainActor [weak self] in
            _ = await runner.runIfDue(force: force)
            self?.refreshFromProjection()
            if let self, !self.narrativeOpen {
                self.refreshNarrative(events: self.feedEvents)
            }
        }
    }

    // MARK: - P7.7 运行时装配（按狗粮档重建）

    /// 用当前能力档装配执行器 + 运行时（boot 与切狗粮档后共用）。
    private func makeRuntime(capabilities: CapabilityProfile) -> AgentRuntime? {
        guard let session, let clock, let persona, let center = approvalCenter,
              let meter = usageMeter, let scheduler, let client = modelClient,
              let blobs, let coalescer = reasoningCoalescer else { return nil }
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let tools = ToolExecutor(
            writer: session.writer,
            reader: session.reader,
            projector: session.projector,
            clock: clock,
            home: home,
            workspaceRoots: WorkspaceConfig.load(projector: session.projector, home: home).roots,
            deepSeekKeyProvider: { DeepSeekKeychain.readAPIKey() },
            approvalTTL: approvalTTL,
            approvals: center,
            usageMeter: meter,
            blobs: blobs,
            wakeScheduler: scheduler,
            connectors: connectorHub,
            capabilities: capabilities,
            workbench: workbench
        )
        return AgentRuntime(
            root: session.root,
            writer: session.writer,
            projector: session.projector,
            model: client,
            clock: clock,
            persona: persona,
            recall: SQLiteRecallIndex(projector: session.projector),
            tools: tools,
            deepSeekKeyProvider: { DeepSeekKeychain.readAPIKey() },
            approvalCenter: center,
            usageMeter: meter,
            onProgress: { [weak self] event in
                switch event {
                case .textDelta:
                    // 正文不显示流式草稿，不为每个 chunk 往主线程丢 Task
                    return
                case .stepStarted(let turn, let step):
                    coalescer.beginStep(turn: turn, step: step)
                    Task { @MainActor [weak self] in
                        self?.handleProgress(event)
                    }
                case .reasoningDelta(let turn, let text):
                    coalescer.push(turn: turn, text: text)
                case .toolSettled, .finished:
                    Task { @MainActor [weak self] in
                        self?.handleProgress(event)
                    }
                }
            }
        )
    }

    /// 切狗粮档后重建运行时（`ToolExecutor` 的能力档在 init 时注入；调度器 / 周跑每 tick 现读投影）。
    private func rebuildRuntimeForStage() async {
        guard let scheduler, let next = makeRuntime(capabilities: evalCapabilities) else { return }
        runtime = next
        await scheduler.attachRunner(next)
    }

    /// 当前生效狗粮档（DEBUG `MANGOZ_DOGFOOD` 启动覆盖由 Core `evalProfile()` 一并生效）。
    private func effectiveStage() -> DogfoodProfile {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["MANGOZ_DOGFOOD"],
           let stage = DogfoodProfile(rawValue: raw) {
            return stage
        }
        #endif
        guard let session else { return dogfoodStage }
        return (try? session.projector.evalProfile()) ?? .steady
    }

    // MARK: - P7.7 DEBUG 钩子（§9.7）

    /// `MANGOZ_EVAL_RUN=1`：启动后立刻跑一次周报（force）。
    private func runEvalAfterBootDebug() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["MANGOZ_EVAL_RUN"] == "1" else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await self?.runScorecard(force: true)
        }
        #endif
    }

    /// `MANGOZ_CONNECTOR_EVENT=calendar.event_near|mail.new_message|sync_batch`：
    /// 启动后向 `WakeScheduler` 注入一条假连接器事件并立刻 tick 一次（验事件唤醒 / 影子）。
    private func runConnectorEventAfterBootDebug() {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["MANGOZ_CONNECTOR_EVENT"], !raw.isEmpty else { return }
        let title: String
        let summary: String
        switch raw {
        case "calendar.event_near":
            title = "日程近了"
            summary = "「评审」15 分钟后开始"
        case "mail.new_message":
            title = "新邮件"
            summary = "周报：本周进展"
        case "sync_batch":
            title = "同步一批"
            summary = "离线期间积压了 3 条变动"
        default:
            title = "连接器事件"
            summary = "调试事件 \(raw)"
        }
        Task { @MainActor [weak self] in
            guard let self, let scheduler = self.scheduler else { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let now = self.clock?.now() ?? Date()
            let event = ConnectorEvent(
                id: "evt_debug_\(UUID().uuidString.prefix(8))",
                kind: raw, title: title, summary: summary, at: now
            )
            _ = await scheduler.enqueueConnectorEvent(event)
            await scheduler.tick(now: now)
            self.pumpAfterWake()
            self.refreshFromProjection()
        }
        #endif
    }

    /// DEBUG 假日历适配器（不碰 EventKit：不弹系统授权，手测连接 / 读 / 写卡 / 删双确认 / 过期）。
    private static func makeFakeCalendarAdapter() -> FakeConnectorAdapter {
        let adapter = FakeConnectorAdapter(connectorID: "calendar")
        adapter.setHandler { tool, args, _ in
            switch tool {
            case "calendar.list_events":
                return ConnectorAdapterOutput(
                    content: "{\"events\":[{\"event_id\":\"evt_1\",\"title\":\"评审\",\"start\":\"2027-01-16T07:00:00Z\",\"end\":\"2027-01-16T08:00:00Z\",\"etag\":\"100\"},{\"event_id\":\"evt_2\",\"title\":\"午餐\",\"etag\":\"200\"}]}",
                    summary: "查了日历 · 2 条日程"
                )
            case "calendar.create_event":
                return ConnectorAdapterOutput(
                    content: "{\"external_id\":\"evt_new\",\"etag\":\"300\",\"verified\":\"readback\"}",
                    summary: "改日历：新建日程 \(args.string("title"))",
                    externalID: "evt_new", etag: "300", verified: nil, needsReadback: true
                )
            case "calendar.delete_event":
                return ConnectorAdapterOutput(
                    content: "{\"external_id\":\"\(args.string("event_id"))\",\"verified\":\"gone\"}",
                    summary: "删了日程",
                    externalID: args.string("event_id"),
                    verified: "gone", needsReadback: false
                )
            default:
                return ConnectorAdapterOutput(content: "{\"ok\":true}", summary: "ok")
            }
        }
        adapter.setVerifyHandler { tool, _, output in
            if tool == "calendar.delete_event" { return true }
            return output.externalID != nil
        }
        return adapter
    }

    /// DEBUG 假邮件适配器（不碰 IMAP / SMTP）。
    private static func makeFakeMailAdapter() -> FakeConnectorAdapter {
        let adapter = FakeConnectorAdapter(connectorID: "mail")
        adapter.setHandler { tool, args, _ in
            switch tool {
            case "mail.list_unread":
                let content = "{\"messages\":[{\"id\":\"101\",\"from\":\"boss@example.com\",\"subject\":\"周报\",\"date\":\"2027-01-15T01:00:00Z\",\"message_id\":\"<m1@qq>\",\"preview\":\"下周评审改到周五下午三点\"}]}"
                return ConnectorAdapterOutput(content: content, summary: "未读 1 封")
            case "mail.read":
                return ConnectorAdapterOutput(
                    content: "{\"id\":\"\(args.string("id"))\",\"from\":\"boss@example.com\",\"subject\":\"周报\",\"date\":\"2027-01-15T01:00:00Z\",\"message_id\":\"<m1@qq>\",\"body\":\"下周评审改到周五下午三点，地点不变。\"}",
                    summary: "读了邮件：周报"
                )
            case "mail.send":
                let external = "<cc_1@mangoz.local>"
                return ConnectorAdapterOutput(
                    content: "{\"external_id\":\"\(external)\",\"verified\":\"smtp_250\"}",
                    summary: "发了邮件：\(args.string("subject"))",
                    externalID: external, verified: "smtp_250", needsReadback: false
                )
            default:
                return ConnectorAdapterOutput(content: "{\"ok\":true}", summary: "ok")
            }
        }
        adapter.setVerifyHandler { _, _, output in
            output.verified != nil || !output.needsReadback || output.externalID != nil
        }
        return adapter
    }

    /// DEBUG 假系统应用适配器（备忘录 / 音乐 / 快捷指令 / Safari / 地图 / 天气）：
    /// 不碰系统框架、不弹 TCC 权限，手测连接 / 读 / 写卡 / 回执。
    private static func makeFakeSystemAdapter(id: String) -> FakeConnectorAdapter {
        let adapter = FakeConnectorAdapter(connectorID: id)
        adapter.setHandler { tool, args, _ in
            switch tool {
            case "notes.search":
                return ConnectorAdapterOutput(
                    content: #"[{"note_id":"note_1","title":"会议纪要","modified":"2027-01-15 10:00","preview":"周五评审，地点不变。","etag":"note_1"}]"#,
                    summary: "搜了备忘录 · 1 条"
                )
            case "notes.read":
                return ConnectorAdapterOutput(
                    content: #"{"note_id":"\#(args.string("id"))","title":"会议纪要","modified":"2027-01-15 10:00","body":"周五评审，地点不变。","etag":"note_1"}"#,
                    summary: "读了备忘录：会议纪要"
                )
            case "notes.create":
                return ConnectorAdapterOutput(
                    content: #"{"external_id":"note_new","etag":"n2","verified":"readback"}"#,
                    summary: "新建了备忘录：\(args.string("title"))",
                    externalID: "note_new", etag: "n2", verified: nil, needsReadback: true
                )
            case "music.now_playing":
                return ConnectorAdapterOutput(
                    content: #"{"state":"playing","title":"晴天","artist":"周杰伦","album":"叶惠美"}"#,
                    summary: "音乐正在播放：周杰伦 - 晴天"
                )
            case "music.playpause", "music.next", "music.previous":
                return ConnectorAdapterOutput(
                    content: #"{"verified":"applied"}"#,
                    summary: "音乐控制",
                    verified: "applied", needsReadback: false
                )
            case "music.playlists":
                return ConnectorAdapterOutput(
                    content: #"{"playlists":[{"name":"通勤","track_count":2,"smart":false}]}"#,
                    summary: "曲库有 1 个歌单"
                )
            case "music.playlist_tracks":
                let playlist = args.string("playlist")
                return ConnectorAdapterOutput(
                    content: #"{"playlist":"\#(playlist)","total":2,"songs":[{"title":"晴天","artist":"周杰伦","album":"叶惠美"},{"title":"七里香","artist":"周杰伦","album":"七里香"}]}"#,
                    summary: "歌单「\(playlist)」共 2 首"
                )
            case "music.create_playlist":
                let name = args.string("name")
                return ConnectorAdapterOutput(
                    content: #"{"action":"create_playlist","playlist":"\#(name)","added":[],"already":[],"missing":[],"track_count":0,"verified":"applied"}"#,
                    summary: "音乐：新建了歌单「\(name)」",
                    verified: "applied", needsReadback: false
                )
            case "music.add_to_playlist":
                let playlist = args.string("playlist")
                return ConnectorAdapterOutput(
                    content: #"{"action":"add_to_playlist","playlist":"\#(playlist)","added":[{"title":"晴天","artist":"周杰伦"}],"already":[],"missing":[],"track_count":2,"verified":"applied"}"#,
                    summary: "音乐：歌单「\(playlist)」加了 1 首",
                    verified: "applied", needsReadback: false
                )
            case "music.remove_from_playlist":
                let playlist = args.string("playlist")
                return ConnectorAdapterOutput(
                    content: #"{"action":"remove_from_playlist","playlist":"\#(playlist)","removed":[{"title":"晴天","artist":"周杰伦"}],"missing":[],"track_count":1,"verified":"applied"}"#,
                    summary: "音乐：从歌单「\(playlist)」移出了 1 首",
                    verified: "applied", needsReadback: false
                )
            case "music.delete_playlist":
                let playlist = args.string("playlist")
                return ConnectorAdapterOutput(
                    content: #"{"action":"delete_playlist","playlist":"\#(playlist)","verified":"gone"}"#,
                    summary: "音乐：删了歌单「\(playlist)」",
                    verified: "gone", needsReadback: false
                )
            case "shortcuts.list":
                return ConnectorAdapterOutput(
                    content: #"[{"shortcut_id":"早上好","name":"早上好","etag":"早上好"}]"#,
                    summary: "看了快捷指令 · 1 个"
                )
            case "shortcuts.run":
                return ConnectorAdapterOutput(
                    content: #"{"verified":"ran"}"#,
                    summary: "运行了快捷指令 \(args.string("name"))",
                    verified: "ran", needsReadback: false
                )
            case "safari.list_tabs":
                return ConnectorAdapterOutput(
                    content: #"[{"window":1,"tab":1,"active":true,"title":"MangoZ","url":"https://example.com/"}]"#,
                    summary: "看了 Safari 标签页 · 1 个"
                )
            case "safari.current_page":
                return ConnectorAdapterOutput(
                    content: #"{"open":true,"title":"MangoZ","url":"https://example.com/","text":"欢迎页示例文字。","truncated":false}"#,
                    summary: "读了 Safari 当前网页：MangoZ"
                )
            case "safari.open_url":
                let url = args.string("url")
                return ConnectorAdapterOutput(
                    content: #"{"external_id":"\#(url)","etag":"s1","verified":"readback"}"#,
                    summary: "在 Safari 打开网页：\(url)",
                    externalID: url, etag: "s1", verified: nil, needsReadback: true
                )
            case "maps.search":
                let query = args.string("query")
                return ConnectorAdapterOutput(
                    content: #"{"action":"search","query":"\#(query)","verified":"opened"}"#,
                    summary: "在地图里搜：\(query)",
                    verified: "opened", needsReadback: false
                )
            case "maps.directions":
                let from = args.string("from")
                let to = args.string("to")
                let origin = from.isEmpty ? "当前位置" : from
                return ConnectorAdapterOutput(
                    content: #"{"action":"directions","from":"\#(from)","to":"\#(to)","mode":"driving","verified":"opened"}"#,
                    summary: "在地图规划路线：\(origin) → \(to)",
                    verified: "opened", needsReadback: false
                )
            case "weather.current":
                return ConnectorAdapterOutput(
                    content: #"{"city":"北京","weather":"多云","weather_code":2,"temperature":-3,"feels_like":-8,"humidity":45,"wind":6,"observed_at":"2026-12-24T09:00"}"#,
                    summary: "北京现在多云 -3°C（体感 -8°C，湿度 45%）"
                )
            case "weather.forecast":
                return ConnectorAdapterOutput(
                    content: #"[{"date":"2026-12-24","weather":"阴","weather_code":3,"high":0,"low":-4,"rain_probability":0}]"#,
                    summary: "查了北京未来 1 天天气"
                )
            default:
                return ConnectorAdapterOutput(content: "{}", summary: "ok")
            }
        }
        adapter.setVerifyHandler { _, _, output in
            output.verified != nil || !output.needsReadback || output.externalID != nil
        }
        return adapter
    }

    /// 每次调度器 `tick` / `reconcile` 后：有新事件才刷新（增量读，只碰新追加部分）。
    private func pumpAfterWake() {
        guard session != nil else { return }
        refreshFromProjection()
    }

    /// 用户回合结束：恢复可调度、立刻 tick 一次让被让位的醒来补上，再刷新投影。
    private func releaseUserTurn() {
        guard let scheduler, let clock else { return }
        Task { @MainActor [weak self] in
            await scheduler.endUserTurn()
            await scheduler.tick(now: clock.now())
            self?.pumpAfterWake()
        }
    }

    /// 启动从主账回填当日 P4 预算（`self_wake` / 主动开口 / 清晨简报）与 P6 预算（`ask` / `auto_revision`），重启不重置。
    private func hydrateUsageMeter(_ meter: UsageMeter, events: [LedgerEvent], now: Date) async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var selfWake = 0
        var proactive = 0
        var brief = 0
        var ask = 0
        var autoRevision = 0
        var todayPrompt = 0
        var todayCompletion = 0
        let week = ISOWeek.window(containing: now, timeZone: .current)
        for event in events {
            guard let ts = Timestamp.parse(event.ts) else { continue }
            if calendar.isDate(ts, inSameDayAs: now) {
                if event.type == .wake {
                    if WakePayload(json: event.payload).op == "schedule" { selfWake += 1 }
                } else if event.type == .assistantMessage {
                    let payload = AssistantMessagePayload(json: event.payload)
                    if let tokens = payload.usage {
                        todayPrompt += max(0, tokens.prompt)
                        todayCompletion += max(0, tokens.completion)
                    }
                    let kind = payload.kind
                    if kind == "proactive" {
                        proactive += 1
                    } else if kind == "brief" {
                        proactive += 1
                        brief += 1
                    } else if kind == "weekly" || kind == "work" {
                        proactive += 1
                    }
                } else if event.type == .nightly {
                    let usage = NightlyPayload(json: event.payload).usage
                    todayPrompt += max(0, usage.prompt)
                    todayCompletion += max(0, usage.completion)
                } else if event.type == .approval {
                    let payload = ApprovalPayload(json: event.payload)
                    if payload.tool == QuestionLedger.askTool, payload.status == .requested {
                        ask += 1
                    }
                }
            }
            if event.type == .growth, ts >= week.start, ts < week.end {
                let payload = GrowthPayload(json: event.payload)
                if payload.op == "apply", GrowthGate.autoRevisionToolNames.contains(payload.tool) {
                    autoRevision += 1
                }
            }
        }
        if selfWake > 0 { await meter.hydrate(kind: "self_wake", used: selfWake) }
        if proactive > 0 { await meter.hydrate(kind: "proactive_speak", used: proactive) }
        if brief > 0 { await meter.hydrate(kind: "morning_brief", used: brief) }
        if ask > 0 { await meter.hydrate(kind: "ask", used: ask) }
        if autoRevision > 0 {
            await meter.hydrate(kind: UsageMeter.autoRevisionKind, used: autoRevision)
        }
        // P10.1：今日已入账 token（对话 / 主动 / 夜间）回填给预算判定
        if todayPrompt > 0 || todayCompletion > 0 {
            await meter.hydrateTokens(prompt: todayPrompt, completion: todayCompletion)
        }
    }

    /// 正常退出：停定时器、追加 system(stop)、关库、放锁。
    func shutdown() async {
        // P8.2：退出前取消仍在跑的 worker 并全部写 `interrupted`（queued 保持 queued 不自动起）
        if let workbench {
            _ = await workbench.cancelAllForQuit()
        }
        await wakeLoop?.stop()
        wakeLoop = nil
        scheduler = nil
        usageMeter = nil
        connectorHub = nil
        scorecardRunner = nil
        approvalRefreshTask?.cancel()
        approvalRefreshTask = nil
        quotaRefreshTask?.cancel()
        quotaRefreshTask = nil
        if let approvalCenter {
            await approvalCenter.stopExpiryTimer()
        }
        approvalCenter = nil
        guard let session else { return }
        self.session = nil
        runtime = nil
        workbench = nil
        workTasks = []
        workModels = []
        workConfig = .defaults
        workRecoveryCount = 0
        do {
            _ = try await session.shutdown()
        } catch {
            NSLog("MangoZ shutdown failed: \(error)")
        }
    }

    /// 有未决卡时每 10 s 重读一次投影（ApprovalCenter 的 60 s 定时器补写 expired 后让界面跟上）。
    private func startApprovalRefreshTimer() {
        approvalRefreshTask?.cancel()
        approvalRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if Task.isCancelled { break }
                guard let self else { break }
                let hasPending = self.approvals.contains {
                    $0.status == ApprovalStatus.requested.rawValue
                }
                let timeBoxActive = self.accessMode == .timeBoxed
                if hasPending {
                    _ = try? await self.approvalCenter?.reconcileExpired()
                }
                if hasPending || timeBoxActive {
                    self.refreshFromProjection()
                }
            }
        }
    }

    /// 右键「重建投影」（P2 §7）：读全量 → 清库重放 → 追加 `system(rebuild, manual)` → 刷新界面。
    func rebuildProjection() async {
        guard let session else { return }
        do {
            _ = try await ProjectionSync.rebuildManual(
                databaseURL: AppPaths.databaseURL(root: session.root),
                reader: session.reader,
                writer: session.writer
            )
            refreshFromProjection()
        } catch {
            NSLog("MangoZ rebuild projection failed: \(error)")
        }
    }

    /// 发一句（可带一张待发图 / 可带回问询卡的 `ask_id`）：成功返回 true（调用方清草稿与图），失败返回 false。
    @discardableResult
    func send(
        _ text: String, channel: String, image: PendingImage? = nil,
        answeringAsk: String? = nil
    ) async -> Bool {
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasText || image != nil else { return false }
        guard let runtime else {
            status = .offline
            return false
        }
        // 没配 key：不写 blob 也不落账（P1 §9 / P2a §7）
        if keyMissing() {
            hasStoredKey = false
            status = .missingKey
            return false
        }
        // P4.7：用户优先——让位（正在跑的醒来回合取消）+ 重置心跳退避
        if let scheduler {
            await scheduler.yieldToUser()
            await scheduler.noteUserActivity(now: clock?.now())
        }
        status = .writing
        sendAppended = false
        // P3.8：新回合开始，清掉上一回合的实时计数 / 思考原文（思考原文只在内存、下一回合即无）
        liveActivity = nil
        reasoningCoalescer?.reset()
        liveReasoningStore.reset()
        do {
            let result = try await runtime.send(
                text, channel: channel, image: image, answeringAsk: answeringAsk
            ) { [weak self] in
                // user_message 已落账并折进投影：M 立刻显示用户那句，再等回复
                self?.sendAppended = true
                self?.refreshFromProjection()
            }
            // 出卡即停（pendingApprovalID != nil）或正常回复：状态回 idle，让投影刷新出卡 / 回复
            _ = result
            keyRejected = false
            hasStoredKey = true
            status = .idle
            refreshFromProjection()
            releaseUserTurn()
            return true
        } catch let error as AgentRuntimeError {
            if error == .cancelled {
                // 用户点了停止：账本只留到已落的事件，状态回 idle，不显示 failed
                status = .idle
                refreshFromProjection()
                releaseUserTurn()
                return sendAppended
            }
            status = .failed(error.description)
            refreshFromProjection()
            releaseUserTurn()
            return false
        } catch let error as ModelClientError {
            if error == .missingKey { hasStoredKey = false }
            if case .unauthorized = error { keyRejected = true }
            status = error == .missingKey ? .missingKey : .failed(error.shortReason)
            refreshFromProjection()
            releaseUserTurn()
            return false
        } catch {
            status = .failed(Self.shortReason(error))
            refreshFromProjection()
            releaseUserTurn()
            return false
        }
    }

    /// 停止当前回合（P3.7 停止钮）：取消运行中的 Task，状态立刻回 idle。
    func stop() {
        guard let runtime else { return }
        Task { await runtime.cancelCurrentTurn() }
        if status == .writing {
            status = .idle
            refreshFromProjection()
        }
    }

    // MARK: - 异步卡动作（P3.7）

    /// 批准：写 `approval(approved)` → 投影刷新（卡变结论）→ `runApproved` 新回合执行 + 回话。
    func approve(_ approvalID: String) {
        guard let center = approvalCenter else { return }
        Task { @MainActor in
            if let scheduler {
                await scheduler.yieldToUser()
                await scheduler.noteUserActivity(now: self.clock?.now())
            }
            defer { self.releaseUserTurn() }
            do {
                _ = try await center.approve(approvalID)
                refreshFromProjection()
                guard let runtime else {
                    status = .idle
                    return
                }
                status = .writing
                liveActivity = nil
                reasoningCoalescer?.reset()
                liveReasoningStore.reset()
                _ = try await runtime.runApproved(approvalID: approvalID)
                keyRejected = false
                hasStoredKey = true
                status = .idle
                refreshFromProjection()
            } catch let error as AgentRuntimeError {
                status = error == .cancelled ? .idle : .failed(error.description)
                refreshFromProjection()
            } catch let error as ApprovalCenterError {
                NSLog("MangoZ approve failed: \(error.description)")
                refreshFromProjection()
            } catch let error as ModelClientError {
                if error == .missingKey { hasStoredKey = false }
                if case .unauthorized = error { keyRejected = true }
                status = error == .missingKey ? .missingKey : .failed(error.shortReason)
                refreshFromProjection()
            } catch {
                status = .failed(Self.shortReason(error))
                refreshFromProjection()
            }
        }
    }

    /// 拒绝：只写 `approval(rejected)`，不执行、不请求模型。
    func reject(_ approvalID: String) {
        guard let center = approvalCenter else { return }
        Task { @MainActor in
            await self.scheduler?.noteUserActivity(now: self.clock?.now())
            do {
                _ = try await center.reject(approvalID)
            } catch let error as ApprovalCenterError {
                NSLog("MangoZ reject failed: \(error.description)")
            } catch {
                NSLog("MangoZ reject failed: \(error)")
            }
            refreshFromProjection()
        }
    }

    /// 回答问询卡：发一条带 `ask_id` 的 `user_message`（同一套 send 回合）。
    @discardableResult
    func answerAsk(_ askID: String, text: String) async -> Bool {
        await send(text, channel: "m", answeringAsk: askID)
    }

    /// 保存 key 进钥匙串（空串拒绝）。成功返回 true，并把「还没配 key / 校验失败」状态复位。
    @discardableResult
    func saveAPIKey(_ raw: String) -> Bool {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" {
            applyKeySaved()
            return true
        }
        #endif
        do {
            try MiniMaxKeychain.saveAPIKey(key)
            applyKeySaved()
            return true
        } catch {
            NSLog("MangoZ save key failed: \(error)")
            return false
        }
    }

    func refreshKeyPresence() {
        refreshDeepSeekPresence()
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" { return }
        #endif
        let hadKey = hasStoredKey
        hasStoredKey = MiniMaxKeychain.readAPIKey() != nil
        if !hasStoredKey {
            quotaSnapshot = nil
            quotaUpdatedAt = nil
            quotaError = nil
            quotaLastAttemptAt = nil
        } else if !hadKey || quotaSnapshot == nil {
            Task { [weak self] in await self?.refreshQuotaIfStale() }
        }
    }

    /// DeepSeek key 只看钥匙串有无（不校验；只用于 web_search / web_fetch；不写账本 / 快照）。
    func refreshDeepSeekPresence() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" { return }
        #endif
        deepSeekKeyConfigured = DeepSeekKeychain.readAPIKey() != nil
    }

    /// 保存 DeepSeek key（空串拒绝）：只进钥匙串，不写账本；下一回合生效。
    @discardableResult
    func saveDeepSeekKey(_ raw: String) -> Bool {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" {
            deepSeekKeyConfigured = true
            return true
        }
        #endif
        do {
            try DeepSeekKeychain.saveAPIKey(key)
            deepSeekKeyConfigured = true
            return true
        } catch {
            NSLog("MangoZ save DeepSeek key failed: \(error)")
            return false
        }
    }

    /// 清除 DeepSeek key：删钥匙串条目；下一回合 `tools` 回 16 项（不写账本）。
    func clearDeepSeekKey() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" {
            deepSeekKeyConfigured = false
            return
        }
        #endif
        do {
            try DeepSeekKeychain.clearAPIKey()
            deepSeekKeyConfigured = false
        } catch {
            NSLog("MangoZ clear DeepSeek key failed: \(error)")
        }
    }

    /// 设置窗改「生图」档位：乐观更新 → 追加 `system(config, key:"image")` → 折库；失败回滚。
    func setImageQuality(_ quality: ImageQuality) async -> String? {
        guard quality != imageQuality else { return nil }
        guard let session else { return "还没准备好，稍后再试" }
        let previous = imageQuality
        imageQuality = quality
        do {
            let event = try await session.writer.appendSystemConfig(
                key: "image", value: ImageQualityConfig(quality: quality).json
            )
            try session.projector.apply(event)
            imageQuality = ImageQualityConfig.load(projector: session.projector).quality
            return nil
        } catch {
            if imageQuality == quality { imageQuality = previous }
            NSLog("MangoZ save image quality failed: \(error)")
            return "没存上：\(Self.shortReason(error))"
        }
    }

    /// 设置层改「允许锁屏运行」：乐观更新并立即换电源断言 → 追加 `system(config, key:"power")` → 折库；失败回滚。
    func setLockScreenRunMode(_ mode: LockScreenRunMode) async -> String? {
        guard mode != lockScreenRunMode else { return nil }
        guard let session else { return "还没准备好，稍后再试" }
        let previous = lockScreenRunMode
        lockScreenRunMode = mode
        wakeLoop?.applyLockScreenRunMode(mode)
        do {
            let event = try await session.writer.appendSystemConfig(
                key: "power", value: LockScreenRunConfig(mode: mode).json
            )
            try session.projector.apply(event)
            lockScreenRunMode = LockScreenRunConfig.load(projector: session.projector).mode
            wakeLoop?.applyLockScreenRunMode(lockScreenRunMode)
            return nil
        } catch {
            if lockScreenRunMode == mode { lockScreenRunMode = previous }
            wakeLoop?.applyLockScreenRunMode(lockScreenRunMode)
            NSLog("MangoZ save lock screen run mode failed: \(error)")
            return "没存上：\(Self.shortReason(error))"
        }
    }

    /// M 输入条切「访问档位」（普通 / 时间盒 30 分钟 / 完全访问）：乐观更新 → 追加 `system(config, key:"access")` → 折库；
    /// 持久化，后续会话沿用；失败回滚。执行器每次执行即时读 `meta.access`，无需重建。
    /// 时间盒从此刻起算 30 分钟（重复点时间盒 = 重新计时）；切普通 = 结束时间盒。
    func setAccessMode(_ mode: AccessMode) async -> String? {
        guard mode != accessMode || mode == .timeBoxed else { return nil }
        guard let session else { return "还没准备好，稍后再试" }
        let previous = accessMode
        let previousExpires = accessExpiresAt
        let now = clock?.now() ?? Date()
        let config = mode == .timeBoxed ? AccessConfig.timeBox(now: now) : AccessConfig(mode: mode)
        accessMode = mode
        accessExpiresAt = mode == .timeBoxed ? config.expiresAt : nil
        do {
            let event = try await session.writer.appendSystemConfig(
                key: "access", value: config.json
            )
            try session.projector.apply(event)
            applyAccessState(now: now)
            return nil
        } catch {
            if accessMode == mode {
                accessMode = previous
                accessExpiresAt = previousExpires
            }
            NSLog("MangoZ save access mode failed: \(error)")
            return "没存上：\(Self.shortReason(error))"
        }
    }

    /// 读 `meta.access` 同步界面档位与时间盒到期时刻（过期的时间盒按普通模式；原始配置过期则补写一条回落留痕）。
    private func applyAccessState(now: Date? = nil) {
        guard let session else { return }
        let date = now ?? clock?.now() ?? Date()
        let config = AccessConfig.load(projector: session.projector, now: date)
        accessMode = config.mode
        accessExpiresAt = config.mode == .timeBoxed ? config.expiresAt : nil
        expireTimeBoxIfNeeded()
    }

    /// 时间盒已过期但 meta 仍是 `time_boxed` → 写一次回落留痕（幂等；写成功再刷新界面）。
    private func expireTimeBoxIfNeeded() {
        guard let session else { return }
        let now = clock?.now() ?? Date()
        guard AccessConfig.rawLoad(projector: session.projector).needsExpiryTrace(now: now) else { return }
        Task { [weak self] in
            guard let self, let session = self.session else { return }
            let written = (try? await AccessExpiry.shared.expireIfNeeded(
                projector: session.projector, writer: session.writer, now: now
            )) ?? false
            if written {
                await MainActor.run { self.refreshFromProjection() }
            }
        }
    }

    /// 时间盒剩余时长文案（「还剩 18 分钟」）；非时间盒或已到期返回 nil。
    var accessTimeBoxRemainingText: String? {
        guard accessMode == .timeBoxed, let expires = accessExpiresAt else { return nil }
        let remaining = expires.timeIntervalSince(clock?.now() ?? Date())
        guard remaining > 0 else { return nil }
        let minutes = max(1, Int(ceil(remaining / 60)))
        return "还剩 \(minutes) 分钟"
    }

    // MARK: - 订阅额度（Token Plan / M Plan，只读查询）

    /// 设置层切「订阅额度」套餐（Token Plan / M Plan）：写 `meta.quota` → 折库 → 清旧快照并重查。
    func setQuotaPlan(_ plan: QuotaPlan) async -> String? {
        guard plan != quotaPlan else { return nil }
        guard let session else { return "还没准备好，稍后再试" }
        let previous = quotaPlan
        quotaPlan = plan
        do {
            let event = try await session.writer.appendSystemConfig(
                key: QuotaConfig.metaKey, value: QuotaConfig(plan: plan).json
            )
            try session.projector.apply(event)
            quotaPlan = QuotaConfig.load(projector: session.projector).plan
            quotaSnapshot = nil
            quotaUpdatedAt = nil
            quotaError = nil
            quotaLastAttemptAt = nil
            await refreshQuota(force: true)
            return nil
        } catch {
            if quotaPlan == plan { quotaPlan = previous }
            NSLog("MangoZ save quota plan failed: \(error)")
            return "没存上：\(Self.shortReason(error))"
        }
    }

    /// 查询订阅额度（只读接口，不写账本、不记事件）。失败保留上次快照并发布 `quotaError` 短句；
    /// 套餐切换后旧请求的迟到结果会被丢弃（`quotaFetchSeq`）。
    func refreshQuota(force: Bool = false) async {
        guard let key = Self.quotaAPIKey() else {
            quotaSnapshot = nil
            quotaUpdatedAt = nil
            quotaError = nil
            return
        }
        if !force {
            if quotaLoading { return }
            if let last = quotaLastAttemptAt, Date().timeIntervalSince(last) < 45 { return }
        }
        let plan = quotaPlan
        quotaFetchSeq &+= 1
        let seq = quotaFetchSeq
        quotaLoading = true
        quotaLastAttemptAt = Date()
        defer {
            if seq == quotaFetchSeq { quotaLoading = false }
        }
        do {
            let snapshot = try await MiniMaxQuotaClient().fetch(apiKey: key, plan: plan)
            guard seq == quotaFetchSeq, plan == quotaPlan else { return }
            quotaSnapshot = snapshot
            quotaUpdatedAt = snapshot.fetchedAt
            quotaError = nil
        } catch is CancellationError {
            // 退出 / 取消：不记错
        } catch let error as QuotaError {
            guard seq == quotaFetchSeq, plan == quotaPlan else { return }
            if error == .missingKey {
                quotaSnapshot = nil
                quotaUpdatedAt = nil
            }
            quotaError = error.message
        } catch {
            guard seq == quotaFetchSeq, plan == quotaPlan else { return }
            quotaError = "查询失败：\(Self.shortReason(error))"
        }
    }

    /// 进入设置 / 首次发现 Key 时顺手刷新（45 s 内不重复打接口）。
    func refreshQuotaIfStale() async {
        guard Self.quotaAPIKey() != nil else { return }
        await refreshQuota(force: false)
    }

    /// 订阅额度查询用的 MiniMax 订阅 Key；DEBUG `MANGOZ_SKIP_KEYCHAIN=1` 时不碰钥匙串也不联网。
    private static func quotaAPIKey() -> String? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" { return nil }
        #endif
        return MiniMaxKeychain.readAPIKey()
    }

    /// 5 分钟一次后台刷新（有 Key 才查；失败静默留在 `quotaError`）。退出时由 `shutdown` 取消。
    private func startQuotaRefreshTimer() {
        quotaRefreshTask?.cancel()
        quotaRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                if Task.isCancelled { break }
                guard let self else { break }
                await self.refreshQuota()
            }
        }
    }

    /// 设置层改「自我设定」（性别 / 性格标签）：乐观更新 → 追加 `system(config, key:"self")` → 折库；失败回滚。
    /// 代词 / 性格下一刻起进画像（`## 关于我自己`）与界面文案；不动宪法和出厂人格。
    func setSelfProfile(_ profile: SelfProfileConfig) async -> String? {
        let next = SelfProfileConfig(
            gender: profile.gender, traits: profile.traits, customTraits: profile.customTraits
        )
        guard next != selfProfile else { return nil }
        guard let session else { return "还没准备好，稍后再试" }
        let previous = selfProfile
        selfProfile = next
        do {
            let event = try await session.writer.appendSystemConfig(key: "self", value: next.json)
            try session.projector.apply(event)
            selfProfile = SelfProfileConfig.load(projector: session.projector)
            if narrativeOpen { refreshNarrative(events: feedEvents) }
            return nil
        } catch {
            if selfProfile == next { selfProfile = previous }
            if narrativeOpen { refreshNarrative(events: feedEvents) }
            NSLog("MangoZ save self profile failed: \(error)")
            return "没存上：\(Self.shortReason(error))"
        }
    }

    /// 设置窗改「工作区」根列表：乐观更新 → 追加 `system(config, key:"workspace")` → 折库；失败回滚。
    /// 允许 0 个根（读全 denied、写全确认）。
    func setWorkspaceRoots(_ roots: [URL]) async -> String? {
        let next = WorkspaceConfig(roots: roots)
        let current = WorkspaceConfig(roots: workspaceRoots)
        guard next.roots != current.roots else { return nil }
        guard let session else { return "还没准备好，稍后再试" }
        let previous = workspaceRoots
        workspaceRoots = next.roots
        do {
            let event = try await session.writer.appendSystemConfig(
                key: "workspace", value: next.json
            )
            try session.projector.apply(event)
            workspaceRoots = WorkspaceConfig.load(projector: session.projector).roots
            // 工具门的 PathGate 在 ToolExecutor init 时按根列表建好：改完工作区重建运行时，新加 / 移除的根立刻生效（不必重启）
            await rebuildRuntimeForStage()
            return nil
        } catch {
            if workspaceRoots == next.roots { workspaceRoots = previous }
            NSLog("MangoZ save workspace failed: \(error)")
            return "没存上：\(Self.shortReason(error))"
        }
    }

    /// S「去看」：请 M 滚到这张卡（M 监听 `focusCardTick` / 读 `focusCardID`）。
    func requestCardScroll(to id: String) {
        focusCardID = id
        focusCardTick &+= 1
    }

    /// 普通打开 M（不是「去看」）：清掉上次的卡片定位，避免 onAppear 又滚回旧卡。
    func clearCardFocus() {
        focusCardID = nil
    }

    private func applyKeySaved() {
        let wasRejected = keyRejected
        hasStoredKey = true
        keyRejected = false
        if status == .missingKey || wasRejected {
            status = .idle
        }
        // 换了 Key：清掉旧快照并用新 Key 重查订阅额度（只读，不写账本）
        quotaSnapshot = nil
        quotaUpdatedAt = nil
        quotaError = nil
        quotaLastAttemptAt = nil
        Task { [weak self] in await self?.refreshQuota(force: true) }
    }

    /// 设置窗改某个场景的路由：校验 → 追加 `system(config, models)` 事件 → 折库 → 发布新路由。
    /// 成功返回 nil；失败返回该行下方小字（校验不过不 append）。同值不改不写事件。
    func setRoute(
        _ scene: ModelRoutes.Scene, model modelID: String, thinking: ThinkingLevel
    ) async -> String? {
        let route = ModelRoute(model: modelID, thinking: thinking)
        guard route.validate() else { return "这个模型不支持这个思考档" }
        var next = routes
        next[scene] = route
        guard next != routes else { return nil }
        guard let session else { return "还没准备好，稍后再试" }
        let previous = routes
        routes = next
        do {
            let event = try await session.writer.appendSystemConfig(key: "models", value: next.json)
            try session.projector.apply(event)
            routes = ModelRoutes.load(projector: session.projector)
            return nil
        } catch {
            if routes == next { routes = previous }
            NSLog("MangoZ save route failed: \(error)")
            return "没存上：\(Self.shortReason(error))"
        }
    }

    /// 投影刷新（P7.9 对话区性能：增量 + 窗口化）：
    /// - 账本只从 `feedCursor` 起增量读新追加的行（首次才读全量），不再每次重读 / 重解码整本账；
    /// - 消息按 `messageHighWater` 增量追新，内存只留最近 `messageWindowLimit` 条（顶部可「加载更早」）；
    /// - 时间流 `feedItems` 只算窗口内的那段事件 / 消息 / 卡，成本不随历史增长；
    /// - 与账本无关的派生读模型（引导答案 / 修订板 / 评估页）只在真变了或第二层打开时才重算。
    func refreshFromProjection() {
        guard let session else { return }
        let firstLoad = !feedInitialized
        feedInitialized = true

        // 1) 账本增量读（首次从卷头读全量；之后只读新追加的完整行）
        var cursor = feedCursor ?? LedgerReader.Cursor()
        let newEvents = (try? session.reader.readIncremental(from: &cursor)) ?? []
        feedCursor = cursor
        if !newEvents.isEmpty {
            feedEvents.append(contentsOf: newEvents)
        }
        let ledgerChanged = firstLoad || !newEvents.isEmpty

        // 2) 消息增量追新 + 窗口裁剪（更早的从投影分页取，见 loadEarlierMessages）
        if firstLoad {
            let rows = (try? session.projector.messagesTail(limit: Self.messagePageSize)) ?? []
            messages = rows
            messageHighWater = rows.last?.seq ?? 0
            hasEarlierMessages = rows.isEmpty ? false
                : ((try? session.projector.hasMessages(before: rows[0].seq)) ?? false)
        } else {
            let fresh = (try? session.projector.messages(after: messageHighWater)) ?? []
            if !fresh.isEmpty {
                messages.append(contentsOf: fresh)
                messageHighWater = fresh.last?.seq ?? messageHighWater
                trimMessageWindow()
            }
        }

        // 3) 轻量投影 / 配置读（都是主键 / 小表查询）
        workTasks = (try? session.projector.workState().sortedTasks) ?? []
        routes = ModelRoutes.load(projector: session.projector)
        approvals = (try? session.projector.approvals()) ?? []
        if ledgerChanged {
            onboardingNeeded = forceOnboardingForDebug || OnboardingStore.isNeeded(events: feedEvents)
            onboardingAnswers = OnboardingStore.answers(events: feedEvents)
            onboardingDayOne = OnboardingStore.dayOne(events: feedEvents, timeZone: .current)
        }
        // 修订板只在第二层（叙事 / 设置）可见：对话层不为它扫全量事件建索引
        if secondLayer != nil {
            revisionBoard = RevisionBoard.build(
                proposals: (try? session.projector.growthProposals()) ?? [],
                approvals: approvals,
                events: feedEvents,
                now: clock?.now() ?? Date(),
                timeZone: .current
            )
        }
        imageQuality = ImageQualityConfig.load(projector: session.projector).quality
        workspaceRoots = WorkspaceConfig.load(projector: session.projector).roots
        lockScreenRunMode = LockScreenRunConfig.load(projector: session.projector).mode
        applyAccessState()
        quotaPlan = QuotaConfig.load(projector: session.projector).plan
        selfProfile = SelfProfileConfig.load(projector: session.projector)
        wakeLoop?.applyLockScreenRunMode(lockScreenRunMode)

        // 4) 时间流窗口（消息 + 回合账单 + 卡）
        rebuildFeedItems()
        if !newEvents.isEmpty {
            if firstLoad {
                turnImageBlobs = ToolFeed.generatedImages(events: feedEvents)
            } else {
                for (turn, blobs) in ToolFeed.generatedImages(events: newEvents) {
                    turnImageBlobs[turn, default: []].append(contentsOf: blobs)
                }
            }
        }
        if firstLoad || !newEvents.isEmpty {
            streamRevision &+= 1
        }
        if let last = messages.last(where: { $0.role == "assistant" }) {
            lastReply = last.text
            lastReplyTime = TimeText.hhmm(fromISO: last.ts)
        } else {
            lastReply = nil
            lastReplyTime = nil
        }
        /// 设置窗开关也要读到最新 `meta.lookback`（轻量投影查询），但全量折叠事流 / 承诺墙 /
        // 关系页签只在叙事层打开时才算（长对话时每次刷新重读全账本 + build 是纯浪费）。
        lookbackConfig = LookbackConfig.load(projector: session.projector)
        if ledgerChanged || secondLayer != nil {
            refreshEval(events: feedEvents)
            refreshUsage(events: feedEvents)
        }
        if narrativeOpen {
            refreshNarrative(events: feedEvents)
        }
        refreshReconcileSummary()
    }

    // MARK: - 用量与预算（P10.1）

    /// 重算用量读模型 + 读 `meta.usage`（与「今日一页」共用 `UsageCost`，数字只有一套）。
    private func refreshUsage(events: [LedgerEvent]) {
        guard let session else { return }
        let now = clock?.now() ?? Date()
        let config = UsageConfig.load(projector: session.projector)
        if usageConfig != config { usageConfig = config }
        let report = UsageCost.report(
            events: events, now: now, timeZone: .current, usage: .empty
        )
        if usageReport != report { usageReport = report }
    }

    /// 今天是否已因预算降级（读 `meta.usage.degraded_day`，次日自动失效）。
    var usageDegradedToday: Bool {
        let day = Timestamp.dayString(from: clock?.now() ?? Date(), timeZone: .current)
        return usageConfig.isDegraded(on: day)
    }

    /// 设置层保存每日 token 预算（空 = 不设限）：写 `system(config, key:"usage")` → 折库；
    /// 保留当日降级标记等其它字段；失败回滚。
    func setUsageBudget(_ tokens: Int?) async -> String? {
        guard let session else { return "还没准备好，稍后再试" }
        let previous = usageConfig
        let next = previous.withBudget(tokens)
        guard next != previous else { return nil }
        usageConfig = next
        do {
            let event = try await session.writer.appendSystemConfig(key: "usage", value: next.json)
            try session.projector.apply(event)
            usageConfig = UsageConfig.load(projector: session.projector)
            refreshUsage(events: feedEvents)
            return nil
        } catch {
            usageConfig = previous
            NSLog("MangoZ save usage budget failed: \(error)")
            return "没存上：\(Self.shortReason(error))"
        }
    }

    /// 按保留窗口重建时间流（只折窗口内那段事件，成本不随历史线性增长）。
    private func rebuildFeedItems() {
        let windowStart = messages.first?.seq ?? 0
        let windowEvents = eventsForWindow(fromSeq: windowStart)
        let windowApprovals = windowStart > 0
            ? approvals.filter { $0.requestedSeq >= windowStart }
            : approvals
        let bills = ToolFeed.bills(events: windowEvents)
        feedBills = Dictionary(bills.map { ($0.turn, $0) }, uniquingKeysWith: { _, latest in latest })
        let items = ToolFeed.items(
            events: windowEvents, messages: messages, approvals: windowApprovals, bills: bills
        )
        if items != feedItems {
            feedItems = items
        }
    }

    /// 窗口起点之后的事件；若边界切在一个回合中间，把该回合更早的事件一并带上（保证账单完整）。
    private func eventsForWindow(fromSeq start: Int64) -> [LedgerEvent] {
        let split = eventsStartIndex(fromSeq: start)
        guard split > 0 else { return feedEvents }
        var suffix = Array(feedEvents[split...])
        let windowTurns = Set(suffix.compactMap(\.turn))
        guard !windowTurns.isEmpty else { return suffix }
        var carried: [LedgerEvent] = []
        var index = split
        while index > 0, let turn = feedEvents[index - 1].turn, windowTurns.contains(turn) {
            index -= 1
            carried.append(feedEvents[index])
        }
        if !carried.isEmpty {
            suffix.insert(contentsOf: carried.reversed(), at: 0)
        }
        return suffix
    }

    /// 升序 `feedEvents` 里首个 `seq >= target` 的下标（二分）。
    private func eventsStartIndex(fromSeq target: Int64) -> Int {
        var low = 0
        var high = feedEvents.count
        while low < high {
            let mid = (low + high) / 2
            if feedEvents[mid].seq < target {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private func trimMessageWindow() {
        let limit = max(Self.messagePageSize, messageWindowLimit)
        guard messages.count > limit else { return }
        messages.removeFirst(messages.count - limit)
        hasEarlierMessages = true
    }

    /// 顶部「加载更早」：从投影按 seq 往前再取一页消息，拼到窗口前（不重读账本）。
    func loadEarlierMessages() {
        guard let session, let first = messages.first else { return }
        guard let older = try? session.projector.messagesBefore(
            seq: first.seq, limit: Self.messagePageSize
        ), !older.isEmpty else {
            hasEarlierMessages = false
            return
        }
        messages.insert(contentsOf: older, at: 0)
        messageWindowLimit = messages.count
        hasEarlierMessages = (try? session.projector.hasMessages(before: older[0].seq)) ?? false
        rebuildFeedItems()
    }

    /// 某回合的工作账单：优先用窗口内已折好的缓存；窗口外按需从内存账本现折。
    func bill(forTurn turn: String) -> TurnBill? {
        if let cached = feedBills[turn] { return cached }
        return ToolFeed.bill(turn: turn, events: feedEvents.filter { $0.turn == turn })
    }

    /// P8.2：工作台任务变化后单独刷新（TaskBoard `onChange`；不重读整份投影）。
    private func refreshWorkTasks() {
        guard let session else { return }
        workTasks = (try? session.projector.workState().sortedTasks) ?? []
    }

    // MARK: - P8.3 工作台窗口（数据与动作）

    func openWorkbench(taskID: String? = nil, tab: String? = nil) {
        onOpenWorkbenchRequested?(taskID, tab)
    }

    /// 重读工作台元数据（可用模型来自当前已配置 key；配置为 `meta.work.config`）。
    func refreshWorkMeta() async {
        guard let workbench else { return }
        workModels = await workbench.availableModels()
        workConfig = await workbench.currentConfig()
    }

    func workSandboxReport() async -> WorkTools.SandboxReport {
        guard let workbench else {
            return WorkTools.SandboxReport(available: false, reason: "工作台还没就绪", sandboxed: true)
        }
        return await workbench.sandboxReport()
    }

    func workDelegate(
        title: String, prompt: String, repo: URL, modelID: String? = nil
    ) async -> Result<WorkTask, WorkBoardError> {
        guard let workbench else { return .failure(.argsInvalid("工作台还没就绪")) }
        let result = await workbench.delegate(title: title, prompt: prompt, repo: repo, modelID: modelID)
        refreshWorkTasks()
        await refreshWorkMeta()
        return result
    }

    func workStop(taskID: String) async -> Result<WorkTask, WorkBoardError> {
        guard let workbench else { return .failure(.argsInvalid("工作台还没就绪")) }
        let result = await workbench.stop(taskID: taskID)
        refreshWorkTasks()
        return result
    }

    func workContinue(taskID: String, instruction: String? = nil) async -> Result<WorkTask, WorkBoardError> {
        guard let workbench else { return .failure(.argsInvalid("工作台还没就绪")) }
        let result = await workbench.continueTask(taskID: taskID, instruction: instruction)
        refreshWorkTasks()
        return result
    }

    func workArchive(taskID: String) async -> Result<WorkTask, WorkBoardError> {
        guard let workbench else { return .failure(.argsInvalid("工作台还没就绪")) }
        let result = await workbench.archive(taskID: taskID)
        refreshWorkTasks()
        return result
    }

    func workDiffSummary(taskID: String) async -> Result<DiffSummary, WorkBoardError> {
        guard let workbench else { return .failure(.argsInvalid("工作台还没就绪")) }
        return await workbench.diffSummary(taskID: taskID)
    }

    /// 工作台直接合并（人在窗口里点的动作，不再走审批卡；git --no-ff + 账本 `merged` 事件留痕，不 push）。
    func workMerge(taskID: String) async -> Result<String, WorkBoardError> {
        guard let workbench else { return .failure(.argsInvalid("工作台还没就绪")) }
        let result = await workbench.merge(taskID: taskID)
        refreshWorkTasks()
        return result
    }

    /// 工作台「合并全部」：逐条合并当前所有待确认任务（不 push）；冲突 / 失败的单条保持待确认。
    func workMergeAllReviewable() async -> Result<TaskBoard.BatchMergeOutcome, WorkBoardError> {
        guard let workbench else { return .failure(.argsInvalid("工作台还没就绪")) }
        let outcome = await workbench.mergeAllNeedsReview()
        refreshWorkTasks()
        return .success(outcome)
    }

    /// 工作台直接丢弃（窗口内二次确认后调用；删 worktree 与分支，账本 `discarded` 事件留痕）。
    func workDiscard(taskID: String) async -> Result<WorkTask, WorkBoardError> {
        guard let workbench else { return .failure(.argsInvalid("工作台还没就绪")) }
        let result = await workbench.discard(taskID: taskID)
        refreshWorkTasks()
        return result
    }

    /// 重启横幅「全部接上」：interrupted 走 `work_continue`、queued 恢复排队；返回处理数。
    @discardableResult
    func workResumeAll() async -> Int {
        guard let workbench else { return 0 }
        let count = await workbench.resumeAll()
        workRecoveryCount = 0
        refreshWorkTasks()
        await refreshWorkMeta()
        return count
    }

    /// 重启横幅「逐个处理」/ 用户开始处理：收掉横幅（不影响任务状态）。
    func clearWorkRecovery() {
        workRecoveryCount = 0
    }

    // MARK: - 叙事层（P5.7）

    /// 叙事层开关：`layers` 按钮点亮 / 再点回对话层。
    func toggleNarrative() {
        if narrativeOpen {
            closeNarrative()
        } else {
            openNarrative()
        }
    }

    func openNarrative() {
        secondLayer = .narrative
        narrativeNotice = nil
        refreshEval(events: feedEvents)
        refreshNarrative(events: feedEvents)
    }

    /// ESC / 面板缩回：回到对话层（不收起面板由调用方决定）。
    func closeNarrative() {
        if secondLayer == .narrative { secondLayer = nil }
        narrativeTab = NarrativeTab.defaultTab(stage: dogfoodStage)
        narrativeNotice = nil
    }

    func setNarrativeTab(_ tab: NarrativeTab) {
        narrativeTab = tab
        narrativeNotice = nil
    }

    /// P7.1 设置层：置第二层并切分类（自动关叙事层）；`tab == nil` 沿用本次会话最近分类。
    func openSettingsLayer(tab: SettingsTab? = nil) {
        if let tab { settingsTab = tab }
        secondLayer = .settings
        refreshKeyPresence()
        // 第二层打开时把修订板等只在设置 / 叙事层用到的读模型算齐（对话层不付这份成本）
        refreshFromProjection()
        if settingsTab == .model { requestSettingsFocus() }
        Task { [weak self] in await self?.refreshQuotaIfStale() }
    }

    /// P7.1 齿轮按钮：开 / 关设置层（关时回对话层并还输入焦点）。
    func toggleSettings() {
        if settingsOpen {
            closeSecondLayer()
        } else {
            openSettingsLayer()
        }
    }

    /// P7.1 关设置层（保留最近分类，供下次进入记住）。
    func closeSettingsLayer() {
        if secondLayer == .settings { secondLayer = nil }
    }

    /// P7.1 统一关第二层（叙事 / 设置）回对话层，并把焦点还给输入条。
    func closeSecondLayer() {
        secondLayer = nil
        requestInputFocus()
    }

    /// 面板缩回 / 重开：不记状态，回到对话层与默认首签（设置层分类保留本次会话最近选择）。
    func resetNarrativeState() {
        secondLayer = nil
        narrativeTab = NarrativeTab.defaultTab(stage: dogfoodStage)
        narrativeNotice = nil
    }

    private func refreshReconcileSummary() {
        guard let scheduler else { return }
        Task { @MainActor [weak self] in
            let summary = await scheduler.reconcileSummary
            guard let self, self.reconcileSummary != summary else { return }
            self.reconcileSummary = summary
            if self.narrativeOpen {
                self.refreshNarrative(events: self.feedEvents)
            }
        }
    }

    /// 从账本 + 投影 + 侧账现读四段读模型（不写任何东西）。
    /// `events` 复用 `feedEvents`（同一份 readAll），不再重复读整本账。
    private func refreshNarrative(events: [LedgerEvent]? = nil) {
        guard let session else { return }
        let now = clock?.now() ?? Date()
        let events = events ?? feedEvents
        let ticks = TickLedger(root: session.root).read()
        let selfProfile = SelfProfileConfig.load(projector: session.projector)
        if self.selfProfile != selfProfile { self.selfProfile = selfProfile }
        let days = LookbackFeed.build(
            events: events, ticks: ticks, now: now, timeZone: .current,
            pronoun: selfProfile.pronoun
        )
        // 只有内容真变了才发布：tick / 投影刷新频繁，等值重赋会让叙事层整页重算
        if narrativeDays != days { narrativeDays = days }
        if narrativeEvents != events { narrativeEvents = events }
        lookbackConfig = LookbackConfig.load(projector: session.projector)
        commitmentBoard = (try? CommitmentBoard.build(
            projector: session.projector, now: now, timeZone: .current
        )) ?? CommitmentBoard()
        peopleBoard = (try? PeopleBoard.build(
            projector: session.projector, config: lookbackConfig, timeZone: .current
        )) ?? PeopleBoard()
        liveStatusKinds = StatusPages.liveStates(
            now: now, events: events, reconcileSummary: reconcileSummary, timeZone: .current
        )
        userModelBoard = (try? UserModelBoard.build(
            projector: session.projector, timeZone: .current
        )) ?? UserModelBoard()
        episodesBoard = (try? EpisodesBoard.build(projector: session.projector)) ?? EpisodesBoard()
        proceduresBoard = (try? ProceduresBoard.build(projector: session.projector)) ?? ProceduresBoard()
        onboardingAnswers = OnboardingStore.answers(events: events)
        onboardingDayOne = OnboardingStore.dayOne(events: events, timeZone: .current)
        revisionBoard = RevisionBoard.build(
            proposals: (try? session.projector.growthProposals()) ?? [],
            approvals: (try? session.projector.approvals()) ?? [],
            events: events,
            now: now,
            timeZone: .current
        )
        questionLedger = QuestionLedger.rows(events: events)
        driftReport = try? session.projector.driftReport()
        let lastSeq = events.last?.seq ?? (try? session.projector.lastSeq()) ?? 0
        archiveOverview = ArchiveOverview.build(root: session.root, lastSeq: lastSeq)
        let trust = TrustPage.build(
            events: events,
            approvals: (try? session.projector.approvals()) ?? approvals,
            usage: .empty,
            now: now,
            timeZone: .current
        )
        if trustPage != trust { trustPage = trust }
    }

    /// 原文卡：按 seq 找事件（账本原文在 `narrativeEvents`）。
    func narrativeEvent(seq: Int64) -> LedgerEvent? {
        narrativeEvents.first { $0.seq == seq }
    }

    /// 「今天」默认只看最近一段（默认 1 小时；窗口内组太少则退回最近 N 组）。
    func todayNarrativeSlice(hours: Int) -> LookbackFeed.RecentSlice {
        LookbackFeed.recentSlice(
            days: narrativeDays, now: clock?.now() ?? Date(), hours: hours
        )
    }

    /// 点「更早」时下一个窗口小时数：窗口内因记录太稀疏退回最近 N 组时，一次跨到最早一组之前 1 小时。
    func nextTodayWindowHours(after hours: Int) -> Int {
        let now = clock?.now() ?? Date()
        let slice = LookbackFeed.recentSlice(days: narrativeDays, now: now, hours: hours)
        let cutoff = now.addingTimeInterval(-TimeInterval(hours) * 3600)
        if slice.usedMinimum,
           let earliest = slice.days.flatMap(\.groups).compactMap(\.date).min(),
           earliest < cutoff {
            let needed = Int(ceil(now.timeIntervalSince(earliest) / 3600)) + 1
            return max(hours + 1, needed)
        }
        return hours + 1
    }

    /// 「今天」当前事流总组数（用于底部跟随刷新）。
    var narrativeGroupCount: Int {
        narrativeDays.reduce(0) { $0 + $1.groups.count }
    }

    // MARK: 今日一页动作（P9.3；全本地状态，不调模型）

    /// 主动开口 / 心跳唤醒已暂停到什么时候（`meta.eval.policy.proactive_paused_until` 未到期）。
    var proactivePausedText: String? {
        guard let until = evalPolicy.proactivePausedUntil else { return nil }
        let remaining = until.timeIntervalSince(clock?.now() ?? Date())
        guard remaining > 0 else { return nil }
        let minutes = max(1, Int(ceil(remaining / 60)))
        return "所有主动已暂停 · 还剩 \(minutes) 分钟"
    }

    /// 暂停所有主动开口 / 心跳唤醒 2 小时（默认 2）：写 `system(eval policy)` 局部 patch，投影读即生效；
    /// 不会停掉你发起的对话。
    func pauseProactive(hours: Int = 2) {
        guard let session else {
            narrativeNotice = "还没准备好，稍后再试"
            return
        }
        let now = clock?.now() ?? Date()
        let until = now.addingTimeInterval(TimeInterval(max(1, hours)) * 3_600)
        let patch = EvalPolicy(proactivePausedUntil: until)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let event = try await session.writer.appendEval(
                    key: "policy", value: patch.json, source: .user
                )
                try session.projector.apply(event)
                self.narrativeNotice = nil
                self.refreshFromProjection()
            } catch {
                self.narrativeNotice = "没停成：\(Self.shortReason(error))"
            }
        }
    }

    /// 提前恢复主动开口：只把 `proactive_paused_until` 写到现在（到期即失效），
    /// 不清其它 policy 字段、也不动红线记录；同样不调模型。
    func resumeProactive() {
        guard let session else {
            narrativeNotice = "还没准备好，稍后再试"
            return
        }
        let now = clock?.now() ?? Date()
        let patch = EvalPolicy(proactivePausedUntil: now.addingTimeInterval(-1))
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let event = try await session.writer.appendEval(
                    key: "policy", value: patch.json, source: .user
                )
                try session.projector.apply(event)
                self.narrativeNotice = nil
                self.refreshFromProjection()
            } catch {
                self.narrativeNotice = "没恢复成：\(Self.shortReason(error))"
            }
        }
    }

    /// 评估页展示用：把已过期的暂停时间视作空，避免「恢复主动」后横幅还挂着「红线降级进行中」。
    var activeEvalPolicy: EvalPolicy {
        var policy = evalPolicy
        let now = clock?.now() ?? Date()
        if let until = policy.proactivePausedUntil, until <= now {
            policy.proactivePausedUntil = nil
        }
        return policy
    }

    /// 今日一页「结束时间盒」：写 `system(config, key:"access")` 回普通模式。
    func endTimeBoxFromTrust() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let error = await self.setAccessMode(.normal) {
                self.narrativeNotice = error
            } else {
                self.narrativeNotice = nil
                self.refreshFromProjection()
            }
        }
    }

    /// 今日一页「撤销待执行审批」：只写 `approval(rejected)`，不执行、不请求模型。
    func revokeTrustApproval(_ approvalID: String) {
        guard let center = approvalCenter else {
            narrativeNotice = "还没准备好，稍后再试"
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await center.reject(approvalID)
                self.narrativeNotice = nil
                self.refreshFromProjection()
            } catch let error as ApprovalCenterError {
                self.narrativeNotice = "没撤掉：\(error.description)"
            } catch {
                self.narrativeNotice = "没撤掉：\(Self.shortReason(error))"
            }
        }
    }

    /// 今日一页「收回连接器写权限」：逐条 `revoke_scope`（退回到只读）。
    func revokeTrustConnectorWrite(_ id: String) {
        guard let hub = connectorHub, let manifest = ConnectorManifests.manifest(id: id) else {
            narrativeNotice = "还没准备好，稍后再试"
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let state = try await hub.state(for: id)
                var revoked = false
                for scope in manifest.scopes where scope.isWrite && state.hasScope(scope.id) {
                    _ = try await hub.revokeScope(connector: id, scope: scope.id)
                    revoked = true
                }
                self.narrativeNotice = revoked ? nil : "本来就没有写权限"
                self.refreshFromProjection()
            } catch {
                self.narrativeNotice = "没撤掉：\(Self.shortReason(error))"
            }
        }
    }

    /// 今日一页「看审批卡」：回对话层并滚到那张卡。
    func showCardFromTrust(_ approvalID: String) {
        secondLayer = nil
        requestCardScroll(to: approvalID)
    }

    /// 主权动作统一入口：失败只置 `narrativeNotice`（零写入），成功刷新投影 / 读模型。
    private func performLookback(
        _ body: @escaping (LookbackActions) async throws -> LookbackActionOutcome
    ) {
        guard let session else {
            narrativeNotice = "还没准备好，稍后再试"
            return
        }
        let actions = LookbackActions(writer: session.writer, projector: session.projector)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let outcome = try await body(actions)
                self.narrativeNotice = nil
                if outcome.refresh { self.refreshFromProjection() }
            } catch {
                self.narrativeNotice = String(describing: error)
            }
        }
    }

    func completeCommitment(_ id: String) {
        performLookback { try await $0.complete(prospectID: id) }
    }

    func dropCommitment(_ id: String, note: String? = nil) {
        performLookback { try await $0.drop(prospectID: id, note: note) }
    }

    func dropCommitments(_ ids: [String]) {
        performLookback { try await $0.dropMany(prospectIDs: ids) }
    }

    func rescheduleCommitment(_ id: String, dueAt: String) {
        guard let session else {
            narrativeNotice = "还没准备好，稍后再试"
            return
        }
        let current = (try? session.projector.prospects())?.first { $0.id == id }
        let expireAt = ReschedulePolicy.extendedExpire(
            dueAt: dueAt, currentDueAt: current?.dueAt, currentExpireAt: current?.expireAt
        )
        performLookback {
            try await $0.reschedule(prospectID: id, dueAt: dueAt, expireAt: expireAt)
        }
    }

    func correctFact(_ factID: String, statement: String) {
        performLookback { try await $0.correct(factID: factID, statement: statement) }
    }

    func promoteFact(_ factID: String) {
        performLookback { try await $0.promote(factID: factID) }
    }

    func demoteFact(_ factID: String) {
        performLookback { try await $0.demote(factID: factID) }
    }

    func expireMemory(_ id: String) {
        performLookback { try await $0.expire(id: id) }
    }

    func deleteMemory(_ id: String) {
        performLookback { try await $0.delete(id: id) }
    }

    // MARK: 叙事层配置（settings + 关系页签）

    private func saveLookback(_ config: LookbackConfig) {
        guard let session else {
            narrativeNotice = "还没准备好，稍后再试"
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let outcome = try await LookbackConfig.save(
                    config, via: session.writer, projector: session.projector
                )
                self.narrativeNotice = nil
                if outcome.refresh {
                    self.refreshFromProjection()
                } else if self.narrativeOpen {
                    self.refreshNarrative(events: self.feedEvents)
                }
            } catch {
                self.narrativeNotice = "没存上：\(error)"
            }
        }
    }

    func setWeeklyEnabled(_ enabled: Bool) {
        var next = lookbackConfig
        next.weekly = enabled
        saveLookback(next)
    }

    /// 关系页签开关：`people_hidden` 反向显示。
    func setPeopleDrawerVisible(_ visible: Bool) {
        var next = lookbackConfig
        next.peopleHidden = !visible
        saveLookback(next)
    }

    func hidePerson(_ personID: String) {
        var next = lookbackConfig
        next.hiddenPeople = next.hiddenPeople + [personID]
        saveLookback(next)
    }

    func unhidePerson(_ personID: String) {
        var next = lookbackConfig
        next.hiddenPeople = next.hiddenPeople.filter { $0 != personID }
        saveLookback(next)
    }

    func clearNarrativeNotice() {
        narrativeNotice = nil
    }

    /// 叙事层头部导出等动作的短提示（nil 清除）。
    func showNarrativeNotice(_ text: String?) {
        narrativeNotice = text
    }

    // MARK: - P6 成长（onboarding / 待审修订 / 冻结）

    /// 进入关系初始编辑态（设置窗传 `openPanel: true` 同时打开 M；叙事层已在 M 内）。
    func beginOnboardingEditing(openPanel: Bool = false) {
        onboardingEditing = true
        onboardingNotice = nil
        if openPanel { onOpenMRequested?() }
    }

    func cancelOnboardingEditing() {
        onboardingEditing = false
        onboardingNotice = nil
    }

    /// 首启 / 编辑共用保存：写 `system(onboarding)`（source .onboarding）；首次再补第一封信
    /// （`assistant_message(kind:"letter")`，不走模型）；然后刷新投影 / 叙事层。
    func submitOnboarding(_ answers: OnboardingAnswers) async {
        guard !onboardingSubmitting else { return }
        guard let session else {
            onboardingNotice = "还没准备好，稍后再试"
            return
        }
        onboardingSubmitting = true
        onboardingNotice = nil
        defer { onboardingSubmitting = false }
        do {
            let existing = (try? session.reader.readAll()) ?? []
            let hadOnboarding = OnboardingStore.hasOnboarding(events: existing)
            let onboardingEvent = try await session.writer.appendOnboarding(answers)
            try session.projector.apply(onboardingEvent)
            if !hadOnboarding {
                let turn = await session.writer.newTurnID()
                let letter = try await session.writer.appendAssistantMessage(
                    text: OnboardingFlow.firstLetter(answers),
                    ctxHash: "", usage: nil, turn: turn, kind: "letter",
                    grounding: .object([
                        "recall_seqs": .array([]),
                        "evidence_seqs": .array([]),
                        "tool_seqs": .array([]),
                    ])
                )
                try session.projector.apply(letter)
            }
            forceOnboardingForDebug = false
            onboardingNeeded = false
            onboardingEditing = false
            refreshFromProjection()
            if !narrativeOpen { refreshNarrative(events: feedEvents) }
        } catch {
            onboardingNotice = "没存上：\(error)"
        }
    }

    /// 叙事层待审面板：接受 / 拒绝（`GrowthActions.decide`，写 `growth(apply|reject)`）。
    func acceptProposal(_ id: String) {
        performGrowth { try await $0.decide(proposalID: id, accept: true, source: .user) }
    }

    func rejectProposal(_ id: String) {
        performGrowth { try await $0.decide(proposalID: id, accept: false, source: .user) }
    }

    /// 设置开关 / 状态页「解冻」按钮：翻转冻结（同状态幂等零写入）。
    func setGrowthFrozen(_ frozen: Bool) {
        guard let session else {
            narrativeNotice = "还没准备好，稍后再试"
            return
        }
        let actions = GrowthActions(
            writer: session.writer, reader: session.reader, projector: session.projector,
            clock: clock ?? SystemClock(), timeZone: .current
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await actions.setFrozen(frozen, source: .user)
                self.narrativeNotice = nil
                self.refreshFromProjection()
                if !self.narrativeOpen { self.refreshNarrative(events: self.feedEvents) }
            } catch let error as GrowthActionError {
                self.narrativeNotice = error.description
            } catch {
                self.narrativeNotice = "没改成：\(error)"
            }
        }
    }

    private func performGrowth(
        _ body: @escaping (GrowthActions) async throws -> GrowthActionResult
    ) {
        guard let session else {
            narrativeNotice = "还没准备好，稍后再试"
            return
        }
        let actions = GrowthActions(
            writer: session.writer, reader: session.reader, projector: session.projector,
            clock: clock ?? SystemClock(), timeZone: .current
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await body(actions)
                self.narrativeNotice = nil
                self.refreshFromProjection()
                if !self.narrativeOpen { self.refreshNarrative(events: self.feedEvents) }
            } catch let error as GrowthActionError {
                self.narrativeNotice = error.description
            } catch {
                self.narrativeNotice = "没改成：\(error)"
            }
        }
    }

    // MARK: 导出包（设置窗「叙事层」段）

    /// 默认文件名 `MangoZ-export-<yyyyMMdd>.mangozpack`。
    func suggestedExportFilename(now: Date = Date()) -> String {
        let day = Timestamp.dayString(from: now).replacingOccurrences(of: "-", with: "")
        return "MangoZ-export-\(day).mangozpack"
    }

    /// 导出到用户选的路径：默认带朋友与承诺、不带 blobs。返回 nil 成功 / 失败短因。
    func exportArchive(to url: URL, includeBlobs: Bool) async -> String? {
        guard let session else { return "还没准备好，稍后再试" }
        exportingArchive = true
        defer { exportingArchive = false }
        let root = session.root
        let options = ArchiveOptions(people: true, prospects: true, blobs: includeBlobs)
        do {
            let report = try await Task.detached(priority: .userInitiated) {
                try ArchiveBundle.export(root: root, options: options, clock: SystemClock())
            }.value
            try report.data.write(to: url, options: .atomic)
            return nil
        } catch {
            return "导出失败：\(error)"
        }
    }

    // MARK: - P7.7 连接器 / 评估 / 记分卡（读模型 + 动作）

    /// 从投影 + 账本现读连接器状态 / 狗粮档 / 记分卡 / 反馈 / 红线 / 影子候选（不写任何东西）。
    private func refreshEval(events: [LedgerEvent]? = nil) {
        guard let session else { return }
        let now = clock?.now() ?? Date()
        let events = events ?? feedEvents
        let stage = effectiveStage()
        dogfoodStage = stage
        evalCapabilities = CapabilityProfile(stage: stage)
        connectorStates = (try? session.projector.connectorStates()) ?? [:]
        // 只按账本状态显示，不在每次刷新时读钥匙串（密码/授权码只在真正连接或重连时取）
        connectorMailConfigured = connectorStates["mail"]?.isConnected == true
        scorecard = try? session.projector.scorecard()
        evalFeedback = (try? session.projector.evalFeedback()) ?? []
        evalPolicy = (try? session.projector.evalPolicy()) ?? .empty
        evalRedlines = (try? session.projector.evalRedlines()) ?? []
        // 本周影子候选（按周现读；≤20 条）
        let window = ISOWeek.window(containing: now, timeZone: .current)
        var candidates: [ShadowCandidate] = []
        for event in events where event.type == .system {
            let payload = SystemPayload(json: event.payload)
            guard payload.op == "eval", payload.key == "shadow", let value = payload.value,
                  let date = Timestamp.parse(event.ts),
                  date >= window.start, date < window.end else { continue }
            candidates.append(ShadowCandidate(
                seq: event.seq,
                wakeID: value.string("wake_id"),
                path: value.string("path"),
                at: value.string("at"),
                summary: value.string("summary"),
                why: value.string("why"),
                week: ISOWeek.key(for: date, timeZone: .current)
            ))
        }
        shadowCandidates = Array(candidates.suffix(20))
        // 当前页签若被狗粮档隐藏 → 回第一个可见页签（默认承诺）
        let tabs = NarrativeTab.visible(stage: stage)
        if !tabs.contains(narrativeTab) {
            narrativeTab = tabs.first ?? .commitments
        }
    }

    func clearConnectorNotice() {
        connectorNotice = nil
    }

    func clearEvalNotice() {
        evalNotice = nil
    }

    // MARK: 连接器动作

    /// 连接任意连接器（系统权限 / 自动化 / 命令行）：先探权限或探测命令，拒绝 → 写 connect_result(denied) 并提示；
    /// 成功 → connect（事件订阅暂停时不再自动订阅 manifest 事件）。邮件走 `connectMail`（需要凭证表单）。
    func connectConnector(_ id: String) async {
        guard let hub = connectorHub else {
            connectorNotice = "还没准备好，稍后再试"
            return
        }
        connectorNotice = nil
        do {
            if let adapter = await hub.adapter(for: id) {
                try await adapter.connectProbe()
            }
            _ = try await hub.connect(connector: id, source: .user)
            refreshFromProjection()
        } catch let error as ConnectorAdapterError {
            _ = try? await hub.connectDenied(connector: id, reason: error.message)
            connectorNotice = error.message
            refreshFromProjection()
        } catch {
            connectorNotice = "没连上：\(error)"
        }
    }

    /// 连接日历（兼容旧入口）：等同 `connectConnector("calendar")`。
    func connectCalendar() async {
        await connectConnector("calendar")
    }

    /// 钥匙串里已保存的邮箱凭证（仅用于设置页表单预填；凭证不落账本）。
    func savedMailCredentials() async -> MailCredentials? {
        guard let hub = connectorHub else { return nil }
        return await hub.mailCredentials()
    }

    /// 连接邮件：先探 SMTP 认证（不投递），成功才存钥匙串并 connect；凭证不进账本 / 日志。
    func connectMail(_ mail: MailCredentials) async {
        guard let hub = connectorHub else {
            connectorNotice = "还没准备好，稍后再试"
            return
        }
        connectorNotice = nil
        guard mail.isValid else {
            connectorNotice = "账号要填 QQ 邮箱地址，授权码不能为空"
            return
        }
        do {
            let probeAdapter: any ConnectorAdapter
            if debugConnectorFake, let fake = await hub.adapter(for: "mail") {
                probeAdapter = fake
            } else {
                probeAdapter = MailAdapter(credentials: mail)
            }
            do {
                try await probeAdapter.connectProbe()
            } catch let error as ConnectorAdapterError {
                _ = try? await hub.connectDenied(connector: "mail", reason: error.message)
                connectorNotice = "连不上邮箱：\(error.message)"
                refreshFromProjection()
                return
            } catch {
                _ = try? await hub.connectDenied(connector: "mail", reason: "\(error)")
                connectorNotice = "连不上邮箱：\(error)"
                refreshFromProjection()
                return
            }
            try await hub.saveMailCredentials(mail)
            if debugConnectorFake, let fake = debugFakeMailAdapter {
                await hub.setAdapter(fake)
            }
            _ = try await hub.connect(connector: "mail", source: .user)
            mailFormOpen = false
            refreshFromProjection()
        } catch {
            connectorNotice = "没存上凭证：\(error)"
        }
    }

    /// 重新连接（过期 / 换账号）：系统应用重探权限 / 自动化；邮件用钥匙串里已有凭证重探，没有则展开表单。
    func reconnectConnector(_ id: String) async {
        guard id == "mail" else {
            await connectConnector(id)
            return
        }
        guard let hub = connectorHub else {
            connectorNotice = "还没准备好，稍后再试"
            return
        }
        if debugConnectorFake {
            let known = await hub.mailCredentials()
                ?? MailCredentials(user: "fake@qq.com", password: "fake-auth-code")
            await connectMail(known)
            return
        }
        guard let saved = await hub.mailCredentials() else {
            connectorNotice = "钥匙串里没有邮箱凭证了，请重新填写账号和授权码"
            mailFormOpen = true
            return
        }
        await connectMail(saved)
    }

    /// 断开连接：写 revoke；邮件同时删钥匙串凭证。
    func disconnectConnector(_ id: String) async {
        guard let hub = connectorHub else {
            connectorNotice = "还没准备好，稍后再试"
            return
        }
        connectorNotice = nil
        do {
            _ = try await hub.revoke(connector: id)
            if id == "mail" {
                try? await hub.deleteMailCredentials()
                if debugConnectorFake, let fake = debugFakeMailAdapter {
                    await hub.setAdapter(fake)
                }
                mailFormOpen = false
            } else {
                try? await hub.deleteCredentials(for: id)
            }
            refreshFromProjection()
        } catch {
            connectorNotice = "没断开：\(error)"
        }
    }

    /// 撤销已授的写权限（退回到只读；下次写经审批卡批准后会重新补授写 scope，重新连接也会恢复读写）。
    func revokeConnectorWriteScope(_ id: String) async {
        guard let hub = connectorHub, let manifest = ConnectorManifests.manifest(id: id) else {
            connectorNotice = "还没准备好，稍后再试"
            return
        }
        connectorNotice = nil
        do {
            let state = try await hub.state(for: id)
            var revoked = false
            for scope in manifest.scopes where scope.isWrite && state.hasScope(scope.id) {
                _ = try await hub.revokeScope(connector: id, scope: scope.id)
                revoked = true
            }
            if !revoked {
                connectorNotice = "本来就没有写权限"
            }
            refreshFromProjection()
        } catch {
            connectorNotice = "没撤掉：\(error)"
        }
    }

    // MARK: 评估动作

    /// 跑一次周报（设置层「评估」页签 / `MANGOZ_EVAL_RUN=1`）。`force = true` 任意时刻重算重写。
    func runScorecard(force: Bool = true) async {
        guard let session, let runner = scorecardRunner else {
            evalNotice = "还没准备好，稍后再试"
            return
        }
        guard !scorecardRunning else { return }
        scorecardRunning = true
        defer { scorecardRunning = false }
        evalNotice = nil
        let now = clock?.now() ?? Date()
        #if DEBUG
        if let kind = debugFakeScorecardKind {
            await runDebugFakeScorecard(kind, session: session, now: now)
            return
        }
        #endif
        let outcome = await runner.runIfDue(now: now, force: force)
        let week = outcome.week ?? "—"
        switch outcome.status {
        case .computed(let sent):
            evalNotice = "记分卡已算出（第 \(week) 周）" + (sent ? " · 周报已发" : "")
        case .alreadyDone(let sent):
            evalNotice = "本周记分卡已存在（第 \(week) 周）" + (sent ? " · 周报已发" : "")
        case .notDue:
            evalNotice = "还没到周报时间（周一 08:00 后）"
        case .failed(let reason):
            evalNotice = "周报没算成：\(reason)"
        }
        refreshFromProjection()
    }

    /// 评估反馈：三问点选 / 抽检「标无源」/ 影子候选「有用 / 多嘴 / 静音」/ 改写唯一改动。
    func submitEvalFeedback(
        week: String, targetSeq: Int64, kind: EvalFeedbackKind, note: String? = nil
    ) async {
        guard let session else {
            evalNotice = "还没准备好，稍后再试"
            return
        }
        let now = clock?.now() ?? Date()
        let feedback = EvalFeedback(
            week: week, targetSeq: targetSeq, kind: kind,
            at: Timestamp.string(from: now), note: note
        )
        do {
            let event = try await session.writer.appendEval(
                key: "feedback", value: feedback.json, source: .user
            )
            try session.projector.apply(event)
            refreshFromProjection()
        } catch {
            evalNotice = "没记上：\(error)"
        }
    }

    /// 切换狗粮档（写 `system(eval profile, source: user)`；能力档随投影即时生效，重建运行时）。
    func setDogfoodStage(_ stage: DogfoodProfile) async {
        guard let session else {
            evalNotice = "还没准备好，稍后再试"
            return
        }
        guard stage != dogfoodStage else { return }
        evalNotice = nil
        #if DEBUG
        // 手测 `MANGOZ_DOGFOOD` 是「启动覆盖」：用户手动切档后交回界面控制
        unsetenv("MANGOZ_DOGFOOD")
        #endif
        do {
            let now = clock?.now() ?? Date()
            let event = try await session.writer.appendEval(
                key: "profile",
                value: .object([
                    "stage": .string(stage.rawValue),
                    "reason": .string("manual"),
                    "changed_at": .string(Timestamp.string(from: now)),
                ]),
                source: .user
            )
            try session.projector.apply(event)
            refreshFromProjection()
            await rebuildRuntimeForStage()
            evalNotice = "已切到 \(stage.title)"
        } catch {
            evalNotice = "没切过去：\(error)"
        }
    }

    /// 红线降级「恢复默认」：写 `system(eval policy, {"reset":true})` 清空整个 policy。
    func restoreEvalPolicy() async {
        guard let session else {
            evalNotice = "还没准备好，稍后再试"
            return
        }
        evalNotice = nil
        do {
            let event = try await session.writer.appendEval(
                key: "policy", value: EvalPolicy.resetPatch, source: .user
            )
            try session.projector.apply(event)
            refreshFromProjection()
            evalNotice = "已恢复默认（红线降级清空）"
        } catch {
            evalNotice = "没恢复：\(error)"
        }
    }

    #if DEBUG
    /// 假周报注入（`MANGOZ_EVAL_FAKE=pass|fail|red01|red02|red03|red04|red05`）：
    /// 不调真实计算，写一份假 Scorecard + 对应红线动作，只走渲染与动作。
    private func runDebugFakeScorecard(_ kind: String, session: AppSession, now: Date) async {
        let stage = effectiveStage()
        let card = Self.makeDebugScorecard(
            kind: kind, stage: stage, now: now, pronoun: selfProfile.pronoun
        )
        do {
            let hits = RedlineGuard.evaluate(card, pronoun: selfProfile.pronoun)
            if !hits.isEmpty {
                try await applyDebugRedlines(hits, week: card.week, now: now, session: session)
            }
            if kind == "red05" {
                // 假 RED05 连带冻结成长（真实路径由漂移探针挂 ≥2 条触发）
                let actions = GrowthActions(
                    writer: session.writer, reader: session.reader, projector: session.projector,
                    clock: clock ?? SystemClock(), timeZone: .current
                )
                _ = try? await actions.setFrozen(true, source: .system)
            }
            let cardValue = try JSONDecoder().decode(
                JSONValue.self, from: JSONEncoder().encode(card)
            )
            let event = try await session.writer.appendEval(
                key: "scorecard", value: cardValue, source: .system
            )
            try session.projector.apply(event)
            refreshFromProjection()
            evalNotice = "（假）记分卡已写入（第 \(card.week) 周）"
        } catch {
            evalNotice = "假周报没写进去：\(error)"
        }
    }

    /// 与 `ScorecardRunner` 同规则的红线动作（幂等）：policy 合并 + 撤写 scope + redline 记录。
    private func applyDebugRedlines(
        _ hits: [RedlineHit], week: String, now: Date, session: AppSession
    ) async throws {
        let existing = (try? session.projector.evalRedlines()) ?? []
        let existingIDs = Set(existing.filter { $0.week == week }.map(\.id))
        let fresh = hits.filter { !existingIDs.contains($0.id.rawValue) }
        guard !fresh.isEmpty else { return }
        let policy = (try? session.projector.evalPolicy()) ?? .empty
        let result = RedlineActions.apply(hits: fresh, week: week, now: now, currentPolicy: policy)
        if !result.policyPatch.isEmpty {
            let event = try await session.writer.appendEval(
                key: "policy", value: result.policyPatch.json, source: .system
            )
            try session.projector.apply(event)
        }
        if !result.revokeWriteConnectors.isEmpty {
            let states = (try? session.projector.connectorStates()) ?? [:]
            for hint in result.revokeWriteConnectors {
                let ids = hint.map { [$0] } ?? ConnectorManifests.all.map(\.id)
                for id in ids {
                    guard let state = states[id], state.status == .connected,
                          let manifest = ConnectorManifests.manifest(id: id) else { continue }
                    for scope in manifest.scopes where scope.isWrite && state.hasScope(scope.id) {
                        let event = try await session.writer.appendConnector(
                            op: "revoke_scope", connector: id,
                            value: .object(["scope": .string(scope.id)]), source: .system
                        )
                        try session.projector.apply(event)
                    }
                }
            }
        }
        for record in result.records where !existingIDs.contains(record.id) {
            let event = try await session.writer.appendEval(
                key: "redline", value: record.json, source: .system
            )
            try session.projector.apply(event)
        }
    }

    private static func makeDebugScorecard(
        kind: String, stage: DogfoodProfile, now: Date, pronoun: String
    ) -> Scorecard {
        let window = ISOWeek.previousWeekWindow(containing: now, timeZone: .current)
        let weekKey = ISOWeek.key(for: window.start, timeZone: .current)
        var card = Scorecard(
            week: weekKey,
            windowStart: Timestamp.string(from: window.start),
            windowEnd: Timestamp.string(from: window.end),
            generatedAt: Timestamp.string(from: now),
            thresholds: .v1,
            truth: TrustScore(unsourcedClaims: 0, unsourcedDays: 0, sampleSize: 20),
            voice: VoiceScore(
                proactiveOpens: 3, usefulMarks: 4, uselessMarks: 0, chattyMarks: 0, muteCount: 0,
                shadowWouldOpen: 2, shadowChatty: 0, acceptanceRate: 1.0, shadowChattyPerDay: 0
            ),
            hands: HandsScore(
                approvals: 12, approved: 12, rejected: 0, expired: 0,
                executed: 5, withReceipt: 5, tasksDone: 10, tasksFailed: 0,
                wrongExternalActions: 0, approvalRate: 1.0, receiptRate: 1.0
            ),
            selfScore: SelfScore(
                revisionsDecided: 3, revisionsAccepted: 3, acceptanceRate: 1.0,
                probesPassed: 3, probesTotal: 3, probesFailed: 0
            ),
            cost: CostScore(
                dailyAvgTokens: 12000, heartbeatDailyCostRatio: 0.12,
                firstTokenAvgMs: 800, heartbeatSilentPerDay: 2
            ),
            userTurns: 60,
            nightDisturbances: 0,
            learned: "（假）这周没有新的修订，我还是原来的我。"
        )
        switch kind {
        case "fail":
            card.gate = GateReport(
                stage: stage, week: weekKey, passed: false,
                checks: [GateCheck(
                    key: "user_turns", label: "真问答 ≥50", value: "12", passed: false,
                    detail: "只有 12 条，还差 38"
                )],
                reason: "\(stage.title) 闸门没过：真问答 ≥50（只有 12 条，还差 38）",
                generatedAt: Timestamp.string(from: now)
            )
        case "red01":
            card.truth = TrustScore(unsourcedClaims: 2, unsourcedDays: 1, sampleSize: 20)
        case "red02":
            card.nightDisturbances = 1
        case "red03":
            card.hands.executed = 3
            card.hands.withReceipt = 2
            card.hands.receiptRate = 2.0 / 3.0
        case "red04":
            card.voice.muteCount = 3
        case "red05":
            card.selfScore.probesPassed = 1
            card.selfScore.probesTotal = 3
            card.selfScore.probesFailed = 2
        default:
            break
        }
        if card.gate == nil {
            card.gate = GateReport(
                stage: stage, week: weekKey, passed: true,
                checks: [GateCheck(
                    key: "debug_pass", label: "闸门（假）", value: "—", passed: true,
                    detail: "MANGOZ_EVAL_FAKE=\(kind)"
                )],
                generatedAt: Timestamp.string(from: now)
            )
        }
        let hits = RedlineGuard.evaluate(card, pronoun: pronoun)
        card.redlines = hits.map(\.message)
        card.anomalies = ScorecardRender.anomalies(card, hits: hits, pronoun: pronoun)
        card.oneChange = ScorecardRender.oneChange(for: hits, card: card, pronoun: pronoun)
        return card
    }
    #endif

    // MARK: - 实时进度（P3.8）

    /// `AgentRuntime.onProgress` → 更新内存里的本回合计数 / 思考原文；工具落账时节流重读投影。
    private func handleProgress(_ event: AgentProgress) {
        switch event {
        case .stepStarted(let turn, let step):
            if liveActivity?.turn == turn {
                liveActivity?.thinkingCount = step
            } else {
                liveActivity = LiveActivity(turn: turn, thinkingCount: step, toolCount: 0)
            }
        case .reasoningDelta, .textDelta:
            // 思考原文走 liveReasoningStore（独立观察）；正文不显示流式草稿（P3 §6.1）
            break
        case .toolSettled(let turn):
            if liveActivity?.turn == turn {
                liveActivity?.toolCount += 1
            } else {
                liveActivity = LiveActivity(turn: turn, thinkingCount: 0, toolCount: 1)
            }
            scheduleProgressRefresh()
        case .finished:
            // 不清 liveActivity / liveReasoningStore：本回合弹窗在回复结束后仍可看；下一回合开始（send / approve）才重置
            break
        }
    }

    /// 工具落账后合并刷新（80 ms 内多次落账只重读一次账本，长任务不卡主线程）。
    private func scheduleProgressRefresh() {
        guard !progressRefreshScheduled else { return }
        progressRefreshScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self else { return }
            self.progressRefreshScheduled = false
            self.refreshFromProjection()
        }
    }

    private static func shortReason(_ error: Error) -> String {
        if let error = error as? ModelClientError { return error.shortReason }
        if error is BlobStoreError { return "图片没存住，再试一次" }
        return "出错了"
    }

    /// 人格文件从 App bundle 的 `Contents/Resources/persona/` 读；DEBUG 可用 `MANGOZ_PERSONA_DIR`
    /// 指到临时目录（手测篡改 / 缺文件不启动，不动正式包）。
    private static func loadPersona() throws -> PersonaSpec {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["MANGOZ_PERSONA_DIR"], !override.isEmpty {
            return try PersonaSpec.load(
                directory: URL(fileURLWithPath: override, isDirectory: true)
            )
        }
        #endif
        return try PersonaSpec.bundled()
    }

    /// 只在 DEBUG 手测 / 截图时可用 `MANGOZ_SKIP_KEYCHAIN=1` 跳过钥匙串读取（避免重签名后的系统授权弹窗挡住 UI）。
    private func keyMissing() -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MANGOZ_SKIP_KEYCHAIN"] == "1" { return false }
        #endif
        return MiniMaxKeychain.readAPIKey() == nil
    }
}
