import Foundation

/// `wake_schedule` 工具调用结果（ToolExecutor 负责把它转成 `ToolOutcome` / 审批卡）。
public enum WakeScheduleToolResult: Equatable, Sendable {
    case done(content: String, summary: String, meta: JSONValue)
    case failed(status: ToolResultStatus, kind: ToolErrorKind, message: String)
    case pendingApproval(ApprovalPreview)
}

/// 调度器向工具层暴露的唯一入口（P4 §6）；测试可注入假实现。
public protocol WakeScheduling: Sendable {
    func scheduleWake(
        arguments: JSONValue,
        callID: String,
        callSeq: Int64,
        turn: String?,
        approved: Bool,
        approvalID: String?,
        approvalSeq: Int64?
    ) async -> WakeScheduleToolResult
    /// P11.2 `wake_manage`：list / cancel 自唤醒（只改她自己的闹钟）。
    func manageWakes(
        arguments: JSONValue,
        callSeq: Int64,
        turn: String?
    ) async -> WakeScheduleToolResult
}

/// 周记投递去向（P5.6；旧 `handleMorning` 静默分支复用同一套侧账码）。
enum WeeklyDeliveryOutcome: Equatable, Sendable {
    case sent(Int64)
    case deferred(String)
    case silent(String)
}

