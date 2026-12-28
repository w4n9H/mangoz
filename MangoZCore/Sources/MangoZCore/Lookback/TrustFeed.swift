import Foundation

/// P9.3：`UsageMeter` 里非 token 的按次人民币花费快照（`spent(_:)`，当前只有生图等 kind）。
/// 生图花费另由账本 `tool_result(meta.price_cny)` 直接汇总（与账本一致、重启可重建），
/// 这里只承接账本里没有金额明细的其它按次记录——当前为空，后续 P10 可扩。
public struct TrustUsage: Equatable, Sendable {
    /// kind → 今日人民币花费（元）
    public var spendCNY: [String: Double]

    public init(spendCNY: [String: Double] = [:]) {
        self.spendCNY = spendCNY
    }

    public static let empty = TrustUsage()
}

/// 模型单价快照（每 1M token 的人民币估算价；**只用于估算展示，不参与任何门禁判定**）。
///
/// 2026-12-28 快照口径：M4 常规输入 $0.80/M、M3.1-Flash 输入 $0.15/M（见 `docs/P0-functional-design.md`），
/// 按 1 USD ≈ 7.2 CNY 折算；输出价按输入的 4 倍估；DeepSeek-Flash 为估价值。
/// 界面固定标「估算 · 以账单为准」，口径与快照日期放 help。
public struct ModelPricing: Equatable, Sendable {
    public static let snapshotDate = "2026-12-28"
    public static let estimateNote = "估算 · 以账单为准"

    /// 每 1M 输入 token 人民币
    public let inputPerMillionCNY: Double
    /// 每 1M 输出 token 人民币
    public let outputPerMillionCNY: Double

    public init(inputPerMillionCNY: Double, outputPerMillionCNY: Double) {
        self.inputPerMillionCNY = inputPerMillionCNY
        self.outputPerMillionCNY = outputPerMillionCNY
    }

    public static let m4 = ModelPricing(inputPerMillionCNY: 5.76, outputPerMillionCNY: 23.04)
    public static let m31Flash = ModelPricing(inputPerMillionCNY: 1.08, outputPerMillionCNY: 4.32)
    public static let deepSeekFlash = ModelPricing(inputPerMillionCNY: 0.50, outputPerMillionCNY: 2.00)

    /// 未知模型按 M4 估（偏保守，不造假低价）。
    public static func snapshot(for model: String) -> ModelPricing {
        switch model {
        case ModelCatalog.m4.requestID: return m4
        case ModelCatalog.m31Flash.requestID: return m31Flash
        case ModelCatalog.deepSeekFlash.requestID: return deepSeekFlash
        default: return m4
        }
    }

    /// 估算人民币（未舍入）。
    public func estimate(prompt: Int, completion: Int) -> Double {
        let p = Double(max(0, prompt)) * inputPerMillionCNY
        let c = Double(max(0, completion)) * outputPerMillionCNY
        return (p + c) / 1_000_000
    }
}

/// P9.3「今日一页」读模型（纯函数，只读账本事件 + 审批列表 + 花费快照，不调模型、不联网、无写路径）。
///
/// 五块人话内容：
/// 1. 今天主动了几次（`assistant_message.kind ∈ {proactive, brief}`，与主动预算口径一致）；
/// 2. 为什么（同回合 `wake(fire)` 的 `source` → 人话来源；无 wake 时按事件来源 / 提问卡兜底）；
/// 3. 估算花了多少（今日 `assistant_message.usage` × 当前对话模型单价快照 + 生图 `meta.price_cny`）；
/// 4. 动了什么 / 回执在哪（今日有副作用的 `tool_result`：`tool_call.effect != read` 或带回执 / 审批 / blob / 指针）；
/// 5. 可撤哪些（只列能撤的：未决审批、生效中的时间盒、已连接连接器的写 scope）——
///    已发出的邮件 / 已删除的内容不可撤，只留回执。
public struct TrustPage: Equatable, Sendable {
    // MARK: 子结构

    /// 一次主动开口 / 清晨简报
    public struct ProactiveEntry: Equatable, Sendable, Identifiable {
        /// `assistant_message` 事件 seq
        public let id: Int64
        public let timeLabel: String
        /// 「主动开口」/「清晨简报」
        public let kindLabel: String
        /// 触发来源（人话）
        public let reason: String
        /// 说了什么（摘要）
        public let summary: String
    }

    /// 今天的估算花费（token + 按次 CNY）
    public struct Spend: Equatable, Sendable {
        public let promptTokens: Int
        public let completionTokens: Int
        /// token 估算（元，已按分四舍五入）
        public let tokenCNY: Double
        public let imageCount: Int
        /// 生图花费（元，来自 `tool_result.meta.price_cny`）
        public let imageCNY: Double
        /// 其它按次花费（元，来自 `TrustUsage`）
        public let otherCNY: Double
        /// 合计估算（元，已按分四舍五入）
        public let totalCNY: Double
    }

