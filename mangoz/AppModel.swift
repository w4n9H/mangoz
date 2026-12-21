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

/// P5.8 叙事层八页签（M 的第二层，不新开窗）：高频前四 + 右侧三角滑出后四。
/// 顺序即展示顺序：今天 / 承诺 / 朋友 / 状态 / 用户模型 / 情景 / 程序 / 工作。
enum NarrativeTab: String, CaseIterable, Equatable {
    case today
    case commitments
    case people
    case states
    case userModel = "user_model"
    case episodes
    case procedures
    case work

    var title: String {
        switch self {
        case .today: return "今天"
        case .commitments: return "承诺"
        case .people: return "朋友"
        case .states: return "状态"
        case .userModel: return "用户模型"
        case .episodes: return "情景"
        case .procedures: return "程序"
        case .work: return "工作"
        }
    }
}

/// P7.1 第二层（与叙事层同级、互斥）：一次只开一层；nil = 对话层。
enum SecondLayer: Equatable {
    case narrative
    case settings
}

/// P7.1 设置层分类 tag（顺序即展示顺序：模型 / 工作区 / 叙事 / 成长 / 连接器 / 评估）。
enum SettingsTab: String, CaseIterable, Equatable {
    case model
    case workspace
    case narrative
    case growth
    case connectors
    case eval

    /// P7.1 已接入的分类 tag（P7.7 追加 connectors / eval）
    static let activeTabs: [SettingsTab] = [.model, .workspace, .narrative, .growth]

    var title: String {
        switch self {
        case .model: return "模型"
        case .workspace: return "工作区"
        case .narrative: return "叙事"
        case .growth: return "成长"
        case .connectors: return "连接器"
        case .eval: return "评估"
        }
    }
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
    @Published private(set) var settingsTick = 0
    @Published private(set) var hasStoredKey = false
    /// 最近一次发消息因 401 被拒（设置窗状态行显示「校验失败」）
    @Published private(set) var keyRejected = false
    /// 三场景路由（P2b）：从投影 meta.models 读回，设置窗改动即写配置事件折库
    @Published private(set) var routes: ModelRoutes = .defaults
    /// P3.7：审批 / 问询卡（投影 `approvals` 全量，按 requested_seq 升序）
    @Published private(set) var approvals: [ProjectedApproval] = []
    /// P3.7：账本事件（M 时间流工作行 / 工作账单用它折回合账单）
    @Published private(set) var feedEvents: [LedgerEvent] = []
    /// P5.7 性能：时间流条目只在投影刷新时算一次（消息 + 回合账单 + 卡合并），
    /// 避免 MView 每次 body 求值（打字 / 切 tab / 开关叙事层）都对全量历史重算。
    @Published private(set) var feedItems: [ToolFeedItem] = []
    /// P3.8：实时进度（当前 / 刚结束回合；只在内存）
    @Published private(set) var liveActivity: LiveActivity?
    /// P3.8：思考原文（仅「工作账单」观察；与 AppModel 的发布面拆开，流式 token 不再刷新 M）
    let liveReasoningStore = LiveReasoningStore()
    /// P3.7：设置窗「生图」档位（`meta.image`，缺省 fast）
    @Published private(set) var imageQuality: ImageQuality = .fast
    /// P3.7：设置窗「工作区」根列表（`meta.workspace`，缺省三目录存在者）
    @Published private(set) var workspaceRoots: [URL] = []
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
    /// 当前段的 tab（八页签，默认 `今天`）
    @Published var narrativeTab: NarrativeTab = .today
    /// 设置层当前分类（本次会话记住最近分类；默认「模型」）
    @Published var settingsTab: SettingsTab = .model
    /// 折叠事流（按日分组，只读）
    @Published private(set) var narrativeDays: [FeedDay] = []
    /// 账本事件（原文卡 / 复制用）
    @Published private(set) var narrativeEvents: [LedgerEvent] = []
    /// 承诺墙三组卡（从投影现读）
    @Published private(set) var commitmentBoard = CommitmentBoard()
    /// 朋友抽屉（从投影 + 配置现读）
    @Published private(set) var peopleBoard = PeopleBoard()
    /// `meta.lookback` 配置（周记 / 朋友抽屉 / 隐藏的人）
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
    /// 提问台账（`ask` + `question.ask` 共用）
    @Published private(set) var questionLedger: [QuestionLedgerRow] = []
    /// 最近一次漂移探针报告
    @Published private(set) var driftReport: DriftProbeReport?