/// 唤醒调度器（actor，P4）：七路触发、三道门、自定唤醒、心跳 / 清晨 / 夜间、合盖补账。
/// Core 内没有 Timer / sleep 循环；App 用 `WakeLoop` 按 `nextFireDate(after:)` 驱动 `tick(now:)`。
public actor WakeScheduler: WakeScheduling {
    private let writer: LedgerWriter
    private let reader: LedgerReader
    private let projector: Projector
    private let clock: Clock
    private let idGen: IDGen
    private let timeZone: TimeZone
    private let root: URL
    private let usageMeter: UsageMeter
    public nonisolated let ticks: TickLedger

    /// 醒来回合期间的非 nil 值：只允许沿用同一前瞻（不能新建 / 改挂）。
    private var activeWakeProspectiveID: String?
    /// P11.2：醒来回合由自记触发时非 nil（可给任意 open 自记排期；不能取消承诺的提醒）。
    private var activeWakeSelfNoteID: String?
    /// 已按批准卡建过 schedule 的 approval id → 当时的回执（内存幂等；重启靠主账 origin_seq 再查）。
    private var processedApprovalResults: [String: WakeScheduleToolResult] = [:]
    /// 醒来回合执行器（P4.5 attach / 注入；P4.4 的单测可为 nil）。
    private var runner: (any WakeRunning)?
    /// 判定器（心跳 / 连接器；P4.6；nil 时连接器按 judge_failed 静默、心跳按空候选）。
    private var judge: (any WakeJudging)?
    /// 夜间整理（P4.6 `.dayRhythmNight` 调用）。
    private var nightly: (any NightlyRunning)?
    /// 周漂移探针（P6.5；可空，旧测试默认 nil 不触发）。
    private var driftProbes: (any DriftProbing)?
    /// 连接器状态中心（P7.5；可空，旧测试默认 nil 不轮询 / 不快照）。
    private var connectorHub: ConnectorHub?
    /// 用户在跑回合（P4.5 抢占）：门 2 `userBusy`，醒来回合让位。
    private var userBusy = false
    /// P4.6 心跳退避状态（用户一开口立刻回 30 min）。
    private var consecutiveSilentHeartbeats = 0
    private var lastHeartbeatSlot: Date?
    private var lastHeartbeatEvaluatedAt: Date?
    private var morningPendingDay: String?
    /// P5.6：周一清晨周记因门 2 延后，周一当天心跳格可再试（过 23:00 过期）。
    private var weeklyPending = false
    /// P5.6：最近一次合盖补账摘要（内存，不落账；状态页「睡眠回来」用）。
    public private(set) var reconcileSummary: ReconcileSummary?
    private var lastNightSlot: Date?
    private var didHydrateBackoff = false
    /// 连接器队列（去重键 = event.id；已入队 / 已交付不再收）。
    private var pendingConnectors: [String: PendingConnector] = [:]
    private var seenConnectorIDs: Set<String> = []
    private var deliveredConnectorIDs: Set<String> = []
    /// 门 2 延后到点再评（内存节流：避免 tick 每分钟刷侧账）。
    private var deferredUntilByProspect: [String: Date] = [:]
    private var deferredUntilByWake: [String: Date] = [:]
    /// P8.2 工作台 `worker_event` 队列（key = `<task_id>:<kind>`）/ 5 min 去重 / 重启 seen 水合。
    private var pendingWorkerEvents: [String: PendingWorkerEvent] = [:]
    private var pendingWorkerOrder: [String] = []
    private var recentWorkerEvents: [String: Date] = [:]
    private var workerSeenHydrated = false
    private var workerSeenKeys: Set<String> = []

    private struct PendingWorkerEvent {
        let key: String
        let taskID: String
        let kind: String
        let filesChanged: Int
        let additions: Int
        let deletions: Int
        let errorCode: String?
        let evidenceSeq: Int64
    }

    private struct PendingConnector {
        var event: ConnectorEvent
        var nextAttemptAt: Date?
    }

    public init(
        root: URL,
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        clock: Clock = SystemClock(),
        idGen: IDGen = IDGen(),
        timeZone: TimeZone = .current,
        usageMeter: UsageMeter? = nil,
        tickLedger: TickLedger? = nil,
        runner: (any WakeRunning)? = nil,
        judge: (any WakeJudging)? = nil,
        nightly: (any NightlyRunning)? = nil,
        driftProbes: (any DriftProbing)? = nil
    ) {
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.clock = clock
        self.idGen = idGen
        self.timeZone = timeZone
        self.root = root
        self.usageMeter = usageMeter ?? UsageMeter(clock: clock, timeZone: timeZone)
        self.ticks = tickLedger ?? TickLedger(root: root, clock: clock, timeZone: timeZone)
        self.runner = runner
        self.judge = judge
        self.nightly = nightly
        self.driftProbes = driftProbes
    }

    /// 接上醒来回合执行器（`AgentRuntime`；构造顺序有环：先建调度器 → 建 runtime → attach）。
    public func attachRunner(_ runner: any WakeRunning) {
        self.runner = runner
    }

    /// 接上判定器 / 夜间整理（P4.6；P4.7 App boot 注入）。
    public func attachJudge(_ judge: any WakeJudging) {
        self.judge = judge
    }

    public func attachNightly(_ nightly: any NightlyRunning) {
        self.nightly = nightly
    }

    /// 接上周漂移探针（P6.5；App boot 注入）。
    public func attachDriftProbes(_ driftProbes: any DriftProbing) {
        self.driftProbes = driftProbes
    }

    /// 接上连接器中心（P7.5：每 tick 轮询；清晨简报连接器快照）。
    public func attachConnectorHub(_ hub: ConnectorHub) {
        connectorHub = hub
    }

    /// 当前能力档（只读 `meta.eval.profile`，缺省 steady 与 P6 一致）。
    private var capabilities: CapabilityProfile {
        CapabilityProfile(stage: (try? projector.evalProfile()) ?? .steady)
    }

    /// 每 tick / 每次判定现读关系偏好（编辑 onboarding 后下一次判定即生效）。
    private func relationPreferences() -> RelationPreferences {
        RelationPreferences.current(projector: projector, now: clock.now())
    }

    // MARK: - P10.1 用量预算闸

    /// 门 2 用偏好：今日 token 已到预算 → 把主动上限压到 0（与「暂停所有主动」同一套门 2 语义：
    /// 主动 / 简报 / 周记 / 连接器 / 工作台提醒全停，静默记账，到次日自动恢复；用户对话不过门 2 不受影响）。
    private func gatedPreferences(now: Date) async -> RelationPreferences {
        var prefs = relationPreferences()
        guard UsageBudget.isOver(
            todayTokens: await usageMeter.todayTokens(),
            budget: UsageConfig.load(projector: projector).effectiveBudget
        ) else { return prefs }
        prefs.proactiveDailyLimit = 0
        try? await UsageDegradeMarker.markIfNeeded(
            writer: writer, projector: projector, now: now, timeZone: timeZone
        )
        return prefs
    }

    /// 后台 / 非常驻调用的预算判定（心跳判定 / 连接器判定）：超限先降 Flash 档，已是 Flash 低档则跳过；
    /// 首次触发时写当日降级标记。
    private func backgroundBudgetAction(
        route: ModelRoute, now: Date
    ) async -> UsageBudgetAction {
        let action = UsageBudget.action(
            scene: .background,
            todayTokens: await usageMeter.todayTokens(),
            budget: UsageConfig.load(projector: projector).effectiveBudget,
            current: route
        )
        if case .allow = action { return action }
        try? await UsageDegradeMarker.markIfNeeded(
            writer: writer, projector: projector, now: now, timeZone: timeZone
        )
        return action
    }

    /// 连接器事件注入入口（P7 真适配器调用）：同 id 二次忽略；返回是否入队。
    @discardableResult
    public func enqueueConnectorEvent(_ event: ConnectorEvent) -> Bool {
        guard !seenConnectorIDs.contains(event.id) else { return false }
        seenConnectorIDs.insert(event.id)
        pendingConnectors[event.id] = PendingConnector(event: event, nextAttemptAt: nil)
        return true
    }

    // MARK: - 用户优先 / 节律状态（P4.5）

    /// 用户开始发消息 / 批准 / 回答：醒来回合让位，门 2 `userBusy`；正在跑的醒来回合取消。
    public func yieldToUser() async {
        userBusy = true
        await runner?.cancelWake()
    }

    /// 用户回合结束：恢复可调度。
    public func endUserTurn() {
        userBusy = false
    }

    /// 用户一开口：心跳退避立刻回 30 min（P4.6 起用）。
    public func noteUserActivity(now: Date? = nil) {
        _ = now
        consecutiveSilentHeartbeats = 0
        lastHeartbeatEvaluatedAt = nil
    }

    // MARK: - 调度：tick / nextFireDate（P4.5）

    /// 待处理触发（七路里除 `user_message` 外的调度触发）。
    private enum PendingWake {
        case connectorEvent(id: String)
        case prospectiveDue(ProspectSnapshot)
        case selfScheduled(ProjectedWake, due: Date)
        case heartbeat(slot: Date, catchUp: Bool)
        case morning(now: Date)
        case night(now: Date)

        var path: WakePath {
            switch self {
            case .connectorEvent: .connectorEvent
            case .prospectiveDue: .prospectiveDue
            case .selfScheduled: .selfScheduled
            case .heartbeat: .heartbeat
            case .morning: .dayRhythmMorning
            case .night: .dayRhythmNight
            }
        }

        /// 同优先级内的稳定排序键。
        var sortKey: String {
            switch self {
            case .connectorEvent(let id):
                return id
            case .prospectiveDue(let prospect):
                return (prospect.dueAt ?? "") + "|" + prospect.id
            case .selfScheduled(let wake, let due):
                return String(format: "%.3f", due.timeIntervalSince1970) + "|" + wake.id
            case .heartbeat(let slot, _):
                return String(format: "%.3f", slot.timeIntervalSince1970)
            case .morning(let now), .night(let now):
                return String(format: "%.3f", now.timeIntervalSince1970)
            }
        }
    }

    /// 醒来回合要处理的前瞻快照（`prospects` 行）。
    private struct ProspectSnapshot: Equatable, Sendable {
        let id: String
        let status: String
        let title: String
        let kind: String
        let dueAt: String?
        let expireAt: String?
        let sourceSeq: Int64
        let remindCount: Int
        let createdSeq: Int64
    }

    /// 下一次该醒来 / 执行节律的时刻（App `WakeLoop` 用它睡眠；Core 内无 Timer）。
    /// 候选：armed 自定、未提醒到期前瞻、下一心跳格、下一 23:30 夜间。
    public nonisolated func nextFireDate(after date: Date) -> Date? {
        var candidates: [Date] = []
        for wake in ((try? projector.armedWakes()) ?? []) {
            if let due = Timestamp.parse(wake.dueAt), due > date {
                candidates.append(due)
            }
            // 已到点但被延后 / 没来得及收口的 armed 唤醒：窗口终点也要排一次 tick，到点按过期收口
            if let expire = wake.expireAt.flatMap(Timestamp.parse), expire > date {
                candidates.append(expire)
            }
        }
        for prospect in openProspects() where prospect.remindCount == 0 {
            if let raw = prospect.dueAt, let due = Timestamp.parse(raw), due > date {
                candidates.append(due)
            }
        }
        if let slot = Self.nextSlot(after: date, timeZone: timeZone) {
            candidates.append(slot)
        }
        candidates.append(Self.nextNightDate(after: date, timeZone: timeZone))
        return candidates.min()
    }

    private static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// 当日 23:30。
    static func nightDate(dayOf date: Date, timeZone: TimeZone) -> Date {
        let start = calendar(timeZone).startOfDay(for: date)
        return start.addingTimeInterval(TimeInterval((23 * 60 + 30) * 60))
    }

    /// 当前所处夜间格：23:30 后取当日 23:30，之前取昨日 23:30（跨午夜补账用）。
    static func nightSlot(for now: Date, timeZone: TimeZone) -> Date {
        let cal = calendar(timeZone)
        let start = cal.startOfDay(for: now)
        let todayNight = start.addingTimeInterval(TimeInterval((23 * 60 + 30) * 60))
        if now >= todayNight { return todayNight }
        return cal.date(byAdding: .day, value: -1, to: todayNight)
            ?? todayNight.addingTimeInterval(-86_400)
    }

    /// 严格晚于 `date` 的下一个 23:30。
    static func nextNightDate(after date: Date, timeZone: TimeZone) -> Date {
        let today = nightDate(dayOf: date, timeZone: timeZone)
        if today > date { return today }
        return calendar(timeZone).date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)
    }

    /// 严格晚于 `date` 的下一个 08:00–23:00 半时心跳格。
    static func nextSlot(after date: Date, timeZone: TimeZone) -> Date? {
        let cal = calendar(timeZone)
        for offset in 0...2 {
            guard let day = cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: date)) else { continue }
            for slot in WakeSchedule.heartbeatSlots(day: day, timeZone: timeZone) where slot > date {
                return slot
            }
        }
        return nil
    }

    /// 调一次表（App 每隔 ≤ 60 s 调一次；Core 无 Timer）：按优先级处理当前到点的触发。
    public func tick(now: Date? = nil) async {
        let at = now ?? clock.now()
        await hydrateBackoffIfNeeded(now: at)
        let caps = capabilities
        if let connectorHub {
            await connectorHub.pollIfDue(now: at) { event in
                _ = await self.enqueueConnectorEvent(event)
            }
        }
        var pending: [PendingWake] = []

        if caps.selfScheduledWake {
            for wake in ((try? projector.armedWakes()) ?? []) {
                guard let due = Timestamp.parse(wake.dueAt), due <= at else { continue }
                // 延后（snooze）不能挡住过期收口：已过 expire_at 的（哪怕 snooze 在明早）照常进 pending → expired
                let pastExpire = wake.expireAt.flatMap(Timestamp.parse).map { $0 <= at } ?? false
                if !pastExpire, let snooze = deferredUntilByWake[wake.id], snooze > at { continue }
                pending.append(.selfScheduled(wake, due: due))
            }
        }
        // 自定唤醒接管的前瞻不再走 prospective_due（避免同一件事两条路重复开口）
        let managed = Set(((try? projector.wakes()) ?? []).map(\.prospectiveID))
        for prospect in openProspects() where prospect.remindCount == 0 {
            guard !managed.contains(prospect.id) else { continue }
            guard let raw = prospect.dueAt, let due = Timestamp.parse(raw), due <= at else { continue }
            if let snooze = deferredUntilByProspect[prospect.id], snooze > at { continue }
            pending.append(.prospectiveDue(prospect))
        }
        // 连接器队列：队首到点且未到重试时刻
        for id in pendingConnectors.keys.sorted() {
            guard let entry = pendingConnectors[id], entry.event.at <= at else { continue }
            if let retryAt = entry.nextAttemptAt, retryAt > at { continue }
            pending.append(.connectorEvent(id: id))
        }

        // 节律：心跳格（08:00 与清晨合并）；错过多个心跳合并成一次 catch-up 巡查。
        // P7.5 能力档：心跳 / 影子心跳都关（W1）→ 不排心跳格；清晨路径仍排（内部跑探针 / 记分卡，不写简报 / 周记）。
        let heartbeatOn = caps.heartbeat || caps.heartbeatShadow
        let slotsToday = WakeSchedule.heartbeatSlots(day: at, timeZone: timeZone)
        let today = Timestamp.dayString(from: at, timeZone: timeZone)
        let morningSlot = slotsToday.first
        let inMorningWindow = morningSlot.map {
            at.timeIntervalSince($0) >= 0
                && at.timeIntervalSince($0) < WakeLimits.heartbeatInterval
        } ?? false
        var consumedThrough: Date?
        if inMorningWindow, morningPendingDay != today, let morningSlot {
            pending.append(.morning(now: at))
            consumedThrough = morningSlot
            if heartbeatOn { lastHeartbeatSlot = morningSlot }
        }
        if heartbeatOn {
            let pendingSlots = slotsToday.filter { slot in
                guard slot <= at else { return false }
                if let consumedThrough, slot <= consumedThrough { return false }
                if let last = lastHeartbeatSlot, slot <= last { return false }
                return true
            }
            if let only = pendingSlots.last {
                if pendingSlots.count == 1 {
                    pending.append(.heartbeat(slot: only, catchUp: false))
                } else if let last = pendingSlots.last {
                    pending.append(.heartbeat(slot: last, catchUp: true))
                }
            }
        }

        // 夜间：23:30 当格必跑；跨过夜间后按 `NightlySchedule.dueDay` 补跑一次（幂等）
        let nightSlot = Self.nightSlot(for: at, timeZone: timeZone)
        if lastNightSlot != nightSlot {
            let todayNight = Self.nightDate(dayOf: at, timeZone: timeZone)
            let afterNight = at >= todayNight
            let catchUpDue = afterNight || !NightlySchedule.dueDays(
                now: at, projector: projector, timeZone: timeZone
            ).isEmpty
            if catchUpDue {
                pending.append(.night(now: at))
            }
        }

        // 同一时刻多触发：按优先级 + 稳定排序键
        pending.sort { lhs, rhs in
            if lhs.path.priority != rhs.path.priority {
                return lhs.path.priority < rhs.path.priority
            }
            return lhs.sortKey < rhs.sortKey
        }
        for item in pending {
            await perform(item.path, item: item, now: at)
        }
        // P8.2：静默 / 占用期间积压的 worker_event 醒来后补一条合并摘要
        await deliverPendingWorkerEvents(now: at)
    }

    /// 合盖补账入口（App boot / 回前台）：与 `tick` 同一条补账路径，幂等可重复调。
    /// P5.6：先算一份内存摘要（离开时长 / 到期承诺 / 其他待办）供状态页「睡眠回来」显示。
    public func reconcile(now: Date? = nil) async {
        let at = now ?? clock.now()
        updateReconcileSummary(now: at)
        await tick(now: at)
    }

    private func updateReconcileSummary(now: Date) {
        let last = [
            (try? projector.latestEventTimestamp()) ?? nil,
            (try? projector.latestMessageTimestamp()) ?? nil,
        ].compactMap { $0 }.max()
        guard let last else {
            reconcileSummary = nil
            return
        }
        let absence = now.timeIntervalSince(last)
        guard absence >= 3600 else {
            reconcileSummary = nil
            return
        }
        let due = openProspects().filter { prospect in
            guard prospect.remindCount == 0,
                  let raw = prospect.dueAt, let dueAt = Timestamp.parse(raw)
            else { return false }
            return dueAt <= now
        }.count
        let approvals = ((try? projector.approvals()) ?? []).filter { $0.status == "requested" }.count
        let other = approvals + pendingConnectors.count
        let summary = ReconcileSummary(
            absenceHours: Int(absence / 3600),
            duePromises: due,
            otherCount: other
        )
        reconcileSummary = summary.isEmpty ? nil : summary
    }

    /// 启动时从 `ticks.jsonl` 最近窗口尽力恢复退避状态（恢复不了从 30m 起）。
    private func hydrateBackoffIfNeeded(now: Date) async {
        guard !didHydrateBackoff else { return }
        didHydrateBackoff = true
        let records = ticks.read()
        guard !records.isEmpty else { return }
        let today = Timestamp.dayString(from: now, timeZone: timeZone)
        let slotsToday = WakeSchedule.heartbeatSlots(day: now, timeZone: timeZone)
        var count = 0
        var lastEval: Date?
        var lastSlot: Date?
        var countingSilent = true
        for record in records.reversed() {
            guard let ts = Timestamp.parse(record.ts) else { continue }
            guard Timestamp.dayString(from: ts, timeZone: timeZone) == today else { continue }
            guard record.kind == .heartbeat || record.kind == .dayRhythmMorning else { continue }
            if lastEval == nil, record.kind == .heartbeat {
                lastEval = ts
            }
            if lastSlot == nil,
               let match = slotsToday.first(where: { slotLabel($0) == record.slot }) {
                lastSlot = match
            }
            if countingSilent {
                if record.decision == .silent || record.decision == .deferred {
                    count += 1
                } else {
                    countingSilent = false
                }
            }
        }
        if let lastEval { lastHeartbeatEvaluatedAt = lastEval }
        if let lastSlot { lastHeartbeatSlot = lastSlot }
        consecutiveSilentHeartbeats = min(count, 8)
    }

    /// 七路穷举分派（没有第八条，不设 default）。`user_message` 走 `AgentRuntime.send`，调度器只让位。
    private func perform(_ path: WakePath, item: PendingWake?, now: Date) async {
        switch path {
        case .userMessage:
            return
        case .connectorEvent:
            if let item { await handleConnector(item, now: now) }
        case .prospectiveDue:
            if let item { await handleProspectiveDue(item, now: now) }
        case .selfScheduled:
            if let item { await handleSelfScheduled(item, now: now) }
        case .heartbeat:
            if let item { await handleHeartbeat(item, now: now) }
        case .dayRhythmMorning:
            if let item { await handleMorning(item, now: now) }
        case .dayRhythmNight:
            if let item { await handleNight(item, now: now) }
        }
    }

    // MARK: - 七路处理（P4.5 落 self_scheduled / prospective_due；P4.6 补心跳 / 清晨 / 夜间 / connector）

    private func appendWakeEvent(
        op: String,
        id: String,
        producer: EventSource,
        payloadSource: String,
        turn: String,
        originSeq: Int64?,
        result: String? = nil,
        evidence: [Int64] = [],
        reason: String? = nil
    ) async -> Int64? {
        do {
            let event = try await writer.appendWake(
                WakePayload(
                    op: op, id: id, source: payloadSource, result: result,
                    evidence: evidence, reason: reason
                ),
                source: producer, turn: turn, originSeq: originSeq
            )
            try? projector.apply(event)
            return event.seq
        } catch {
            return nil
        }
    }

    private func appendProspectRemind(
        _ id: String, source: EventSource, turn: String, originSeq: Int64?
    ) async {
        let payload = ProspectPayload(op: "remind", id: id).json
        if let event = try? await writer.append(
            type: .prospect, source: source, turn: turn, originSeq: originSeq, payload: payload
        ) {
            try? projector.apply(event)
        }
    }

    // MARK: connector_event（P4.6）

    private func handleConnector(_ item: PendingWake, now: Date) async {
        guard case .connectorEvent(let id) = item, let entry = pendingConnectors[id] else { return }
        let started = clock.now()
        let event = entry.event
        let shadow = capabilities.heartbeatShadow

        // 先判相关度（heartbeat 路由）；解析失败 / 不相关 → 静默并移出队列
        // P10.1 预算：判定是后台调用 → 超限先降 Flash 档，已是 Flash 低档则本次跳过（队列留到明早再判）
        let connectorJudgeRoute = ModelRoutes.load(projector: projector).heartbeat
        let connectorBudget = await backgroundBudgetAction(route: connectorJudgeRoute, now: now)
        if case .skip = connectorBudget {
            var updated = entry
            updated.nextAttemptAt = WakeSchedule.nextMorning(
                after: now, timeZone: timeZone, preferences: relationPreferences()
            )
            pendingConnectors[id] = updated
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .deferred,
                why: "gate.budget", ms: elapsedMS(since: started)
            )
            return
        }
        let verdict: ConnectorVerdict?
        if case .degrade(let degradedRoute) = connectorBudget {
            verdict = await judge?.judgeConnector(event, route: degradedRoute)
        } else {
            verdict = await judge?.judgeConnector(event)
        }
        guard let verdict else {
            deliveredConnectorIDs.insert(id)
            pendingConnectors.removeValue(forKey: id)
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .silent,
                why: "gate.judge_failed", ms: elapsedMS(since: started),
                shadow: shadow ? true : nil, would: shadow ? "silent" : nil
            )
            return
        }
        guard verdict.relevant else {
            deliveredConnectorIDs.insert(id)
            pendingConnectors.removeValue(forKey: id)
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .silent,
                why: "gate.not_relevant", ms: elapsedMS(since: started),
                shadow: shadow ? true : nil, would: shadow ? "silent" : nil
            )
            return
        }

        // 相关 → 门 2；被拦下的保留队列，到点再评
        let budget = await budgetSnapshot(now: now)
        let gate2 = WakeGate.canSpeak(
            now: now, timeZone: timeZone, lastChatAt: lastChatAt(),
            budget: budget, userBusy: userBusy, isMorningBrief: false,
            preferences: await gatedPreferences(now: now)
        )
        switch gate2 {
        case .pass:
            break
        case .deferred(let reason, let until):
            if reason != .userBusy {
                var updated = entry
                updated.nextAttemptAt = until ?? now.addingTimeInterval(WakeLimits.heartbeatInterval)
                pendingConnectors[id] = updated
            }
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .deferred,
                why: "gate.\(reason.rawValue)", ms: elapsedMS(since: started)
            )
            return
        case .silent(let reason):
            deliveredConnectorIDs.insert(id)
            pendingConnectors.removeValue(forKey: id)
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .silent,
                why: "gate.\(reason.rawValue)", ms: elapsedMS(since: started),
                shadow: shadow ? true : nil, would: shadow ? "silent" : nil
            )
            return
        }

        guard let runner else {
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .silent,
                why: "runner_missing", ms: elapsedMS(since: started)
            )
            return
        }

        // P7.5 W2 影子周：跑完整回合生成候选文本，但不写 assistant_message / 不上 M / 不计开口预算
        if shadow {
            let wakeID = idGen.entityID(prefix: "wk_")
            let turn = await writer.newTurnID()
            guard let fireSeq = await appendWakeEvent(
                op: "fire", id: wakeID, producer: .connector, payloadSource: "connector_event",
                turn: turn, originSeq: nil, reason: verdict.why.isEmpty ? nil : verdict.why
            ) else {
                ticks.append(
                    kind: .connectorEvent, slot: "-", decision: .silent,
                    why: "write_failed", ms: elapsedMS(since: started)
                )
                return
            }
            let quota = todayQuota(now: now)
            let injection = WakeInjection(
                path: .connectorEvent, wakeID: wakeID, originSeq: nil, fireSeq: fireSeq,
                because: event.title, check: "",
                evidenceSeqs: event.evidenceSeqs, quietOnly: false,
                detail: event.summary.isEmpty ? "连接器事件：\(event.title)" : event.summary,
                upcoming: upcomingWakes(now: now),
                selfWakeUsedToday: await usageMeter.used("self_wake"),
                shareUsedToday: quota.shareUsed, shareLimitToday: quota.shareLimit,
                selfNoteCreatedToday: quota.selfNoteCreated

            )
            let request = WakeRunRequest(
                turn: turn, wakeID: wakeID, wakeSeq: fireSeq,
                kind: "proactive", channel: "wake", injection: injection, shadow: true
            )
            let outcome: WakeRunOutcome
            do {
                outcome = try await runner.runWake(request)
            } catch {
                var updated = entry
                updated.nextAttemptAt = now.addingTimeInterval(WakeLimits.heartbeatInterval)
                pendingConnectors[id] = updated
                ticks.append(
                    kind: .connectorEvent, slot: "-", decision: .silent,
                    why: "error", ms: elapsedMS(since: started), wakeID: wakeID, ledgerSeq: fireSeq
                )
                return
            }
            deliveredConnectorIDs.insert(id)
            pendingConnectors.removeValue(forKey: id)
            await recordShadowCandidate(
                wakeID: wakeID, path: "connector_event",
                text: outcome.resultText ?? "", why: verdict.why,
                source: .connector, now: now
            )
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .silent,
                why: "shadow.open", ms: elapsedMS(since: started),
                wakeID: wakeID, ledgerSeq: outcome.decisionSeq ?? fireSeq,
                shadow: true, would: "open"
            )
            return
        }

        let wakeID = idGen.entityID(prefix: "wk_")
        let turn = await writer.newTurnID()
        guard let fireSeq = await appendWakeEvent(
            op: "fire", id: wakeID, producer: .connector, payloadSource: "connector_event",
            turn: turn, originSeq: nil, reason: verdict.why.isEmpty ? nil : verdict.why
        ) else {
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .silent,
                why: "write_failed", ms: elapsedMS(since: started)
            )
            return
        }

        let quota = todayQuota(now: now)

        let injection = WakeInjection(
            path: .connectorEvent, wakeID: wakeID, originSeq: nil, fireSeq: fireSeq,
            because: event.title, check: "",
            evidenceSeqs: event.evidenceSeqs, quietOnly: false,
            detail: event.summary.isEmpty ? "连接器事件：\(event.title)" : event.summary,
            upcoming: upcomingWakes(now: now),
            selfWakeUsedToday: await usageMeter.used("self_wake"),
            shareUsedToday: quota.shareUsed, shareLimitToday: quota.shareLimit,
            selfNoteCreatedToday: quota.selfNoteCreated

        )
        let request = WakeRunRequest(
            turn: turn, wakeID: wakeID, wakeSeq: fireSeq,
            kind: "proactive", channel: "wake", injection: injection
        )
        let outcome: WakeRunOutcome
        do {
            outcome = try await runner.runWake(request)
        } catch {
            var updated = entry
            updated.nextAttemptAt = now.addingTimeInterval(WakeLimits.heartbeatInterval)
            pendingConnectors[id] = updated
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .silent,
                why: "error", ms: elapsedMS(since: started), wakeID: wakeID, ledgerSeq: fireSeq
            )
            return
        }

        deliveredConnectorIDs.insert(id)
        pendingConnectors.removeValue(forKey: id)

        if outcome.evidenceRejected {
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .silent,
                why: "gate.no_source", ms: elapsedMS(since: started),
                wakeID: wakeID, ledgerSeq: outcome.decisionSeq ?? fireSeq
            )
            return
        }
        if let assistantSeq = outcome.assistantSeq {
            await usageMeter.record("proactive_speak")
            _ = await appendWakeEvent(
                op: "done", id: wakeID, producer: .connector, payloadSource: "connector_event",
                turn: turn, originSeq: fireSeq, result: outcome.resultText ?? "",
                evidence: outcome.evidenceSeqs
            )
            ticks.append(
                kind: .connectorEvent, slot: "-", decision: .acted,
                why: "gate.all_pass", ms: elapsedMS(since: started),
                wakeID: wakeID, ledgerSeq: assistantSeq
            )
            return
        }
        let closeSeq = await appendWakeEvent(
            op: "result", id: wakeID, producer: .connector, payloadSource: "connector_event",
            turn: turn, originSeq: fireSeq, result: outcome.resultText ?? "",
            evidence: outcome.evidenceSeqs
        )
        ticks.append(
            kind: .connectorEvent, slot: "-", decision: .silent,
            why: "gate.all_pass", ms: elapsedMS(since: started),
            wakeID: wakeID, ledgerSeq: outcome.decisionSeq ?? closeSeq
        )
    }

    // MARK: heartbeat（P4.6）

    private func heartbeatCandidates(now: Date) -> [HeartbeatCandidate] {
        var result: [HeartbeatCandidate] = []
        let managed = Set(((try? projector.wakes()) ?? []).map(\.prospectiveID))
        for prospect in openProspects() where prospect.remindCount == 0 {
            guard !managed.contains(prospect.id) else { continue }
            guard let raw = prospect.dueAt, let due = Timestamp.parse(raw), due <= now else { continue }
            let ref = prospect.createdSeq > 0 ? prospect.createdSeq : prospect.sourceSeq
            result.append(HeartbeatCandidate(
                refSeq: ref, kind: "prospect", summary: "到期前瞻：\(prospect.title)"
            ))
        }
        for approval in ((try? projector.approvals()) ?? []) where approval.status == "requested" {
            result.append(HeartbeatCandidate(
                refSeq: approval.requestedSeq, kind: "approval",
                summary: "挂着待确认：\(approval.tool)"
            ))
        }
        for entry in pendingConnectors.values.sorted(by: { $0.event.at < $1.event.at }) {
            result.append(HeartbeatCandidate(
                refSeq: entry.event.evidenceSeqs.first ?? 0, kind: "connector",
                summary: "未交付事件：\(entry.event.title)"
            ))
        }
        // 昨夜 growth 提案（昨日 23:30 之后）
        let dayStart = Self.calendar(timeZone).startOfDay(for: now)
        let nightStart = dayStart.addingTimeInterval(-1800)
        for event in ((try? projector.events(from: nightStart, types: [.growth])) ?? []) {
            let payload = GrowthPayload(json: event.payload)
            guard payload.op == "propose",
                  let ts = Timestamp.parse(event.ts), ts >= nightStart, ts <= now
            else { continue }
            result.append(HeartbeatCandidate(
                refSeq: event.seq, kind: "growth", summary: "昨夜提案：\(payload.tool)"
            ))
        }
        // P11.3 §5.6：未排期（无 armed）的 open 自记（仅 say / followup；look 必须显式排期）
        result.append(contentsOf: unscheduledSelfNoteCandidates(now: now))
        return result
    }

    /// 心跳候选里的未排期自记：open 未过期、kind ∈ {say, followup}、无 armed wake、
    /// 创建足 10 分钟（太新的念头不急着同一格捞）；7 天内同 source_seqs 已 spoken 过的去重。
    private func unscheduledSelfNoteCandidates(now: Date) -> [HeartbeatCandidate] {
        let open = (try? projector.openSelfNotes(now: now)) ?? []
        guard !open.isEmpty else { return [] }
        let allNotes = (try? projector.selfNotes()) ?? []
        let createdEvents = (try? projector.events(seqs: allNotes.map(\.createdSeq))) ?? [:]
        func createdDate(_ note: ProjectedSelfNote) -> Date? {
            createdEvents[note.createdSeq].flatMap { Timestamp.parse($0.ts) }
        }
        let armedNoteIDs = Set(((try? projector.armedWakes()) ?? []).compactMap {
            $0.ownerKind == WakeOwnerKind.selfNote.rawValue ? $0.selfNoteID : nil
        })
        let spokenRecent: [(sources: Set<Int64>, spokenAt: Date)] = allNotes.compactMap { other in
            guard other.closeReason == "spoken", let date = createdDate(other) else { return nil }
            return (Set(other.sourceSeqs), date)
        }
        var result: [HeartbeatCandidate] = []
        for note in open {
            guard note.kind == "say" || note.kind == "followup" else { continue }
            guard !armedNoteIDs.contains(note.id) else { continue }
            let created = createdDate(note)
            if let created, now.timeIntervalSince(created) < 600 { continue }
            let sources = Set(note.sourceSeqs)
            if !sources.isEmpty {
                let repeat7d = spokenRecent.contains { spoken in
                    guard spoken.sources == sources,
                          now.timeIntervalSince(spoken.spokenAt) < 7 * 86_400
                    else { return false }
                    guard let created else { return true }
                    return created > spoken.spokenAt
                }
                if repeat7d { continue }
            }
            result.append(HeartbeatCandidate(
                refSeq: note.createdSeq, kind: "self_note",
                summary: "自记：\(String(note.text.prefix(40)))"
            ))
        }
        return result
    }

    /// 心跳判定挑中的自记（`items` 里 ref_seq 命中 self_note 候选）——本回合按 share 收尾。
    private func heartbeatPickedSelfNote(
        verdict: HeartbeatVerdict, candidates: [HeartbeatCandidate], now: Date
    ) -> ProjectedSelfNote? {
        let noteRefs = Set(candidates.filter { $0.kind == "self_note" }.map(\.refSeq))
        let picked = verdict.items.map(\.refSeq).filter { noteRefs.contains($0) }
        guard !picked.isEmpty else { return nil }
        let notes = (try? projector.openSelfNotes(now: now)) ?? []
        for ref in picked {
            if let note = notes.first(where: { $0.createdSeq == ref }) { return note }
        }
        return nil
    }

    private func handleHeartbeat(_ item: PendingWake, now: Date) async {
        guard case .heartbeat(let slot, let catchUp) = item else { return }
        let started = clock.now()
        let shadow = capabilities.heartbeatShadow
        let slotText = slotLabel(slot)
        lastHeartbeatSlot = slot

        // P5.6：周一清晨周记因门 2 延后 → 周一当天 08:30–23:00 心跳格补投（过 23:00 过期）
        if weeklyPending {
            if isWeeklyRetryWindow(now) {
                if let report = weeklyCandidate(now: now) {
                    let outcome = await deliverWeekly(
                        report, now: now, started: started, slot: slotText, lastChatAt: lastChatAt()
                    )
                    if case .sent = outcome { return }
                } else {
                    weeklyPending = false
                }
            } else {
                weeklyPending = false
            }
        }

        // 退避：距上次判定不足当前档间隔 → 不调模型，该格记 backoff
        if !catchUp, let lastEval = lastHeartbeatEvaluatedAt {
            let interval = WakeSchedule.heartbeatInterval(consecutiveSilent: consecutiveSilentHeartbeats)
            if now.timeIntervalSince(lastEval) < interval {
                consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
                ticks.append(
                    kind: .heartbeat, slot: slotText, decision: .silent,
                    why: "backoff", ms: elapsedMS(since: started),
                    shadow: shadow ? true : nil, would: shadow ? "silent" : nil
                )
                return
            }
        }
        lastHeartbeatEvaluatedAt = now

        let candidates = heartbeatCandidates(now: now)
        guard !candidates.isEmpty else {
            consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .silent,
                why: catchUp ? "catchup_merged" : "gate.no_thing",
                ms: elapsedMS(since: started),
                shadow: shadow ? true : nil, would: shadow ? "silent" : nil
            )
            return
        }
        // P10.1 预算：心跳判定是后台调用 → 超限先降 Flash 档，已是 Flash 低档则跳过（静默记账）
        let heartbeatJudgeRoute = ModelRoutes.load(projector: projector).heartbeat
        let heartbeatBudget = await backgroundBudgetAction(route: heartbeatJudgeRoute, now: now)
        if case .skip = heartbeatBudget {
            consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .silent,
                why: "gate.budget", ms: elapsedMS(since: started),
                shadow: shadow ? true : nil, would: shadow ? "silent" : nil
            )
            return
        }
        let verdict: HeartbeatVerdict?
        if case .degrade(let degradedRoute) = heartbeatBudget {
            verdict = await judge?.judgeHeartbeat(candidates, route: degradedRoute)
        } else {
            verdict = await judge?.judgeHeartbeat(candidates)
        }
        guard let verdict else {
            consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .silent,
                why: catchUp ? "catchup_merged" : "gate.judge_failed",
                ms: elapsedMS(since: started),
                shadow: shadow ? true : nil, would: shadow ? "silent" : nil
            )
            return
        }
        guard verdict.matter else {
            consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .silent,
                why: catchUp ? "catchup_merged" : "gate.no_matter",
                ms: elapsedMS(since: started),
                shadow: shadow ? true : nil, would: shadow ? "silent" : nil
            )
            return
        }

        // 有事 → 门 2；P11.3：判定挑中未排期自记 → 本回合按随口说（share 额度）走
        let pickedNote = heartbeatPickedSelfNote(verdict: verdict, candidates: candidates, now: now)
        let isShare = pickedNote != nil
        let budget = await budgetSnapshot(now: now)
        let gate2 = WakeGate.canSpeak(
            now: now, timeZone: timeZone, lastChatAt: lastChatAt(),
            budget: budget, userBusy: userBusy, isMorningBrief: false,
            preferences: await gatedPreferences(now: now), isShare: isShare
        )
        switch gate2 {
        case .pass:
            break
        case .deferred(let reason, _):
            consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .deferred,
                why: "gate.\(reason.rawValue)", ms: elapsedMS(since: started)
            )
            return
        case .silent(let reason):
            consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .silent,
                why: "gate.\(reason.rawValue)", ms: elapsedMS(since: started),
                shadow: shadow ? true : nil, would: shadow ? "silent" : nil
            )
            return
        }

        guard let runner else {
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .silent,
                why: "runner_missing", ms: elapsedMS(since: started)
            )
            return
        }

        // P7.5 W2 影子周：心跳照跑但只记影子候选（不写 assistant_message / 不计数 / 不进入承诺）
        if shadow {
            let wakeID = idGen.entityID(prefix: "wk_")
            let turn = await writer.newTurnID()
            guard let fireSeq = await appendWakeEvent(
                op: "fire", id: wakeID, producer: .heartbeat, payloadSource: "heartbeat",
                turn: turn, originSeq: nil
            ) else {
                ticks.append(
                    kind: .heartbeat, slot: slotText, decision: .silent,
                    why: "write_failed", ms: elapsedMS(since: started)
                )
                return
            }
            let candidateRefs = Set(candidates.map(\.refSeq))
            var evidence = verdict.items.map(\.refSeq).filter { $0 > 0 && candidateRefs.contains($0) }
            if let pickedNote {
                for seq in pickedNote.sourceSeqs where seq > 0 && !evidence.contains(seq) {
                    evidence.append(seq)
                }
            }
            let whyText = verdict.items.map(\.why).filter { !$0.isEmpty }.joined(separator: "；")
            let summary = candidates.map(\.summary).joined(separator: "；")
            let quota = todayQuota(now: now)
            let injection = WakeInjection(
                path: .heartbeat, wakeID: wakeID, originSeq: nil, fireSeq: fireSeq,
                because: whyText.isEmpty ? "心跳巡查" : whyText, check: "",
                evidenceSeqs: evidence, quietOnly: false,
                detail: summary,
                ownerKind: isShare ? .selfNote : .prospect,
                selfNoteID: pickedNote?.id, selfNoteKind: pickedNote?.kind,
                selfNoteText: pickedNote?.text,
                upcoming: upcomingWakes(now: now),
                selfWakeUsedToday: await usageMeter.used("self_wake"),
                shareUsedToday: quota.shareUsed, shareLimitToday: quota.shareLimit,
                selfNoteCreatedToday: quota.selfNoteCreated

            )
            let request = WakeRunRequest(
                turn: turn, wakeID: wakeID, wakeSeq: fireSeq,
                kind: "proactive", channel: "wake", injection: injection, shadow: true
            )
            let outcome: WakeRunOutcome
            do {
                outcome = try await runner.runWake(request)
            } catch {
                consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
                _ = await appendWakeEvent(
                    op: "result", id: wakeID, producer: .heartbeat, payloadSource: "heartbeat",
                    turn: turn, originSeq: fireSeq, result: "中断：\(error.localizedDescription)",
                    evidence: []
                )
                ticks.append(
                    kind: .heartbeat, slot: slotText, decision: .silent, why: "error",
                    ms: elapsedMS(since: started), wakeID: wakeID, ledgerSeq: fireSeq
                )
                return
            }
            await recordShadowCandidate(
                wakeID: wakeID, path: "heartbeat",
                text: outcome.resultText ?? "", why: whyText,
                source: .heartbeat, now: now
            )
            consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .silent,
                why: "shadow.open", ms: elapsedMS(since: started),
                wakeID: wakeID, ledgerSeq: outcome.decisionSeq ?? fireSeq,
                shadow: true, would: "open"
            )
            return
        }

        let wakeID = idGen.entityID(prefix: "wk_")
        let turn = await writer.newTurnID()
        guard let fireSeq = await appendWakeEvent(
            op: "fire", id: wakeID, producer: .heartbeat, payloadSource: "heartbeat",
            turn: turn, originSeq: nil
        ) else {
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .silent,
                why: "write_failed", ms: elapsedMS(since: started)
            )
            return
        }

        let candidateRefs = Set(candidates.map(\.refSeq))
        var evidence = verdict.items.map(\.refSeq).filter { $0 > 0 && candidateRefs.contains($0) }
        if let pickedNote {
            for seq in pickedNote.sourceSeqs where seq > 0 && !evidence.contains(seq) {
                evidence.append(seq)
            }
        }
        let whyText = verdict.items.map(\.why).filter { !$0.isEmpty }.joined(separator: "；")
        let summary = candidates.map(\.summary).joined(separator: "；")
        let quota = todayQuota(now: now)
        let injection = WakeInjection(
            path: .heartbeat, wakeID: wakeID, originSeq: nil, fireSeq: fireSeq,
            because: whyText.isEmpty ? "心跳巡查" : whyText, check: "",
            evidenceSeqs: evidence, quietOnly: false,
            detail: summary,
            ownerKind: isShare ? .selfNote : .prospect,
            selfNoteID: pickedNote?.id, selfNoteKind: pickedNote?.kind,
            selfNoteText: pickedNote?.text,
            upcoming: upcomingWakes(now: now),
            selfWakeUsedToday: await usageMeter.used("self_wake"),
            shareUsedToday: quota.shareUsed, shareLimitToday: quota.shareLimit,
            selfNoteCreatedToday: quota.selfNoteCreated

        )
        let request = WakeRunRequest(
            turn: turn, wakeID: wakeID, wakeSeq: fireSeq,
            kind: "proactive", channel: "wake", injection: injection
        )
        let outcome: WakeRunOutcome
        do {
            outcome = try await runner.runWake(request)
        } catch {
            consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
            _ = await appendWakeEvent(
                op: "result", id: wakeID, producer: .heartbeat, payloadSource: "heartbeat",
                turn: turn, originSeq: fireSeq, result: "中断：\(error.localizedDescription)",
                evidence: []
            )
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .silent, why: "error",
                ms: elapsedMS(since: started), wakeID: wakeID, ledgerSeq: fireSeq
            )
            return
        }
        if outcome.evidenceRejected {
            consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .silent, why: "gate.no_source",
                ms: elapsedMS(since: started), wakeID: wakeID,
                ledgerSeq: outcome.decisionSeq ?? fireSeq
            )
            return
        }
        if let assistantSeq = outcome.assistantSeq {
            if let pickedNote {
                // P11.3：自记驱动的开口 = share；说出即关自记 + 取消其剩余 armed
                await usageMeter.record("share")
                if let close = try? await writer.appendSelfNote(
                    op: "close", id: pickedNote.id, reason: "spoken",
                    source: .heartbeat, turn: turn, originSeq: fireSeq
                ) {
                    try? projector.apply(close)
                }
                await cancelRemainingSelfNoteWakes(
                    noteID: pickedNote.id, excluding: nil, reason: "self_note_spoken",
                    turn: turn, originSeq: fireSeq, source: .heartbeat
                )
            } else {
                await usageMeter.record("proactive_speak")
            }
            consecutiveSilentHeartbeats = 0
            // 开口后把对应到期前瞻标已交付（prospect(remind)）；随口说不动用户承诺的交付状态
            if pickedNote == nil {
                for prospect in openProspects() where prospect.remindCount == 0 {
                    guard !managedProspectIDs().contains(prospect.id),
                          let raw = prospect.dueAt,
                          let due = Timestamp.parse(raw), due <= now
                    else { continue }
                    await appendProspectRemind(prospect.id, source: .heartbeat, turn: turn, originSeq: fireSeq)
                }
            }
            _ = await appendWakeEvent(
                op: "done", id: wakeID, producer: .heartbeat, payloadSource: "heartbeat",
                turn: turn, originSeq: fireSeq, result: outcome.resultText ?? "",
                evidence: outcome.evidenceSeqs
            )
            ticks.append(
                kind: .heartbeat, slot: slotText, decision: .acted, why: "gate.all_pass",
                ms: elapsedMS(since: started), wakeID: wakeID, ledgerSeq: assistantSeq
            )
            return
        }
        consecutiveSilentHeartbeats = min(consecutiveSilentHeartbeats + 1, 8)
        let closeSeq = await appendWakeEvent(
            op: "result", id: wakeID, producer: .heartbeat, payloadSource: "heartbeat",
            turn: turn, originSeq: fireSeq, result: outcome.resultText ?? "",
            evidence: outcome.evidenceSeqs
        )
        ticks.append(
            kind: .heartbeat, slot: slotText, decision: .silent, why: "gate.all_pass",
            ms: elapsedMS(since: started), wakeID: wakeID,
            ledgerSeq: outcome.decisionSeq ?? closeSeq
        )
    }

    /// 影子候选：`system(eval key:"shadow", value:{wake_id, path, at, summary, why})`（不进上下文 / 不进 M）。
    private func recordShadowCandidate(
        wakeID: String, path: String, text: String, why: String,
        source: EventSource, now: Date
    ) async {
        let candidate = String(
            text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
        )
        let value: JSONValue = .object([
            "wake_id": .string(wakeID),
            "path": .string(path),
            "at": .string(Timestamp.string(from: now)),
            "summary": .string(candidate),
            "why": .string(why),
        ])
        if let event = try? await writer.appendEval(key: "shadow", value: value, source: source) {
            try? projector.apply(event)
        }
    }

    private func managedProspectIDs() -> Set<String> {
        Set(((try? projector.wakes()) ?? []).map(\.prospectiveID))
    }

    // MARK: 清晨简报（P4.6）

    private struct MorningItem {
        let refSeq: Int64
        let summary: String
        let urgent: Bool
    }

    private func morningItems(now: Date, urgentRemaining: Int) -> [MorningItem] {
        var items: [MorningItem] = []
        let cal = Self.calendar(timeZone)
        let todayStart = cal.startOfDay(for: now)
        let todayEnd = cal.date(byAdding: .day, value: 1, to: todayStart)
            ?? todayStart.addingTimeInterval(86_400)
        // 静默时段：昨日 23:30 ～ 今日 08:00
        let quietStart = todayStart.addingTimeInterval(-1800)
        let morningStart = todayStart.addingTimeInterval(8 * 3600)
        var urgentUsed = 0

        for prospect in openProspects() {
            guard let raw = prospect.dueAt, let due = Timestamp.parse(raw), due < todayEnd else { continue }
            let ref = prospect.createdSeq > 0 ? prospect.createdSeq : prospect.sourceSeq
            guard ref > 0 else { continue }
            let isUrgent = due >= quietStart && due < morningStart
            if isUrgent {
                guard urgentUsed < urgentRemaining else { continue }
                urgentUsed += 1
            }
            let prefix = isUrgent ? "夜间到期：" : (due <= now ? "逾期：" : "今天到期：")
            items.append(MorningItem(
                refSeq: ref, summary: prefix + prospect.title, urgent: isUrgent
            ))
        }
        for event in ((try? projector.events(from: quietStart, types: [.growth])) ?? []) {
            let payload = GrowthPayload(json: event.payload)
            guard payload.op == "propose",
                  let ts = Timestamp.parse(event.ts), ts >= quietStart, ts <= now
            else { continue }
            items.append(MorningItem(
                refSeq: event.seq, summary: "昨夜提案：\(payload.tool)", urgent: false
            ))
        }
        for approval in ((try? projector.approvals()) ?? []) where approval.status == "requested" {
            let notExpired = Timestamp.parse(approval.expiresAt).map { $0 > now } ?? true
            guard notExpired else { continue }
            items.append(MorningItem(
                refSeq: approval.requestedSeq, summary: "待你确认：\(approval.tool)", urgent: false
            ))
        }
        return items
    }

    private func handleMorning(_ item: PendingWake, now: Date) async {
        guard case .morning = item else { return }
        await deliverMorning(item, now: now)
        // P6.5：清晨流程（含周记）之后顺带跑本周漂移探针（不占门 2/3、不写 assistant_message）
        _ = await driftProbes?.runIfDue(now: now, force: false)
    }

    private func deliverMorning(_ item: PendingWake, now: Date) async {
        let started = clock.now()
        let today = Timestamp.dayString(from: now, timeZone: timeZone)
        morningPendingDay = today
        if lastHeartbeatSlot == nil {
            lastHeartbeatSlot = WakeSchedule.heartbeatSlots(day: now, timeZone: timeZone).first
        }
        // P7.5 能力档：W1–W2 不写清晨简报 / 周记（内部探针 / 记分卡由 handleMorning 继续跑）
        guard capabilities.morningBrief else {
            ticks.append(
                kind: .dayRhythmMorning, slot: "08:00", decision: .silent,
                why: "capability.disabled", ms: elapsedMS(since: started)
            )
            return
        }

        let budget = await budgetSnapshot(now: now)
        let items = morningItems(now: now, urgentRemaining: budget.urgentReminderRemaining)
        // 周记门 2 豁免：本次醒来刚发 brief 造成的 lastChatAt 不算「刚聊过」
        let lastChatBefore = lastChatAt()

        guard !items.isEmpty else {
            // 周一：清晨简报为空但周记候选命中 → 走周记分支（侧账只记一条，不双写 gate.empty_brief）
            guard let report = weeklyCandidate(now: now) else {
                ticks.append(
                    kind: .dayRhythmMorning, slot: "08:00", decision: .silent,
                    why: "gate.empty_brief", ms: elapsedMS(since: started)
                )
                return
            }
            await attemptWeekly(report, now: now, started: started, slot: "08:00", lastChatAt: lastChatBefore)
            return
        }

        let briefSent = await deliverMorningBrief(
            items: items, budget: budget, now: now, started: started
        )
        guard briefSent else { return }

        // 周一：原清晨简报之后，同一次醒来内尝试周记
        guard let report = weeklyCandidate(now: now) else { return }
        await attemptWeekly(report, now: now, started: started, slot: "08:00", lastChatAt: lastChatBefore)
    }

    private func attemptWeekly(
        _ report: WeeklyReport, now: Date, started: Date, slot: String, lastChatAt: Date?
    ) async {
        let outcome = await deliverWeekly(
            report, now: now, started: started, slot: slot, lastChatAt: lastChatAt
        )
        if case .deferred = outcome {
            weeklyPending = true
        }
    }

    /// 原清晨简报逻辑（P4.6）；返回是否真的发出（未发时已写对应侧账）。
    private func deliverMorningBrief(
        items: [MorningItem], budget: WakeBudgetSnapshot, now: Date, started: Date
    ) async -> Bool {
        // 门 2（清晨简报口径）
        let gate2 = WakeGate.canSpeak(
            now: now, timeZone: timeZone, lastChatAt: lastChatAt(),
            budget: budget, userBusy: userBusy, isMorningBrief: true,
            preferences: await gatedPreferences(now: now)
        )
        switch gate2 {
        case .pass:
            break
        case .silent(let reason):
            ticks.append(
                kind: .dayRhythmMorning, slot: "08:00", decision: .silent,
                why: "gate.\(reason.rawValue)", ms: elapsedMS(since: started)
            )
            return false
        case .deferred(let reason, _):
            ticks.append(
                kind: .dayRhythmMorning, slot: "08:00", decision: .deferred,
                why: "gate.\(reason.rawValue)", ms: elapsedMS(since: started)
            )
            return false
        }

        guard let runner else {
            ticks.append(
                kind: .dayRhythmMorning, slot: "08:00", decision: .silent,
                why: "runner_missing", ms: elapsedMS(since: started)
            )
            return false
        }

        let wakeID = idGen.entityID(prefix: "wk_")
        let turn = await writer.newTurnID()
        guard let fireSeq = await appendWakeEvent(
            op: "fire", id: wakeID, producer: .rhythm,
            payloadSource: "day_rhythm_morning", turn: turn, originSeq: nil
        ) else {
            ticks.append(
                kind: .dayRhythmMorning, slot: "08:00", decision: .silent,
                why: "write_failed", ms: elapsedMS(since: started)
            )
            return false
        }

        let evidence = items.map(\.refSeq)
        var detail = items.map(\.summary).joined(separator: "；")
        if let snapshot = await connectorHub?.morningSnapshot(now: now), !snapshot.isEmpty {
            detail = detail.isEmpty ? snapshot : detail + "\n" + snapshot
        }
        let quota = todayQuota(now: now)
        let injection = WakeInjection(
            path: .dayRhythmMorning, wakeID: wakeID, originSeq: nil, fireSeq: fireSeq,
            because: "清晨简报", check: "",
            evidenceSeqs: evidence, quietOnly: false,
            detail: detail,
            upcoming: upcomingWakes(now: now),
            selfWakeUsedToday: await usageMeter.used("self_wake"),
            shareUsedToday: quota.shareUsed, shareLimitToday: quota.shareLimit,
            selfNoteCreatedToday: quota.selfNoteCreated

        )
        let request = WakeRunRequest(
            turn: turn, wakeID: wakeID, wakeSeq: fireSeq,
            kind: "brief", channel: "wake", injection: injection
        )
        let outcome: WakeRunOutcome
        do {
            outcome = try await runner.runWake(request)
        } catch {
            _ = await appendWakeEvent(
                op: "result", id: wakeID, producer: .rhythm,
                payloadSource: "day_rhythm_morning", turn: turn, originSeq: fireSeq,
                result: "中断：\(error.localizedDescription)", evidence: []
            )
            ticks.append(
                kind: .dayRhythmMorning, slot: "08:00", decision: .silent, why: "error",
                ms: elapsedMS(since: started), wakeID: wakeID, ledgerSeq: fireSeq
            )
            return false
        }
        if outcome.evidenceRejected {
            ticks.append(
                kind: .dayRhythmMorning, slot: "08:00", decision: .silent,
                why: "gate.no_source", ms: elapsedMS(since: started),
                wakeID: wakeID, ledgerSeq: outcome.decisionSeq ?? fireSeq
            )
            return false
        }
        if let assistantSeq = outcome.assistantSeq {
            await usageMeter.record("proactive_speak")
            await usageMeter.record("morning_brief")
            if items.contains(where: \.urgent) {
                await usageMeter.record("urgent_reminder")
            }
            _ = await appendWakeEvent(
                op: "done", id: wakeID, producer: .rhythm,
                payloadSource: "day_rhythm_morning", turn: turn, originSeq: fireSeq,
                result: outcome.resultText ?? "", evidence: outcome.evidenceSeqs
            )
            ticks.append(
                kind: .dayRhythmMorning, slot: "08:00", decision: .acted,
                why: "gate.all_pass", ms: elapsedMS(since: started),
                wakeID: wakeID, ledgerSeq: assistantSeq
            )
            return true
        }
        let closeSeq = await appendWakeEvent(
            op: "result", id: wakeID, producer: .rhythm,
            payloadSource: "day_rhythm_morning", turn: turn, originSeq: fireSeq,
            result: outcome.resultText ?? "", evidence: outcome.evidenceSeqs
        )
        ticks.append(
            kind: .dayRhythmMorning, slot: "08:00", decision: .silent,
            why: "gate.all_pass", ms: elapsedMS(since: started),
            wakeID: wakeID, ledgerSeq: outcome.decisionSeq ?? closeSeq
        )
        return false
    }

    // MARK: 周记投递（P5.6 §9.2）

    /// 周一清晨周记候选：本地周一、`meta.lookback.weekly == true`、本周尚无 weekly、
    /// 上周有业务事件（`WeeklyReport.compose` 非 nil）。
    private func weeklyCandidate(now: Date) -> WeeklyReport? {
        let cal = Self.calendar(timeZone)
        guard cal.component(.weekday, from: now) == 2 else { return nil }
        guard capabilities.weeklyReview else { return nil }
        guard LookbackConfig.load(projector: projector).weekly else { return nil }
        let weekStart = cal.startOfDay(for: now)
        let sentThisWeek = (try? projector.events(from: weekStart, types: [.assistantMessage])) ?? []
        let alreadySent = sentThisWeek.contains { event in
            AssistantMessagePayload(json: event.payload).kind == "weekly"
        }
        guard !alreadySent else { return nil }
        guard let window = WeeklyReport.lastWeekWindow(now: now, timeZone: timeZone) else {
            return nil
        }
        let weekEvents = ((try? projector.events(from: window.start, to: window.end)) ?? [])
            .compactMap { $0.ledgerEvent() }
        return WeeklyReport.compose(events: weekEvents, now: now, timeZone: timeZone)
    }

    /// 上周（本地 `[上周一 00:00, 本周一 00:00)`）账本 seq 集（门 3 允许集合）。
    private func weeklyAllowedSeqs(now: Date) -> Set<Int64> {
        guard let window = WeeklyReport.lastWeekWindow(now: now, timeZone: timeZone) else {
            return []
        }
        return Set((try? projector.eventSeqs(from: window.start, to: window.end)) ?? [])
    }

    /// 周一当天 08:00–23:00（含 23:00 格）；过点过期。
    private func isWeeklyRetryWindow(_ now: Date) -> Bool {
        let cal = Self.calendar(timeZone)
        guard cal.component(.weekday, from: now) == 2 else { return false }
        let parts = cal.dateComponents([.hour, .minute], from: now)
        let minuteOfDay = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return minuteOfDay <= WakeLimits.heartbeatEndMinute
    }

    /// 门 2 → 门 3 → 写 `assistant_message(kind:"weekly")` → 记 `proactive_speak` → 侧账。
    /// 不调模型；`lastChatAt` 由调用方给（清晨豁免本次 brief）。
    @discardableResult
    func deliverWeekly(
        _ report: WeeklyReport,
        now: Date,
        started: Date,
        slot: String,
        lastChatAt: Date?
    ) async -> WeeklyDeliveryOutcome {
        let budget = await budgetSnapshot(now: now)
        let gate2 = WakeGate.canSpeak(
            now: now, timeZone: timeZone, lastChatAt: lastChatAt,
            budget: budget, userBusy: userBusy, isMorningBrief: false,
            preferences: await gatedPreferences(now: now)
        )
        switch gate2 {
        case .pass:
            break
        case .deferred(let reason, _):
            ticks.append(
                kind: .dayRhythmMorning, slot: slot, decision: .deferred,
                why: "gate.\(reason.rawValue)", ms: elapsedMS(since: started)
            )
            return .deferred("gate.\(reason.rawValue)")
        case .silent(let reason):
            ticks.append(
                kind: .dayRhythmMorning, slot: slot, decision: .silent,
                why: "gate.\(reason.rawValue)", ms: elapsedMS(since: started)
            )
            weeklyPending = false
            return .silent("gate.\(reason.rawValue)")
        }

        // 门 3：evidence 全在上周账本 seq 集内
        let gate3 = WakeGate.evidence(
            evidenceSeqs: report.evidenceSeqs, allowedSeqs: weeklyAllowedSeqs(now: now)
        )
        guard gate3.passed else {
            weeklyPending = false
            ticks.append(
                kind: .dayRhythmMorning, slot: slot, decision: .silent,
                why: "gate.no_source", ms: elapsedMS(since: started)
            )
            return .silent("gate.no_source")
        }

        let turn = await writer.newTurnID()
        let grounding: JSONValue = .object([
            "recall_seqs": .array([]),
            "evidence_seqs": .array(report.evidenceSeqs.map { .int($0) }),
        ])
        guard let message = try? await writer.appendAssistantMessage(
            text: report.text, ctxHash: "", usage: nil, turn: turn,
            kind: "weekly", grounding: grounding
        ) else {
            ticks.append(
                kind: .dayRhythmMorning, slot: slot, decision: .silent,
                why: "write_failed", ms: elapsedMS(since: started)
            )
            return .silent("write_failed")
        }
        try? projector.apply(message)
        await usageMeter.record("proactive_speak")
        weeklyPending = false
        ticks.append(
            kind: .dayRhythmMorning, slot: slot, decision: .acted,
            why: "weekly.sent", ms: elapsedMS(since: started), ledgerSeq: message.seq
        )
        return .sent(message.seq)
    }

    // MARK: 夜间整理（P4.6）

    private func handleNight(_ item: PendingWake, now: Date) async {
        guard case .night = item else { return }
        let started = clock.now()
        let slot = Self.nightSlot(for: now, timeZone: timeZone)
        lastNightSlot = slot
        guard let nightly else {
            ticks.append(
                kind: .dayRhythmNight, slot: "-", decision: .nightly,
                why: "nightly.not_due", ms: elapsedMS(since: started)
            )
            return
        }
        let outcome = await nightly.runDueNightly(now: now)
        let why: String
        switch outcome.status {
        case .ok: why = "nightly.ok"
        case .notDue: why = "nightly.not_due"
        case .alreadyDone: why = "nightly.already_done"
        case .failed: why = "nightly.failed"
        }
        ticks.append(
            kind: .dayRhythmNight, slot: "-", decision: .nightly,
            why: why, ms: elapsedMS(since: started)
        )
    }

    // MARK: - P8.2 worker_event（工作台任务完成 / 失败 / 中断 → 规则模板气泡）

    /// 入队一条工作台事件（`TaskBoard` 在 `needs_review`（有改动）/ `failed` / `interrupted` 时调）。
    /// 同一 `(task_id, kind)` 5 min 内去重（内存 + `meta.work.seen` 最近 200，重启不重放；
    /// 5 min 后同进程内再次同键可再提醒）；不调模型，立刻过三道门，静默 / 用户占用则保留顺延。
    public func enqueueWorkerEvent(taskID: String, kind: String) async {
        guard !taskID.isEmpty, !kind.isEmpty else { return }
        let key = "\(taskID):\(kind)"
        let now = clock.now()
        if !workerSeenHydrated {
            workerSeenHydrated = true
            workerSeenKeys = Set(((try? projector.workState().seen) ?? []))
        }
        if let last = recentWorkerEvents[key], now.timeIntervalSince(last) < 300 {
            return
        }
        if recentWorkerEvents[key] == nil, workerSeenKeys.contains(key) {
            return
        }
        guard let task = try? projector.workTask(id: taskID) else { return }
        let filesChanged = task.filesChanged
        var additions = 0
        var deletions = 0
        if kind == "needs_review", filesChanged > 0, !task.worktree.isEmpty,
           FileManager.default.fileExists(atPath: task.worktree) {
            let manager = WorktreeManager(
                repo: URL(fileURLWithPath: task.repo, isDirectory: true),
                worktreesRoot: AppPaths.worktreesRoot(root: root)
            )
            if let summary = try? manager.diffSummary(
                worktree: URL(fileURLWithPath: task.worktree, isDirectory: true),
                baseline: task.baseline
            ) {
                additions = summary.additions
                deletions = summary.deletions
            }
        }
        let evidenceSeq = (try? projector.lastWorkTaskEventSeq(taskID: taskID)) ?? 0

        recentWorkerEvents[key] = now
        workerSeenKeys.insert(key)
        if let seenEvent = try? await writer.appendWork(
            key: "seen", value: .object(["keys": .array([.string(key)])])
        ) {
            try? projector.apply(seenEvent)
        }
        pendingWorkerEvents[key] = PendingWorkerEvent(
            key: key, taskID: taskID, kind: kind,
            filesChanged: filesChanged, additions: additions, deletions: deletions,
            errorCode: task.errorCode, evidenceSeq: evidenceSeq
        )
        if !pendingWorkerOrder.contains(key) { pendingWorkerOrder.append(key) }
        await deliverPendingWorkerEvents(now: now)
    }

    /// 三道门（门 1 有事吗 / 门 2 能说吗 / 门 3 说得出处吗）→ 规则模板写 `assistant_message(kind:"work")`。
    /// 多条积压合并成一条摘要；静默 / 用户占用返回，留待下一次 `tick` 顺延。
    private func deliverPendingWorkerEvents(now: Date) async {
        guard !pendingWorkerEvents.isEmpty else { return }
        let budget = await budgetSnapshot(now: now)
        let gate2 = WakeGate.canSpeak(
            now: now, timeZone: timeZone, lastChatAt: lastChatAt(),
            budget: budget, userBusy: userBusy, isMorningBrief: false,
            preferences: await gatedPreferences(now: now), recentChatExempt: true
        )
        switch gate2 {
        case .deferred, .silent:
            return
        case .pass:
            break
        }
        let pendingSeqs = pendingWorkerOrder.compactMap { pendingWorkerEvents[$0]?.evidenceSeq }
        let existing = Set(((try? projector.events(seqs: pendingSeqs)) ?? [:]).keys)
        var deliverable: [PendingWorkerEvent] = []
        for key in pendingWorkerOrder {
            guard let item = pendingWorkerEvents[key] else { continue }
            let matter = WakeGate.matter(evidenceSeqs: [item.evidenceSeq], existingSeqs: existing)
            guard matter.passed else { continue }
            let evidence = WakeGate.evidence(evidenceSeqs: [item.evidenceSeq], allowedSeqs: existing)
            guard evidence.passed else { continue }
            deliverable.append(item)
        }
        guard !deliverable.isEmpty else { return }
        let entries = deliverable.map { item in
            (taskID: item.taskID, kind: item.kind, filesChanged: item.filesChanged,
             additions: item.additions, deletions: item.deletions, errorCode: item.errorCode)
        }
        let evidenceSeqs = deliverable.map(\.evidenceSeq)
        let text: String
        let grounding: JSONValue
        if deliverable.count > 1 {
            text = WorkTools.summaryText(entries: entries)
            grounding = WorkTools.summaryGrounding(entries: entries, evidenceSeqs: evidenceSeqs)
        } else if let only = deliverable.first {
            text = WorkTools.bubbleText(
                taskID: only.taskID, kind: only.kind,
                filesChanged: only.filesChanged, additions: only.additions,
                deletions: only.deletions, errorCode: only.errorCode
            )
            grounding = WorkTools.bubbleGrounding(
                taskID: only.taskID, kind: only.kind,
                filesChanged: only.filesChanged, additions: only.additions,
                deletions: only.deletions, errorCode: only.errorCode,
                evidenceSeqs: evidenceSeqs
            )
        } else {
            return
        }
        let turn = await writer.newTurnID()
        guard let message = try? await writer.appendAssistantMessage(
            text: text, ctxHash: "", usage: nil, turn: turn, kind: "work", grounding: grounding
        ) else { return }
        try? projector.apply(message)
        await usageMeter.record("proactive_speak")
        for item in deliverable {
            pendingWorkerEvents.removeValue(forKey: item.key)
        }
        pendingWorkerOrder.removeAll { pendingWorkerEvents[$0] == nil }
    }

    // MARK: - 门 1 / 门 2 / 门 3 接线

    private func budgetSnapshot(now: Date) async -> WakeBudgetSnapshot {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let dayStart = calendar.startOfDay(for: now)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(86_400)
        let messages = (try? projector.messages(from: dayStart, to: dayEnd)) ?? []
        var proactive = 0
        var brief = 0
        var share = 0
        for message in messages where message.role == "assistant" {
            switch message.kind {
            case "proactive": proactive += 1
            case "brief": brief += 1
            case "share": share += 1
            default: continue
            }
        }
        let selfWakeUsed = await usageMeter.used("self_wake")
        let urgentUsed = await usageMeter.used("urgent_reminder")
        let prefs = relationPreferences()
        return WakeBudgetSnapshot(
            proactiveSpeakUsed: proactive,
            morningBriefUsed: brief,
            urgentReminderUsed: urgentUsed,
            selfWakeUsed: selfWakeUsed,
            proactiveLimit: prefs.proactiveDailyLimit,
            shareUsed: share,
            shareLimit: WakeLimits.shareDailyLimit(forProactiveLimit: prefs.proactiveDailyLimit)
        )
    }

    /// 今日随口说用量 / 档位额度 + 今日新建自记数（醒来注入【今日额度】用）。
    private func todayQuota(now: Date) -> (shareUsed: Int, shareLimit: Int, selfNoteCreated: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let dayStart = calendar.startOfDay(for: now)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(86_400)
        let messages = (try? projector.messages(from: dayStart, to: dayEnd)) ?? []
        let shareUsed = messages.filter { $0.role == "assistant" && $0.kind == "share" }.count
        let shareLimit = WakeLimits.shareDailyLimit(
            forProactiveLimit: relationPreferences().proactiveDailyLimit
        )
        let created = (try? SelfNoteTools.createdTodayCount(projector: projector, now: now)) ?? 0
        return (shareUsed, shareLimit, created)
    }

    private func lastChatAt() -> Date? {
        let tail = (try? projector.messagesTail(limit: 16)) ?? []
        for message in tail.reversed()
        where message.role == "user" || message.role == "assistant" {
            if let ts = Timestamp.parse(message.ts) { return ts }
        }
        guard !tail.isEmpty, let messages = try? projector.messages() else { return nil }
        for message in messages.reversed()
        where message.role == "user" || message.role == "assistant" {
            if let ts = Timestamp.parse(message.ts) { return ts }
        }
        return nil
    }

    private nonisolated func openProspects() -> [ProspectSnapshot] {
        let rows = (try? projector.readLocked { box in
            try box.rows("""
                SELECT id, status, title, kind, due_at, expire_at, source_seq, remind_count, created_seq
                FROM prospects WHERE status = 'open' AND due_at IS NOT NULL
                ORDER BY due_at ASC, id ASC;
                """)
        }) ?? []
        return rows.compactMap { row in
            guard let id = row[0].stringValue, let status = row[1].stringValue else { return nil }
            return ProspectSnapshot(
                id: id, status: status, title: row[2].stringValue ?? "",
                kind: row[3].stringValue ?? "", dueAt: row[4].stringValue,
                expireAt: row[5].stringValue,
                sourceSeq: row[6].intValue ?? 0,
                remindCount: Int(row[7].intValue ?? 0),
                createdSeq: row[8].intValue ?? 0
            )
        }
    }

    private func prospectInfo(id: String) -> ProspectSnapshot? {
        let rows = (try? projector.readLocked { box in
            try box.rows("""
                SELECT id, status, title, kind, due_at, expire_at, source_seq, remind_count, created_seq
                FROM prospects WHERE id = ?;
                """, [.text(id)])
        }) ?? []
        guard let row = rows.first, let id = row[0].stringValue,
              let status = row[1].stringValue
        else { return nil }
        return ProspectSnapshot(
            id: id, status: status, title: row[2].stringValue ?? "",
            kind: row[3].stringValue ?? "", dueAt: row[4].stringValue,
            expireAt: row[5].stringValue,
            sourceSeq: row[6].intValue ?? 0,
            remindCount: Int(row[7].intValue ?? 0),
            createdSeq: row[8].intValue ?? 0
        )
    }

    private func slotLabel(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    private func elapsedMS(since started: Date) -> Int {
        max(0, Int(clock.now().timeIntervalSince(started) * 1000))
    }

    // MARK: - self_scheduled（P4.5）

    private func handleSelfScheduled(_ item: PendingWake, now: Date) async {
        guard case .selfScheduled(let wake, let due) = item else { return }
        let owner = WakeOwnerKind(rawValue: wake.ownerKind) ?? .prospect
        if owner == .selfNote {
            await handleSelfNoteScheduled(wake, due: due, now: now)
        } else {
            await handleProspectScheduled(wake, due: due, now: now)
        }
    }

    /// 承诺（prospect）归属的自唤醒：P4 既有逻辑逐例不变。
    private func handleProspectScheduled(_ wake: ProjectedWake, due: Date, now: Date) async {
        let started = clock.now()
        let slot = slotLabel(due)

        // 门 1（结构）：前瞻仍 open；否则不执行，取消这条武装唤醒
        guard let prospect = prospectInfo(id: wake.prospectiveID), prospect.status == "open" else {
            if let cancel = try? await writer.appendWake(
                WakePayload(
                    op: "cancel", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", reason: "prospective_closed"
                ),
                source: .selfScheduled, turn: nil, originSeq: wake.createdSeq
            ) {
                try? projector.apply(cancel)
                ticks.append(
                    kind: .selfScheduled, slot: slot, decision: .silent,
                    why: "prospective_closed", ms: elapsedMS(since: started),
                    wakeID: wake.id, ledgerSeq: cancel.seq
                )
            } else {
                ticks.append(
                    kind: .selfScheduled, slot: slot, decision: .silent,
                    why: "prospective_closed", ms: elapsedMS(since: started), wakeID: wake.id
                )
            }
            return
        }

        // 到期过期 → expired + prospect(expire)（超过 expire_at 不执行检查）
        if let expireRaw = wake.expireAt, let expire = Timestamp.parse(expireRaw), expire <= now {
            await expireSelfScheduled(wake, prospect: prospect, due: due, now: now, started: started)
            return
        }

        // 门 2：静默时段允许只读检查（不开口）；刚聊过 / 预算 → 延后，不写主账
        let budget = await budgetSnapshot(now: now)
        let gate2 = WakeGate.canSpeak(
            now: now, timeZone: timeZone, lastChatAt: lastChatAt(),
            budget: budget, userBusy: userBusy, isMorningBrief: false,
            preferences: await gatedPreferences(now: now), recentChatExempt: true
        )
        var gateQuiet = false
        switch gate2 {
        case .pass:
            break
        case .deferred(.quiet, _):
            gateQuiet = true
            deferredUntilByWake.removeValue(forKey: wake.id)
        case .deferred(let reason, let until):
            if reason == .userBusy {
                deferredUntilByWake.removeValue(forKey: wake.id)
            } else {
                deferredUntilByWake[wake.id] = until ?? now.addingTimeInterval(60)
            }
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .deferred,
                why: "gate.\(reason.rawValue)", wakeID: wake.id
            )
            return
        case .silent(let reason):
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: "gate.\(reason.rawValue)", wakeID: wake.id
            )
            return
        }
        let quietOnly = gateQuiet || wake.onReady == "quiet"

        guard let runner else {
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: "runner_missing", wakeID: wake.id
            )
            return
        }

        // 写 wake(fire) 后调起醒来回合
        let turn = await writer.newTurnID()
        let fireEvent: LedgerEvent
        do {
            fireEvent = try await writer.appendWake(
                WakePayload(
                    op: "fire", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", fires: wake.fires + 1
                ),
                source: .selfScheduled, turn: turn, originSeq: wake.createdSeq
            )
            try projector.apply(fireEvent)
        } catch {
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: "write_failed", wakeID: wake.id
            )
            return
        }

        let gateQuietHolder = gateQuiet
        let quota = todayQuota(now: now)
        let injection = WakeInjection(
            path: .selfScheduled, wakeID: wake.id, originSeq: wake.createdSeq,
            fireSeq: fireEvent.seq, because: wake.because, check: wake.check,
            evidenceSeqs: prospect.sourceSeq > 0 ? [prospect.sourceSeq] : [],
            quietOnly: quietOnly,
            prospectiveID: wake.prospectiveID,
            upcoming: upcomingWakes(now: now),
            selfWakeUsedToday: await usageMeter.used("self_wake"),
            shareUsedToday: quota.shareUsed, shareLimitToday: quota.shareLimit,
            selfNoteCreatedToday: quota.selfNoteCreated

        )
        let request = WakeRunRequest(
            turn: turn, wakeID: wake.id, wakeSeq: fireEvent.seq,
            kind: "proactive", channel: "wake", injection: injection
        )

        beginWakeTurn(prospectiveID: wake.prospectiveID)
        let outcome: WakeRunOutcome
        do {
            outcome = try await runner.runWake(request)
        } catch {
            endWakeTurn()
            await closeInterruptedWake(
                wake, turn: turn, fireSeq: fireEvent.seq, slot: slot,
                started: started, error: error
            )
            return
        }
        endWakeTurn()

        await finishSelfScheduled(
            wake, prospect: prospect, outcome: outcome, turn: turn,
            fireSeq: fireEvent.seq, slot: slot, started: started,
            gateQuiet: gateQuietHolder, quietOnly: quietOnly
        )
    }

    // MARK: - self_scheduled · 自记归属（P11.2 §5.5）

    private func handleSelfNoteScheduled(_ wake: ProjectedWake, due: Date, now: Date) async {
        let started = clock.now()
        let slot = slotLabel(due)
        let noteID = wake.selfNoteID ?? ""
        let note = (try? projector.selfNote(id: noteID)) ?? nil

        // 自记仍 open 且未过 expire_at；否则不执行，取消这条武装唤醒（与承诺前瞻 closed 侧账对称）
        if note == nil || note?.status != "open" {
            await cancelSelfNoteWake(
                wake, reason: "self_note_closed", started: started, slot: slot
            )
            return
        }
        guard let note, note.isActive(now: now) else {
            await cancelSelfNoteWake(
                wake, reason: "self_note_expired", started: started, slot: slot
            )
            return
        }

        // 窗口过期 → expired，不写消息、不关自记
        if let expireRaw = wake.expireAt, let expire = Timestamp.parse(expireRaw), expire <= now {
            let turn = await writer.newTurnID()
            let expired = try? await writer.appendWake(
                WakePayload(
                    op: "expired", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", result: "过期没追上", evidence: [wake.createdSeq],
                    ownerKind: wake.ownerKind, selfNoteID: wake.selfNoteID
                ),
                source: .selfScheduled, turn: turn, originSeq: wake.createdSeq
            )
            if let expired { try? projector.apply(expired) }
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .expired,
                why: expired == nil ? "write_failed" : "expired",
                ms: elapsedMS(since: started), wakeID: wake.id, ledgerSeq: expired?.seq
            )
            return
        }

        // 门 1（P11 §6.3）：自记本身即由头（创建时已校验 source 在账；读时兜底）
        let existingSeqs = Set(((try? projector.events(seqs: note.sourceSeqs)) ?? [:]).keys)
        let gate1 = WakeGate.matter(
            evidenceSeqs: note.sourceSeqs, existingSeqs: existingSeqs, ownerKind: .selfNote
        )
        guard gate1.passed else {
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: "gate.no_thing", ms: elapsedMS(since: started), wakeID: wake.id
            )
            return
        }

        // 门 2：静默时段允许只读检查（不开口）；刚聊过豁免（她约好的时间）；随口说按 share 额度
        let budget = await budgetSnapshot(now: now)
        let gate2 = WakeGate.canSpeak(
            now: now, timeZone: timeZone, lastChatAt: lastChatAt(),
            budget: budget, userBusy: userBusy, isMorningBrief: false,
            preferences: await gatedPreferences(now: now),
            recentChatExempt: true, isShare: true
        )
        var gateQuiet = false
        switch gate2 {
        case .pass:
            break
        case .deferred(.quiet, _):
            gateQuiet = true
            deferredUntilByWake.removeValue(forKey: wake.id)
        case .deferred(let reason, let until):
            if reason == .userBusy {
                deferredUntilByWake.removeValue(forKey: wake.id)
            } else {
                deferredUntilByWake[wake.id] = until ?? now.addingTimeInterval(60)
            }
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .deferred,
                why: "gate.\(reason.rawValue)", wakeID: wake.id
            )
            return
        case .silent(let reason):
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: "gate.\(reason.rawValue)", wakeID: wake.id
            )
            return
        }
        let quietOnly = gateQuiet || wake.onReady == "quiet"

        guard let runner else {
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: "runner_missing", wakeID: wake.id
            )
            return
        }

        // 写 wake(fire) 后调起醒来回合
        let turn = await writer.newTurnID()
        let fireEvent: LedgerEvent
        do {
            fireEvent = try await writer.appendWake(
                WakePayload(
                    op: "fire", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", fires: wake.fires + 1,
                    ownerKind: wake.ownerKind, selfNoteID: wake.selfNoteID
                ),
                source: .selfScheduled, turn: turn, originSeq: wake.createdSeq
            )
            try projector.apply(fireEvent)
        } catch {
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: "write_failed", wakeID: wake.id
            )
            return
        }

        let quota = todayQuota(now: now)

        let injection = WakeInjection(
            path: .selfScheduled, wakeID: wake.id, originSeq: wake.createdSeq,
            fireSeq: fireEvent.seq, because: wake.because, check: wake.check,
            evidenceSeqs: note.sourceSeqs, quietOnly: quietOnly,
            ownerKind: .selfNote, selfNoteID: note.id,
            selfNoteKind: note.kind, selfNoteText: note.text,
            upcoming: upcomingWakes(now: now),
            selfWakeUsedToday: await usageMeter.used("self_wake"),
            shareUsedToday: quota.shareUsed, shareLimitToday: quota.shareLimit,
            selfNoteCreatedToday: quota.selfNoteCreated
        )
        let request = WakeRunRequest(
            turn: turn, wakeID: wake.id, wakeSeq: fireEvent.seq,
            kind: "proactive", channel: "wake", injection: injection
        )

        beginWakeTurn(selfNoteID: note.id)
        let outcome: WakeRunOutcome
        do {
            outcome = try await runner.runWake(request)
        } catch {
            endWakeTurn()
            await closeInterruptedWake(
                wake, turn: turn, fireSeq: fireEvent.seq, slot: slot,
                started: started, error: error
            )
            return
        }
        endWakeTurn()

        await finishSelfNoteScheduled(
            wake, note: note, outcome: outcome, turn: turn,
            fireSeq: fireEvent.seq, slot: slot, started: started,
            gateQuiet: gateQuiet, quietOnly: quietOnly
        )
    }

    private func cancelSelfNoteWake(
        _ wake: ProjectedWake, reason: String, started: Date, slot: String
    ) async {
        if let cancel = try? await writer.appendWake(
            WakePayload(
                op: "cancel", id: wake.id, prospectiveID: wake.prospectiveID,
                source: "self_scheduled", reason: reason,
                ownerKind: wake.ownerKind, selfNoteID: wake.selfNoteID
            ),
            source: .selfScheduled, turn: nil, originSeq: wake.createdSeq
        ) {
            try? projector.apply(cancel)
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: reason, ms: elapsedMS(since: started),
                wakeID: wake.id, ledgerSeq: cancel.seq
            )
        } else {
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: reason, ms: elapsedMS(since: started), wakeID: wake.id
            )
        }
    }

    private func finishSelfNoteScheduled(
        _ wake: ProjectedWake, note: ProjectedSelfNote, outcome: WakeRunOutcome,
        turn: String, fireSeq: Int64, slot: String, started: Date,
        gateQuiet: Bool, quietOnly: Bool
    ) async {
        let ownerKind = wake.ownerKind
        let selfNoteID = wake.selfNoteID

        if outcome.pendingApprovalID != nil {
            var closeSeq: Int64?
            if let close = try? await writer.appendWake(
                WakePayload(
                    op: "done", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", result: "等你批准下一次唤醒",
                    evidence: outcome.evidenceSeqs,
                    ownerKind: ownerKind, selfNoteID: selfNoteID
                ),
                source: .selfScheduled, turn: turn, originSeq: fireSeq
            ) {
                try? projector.apply(close)
                closeSeq = close.seq
            }
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .acted,
                why: "approval_pending", ms: elapsedMS(since: started),
                wakeID: wake.id, ledgerSeq: closeSeq
            )
            return
        }

        if outcome.evidenceRejected {
            var doneSeq: Int64?
            if let done = try? await writer.appendWake(
                WakePayload(
                    op: "done", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", result: "没说出处，没开口",
                    evidence: outcome.evidenceSeqs,
                    ownerKind: ownerKind, selfNoteID: selfNoteID
                ),
                source: .selfScheduled, turn: turn, originSeq: fireSeq
            ) {
                try? projector.apply(done)
                doneSeq = done.seq
            }
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: "gate.no_source", ms: elapsedMS(since: started),
                wakeID: wake.id, ledgerSeq: outcome.decisionSeq ?? doneSeq
            )
            return
        }

        // 沉默 / 只读检查 / 门未过：只留 wake(result)，自记保持 open（可由心跳再捞 / 改约 / 自己收起）
        if quietOnly || outcome.assistantSeq == nil {
            var resultSeq: Int64?
            if let result = try? await writer.appendWake(
                WakePayload(
                    op: "result", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", result: outcome.resultText ?? "",
                    evidence: outcome.evidenceSeqs,
                    ownerKind: ownerKind, selfNoteID: selfNoteID
                ),
                source: .selfScheduled, turn: turn, originSeq: fireSeq
            ) {
                try? projector.apply(result)
                resultSeq = result.seq
            }
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: gateQuiet ? "gate.quiet" : "gate.all_pass",
                ms: elapsedMS(since: started), wakeID: wake.id, ledgerSeq: resultSeq
            )
            return
        }

        // speak：runtime 已过门 3 并按自记归属写 assistant_message(kind:"share")（P11.3）
        await usageMeter.record("share")
        if let done = try? await writer.appendWake(
            WakePayload(
                op: "done", id: wake.id, prospectiveID: wake.prospectiveID,
                source: "self_scheduled", result: outcome.resultText ?? "",
                evidence: outcome.evidenceSeqs,
                ownerKind: ownerKind, selfNoteID: selfNoteID
            ),
            source: .selfScheduled, turn: turn, originSeq: fireSeq
        ) {
            try? projector.apply(done)
        }
        await cancelRemainingSelfNoteWakes(
            noteID: note.id, excluding: wake.id, reason: "self_note_spoken",
            turn: turn, originSeq: fireSeq, source: .selfScheduled
        )
        if let close = try? await writer.appendSelfNote(
            op: "close", id: note.id, reason: "spoken",
            source: .selfScheduled, turn: turn, originSeq: fireSeq
        ) {
            try? projector.apply(close)
        }
        ticks.append(
            kind: .selfScheduled, slot: slot, decision: .acted,
            why: "gate.all_pass", ms: elapsedMS(since: started),
            wakeID: wake.id, ledgerSeq: outcome.assistantSeq ?? fireSeq
        )
    }

    /// 取消某条自记剩下的 armed（说出去 / 用户回合收口时用）；返回取消条数。
    @discardableResult
    private func cancelRemainingSelfNoteWakes(
        noteID: String, excluding wakeID: String?, reason: String,
        turn: String?, originSeq: Int64?, source: EventSource
    ) async -> [ProjectedWake] {
        let armed = ((try? projector.armedWakes()) ?? []).filter {
            $0.ownerKind == WakeOwnerKind.selfNote.rawValue
                && $0.selfNoteID == noteID
                && $0.id != wakeID
        }
        var cancelled: [ProjectedWake] = []
        for old in armed {
            if let cancel = try? await writer.appendWake(
                WakePayload(
                    op: "cancel", id: old.id, prospectiveID: old.prospectiveID,
                    source: "self_scheduled", reason: reason,
                    ownerKind: old.ownerKind, selfNoteID: old.selfNoteID
                ),
                source: source, turn: turn, originSeq: originSeq
            ) {
                try? projector.apply(cancel)
                cancelled.append(old)
            }
        }
        return cancelled
    }

    private func expireSelfScheduled(
        _ wake: ProjectedWake, prospect: ProspectSnapshot, due: Date, now: Date, started: Date
    ) async {
        let slot = slotLabel(due)
        let turn = await writer.newTurnID()
        guard let expired = try? await writer.appendWake(
            WakePayload(
                op: "expired", id: wake.id, prospectiveID: wake.prospectiveID,
                source: "self_scheduled", result: "过期没追上", evidence: [wake.createdSeq]
            ),
            source: .selfScheduled, turn: turn, originSeq: wake.createdSeq
        ) else {
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .expired,
                why: "write_failed", wakeID: wake.id
            )
            return
        }
        try? projector.apply(expired)
        var ledgerSeq = expired.seq
        if prospect.status == "open",
           let expireEvent = try? await writer.appendProspect(
               op: "expire", id: wake.prospectiveID, source: .selfScheduled
           ) {
            try? projector.apply(expireEvent)
        }

        // `on_ready: speak` 且门 2 过 → 「没赶上，不追了」（evidence = schedule seq）
        var spoke = false
        if wake.onReady == "speak" {
            let budget = await budgetSnapshot(now: now)
            let gate2 = WakeGate.canSpeak(
                now: now, timeZone: timeZone, lastChatAt: lastChatAt(),
                budget: budget, userBusy: userBusy, isMorningBrief: false,
                preferences: await gatedPreferences(now: now), recentChatExempt: true
            )
            if gate2.passed {
                let evidence = [wake.createdSeq]
                let grounding: JSONValue = .object([
                    "recall_seqs": .array([]),
                    "evidence_seqs": .array(evidence.map { .int($0) }),
                    "tool_seqs": .array([]),
                ])
                if let message = try? await writer.appendAssistantMessage(
                    text: "没赶上，不追了",
                    ctxHash: "", usage: nil, turn: turn, originSeq: expired.seq,
                    kind: "proactive", grounding: grounding
                ) {
                    try? projector.apply(message)
                    ledgerSeq = message.seq
                    spoke = true
                    await usageMeter.record("proactive_speak")
                }
            }
        }
        ticks.append(
            kind: .selfScheduled, slot: slot,
            decision: .expired, why: spoke ? "gate.all_pass" : "expired",
            ms: elapsedMS(since: started), wakeID: wake.id, ledgerSeq: ledgerSeq
        )
    }

    private func closeInterruptedWake(
        _ wake: ProjectedWake, turn: String, fireSeq: Int64, slot: String,
        started: Date, error: Error
    ) async {
        let message = (error as? AgentRuntimeError)?.description ?? error.localizedDescription
        var closeSeq: Int64?
        if let close = try? await writer.appendWake(
            WakePayload(
                op: "result", id: wake.id, prospectiveID: wake.prospectiveID,
                source: "self_scheduled", result: "中断：\(message)", evidence: [],
                ownerKind: wake.ownerKind == WakeOwnerKind.selfNote.rawValue ? wake.ownerKind : nil,
                selfNoteID: wake.selfNoteID
            ),
            source: .selfScheduled, turn: turn, originSeq: fireSeq
        ) {
            try? projector.apply(close)
            closeSeq = close.seq
        }
        ticks.append(
            kind: .selfScheduled, slot: slot, decision: .silent,
            why: "error", ms: elapsedMS(since: started),
            wakeID: wake.id, ledgerSeq: closeSeq
        )
    }

    private func finishSelfScheduled(
        _ wake: ProjectedWake, prospect: ProspectSnapshot, outcome: WakeRunOutcome,
        turn: String, fireSeq: Int64, slot: String, started: Date,
        gateQuiet: Bool, quietOnly: Bool
    ) async {
        // 醒来回合里再次调用 wake_schedule（改期）：旧 wake 收口为 done，前瞻不 done
        let rescheduled = ((try? projector.wakes()) ?? []).contains {
            $0.prospectiveID == wake.prospectiveID && $0.id != wake.id
                && $0.status == "armed" && $0.createdSeq > wake.createdSeq
        }

        if outcome.pendingApprovalID != nil {
            var closeSeq: Int64?
            if let close = try? await writer.appendWake(
                WakePayload(
                    op: "done", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", result: "等你批准下一次唤醒",
                    evidence: outcome.evidenceSeqs
                ),
                source: .selfScheduled, turn: turn, originSeq: fireSeq
            ) {
                try? projector.apply(close)
                closeSeq = close.seq
            }
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .acted,
                why: "approval_pending", ms: elapsedMS(since: started),
                wakeID: wake.id, ledgerSeq: closeSeq
            )
            return
        }

        if outcome.evidenceRejected {
            var doneSeq: Int64?
            if let done = try? await writer.appendWake(
                WakePayload(
                    op: "done", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", result: "没说出处，没开口",
                    evidence: outcome.evidenceSeqs
                ),
                source: .selfScheduled, turn: turn, originSeq: fireSeq
            ) {
                try? projector.apply(done)
                doneSeq = done.seq
            }
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .silent,
                why: "gate.no_source", ms: elapsedMS(since: started),
                wakeID: wake.id, ledgerSeq: outcome.decisionSeq ?? doneSeq
            )
            return
        }

        if quietOnly {
            var resultSeq: Int64?
            if let result = try? await writer.appendWake(
                WakePayload(
                    op: "result", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", result: outcome.resultText ?? "",
                    evidence: outcome.evidenceSeqs
                ),
                source: .selfScheduled, turn: turn, originSeq: fireSeq
            ) {
                try? projector.apply(result)
                resultSeq = result.seq
            }
            if gateQuiet {
                // 静默时段只读检查：前瞻保持 open（清晨按门重评）
                ticks.append(
                    kind: .selfScheduled, slot: slot, decision: .silent,
                    why: "gate.quiet", ms: elapsedMS(since: started),
                    wakeID: wake.id, ledgerSeq: resultSeq
                )
            } else {
                if !rescheduled {
                    await closeProspectDone(prospect.id, note: outcome.resultText ?? "", turn: turn, originSeq: fireSeq)
                }
                ticks.append(
                    kind: .selfScheduled, slot: slot, decision: .silent,
                    why: "gate.all_pass", ms: elapsedMS(since: started),
                    wakeID: wake.id, ledgerSeq: resultSeq
                )
            }
            return
        }

        // speak：runtime 已过门 3 并写 assistant_message
        if let assistantSeq = outcome.assistantSeq {
            await usageMeter.record("proactive_speak")
            if outcome.kind == "brief" {
                await usageMeter.record("morning_brief")
            }
            if let done = try? await writer.appendWake(
                WakePayload(
                    op: "done", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "self_scheduled", result: outcome.resultText ?? "",
                    evidence: outcome.evidenceSeqs
                ),
                source: .selfScheduled, turn: turn, originSeq: fireSeq
            ) {
                try? projector.apply(done)
            }
            if !rescheduled {
                await closeProspectDone(
                    prospect.id, note: outcome.resultText ?? "", turn: turn, originSeq: fireSeq
                )
            }
            ticks.append(
                kind: .selfScheduled, slot: slot, decision: .acted,
                why: "gate.all_pass", ms: elapsedMS(since: started),
                wakeID: wake.id, ledgerSeq: assistantSeq
            )
            return
        }

        // 兜底：门 3 过了但没写消息（例如 quiet 语义混入）→ 只留 result
        var resultSeq: Int64?
        if let result = try? await writer.appendWake(
            WakePayload(
                op: "result", id: wake.id, prospectiveID: wake.prospectiveID,
                source: "self_scheduled", result: outcome.resultText ?? "",
                evidence: outcome.evidenceSeqs
            ),
            source: .selfScheduled, turn: turn, originSeq: fireSeq
        ) {
            try? projector.apply(result)
            resultSeq = result.seq
        }
        ticks.append(
            kind: .selfScheduled, slot: slot, decision: .silent,
            why: "gate.all_pass", ms: elapsedMS(since: started),
            wakeID: wake.id, ledgerSeq: resultSeq
        )
    }

    private func closeProspectDone(
        _ id: String, note: String, turn: String, originSeq: Int64
    ) async {
        let payload = ProspectPayload(op: "done", id: id, note: note.isEmpty ? nil : note).json
        if let event = try? await writer.append(
            type: .prospect, source: .selfScheduled, turn: turn,
            originSeq: originSeq, payload: payload
        ) {
            try? projector.apply(event)
        }
    }

    // MARK: - prospective_due（P4.5 主路径；P4.6 补合盖补账 / 紧急例外）

    private func handleProspectiveDue(_ item: PendingWake, now: Date) async {
        guard case .prospectiveDue(let prospect) = item else { return }
        let started = clock.now()
        let due = prospect.dueAt.flatMap(Timestamp.parse) ?? now
        let slot = slotLabel(due)

        let budget = await budgetSnapshot(now: now)
        let gate2 = WakeGate.canSpeak(
            now: now, timeZone: timeZone, lastChatAt: lastChatAt(),
            budget: budget, userBusy: userBusy, isMorningBrief: false,
            preferences: await gatedPreferences(now: now), recentChatExempt: true
        )
        var gateQuiet = false
        switch gate2 {
        case .pass:
            break
        case .deferred(.quiet, _):
            gateQuiet = true
            deferredUntilByProspect.removeValue(forKey: prospect.id)
        case .deferred(let reason, let until):
            if reason == .userBusy {
                deferredUntilByProspect.removeValue(forKey: prospect.id)
            } else {
                deferredUntilByProspect[prospect.id] = until ?? now.addingTimeInterval(60)
            }
            ticks.append(
                kind: .prospectiveDue, slot: slot, decision: .deferred,
                why: "gate.\(reason.rawValue)"
            )
            return
        case .silent(let reason):
            ticks.append(
                kind: .prospectiveDue, slot: slot, decision: .silent,
                why: "gate.\(reason.rawValue)"
            )
            return
        }
        let quietOnly = gateQuiet

        guard let runner else {
            ticks.append(
                kind: .prospectiveDue, slot: slot, decision: .silent, why: "runner_missing"
            )
            return
        }

        let turn = await writer.newTurnID()
        let wakeID = idGen.entityID(prefix: "wk_")
        let fireEvent: LedgerEvent
        do {
            fireEvent = try await writer.appendWake(
                WakePayload(
                    op: "fire", id: wakeID, prospectiveID: prospect.id,
                    source: "prospective_due", reason: "due"
                ),
                source: .prospectiveDue, turn: turn, originSeq: prospect.createdSeq
            )
            try projector.apply(fireEvent)
        } catch {
            ticks.append(
                kind: .prospectiveDue, slot: slot, decision: .silent, why: "write_failed"
            )
            return
        }

        let quota = todayQuota(now: now)

        let injection = WakeInjection(
            path: .prospectiveDue, wakeID: wakeID, originSeq: prospect.createdSeq,
            fireSeq: fireEvent.seq, because: prospect.title,
            check: "", evidenceSeqs: prospect.sourceSeq > 0 ? [prospect.sourceSeq] : [],
            quietOnly: quietOnly,
            detail: "到期前瞻：\(prospect.title)",
            prospectiveID: prospect.id,
            upcoming: upcomingWakes(now: now),
            selfWakeUsedToday: await usageMeter.used("self_wake"),
            shareUsedToday: quota.shareUsed, shareLimitToday: quota.shareLimit,
            selfNoteCreatedToday: quota.selfNoteCreated

        )
        let request = WakeRunRequest(
            turn: turn, wakeID: wakeID, wakeSeq: fireEvent.seq,
            kind: "proactive", channel: "wake", injection: injection
        )
        let outcome: WakeRunOutcome
        do {
            outcome = try await runner.runWake(request)
        } catch {
            ticks.append(
                kind: .prospectiveDue, slot: slot, decision: .silent, why: "error",
                ms: elapsedMS(since: started), wakeID: wakeID, ledgerSeq: fireEvent.seq
            )
            return
        }

        guard !outcome.evidenceRejected else {
            ticks.append(
                kind: .prospectiveDue, slot: slot, decision: .silent, why: "gate.no_source",
                ms: elapsedMS(since: started), wakeID: wakeID, ledgerSeq: outcome.decisionSeq
            )
            return
        }

        // 交付：记 prospect(remind)（下个 tick 不再重复）；开口时另写 assistant_message（已由 runtime 写）
        var remindSeq: Int64?
        let payload = ProspectPayload(op: "remind", id: prospect.id).json
        if let remind = try? await writer.append(
            type: .prospect, source: .prospectiveDue, turn: turn,
            originSeq: fireEvent.seq, payload: payload
        ) {
            try? projector.apply(remind)
            remindSeq = remind.seq
        }
        if let assistantSeq = outcome.assistantSeq {
            await usageMeter.record("proactive_speak")
            ticks.append(
                kind: .prospectiveDue, slot: slot, decision: .acted,
                why: "gate.all_pass", ms: elapsedMS(since: started),
                wakeID: wakeID, ledgerSeq: assistantSeq
            )
        } else if gateQuiet {
            ticks.append(
                kind: .prospectiveDue, slot: slot, decision: .silent, why: "gate.quiet",
                ms: elapsedMS(since: started), wakeID: wakeID,
                ledgerSeq: remindSeq ?? fireEvent.seq
            )
        } else {
            ticks.append(
                kind: .prospectiveDue, slot: slot, decision: .silent, why: "gate.all_pass",
                ms: elapsedMS(since: started), wakeID: wakeID,
                ledgerSeq: remindSeq ?? fireEvent.seq
            )
        }
    }

    // MARK: - 合盖补账（P4.6 接 catchUpPlan）

    // MARK: - 醒来回合范围（P4.5 用）

    public func beginWakeTurn(prospectiveID: String) {
        activeWakeProspectiveID = prospectiveID
        activeWakeSelfNoteID = nil
    }

    /// P11.2：自记触发的醒来回合（`wake_schedule(self_note_id)` 可给任意 open 自记排期）。
    public func beginWakeTurn(selfNoteID: String) {
        activeWakeSelfNoteID = selfNoteID
        activeWakeProspectiveID = nil
    }

    public func endWakeTurn() {
        activeWakeProspectiveID = nil
        activeWakeSelfNoteID = nil
    }

    // MARK: - wake_schedule（P4.4）

    public func scheduleWake(
        arguments: JSONValue,
        callID: String,
        callSeq: Int64,
        turn: String?,
        approved: Bool,
        approvalID: String?,
        approvalSeq: Int64?
    ) async -> WakeScheduleToolResult {
        let now = clock.now()
        let caps = capabilities
        guard caps.selfScheduledWake else {
            return .failed(
                status: .error, kind: .toolFailed,
                message: "这一周这项还关着（狗粮阶段 \(caps.stage.rawValue.uppercased())）：capability_disabled"
            )
        }

        // 批准后执行先看幂等（同 approval 已建过 → 直接回现有回执，不重复建前瞻 / 闹钟）
        if approved, let approvalID, let cached = processedApprovalResults[approvalID] {
            return cached
        }
        if approved {
            if let existing = existingApprovedSchedule(
                approvalID: approvalID, approvalSeq: approvalSeq
            ) {
                let result = doneResult(
                    wakeID: existing.wakeID, prospectiveID: existing.prospectiveID,
                    selfNoteID: existing.selfNoteID, dueAt: existing.dueAt,
                    firesRemaining: existing.firesRemaining,
                    clamped: false, effectiveAfterSec: existing.effectiveAfterSec
                )
                if let approvalID { processedApprovalResults[approvalID] = result }
                return result
            }
        }

        let because = arguments.string("because").trimmingCharacters(in: .whitespacesAndNewlines)
        let check = arguments.string("check").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !because.isEmpty, !check.isEmpty else {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "tool_invalid_args：because 与 check 不能为空"
            )
        }

        var prospectiveArg = arguments.optionalString("prospective_id")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = arguments.optionalString("title")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let selfNoteArg = arguments.optionalString("self_note_id")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 2026-12-31（B）：承诺醒来回合省略归属时默认沿用本次前瞻，不靠模型抄 id
        if prospectiveArg.isEmpty, title.isEmpty, selfNoteArg.isEmpty,
           let active = activeWakeProspectiveID {
            prospectiveArg = active
        }
        let hasProspective = !prospectiveArg.isEmpty
        let hasTitle = !title.isEmpty
        let hasSelfNote = !selfNoteArg.isEmpty
        let ownerCount = (hasProspective ? 1 : 0) + (hasTitle ? 1 : 0) + (hasSelfNote ? 1 : 0)
        if ownerCount > 1 {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "prospective_id / title / self_note_id 只能给一个"
            )
        }
        guard ownerCount == 1 else {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "no_owner：wake_schedule 必须挂到一条前瞻或自记上（prospective_id / title / self_note_id）"
            )
        }

        // 醒来回合限制（P11 §5.1）：不能新建承诺；prospect 只能沿用本次触发的那条；
        // self_note_id 可引用任意一条 open 且未过期的自记（含当前触发的）
        if activeWakeProspectiveID != nil || activeWakeSelfNoteID != nil {
            if hasTitle {
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "no_owner：醒来回合不能新建承诺（title）"
                )
            }
            if hasProspective {
                guard let active = activeWakeProspectiveID, prospectiveArg == active else {
                    return .failed(
                        status: .error, kind: .toolInvalidArgs,
                        message: "no_owner：醒来回合只能沿用本次前瞻 \(activeWakeProspectiveID ?? "（本次不是承诺唤醒）")，不能新建或改挂"
                    )
                }
            }
        }

        // 同名 open 前瞻（例如刚批准 `prospective_add` 的承诺）直接用：不新建第二条；
        // 已过 expire_at（还没被 tick 收口）的不复用
        let isPastExpire: (String?) -> Bool = { raw in
            guard let raw, let expire = Timestamp.parse(raw) else { return false }
            return expire <= now
        }
        let reusedProspectiveID: String? = hasTitle
            ? (try? projector.prospects())?.first {
                $0.status == "open"
                    && !isPastExpire($0.expireAt)
                    && $0.title.trimmingCharacters(in: .whitespacesAndNewlines) == title
            }?.id
            : nil

        // 归属校验：引用已有前瞻时必须存在、open 且窗口没过 expire_at
        if hasProspective {
            guard let prospect = prospectRow(id: prospectiveArg) else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "prospective_not_open：找不到前瞻 \(prospectiveArg)"
                )
            }
            guard prospect.status == "open" else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "prospective_not_open：前瞻 \(prospectiveArg) 状态是 \(prospect.status)"
                )
            }
            if isPastExpire(prospect.expireAt) {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "prospective_not_open：前瞻 \(prospectiveArg) 已过 expire_at（\(prospect.expireAt ?? "")），请用 title 新建或改期"
                )
            }
        }

        // 归属校验（P11.2）：引用自记时必须存在、open 且没过 expire_at
        if hasSelfNote {
            guard let note = try? projector.selfNote(id: selfNoteArg) else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "self_note_not_open：找不到自记 \(selfNoteArg)"
                )
            }
            guard note.status == "open" else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "self_note_not_open：自记 \(selfNoteArg) 已收起（\(note.closeReason ?? "closed")）"
                )
            }
            guard note.isActive(now: now) else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "self_note_not_open：自记 \(selfNoteArg) 已过期"
                )
            }
        }

        // 时间解析
        let afterRaw = arguments.optionalString("after")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let atRaw = arguments.optionalString("at")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !afterRaw.isEmpty && !atRaw.isEmpty {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "after 与 at 只能给一个"
            )
        }
        let requestedInterval: TimeInterval
        if !afterRaw.isEmpty {
            guard let seconds = WakeTime.parseAfter(afterRaw) else {
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "after 格式不对（支持 30m / 2h / 90s，范围 5s–24h）"
                )
            }
            requestedInterval = WakeTime.effectiveAfter(seconds)
        } else if !atRaw.isEmpty {
            guard let target = WakeTime.parseAt(atRaw, now: now, timeZone: timeZone) else {
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "at 格式不对（ISO8601 或本地 HH:MM）"
                )
            }
            requestedInterval = target.timeIntervalSince(now)
        } else {
            requestedInterval = WakeLimits.defaultWakeInterval
        }

        // owner 链：promise（现有逻辑逐例不变）/ self_note（P11.2 §5.2：≤3 armed、≥30min 间隔、同 due 替换、退避只对 fire 后再次登记）
        let sourceOrigin = approved ? approvalSeq : callSeq
        var effective = WakeSchedule.Interval(interval: requestedInterval, clamped: false)
        var targetBase = requestedInterval
        var previousFires = 0
        var dueAt = now.addingTimeInterval(requestedInterval)
        var sameDueArmedID: String?
        if hasSelfNote {
            let chain = ((try? projector.wakes()) ?? []).filter {
                $0.ownerKind == WakeOwnerKind.selfNote.rawValue && $0.selfNoteID == selfNoteArg
            }
            let rawDue = dueAt
            let sameDue = chain.first { wake in
                guard wake.status == "armed", let due = Timestamp.parse(wake.dueAt) else { return false }
                return abs(due.timeIntervalSince(rawDue)) < 0.5
            }
            sameDueArmedID = sameDue?.id
            let live = chain.filter { wake in
                guard wake.status != "cancelled", wake.id != sameDue?.id else { return false }
                if let raw = wake.expireAt, let expire = Timestamp.parse(raw) { return expire > now }
                return true
            }
            previousFires = live.count
            guard WakeSchedule.canScheduleMoreFires(previousFires: previousFires) else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "target_fires_exceeded：同一自记最多连续 \(WakeLimits.targetMaxFires) 次自唤醒"
                )
            }
            if let first = live.min(by: { $0.createdSeq < $1.createdSeq }) {
                let stored = TimeInterval(first.baseInterval)
                targetBase = stored > 0 ? stored : requestedInterval
            }
            let hasFired = live.contains { $0.fires > 0 || $0.status == "fired" || $0.status == "done" }
            if hasFired {
                guard let scheduled = WakeSchedule.effectiveScheduleInterval(
                    requested: requestedInterval, baseInterval: targetBase, previousFires: previousFires
                ) else {
                    return .failed(
                        status: .error, kind: .toolFailed,
                        message: "target_fires_exceeded：同一自记最多连续 \(WakeLimits.targetMaxFires) 次自唤醒"
                    )
                }
                effective = scheduled
                dueAt = now.addingTimeInterval(scheduled.interval)
                sameDueArmedID = chain.first { wake in
                    guard wake.status == "armed", let due = Timestamp.parse(wake.dueAt) else { return false }
                    return abs(due.timeIntervalSince(dueAt)) < 0.5
                }?.id
            }
            let armedOthers = chain.filter { $0.status == "armed" && $0.id != sameDueArmedID }
            if sameDueArmedID == nil && armedOthers.count >= WakeLimits.selfNoteMaxArmed {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "self_note_armed_exceeded：同一自记同时最多 \(WakeLimits.selfNoteMaxArmed) 条自唤醒，先用 wake_manage 取消几条"
                )
            }
            for old in armedOthers {
                guard let oldDue = Timestamp.parse(old.dueAt) else { continue }
                if abs(oldDue.timeIntervalSince(dueAt)) < WakeLimits.selfNoteArmedMinGap {
                    let label = Timestamp.hhmm(from: oldDue, timeZone: timeZone)
                    return .failed(
                        status: .error, kind: .toolFailed,
                        message: "self_note_gap_too_small：和已有自唤醒（\(label)）至少隔 \(Int(WakeLimits.selfNoteArmedMinGap / 60)) 分钟"
                    )
                }
            }
        } else {
            // 单目标连续上限（已受理的 arm / 已 fire 都计入）；退避基准也只看这条连续链
            let boundProspectiveID: String? = hasProspective ? prospectiveArg : reusedProspectiveID
            let targetWakes: [ProjectedWake]
            if let boundProspectiveID {
                targetWakes = ((try? projector.wakes()) ?? [])
                    .filter { $0.prospectiveID == boundProspectiveID }
            } else {
                targetWakes = []
            }
            // 已过 expire_at 的旧条（一直没触发、窗口已作废，哪怕还没来得及被 tick 标 expired）
            // 不算「连续自醒」，既不占次数也不触发 3× / 6× 退避
            let liveWakes = targetWakes.filter { wake in
                guard let raw = wake.expireAt, let expire = Timestamp.parse(raw) else { return true }
                return expire > now
            }
            previousFires = liveWakes.count
            guard WakeSchedule.canScheduleMoreFires(previousFires: previousFires) else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "target_fires_exceeded：同一前瞻最多连续 \(WakeLimits.targetMaxFires) 次自唤醒"
                )
            }
            // 退避：基准 = 该目标连续链里首次成功 schedule 的请求间隔
            if let first = liveWakes.min(by: { $0.createdSeq < $1.createdSeq }) {
                let stored = TimeInterval(first.baseInterval)
                targetBase = stored > 0 ? stored : requestedInterval
            }
            guard let scheduled = WakeSchedule.effectiveScheduleInterval(
                requested: requestedInterval, baseInterval: targetBase, previousFires: previousFires
            ) else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "target_fires_exceeded：同一前瞻最多连续 \(WakeLimits.targetMaxFires) 次自唤醒"
                )
            }
            effective = scheduled
            dueAt = now.addingTimeInterval(scheduled.interval)
        }

        let maxFires = arguments.optionalInt("max_fires") ?? WakeLimits.targetMaxFires
        guard (1...WakeLimits.targetMaxFires).contains(maxFires) else {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "max_fires 只能是 1…\(WakeLimits.targetMaxFires)"
            )
        }
        let onReady = arguments.optionalString("on_ready") ?? "speak"
        guard onReady == "speak" || onReady == "quiet" else {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "on_ready 只能是 speak 或 quiet"
            )
        }

        // 时间窗校验（默认 expire = now + 3h；被抬到更晚时至少留 30 min）
        let explicitExpire = arguments.optionalString("expire_at")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var expireDate: Date?
        if !explicitExpire.isEmpty {
            guard let parsed = Timestamp.parse(explicitExpire) else {
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "invalid_expire：expire_at 不是 ISO8601 时间"
                )
            }
            expireDate = parsed
        } else {
            let standard = WakeSchedule.defaultExpireAt(now: now, timeZone: timeZone)
            if dueAt >= standard {
                expireDate = dueAt.addingTimeInterval(WakeLimits.defaultWakeInterval)
            }
        }
        let window: WakeSchedule.Window
        switch WakeSchedule.validateWindow(
            dueAt: dueAt, expireAt: expireDate, now: now, timeZone: timeZone
        ) {
        case .success(let value):
            window = value
        case .failure(let error):
            switch error {
            case .dueInPast:
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "too_far：醒来时间必须晚于现在"
                )
            case .expireNotAfterDue:
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "invalid_expire：expire_at 必须晚于醒来时间"
                )
            case .dueBeyondHorizon:
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "too_far：醒来时间不能超过 24 小时"
                )
            case .expireBeyondHorizon:
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "invalid_expire：expire_at 不能超过 24 小时"
                )
            }
        }

        // 每日上限预算：超出起不直接受理，出审批卡；批准后只建这一次（计入溢出）
        // 同 due 替换旧 armed（自记）不算新增，不扣预算
        let approvedOverflow = approved
        if !approved, sameDueArmedID == nil {
            let consumed = await usageMeter.tryConsume("self_wake")
            guard consumed else {
                return .pendingApproval(approvalPreview(
                    prospectiveArg: prospectiveArg, title: title,
                    selfNoteArg: selfNoteArg,
                    because: because, check: check, dueAt: window.dueAt
                ))
            }
        }

        // 归属 / 用户消息（新建前瞻绑定当前 user_message.seq）
        let targetProspectiveID: String
        if hasTitle {
            if let reusedProspectiveID {
                targetProspectiveID = reusedProspectiveID
            } else {
                targetProspectiveID = idGen.entityID(prefix: "p_")
                let userSeq = latestUserMessageSeq(turn: turn)
                guard userSeq > 0 else {
                    if approved { await usageMeter.record("self_wake") }
                    return .failed(
                        status: .error, kind: .toolFailed,
                        message: "no_owner：找不到当前用户消息，不能新建前瞻"
                    )
                }
                do {
                    let prospectEvent = try await writer.append(
                        type: .prospect,
                        source: .assistant,
                        turn: turn,
                        originSeq: userSeq,
                        payload: ProspectPayload(
                            op: "add", id: targetProspectiveID, kind: "promise",
                            title: title,
                            dueAt: Timestamp.string(from: window.dueAt, timeZone: timeZone),
                            expireAt: Timestamp.string(from: window.expireAt, timeZone: timeZone)
                        ).json
                    )
                    try projector.apply(prospectEvent)
                } catch {
                    if approved { await usageMeter.record("self_wake") }
                    return .failed(
                        status: .error, kind: .toolFailed,
                        message: "tool_failed：写前瞻失败（\(error.localizedDescription)）"
                    )
                }
            }
        } else if hasSelfNote {
            targetProspectiveID = ""
        } else {
            targetProspectiveID = prospectiveArg
        }

        // 同一 owner 的 superseded：承诺 = 旧 armed 全取消（同时只留 1 条）；
        // 自记 = 只替换同 due 的那条（10 / 11 / 12 多条共存）
        do {
            let superseded: [ProjectedWake]
            if hasSelfNote {
                superseded = try projector.armedWakes().filter { $0.id == sameDueArmedID }
            } else {
                superseded = try projector.armedWakes().filter {
                    $0.prospectiveID == targetProspectiveID
                        && $0.ownerKind != WakeOwnerKind.selfNote.rawValue
                }
            }
            for old in superseded {
                let cancelEvent = try await writer.appendWake(
                    WakePayload(
                        op: "cancel", id: old.id, prospectiveID: old.prospectiveID,
                        source: "self_scheduled", reason: "superseded",
                        ownerKind: old.ownerKind == WakeOwnerKind.selfNote.rawValue ? old.ownerKind : nil,
                        selfNoteID: old.selfNoteID
                    ),
                    source: .assistant, turn: turn, originSeq: sourceOrigin
                )
                try projector.apply(cancelEvent)
            }
        } catch {
            if approved { await usageMeter.record("self_wake") }
            return .failed(
                status: .error, kind: .toolFailed,
                message: "tool_failed：取消失效闹钟失败（\(error.localizedDescription)）"
            )
        }

        // 写主账 wake(schedule) + 投影
        let wakeID = idGen.entityID(prefix: "wk_")
        let dueString = Timestamp.string(from: window.dueAt, timeZone: timeZone)
        let expireString = Timestamp.string(from: window.expireAt, timeZone: timeZone)
        let payload = WakePayload(
            op: "schedule", id: wakeID, prospectiveID: targetProspectiveID,
            source: "self_scheduled", because: because, check: check,
            dueAt: dueString, expireAt: expireString, onReady: onReady,
            maxFires: maxFires, fires: 0, baseInterval: Int(targetBase),
            approvedOverflow: approvedOverflow ? true : nil,
            ownerKind: hasSelfNote ? WakeOwnerKind.selfNote.rawValue : nil,
            selfNoteID: hasSelfNote ? selfNoteArg : nil
        )
        do {
            let event = try await writer.appendWake(
                payload, source: .assistant, turn: turn, originSeq: sourceOrigin
            )
            try projector.apply(event)
        } catch {
            if approved { await usageMeter.record("self_wake") }
            return .failed(
                status: .error, kind: .toolFailed,
                message: "tool_failed：写调度失败（\(error.localizedDescription)）"
            )
        }
        let firesRemaining = max(0, WakeLimits.targetMaxFires - (previousFires + 1))
        let result = doneResult(
            wakeID: wakeID, prospectiveID: targetProspectiveID,
            selfNoteID: hasSelfNote ? selfNoteArg : nil,
            dueAt: dueString,
            firesRemaining: firesRemaining, clamped: effective.clamped,
            effectiveAfterSec: Int(effective.interval)
        )
        if approved, sameDueArmedID == nil {
            await usageMeter.record("self_wake")
            if let approvalID {
                processedApprovalResults[approvalID] = result
            }
        }
        return result
    }

    // MARK: - wake_manage（P11.2 §5.3）

    public func manageWakes(
        arguments: JSONValue,
        callSeq: Int64,
        turn: String?
    ) async -> WakeScheduleToolResult {
        let now = clock.now()
        let action = arguments.string("action").trimmingCharacters(in: .whitespacesAndNewlines)
        switch action {
        case "list":
            let armed = ((try? projector.armedWakes()) ?? [])
            let lines = armed.prefix(20).map { wakeLine($0, now: now) }
            if lines.isEmpty {
                return .done(
                    content: "没有已约的自唤醒",
                    summary: "已约自唤醒：0 条",
                    meta: .object(["count": .int(0)])
                )
            }
            return .done(
                content: lines.joined(separator: "\n"),
                summary: "已约自唤醒：\(armed.count) 条",
                meta: .object(["count": .int(Int64(armed.count))])
            )
        case "cancel":
            return await cancelArmedWakes(arguments: arguments, callSeq: callSeq, turn: turn, now: now)
        default:
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "action 只能是 list 或 cancel"
            )
        }
    }

    private func cancelArmedWakes(
        arguments: JSONValue, callSeq: Int64, turn: String?, now: Date
    ) async -> WakeScheduleToolResult {
        let wakeArg = arguments.optionalString("wake_id")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let noteArg = arguments.optionalString("self_note_id")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let allFlag = arguments["all"]?.boolValue ?? false
        let chosen = (!wakeArg.isEmpty ? 1 : 0) + (!noteArg.isEmpty ? 1 : 0) + (allFlag ? 1 : 0)
        guard chosen == 1 else {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "wake_id / self_note_id / all 必须且只能给一个"
            )
        }
        let rawReason = arguments.string("reason").trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = rawReason.isEmpty ? "self_pruned" : rawReason
        guard reason.count <= 40 else {
            return .failed(status: .error, kind: .toolInvalidArgs, message: "reason 最多 40 字")
        }
        let inWakeTurn = activeWakeProspectiveID != nil || activeWakeSelfNoteID != nil
        let armed = (try? projector.armedWakes()) ?? []
        var targets: [ProjectedWake] = []
        if !wakeArg.isEmpty {
            guard let wake = ((try? projector.wakes()) ?? []).first(where: { $0.id == wakeArg }) else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "wake_not_found：找不到唤醒 \(wakeArg)"
                )
            }
            guard wake.status == "armed" else {
                let remaining = armed.map { wakeLine($0, now: now) }
                return cancelWakeResult(cancelled: [], remaining: remaining)
            }
            if inWakeTurn, wake.ownerKind != WakeOwnerKind.selfNote.rawValue {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "wake_cancel_forbidden：醒来回合只能取消自记的唤醒（\(wakeArg) 挂在承诺 \(wake.prospectiveID) 上）"
                )
            }
            targets = [wake]
        } else if !noteArg.isEmpty {
            guard (try? projector.selfNote(id: noteArg)) != nil else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "self_note_not_found：没有这条自记 \(noteArg)"
                )
            }
            targets = armed.filter {
                $0.ownerKind == WakeOwnerKind.selfNote.rawValue && $0.selfNoteID == noteArg
            }
        } else {
            // all：只取消 self-note-owned 的全部未来自唤醒，不动承诺的
            targets = armed.filter { $0.ownerKind == WakeOwnerKind.selfNote.rawValue }
        }
        var cancelled: [ProjectedWake] = []
        for wake in targets {
            if let event = try? await writer.appendWake(
                WakePayload(
                    op: "cancel", id: wake.id, prospectiveID: wake.prospectiveID,
                    source: "wake_manage", reason: reason,
                    ownerKind: wake.ownerKind == WakeOwnerKind.selfNote.rawValue ? wake.ownerKind : nil,
                    selfNoteID: wake.selfNoteID
                ),
                source: .assistant, turn: turn, originSeq: callSeq
            ) {
                try? projector.apply(event)
                cancelled.append(wake)
            }
        }
        let remaining = ((try? projector.armedWakes()) ?? []).map { wakeLine($0, now: now) }
        return cancelWakeResult(cancelled: cancelled, remaining: remaining)
    }

    private func cancelWakeResult(
        cancelled: [ProjectedWake], remaining: [String]
    ) -> WakeScheduleToolResult {
        var lines = ["wake_cancelled · \(cancelled.count) 条"]
        if remaining.isEmpty {
            lines.append("没有已约的自唤醒")
        } else {
            lines.append(contentsOf: remaining)
        }
        return .done(
            content: lines.joined(separator: "\n"),
            summary: "取消 \(cancelled.count) 条自唤醒",
            meta: .object([
                "cancelled": .int(Int64(cancelled.count)),
                "remaining": .int(Int64(remaining.count)),
            ])
        )
    }

    private func wakeLine(_ wake: ProjectedWake, now: Date) -> String {
        let owner = WakeOwnerKind(rawValue: wake.ownerKind) ?? .prospect
        let due = Timestamp.parse(wake.dueAt)
        let time = due.map { upcomingTimeLabel($0, now: now) } ?? wake.dueAt
        var parts = ["- \(wake.id)", time]
        if owner == .selfNote {
            let note = wake.selfNoteID.flatMap { try? projector.selfNote(id: $0) } ?? nil
            var label = "自记 \(wake.selfNoteID ?? "")"
            if let note {
                label += " [\(note.kind)]「\(Self.truncateText(note.text, limit: 30))」"
            }
            parts.append(label)
        } else {
            let title = ((try? projector.prospects()) ?? [])
                .first { $0.id == wake.prospectiveID }?.title ?? ""
            var label = "承诺 \(wake.prospectiveID)"
            if !title.isEmpty { label += "「\(Self.truncateText(title, limit: 30))」" }
            parts.append(label)
        }
        if !wake.because.isEmpty {
            parts.append("因为\(Self.truncateText(wake.because, limit: 40))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 接下来已约的自唤醒（醒来注入用）

    private func upcomingWakes(now: Date) -> [UpcomingWake] {
        guard let armed = try? projector.armedWakes() else { return [] }
        var prospectTitles: [String: String] = [:]
        if let prospects = try? projector.prospects() {
            for prospect in prospects { prospectTitles[prospect.id] = prospect.title }
        }
        var notes: [String: ProjectedSelfNote] = [:]
        if let all = try? projector.selfNotes() {
            for note in all { notes[note.id] = note }
        }
        return armed.compactMap { wake in
            guard let due = Timestamp.parse(wake.dueAt) else { return nil }
            let owner = WakeOwnerKind(rawValue: wake.ownerKind) ?? .prospect
            if owner == .selfNote {
                let note = wake.selfNoteID.flatMap { notes[$0] }
                return UpcomingWake(
                    id: wake.id, timeLabel: upcomingTimeLabel(due, now: now),
                    ownerKind: .selfNote, ownerRef: wake.selfNoteID ?? "",
                    ownerText: note?.text ?? note?.kind,
                    because: wake.because, dueAt: due
                )
            }
            return UpcomingWake(
                id: wake.id, timeLabel: upcomingTimeLabel(due, now: now),
                ownerKind: .prospect, ownerRef: wake.prospectiveID,
                ownerText: prospectTitles[wake.prospectiveID],
                because: wake.because, dueAt: due
            )
        }
    }

    private func upcomingTimeLabel(_ due: Date, now: Date) -> String {
        let cal = Self.calendar(timeZone)
        let hhmm = Timestamp.hhmm(from: due, timeZone: timeZone)
        if cal.isDate(due, inSameDayAs: now) { return hhmm }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now)),
           cal.isDate(due, inSameDayAs: tomorrow) {
            return "明天 \(hhmm)"
        }
        let parts = cal.dateComponents([.month, .day], from: due)
        return String(format: "%02d-%02d %@", parts.month ?? 0, parts.day ?? 0, hhmm)
    }

    private static func truncateText(_ text: String, limit: Int) -> String {
        if text.count <= limit { return text }
        return String(text.prefix(limit)) + "…"
    }

    // MARK: - wake_schedule 内部工具

    private func doneResult(
        wakeID: String, prospectiveID: String, selfNoteID: String? = nil, dueAt: String,
        firesRemaining: Int, clamped: Bool, effectiveAfterSec: Int
    ) -> WakeScheduleToolResult {
        var receiptObject: [String: JSONValue] = [
            "id": .string(wakeID),
            "due_at": .string(dueAt),
            "fires_remaining": .int(Int64(firesRemaining)),
            "clamped": .bool(clamped),
            "effective_after_sec": .int(Int64(effectiveAfterSec)),
        ]
        if let selfNoteID {
            receiptObject["self_note_id"] = .string(selfNoteID)
        } else {
            receiptObject["prospective_id"] = .string(prospectiveID)
        }
        let receipt: JSONValue = .object(receiptObject)
        let content = (try? LedgerCodec.encodePayloadText(receipt)) ?? "{}"
        let dueDisplay = Timestamp.parse(dueAt).map {
            Timestamp.minuteString(from: $0, timeZone: timeZone)
        } ?? dueAt
        let summary = "约好 \(dueDisplay) 醒来"
            + (clamped ? "（已抬到 \(max(1, effectiveAfterSec / 60)) 分钟）" : "")
        return .done(content: content, summary: summary, meta: receipt)
    }

    private func approvalPreview(
        prospectiveArg: String, title: String, selfNoteArg: String = "",
        because: String, check: String, dueAt: Date
    ) -> ApprovalPreview {
        let ownerLine: String
        if !prospectiveArg.isEmpty {
            ownerLine = "前瞻：\(prospectiveArg) · \(because)"
        } else if !selfNoteArg.isEmpty {
            ownerLine = "自记：\(selfNoteArg) · \(because)"
        } else {
            ownerLine = "新建前瞻：\(title) · \(because)"
        }
        return ApprovalPreview(
            title: "第 \(WakeLimits.selfWakeDailyLimit + 1) 次自定唤醒",
            lines: [
                ownerLine,
                "醒来时间：\(Timestamp.minuteString(from: dueAt, timeZone: timeZone))",
                "检查：\(check)",
            ],
            effect: "write",
            note: "每天第 \(WakeLimits.selfWakeDailyLimit + 1) 次起需你点头；批准后只建这一次，30 分钟不点默认拒"
        )
    }

    private func prospectRow(id: String) -> (status: String, title: String, expireAt: String?)? {
        let rows = (try? projector.readLocked { box in
            try box.rows(
                "SELECT status, title, expire_at FROM prospects WHERE id = ?;", [.text(id)]
            )
        }) ?? []
        guard let row = rows.first, let status = row[0].stringValue else { return nil }
        return (status, row[1].stringValue ?? "", row[2].stringValue)
    }

    private func latestUserMessageSeq(turn: String?) -> Int64 {
        if let turn, let match = try? projector.lastEvent(type: .userMessage, turn: turn) {
            return match.seq
        }
        return ((try? projector.lastEvent(type: .userMessage)) ?? nil)?.seq ?? 0
    }

    private func existingApprovedSchedule(
        approvalID: String?, approvalSeq: Int64?
    ) -> (wakeID: String, prospectiveID: String, selfNoteID: String?, dueAt: String, firesRemaining: Int, effectiveAfterSec: Int)? {
        guard let approvalSeq else { return nil }
        let events = (try? projector.events(type: .wake, originSeq: approvalSeq)) ?? []
        for event in events.reversed() {
            let payload = WakePayload(json: event.payload)
            guard payload.op == "schedule", payload.approvedOverflow == true else { continue }
            guard event.originSeq == approvalSeq else { continue }
            let dueAt = payload.dueAt ?? ""
            let effectiveAfter = payload.baseInterval ?? Int(WakeLimits.defaultWakeInterval)
            let priorCount: Int
            if let selfNoteID = payload.selfNoteID, !selfNoteID.isEmpty {
                priorCount = ((try? projector.wakes()) ?? [])
                    .filter {
                        $0.ownerKind == WakeOwnerKind.selfNote.rawValue
                            && $0.selfNoteID == selfNoteID && $0.id != payload.id
                    }
                    .count
            } else {
                priorCount = ((try? projector.wakes()) ?? [])
                    .filter { $0.prospectiveID == (payload.prospectiveID ?? "") && $0.id != payload.id }
                    .count
            }
            return (
                wakeID: payload.id, prospectiveID: payload.prospectiveID ?? "",
                selfNoteID: payload.selfNoteID, dueAt: dueAt,
                firesRemaining: max(0, WakeLimits.targetMaxFires - (priorCount + 1)),
                effectiveAfterSec: effectiveAfter
            )
        }
        return nil
    }
}