    /// 今天动过的一件有副作用的事
    public struct ActionEntry: Equatable, Sendable, Identifiable {
        /// `tool_result` 事件 seq
        public let id: Int64
        public let timeLabel: String
        /// 人话动作名（写文件 / 跑命令 / 画图 / 发邮件…）
        public let toolLabel: String
        public let summary: String
        public let receiptID: String?
        /// 关联的审批卡 id（未决 / 已决都可能有），可跳回对话层看卡
        public let approvalID: String?
        /// 尚未执行完（待批准 / 待回答）
        public let pending: Bool
    }

    /// 可撤销的未决审批（不包含问询卡 `ask`）
    public struct PendingApproval: Equatable, Sendable, Identifiable {
        public let id: String
        public let timeLabel: String
        public let toolLabel: String
        public let title: String
        public let note: String
    }

    /// 生效中的时间盒授权
    public struct TimeBox: Equatable, Sendable {
        public let remainingMinutes: Int
        /// 到期时刻 HH:mm
        public let untilLabel: String
    }

    /// 已连接连接器的写权限
    public struct ConnectorWrite: Equatable, Sendable, Identifiable {
        /// 连接器 id（`mail` / `calendar`…）
        public let id: String
        public let name: String
        /// 写 scope 的人话标题（「发邮件」「改日程」…）
        public let scopeTitles: [String]
    }

    // MARK: 字段

    /// 本地日期 `yyyy-MM-dd`
    public let day: String
    public let proactiveCount: Int
    public let proactive: [ProactiveEntry]
    /// nil = 今天没有任何用量记录（界面显示空态，不显示 ¥0.00 假数）
    public let spend: Spend?
    public let actions: [ActionEntry]
    public let pendingApprovals: [PendingApproval]
    public let timeBox: TimeBox?
    public let connectorWrites: [ConnectorWrite]
    /// 五块全空（无主动、无花费、无动作、无未决审批、无时间盒、无连接器写权限）
    public let isEmpty: Bool

    /// 不可撤的边界（界面固定脚注）
    public static let irreversibleNote = "已发出的邮件 / 已删除的内容不可撤，只留回执"

    public static let empty = TrustPage(
        day: "", proactiveCount: 0, proactive: [], spend: nil, actions: [],
        pendingApprovals: [], timeBox: nil, connectorWrites: [], isEmpty: true
    )

    // MARK: - 构建（纯函数）