    private var session: AppSession?
    private var runtime: AgentRuntime?
    private var approvalCenter: ApprovalCenter?
    private var rootURL: URL?
    private var nightly: NightlyOrganizer?
    /// P4.7：App 时钟 / 预算计 / 唤醒调度器 / 定时循环
    private var clock: AppClock?
    private var usageMeter: UsageMeter?
    private var scheduler: WakeScheduler?
    private var wakeLoop: WakeLoop?
    private var booted = false
    private var approvalRefreshTask: Task<Void, Never>?
    private var progressRefreshScheduled = false
    private var reasoningCoalescer: ReasoningCoalescer?
    private var sendAppended = false
    /// 启动门校验通过的人设稳定层（P2.1；P2.5 装配时渲染 system）
    private(set) var persona: PersonaSpec?
    /// P6.5：周漂移探针运行器（boot 注入调度器 + boot 后兜底跑一次）
    private var driftProbeRunner: DriftProbeRunner?
    /// DEBUG `MANGOZ_ONBOARDING=1`：强制显示首启引导（提交后清除）
    private var forceOnboardingForDebug = false
    /// PanelController 注入：打开 M 面板（设置窗「改关系初始…」用）
    var onOpenMRequested: (() -> Void)?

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
            #if DEBUG
            // 手测过期用：MANGOZ_APPROVAL_TTL=秒（不改正式包）
            let envTTL = ProcessInfo.processInfo.environment["MANGOZ_APPROVAL_TTL"]
                .flatMap { TimeInterval($0) }
            let ttl = envTTL.map { $0 > 0 ? $0 : ApprovalCenter.defaultTTL } ?? ApprovalCenter.defaultTTL
            #else
            let ttl = ApprovalCenter.defaultTTL
            #endif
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
            let home = URL(fileURLWithPath: NSHomeDirectory())
            let blobs = BlobStore(root: root)
            let tools = ToolExecutor(
                writer: session.writer,
                reader: session.reader,
                projector: session.projector,
                clock: clock,
                home: home,
                workspaceRoots: WorkspaceConfig.load(projector: session.projector, home: home).roots,
                deepSeekKeyProvider: { DeepSeekKeychain.readAPIKey() },
                approvalTTL: ttl,
                approvals: center,
                usageMeter: meter,
                blobs: blobs,
                wakeScheduler: scheduler
            )
            let runtime = AgentRuntime(
                root: root,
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
            self.runtime = runtime
            let nightly = NightlyOrganizer(
                root: root,
                writer: session.writer,
                reader: session.reader,
                projector: session.projector,
                model: client,
                clock: clock
            )
            self.nightly = nightly
            let judge = ModelWakeJudge(model: client, projector: session.projector, timeZone: .current)
            await scheduler.attachRunner(runtime)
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
            scheduleNightlyAfterBoot()
            startWakeLoop()
            runDriftProbeAfterBoot()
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

    /// 每次调度器 `tick` / `reconcile` 后：有新事件才重读投影刷新 M 消息 / S `lastReply`。
    private func pumpAfterWake() {
        guard let session else { return }
        let events = (try? session.reader.readAll()) ?? []
        guard events.last?.seq != feedEvents.last?.seq else { return }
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
        let week = ISOWeek.window(containing: now, timeZone: .current)
        for event in events {
            guard let ts = Timestamp.parse(event.ts) else { continue }
            if calendar.isDate(ts, inSameDayAs: now) {
                if event.type == .wake {
                    if WakePayload(json: event.payload).op == "schedule" { selfWake += 1 }
                } else if event.type == .assistantMessage {
                    let kind = AssistantMessagePayload(json: event.payload).kind
                    if kind == "proactive" {
                        proactive += 1
                    } else if kind == "brief" {
                        proactive += 1
                        brief += 1
                    }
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
    }

    /// 正常退出：停定时器、追加 system(stop)、关库、放锁。
    func shutdown() async {
        await wakeLoop?.stop()
        wakeLoop = nil
        scheduler = nil
        usageMeter = nil
        approvalRefreshTask?.cancel()
        approvalRefreshTask = nil
        if let approvalCenter {
            await approvalCenter.stopExpiryTimer()
        }
        approvalCenter = nil
        guard let session else { return }
        self.session = nil
        runtime = nil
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
                if self.approvals.contains(where: { $0.status == ApprovalStatus.requested.rawValue }) {
                    _ = try? await self.approvalCenter?.reconcileExpired()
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
        hasStoredKey = MiniMaxKeychain.readAPIKey() != nil
    }

    /// DeepSeek key 只看钥匙串有无（不校验；只用于 web.search / web.fetch；不写账本 / 快照）。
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

    func refreshFromProjection() {
        guard let session else { return }
        routes = ModelRoutes.load(projector: session.projector)
        approvals = (try? session.projector.approvals()) ?? []
        feedEvents = (try? session.reader.readAll()) ?? []
        onboardingNeeded = forceOnboardingForDebug || OnboardingStore.isNeeded(events: feedEvents)
        onboardingAnswers = OnboardingStore.answers(events: feedEvents)
        onboardingDayOne = OnboardingStore.dayOne(events: feedEvents, timeZone: .current)
        revisionBoard = RevisionBoard.build(
            proposals: (try? session.projector.growthProposals()) ?? [],
            approvals: approvals,
            events: feedEvents,
            now: clock?.now() ?? Date(),
            timeZone: .current
        )
        imageQuality = ImageQualityConfig.load(projector: session.projector).quality
        workspaceRoots = WorkspaceConfig.load(projector: session.projector).roots
        let rows = (try? session.projector.messages()) ?? []
        messages = rows
        feedItems = ToolFeed.items(
            events: feedEvents, messages: rows, approvals: approvals
        )
        if let last = rows.last(where: { $0.role == "assistant" }) {
            lastReply = last.text
            lastReplyTime = TimeText.hhmm(fromISO: last.ts)
        } else {
            lastReply = nil
            lastReplyTime = nil
        }
        // 设置窗开关也要读到最新 `meta.lookback`（轻量投影查询），但全量折叠事流 / 承诺墙 /
        // 朋友抽屉只在叙事层打开时才算（长对话时每次刷新重读全账本 + build 是纯浪费）。
        lookbackConfig = LookbackConfig.load(projector: session.projector)
        if narrativeOpen {
            refreshNarrative(events: feedEvents)
        }
        refreshReconcileSummary()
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
        refreshNarrative(events: feedEvents)
    }

    /// ESC / 面板缩回：回到对话层（不收起面板由调用方决定）。
    func closeNarrative() {
        if secondLayer == .narrative { secondLayer = nil }
        narrativeTab = .today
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
        if settingsTab == .model { requestSettingsFocus() }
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

    /// 面板缩回 / 重开：不记状态，回到对话层与第一段（设置层分类保留本次会话最近选择）。
    func resetNarrativeState() {
        secondLayer = nil
        narrativeTab = .today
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
        narrativeEvents = events
        narrativeDays = LookbackFeed.build(
            events: events, ticks: ticks, now: now, timeZone: .current
        )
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
    }

    /// 原文卡：按 seq 找事件（账本原文在 `narrativeEvents`）。
    func narrativeEvent(seq: Int64) -> LedgerEvent? {
        narrativeEvents.first { $0.seq == seq }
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
        performLookback { try await $0.reschedule(prospectID: id, dueAt: dueAt) }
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

    // MARK: 叙事层配置（settings + 朋友抽屉）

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

    /// 朋友抽屉开关：`people_hidden` 反向显示。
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