    public static func build(
        events: [LedgerEvent],
        approvals: [ProjectedApproval],
        usage: TrustUsage = .empty,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> TrustPage {
        let today = Timestamp.dayString(from: now, timeZone: timeZone)
        let sorted = events.sorted { $0.seq < $1.seq }
        let todayEvents = sorted.filter { event in
            guard let date = Timestamp.parse(event.ts) else { return false }
            return Timestamp.dayString(from: date, timeZone: timeZone) == today
        }

        // —— 1 / 2：主动了几次 + 为什么
        let wakeFireByTurn = wakeFireEvents(sorted)
        let askAnswerTurns = askAnswerTurns(todayEvents)
        var proactive: [ProactiveEntry] = []
        for event in todayEvents where event.type == .assistantMessage {
            let payload = AssistantMessagePayload(json: event.payload)
            guard payload.kind == "proactive" || payload.kind == "brief" else { continue }
            let reason = reasonText(
                event: event, kind: payload.kind, wake: event.turn.flatMap { wakeFireByTurn[$0] },
                askAnswerTurns: askAnswerTurns
            )
            proactive.append(
                ProactiveEntry(
                    id: event.seq,
                    timeLabel: clockLabel(event.ts, timeZone: timeZone),
                    kindLabel: payload.kind == "brief" ? "清晨简报" : "主动开口",
                    reason: reason,
                    summary: summarized(payload.text, limit: 46)
                )
            )
        }

        // —— 3：估算花了多少
        let pricing = ModelPricing.snapshot(for: chatModel(events: sorted))
        var promptTokens = 0
        var completionTokens = 0
        for event in todayEvents where event.type == .assistantMessage {
            guard let tokens = AssistantMessagePayload(json: event.payload).usage else { continue }
            promptTokens += max(0, tokens.prompt)
            completionTokens += max(0, tokens.completion)
        }
        var imageCNY = 0.0
        var imageCount = 0
        for event in todayEvents where event.type == .toolResult {
            let payload = ToolResultPayload(json: event.payload)
            guard payload.tool == "generate_image", payload.status == .ok,
                  let price = number(payload.meta?["price_cny"]) else { continue }
            imageCNY += price
            imageCount += 1
        }
        let tokenCNY = round2(pricing.estimate(prompt: promptTokens, completion: completionTokens))
        let roundedImageCNY = round2(imageCNY)
        let otherCNY = round2(
            usage.spendCNY.reduce(0.0) { sum, item in
                item.key == "generate_image" ? sum : sum + max(0, item.value)
            }
        )
        let hasTokenUsage = promptTokens > 0 || completionTokens > 0
        let spend: Spend? = (hasTokenUsage || imageCount > 0 || otherCNY > 0)
            ? Spend(
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                tokenCNY: tokenCNY,
                imageCount: imageCount,
                imageCNY: roundedImageCNY,
                otherCNY: otherCNY,
                totalCNY: round2(tokenCNY + roundedImageCNY + otherCNY)
            )
            : nil

        // —— 4：动了什么 / 回执在哪
        let calls = Dictionary(
            todayEvents.filter { $0.type == .toolCall }.map { event -> (String, Effect) in
                let payload = ToolCallPayload(json: event.payload)
                return (payload.callID, payload.effect)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        var actions: [ActionEntry] = []
        for event in todayEvents where event.type == .toolResult {
            let payload = ToolResultPayload(json: event.payload)
            guard payload.status == .ok
                || payload.status == .pendingApproval
                || payload.status == .pendingAnswer
            else { continue }
            let effect = calls[payload.callID]
            let hasArtifacts = payload.receiptID != nil || payload.approval != nil
                || payload.blob != nil || payload.pointer != nil
            let isSideEffect = hasArtifacts
                || (effect.map { $0 != .read }
                    ?? (payload.tool == "connector_call" || payload.tool == "generate_image"))
            guard isSideEffect else { continue }
            let text = payload.summary.isEmpty ? payload.content : payload.summary
            actions.append(
                ActionEntry(
                    id: event.seq,
                    timeLabel: clockLabel(event.ts, timeZone: timeZone),
                    toolLabel: actionLabel(tool: payload.tool),
                    summary: summarized(text, limit: 46),
                    receiptID: payload.receiptID,
                    approvalID: payload.approval,
                    pending: payload.status != .ok
                )
            )
        }

        // —— 5：可撤哪些
        let tsBySeq = Dictionary(sorted.map { ($0.seq, $0.ts) }, uniquingKeysWith: { _, latest in latest })
        var pendingApprovals: [PendingApproval] = []
        for approval in approvals.sorted(by: { $0.requestedSeq < $1.requestedSeq }) {
            guard approval.status == ApprovalStatus.requested.rawValue,
                  approval.tool != "ask" else { continue }
            if let expires = Timestamp.parse(approval.expiresAt), expires <= now { continue }
            let ts = tsBySeq[approval.requestedSeq] ?? approval.expiresAt
            pendingApprovals.append(
                PendingApproval(
                    id: approval.id,
                    timeLabel: clockLabel(ts, timeZone: timeZone),
                    toolLabel: actionLabel(tool: approval.tool),
                    title: approval.preview.title,
                    note: approval.preview.note
                )
            )
        }
        let timeBox = activeTimeBox(events: sorted, now: now, timeZone: timeZone)
        var connectorWrites: [ConnectorWrite] = []
        let states = ConnectorStates.current(events: sorted)
        for id in states.keys.sorted() {
            guard let state = states[id], state.status == .connected,
                  let manifest = ConnectorManifests.manifest(id: id) else { continue }
            let titles = manifest.scopes
                .filter { $0.isWrite && state.hasScope($0.id) }
                .map { shortScopeTitle($0.title) }
            guard !titles.isEmpty else { continue }
            connectorWrites.append(
                ConnectorWrite(id: id, name: manifest.name, scopeTitles: titles)
            )
        }

        let isEmpty = proactive.isEmpty && spend == nil && actions.isEmpty
            && pendingApprovals.isEmpty && timeBox == nil && connectorWrites.isEmpty
        return TrustPage(
            day: today,
            proactiveCount: proactive.count,
            proactive: proactive,
            spend: spend,
            actions: actions,
            pendingApprovals: pendingApprovals,
            timeBox: timeBox,
            connectorWrites: connectorWrites,
            isEmpty: isEmpty
        )
    }

    // MARK: - 私有：来源映射 / 账本折叠

    private static func wakeFireEvents(_ events: [LedgerEvent]) -> [String: WakePayload] {
        var out: [String: WakePayload] = [:]
        for event in events where event.type == .wake {
            guard let turn = event.turn, out[turn] == nil else { continue }
            let payload = WakePayload(json: event.payload)
            if payload.op == "fire" { out[turn] = payload }
        }
        return out
    }

    /// 同一回合里带 `ask_id` 的用户消息（回答之前的提问卡）。
    private static func askAnswerTurns(_ events: [LedgerEvent]) -> Set<String> {
        var turns: Set<String> = []
        for event in events where event.type == .userMessage {
            guard let turn = event.turn else { continue }
            if UserMessagePayload(json: event.payload).askId != nil { turns.insert(turn) }
        }
        return turns
    }

    private static func reasonText(
        event: LedgerEvent, kind: String, wake: WakePayload?, askAnswerTurns: Set<String>
    ) -> String {
        if let wake {
            return reasonLabel(source: wake.source, kind: kind)
        }
        if let turn = event.turn, askAnswerTurns.contains(turn) {
            return "你在回答之前的问题"
        }
        if kind == "brief" { return "清晨简报" }
        switch event.source {
        case .heartbeat: return "心跳：发现有待处理的事"
        case .connector: return "连接器来了新消息"
        case .rhythm: return "清晨简报"
        case .selfScheduled: return "你自己约的定时唤醒"
        case .prospectiveDue: return "承诺到期提醒"
        default: return "自动醒来"
        }
    }

    private static func reasonLabel(source: String?, kind: String) -> String {
        switch source {
        case "self_scheduled": return "你自己约的定时唤醒"
        case "prospective_due": return "承诺到期提醒"
        case "heartbeat": return "心跳：发现有待处理的事"
        case "connector_event": return "连接器来了新消息"
        case "day_rhythm_morning": return "清晨简报"
        case "ask": return "你在回答之前的问题"
        default: return kind == "brief" ? "清晨简报" : "自动醒来"
        }
    }

    /// 当前对话模型（`models` 配置事件最后一条的 `chat` 路由；缺 / 坏回落默认）。
    private static func chatModel(events: [LedgerEvent]) -> String {
        var model = ModelRoutes.defaults.chat.model
        for event in events where event.type == .system {
            let payload = SystemPayload(json: event.payload)
            guard payload.op == "config", payload.key == "models", let value = payload.value,
                  let routes = ModelRoutes(json: value), routes.isValid else { continue }
            model = routes.chat.model
        }
        return model
    }

    private static func activeTimeBox(
        events: [LedgerEvent], now: Date, timeZone: TimeZone
    ) -> TimeBox? {
        var config = AccessConfig()
        for event in events where event.type == .system {
            let payload = SystemPayload(json: event.payload)
            guard payload.op == "config", payload.key == "access", let value = payload.value,
                  let next = AccessConfig(json: value) else { continue }
            config = next
        }
        guard config.isTimeBoxActive(now: now), let expires = config.expiresAt else { return nil }
        let minutes = max(1, Int(ceil(expires.timeIntervalSince(now) / 60)))
        return TimeBox(remainingMinutes: minutes, untilLabel: clockLabel(expires, timeZone: timeZone))
    }

    // MARK: - 私有：人话 / 格式化

    /// scope 标题的短句：去掉「（…）」补充说明，留前面能一眼看懂的短语（「代你发邮件」）。
    private static func shortScopeTitle(_ title: String) -> String {
        if let cut = title.firstIndex(where: { $0 == "（" || $0 == "(" }) {
            let head = String(title[..<cut]).trimmingCharacters(in: .whitespaces)
            if !head.isEmpty { return head }
        }
        return title
    }

    private static func actionLabel(tool: String) -> String {
        switch tool {
        case "write": return "写文件"
        case "edit": return "改文件"
        case "trash": return "移进废纸篓"
        case "shell_run": return "跑命令"
        case "job": return "后台任务"
        case "generate_image": return "画图"
        case "connector_call": return "连接器操作"
        case "wake_schedule": return "约了唤醒"
        case "prospective_add": return "记下承诺"
        case "relationship_propose": return "记下关系"
        case "user_model_propose": return "记下认识"
        case "style_note", "procedural_learn": return "记下习惯"
        case "question_ask": return "向你提问"
        case "work_delegate": return "派了工作"
        case "work_merge": return "合并工作"
        case "work_discard": return "丢弃工作"
        case "work_stop": return "停掉工作"
        case "work_resume": return "续跑工作"
        case "work_message": return "给工作留言"
        default: return "做了件事"
        }
    }

    private static func number(_ value: JSONValue?) -> Double? {
        switch value {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }

    private static func summarized(_ text: String, limit: Int) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if collapsed.count <= limit { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    private static func clockLabel(_ ts: String, timeZone: TimeZone) -> String {
        if let date = Timestamp.parse(ts) {
            return clockLabel(date, timeZone: timeZone)
        }
        return TimeText.hhmm(fromISO: ts)
    }

    private static func clockLabel(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
