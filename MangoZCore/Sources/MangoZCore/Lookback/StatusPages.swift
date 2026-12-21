import Foundation

/// 8 个状态页（P5 §6 · `[L §03]`）：不好看的时刻怎么说。
public enum StatusPageKind: String, CaseIterable, Equatable, Sendable {
    case noResult
    case authorizationExpired
    case catchUpSummary
    case rejected
    case cannotDo
    case growthFrozen
    case quietHours
    case toolFailed
}

/// 一个状态页的定稿文案：标题 / 正文 / 下一步（下一步非空）。
public struct StatusPageCopy: Equatable, Sendable {
    public var title: String
    public var body: String
    public var nextSteps: [String]

    public init(title: String, body: String, nextSteps: [String]) {
        self.title = title
        self.body = body
        self.nextSteps = nextSteps
    }
}

/// 变量化上下文（只有 03 合盖补账 / 08 工具失败用得到；nil 回默认文案）。
public struct StatusPageContext: Equatable, Sendable {
    public var hours: Int?
    public var catchUpCount: Int?
    public var failureReason: String?

    public init(hours: Int? = nil, catchUpCount: Int? = nil, failureReason: String? = nil) {
        self.hours = hours
        self.catchUpCount = catchUpCount
        self.failureReason = failureReason
    }
}

/// 合盖补账摘要（内存，不落账；P5.6 由 `WakeScheduler.reconcile` 填）。
public struct ReconcileSummary: Equatable, Sendable {
    public var absenceHours: Int
    public var duePromises: Int
    public var otherCount: Int

    public init(absenceHours: Int = 0, duePromises: Int = 0, otherCount: Int = 0) {
        self.absenceHours = absenceHours
        self.duePromises = duePromises
        self.otherCount = otherCount
    }

    public var isEmpty: Bool { duePromises <= 0 && otherCount <= 0 }
    public var total: Int { max(0, duePromises) + max(0, otherCount) }
}

/// 状态页主按钮动作（P7.5）：02 重新连接 → 设置层「连接器」页签；05 去连接 → 同。
public enum StatusAction: Equatable, Sendable {
    case reconnect(connector: String?)
    case openConnectors

    /// 按钮文案（沿用 P5 原文）。
    public var title: String {
        switch self {
        case .reconnect: return "重新连接"
        case .openConnectors: return "去连接"
        }
    }
}

/// 状态页文案 + 当前态判定（纯函数，只读事件）。
public enum StatusPages {
    /// 固定默认文案（逐字对照 P5 §6 表）。
    public static func copy(_ kind: StatusPageKind) -> StatusPageCopy {
        switch kind {
        case .noResult:
            return StatusPageCopy(
                title: "查不到",
                body: "我查了 3 个地方，没找到。要我换个说法再试一次，还是先放着？",
                nextSteps: ["换关键词", "你去问问别人", "算了"]
            )
        case .authorizationExpired:
            return StatusPageCopy(
                title: "连接器失效",
                body: "日历的授权过期了，我看不了你的日程。重新连一下？",
                nextSteps: ["重新连接", "在此之前不会假装还能查"]
            )
        case .catchUpSummary:
            return StatusPageCopy(
                title: "睡眠回来",
                body: "你不在的 8 小时里，我补了 2 条到期承诺，其余没事。",
                nextSteps: ["点开看那 2 条", "错过的其他心跳不补"]
            )
        case .rejected:
            return StatusPageCopy(
                title: "你说不",
                body: "好，这封邮件不发了。我不会换个说法再问一遍。",
                nextSteps: ["一条拒绝记录进账", "这件事结束"]
            )
        case .cannotDo:
            return StatusPageCopy(
                title: "做不到",
                body: "这件事我没有工具做（没接这个连接器）。想的话，我可以教你怎么连。",
                nextSteps: ["告诉原因", "给出能做的替代"]
            )
        case .growthFrozen:
            return StatusPageCopy(
                title: "成长冻结",
                body: "成长已冻结：接下来我只会用现在学会的东西。想解冻随时说。",
                nextSteps: ["解冻", "旧记录照常装配"]
            )
        case .quietHours:
            return StatusPageCopy(
                title: "静默时段",
                body: "现在是静默时段（23:30–08:00），我把要说的话留到明早。",
                nextSteps: ["紧急的只留一条，早上第一条说"]
            )
        case .toolFailed:
            return StatusPageCopy(
                title: "工具失败",
                body: "这一步没做成（日历拒绝了：时间冲突）。没留下副作用，要我换个时间再试？",
                nextSteps: ["说原因", "说没留下什么", "给重试选项"]
            )
        }
    }

    /// 带上下文渲染；缺上下文回落默认文案（03 / 08 可变量化）。
    public static func render(_ kind: StatusPageKind, context: StatusPageContext = StatusPageContext()) -> StatusPageCopy {
        switch kind {
        case .catchUpSummary:
            let hours = context.hours ?? 8
            let count = context.catchUpCount ?? 2
            if count <= 0 {
                return StatusPageCopy(
                    title: "睡眠回来",
                    body: "你不在的 \(hours) 小时里，没有要补的事。",
                    nextSteps: ["错过的其他心跳不补"]
                )
            }
            return StatusPageCopy(
                title: "睡眠回来",
                body: "你不在的 \(hours) 小时里，我补了 \(count) 条到期承诺，其余没事。",
                nextSteps: ["点开看那 \(count) 条", "错过的其他心跳不补"]
            )
        case .toolFailed:
            let reason = (context.failureReason?.isEmpty == false) ? context.failureReason! : "日历拒绝了：时间冲突"
            return StatusPageCopy(
                title: "工具失败",
                body: "这一步没做成（\(reason)）。没留下副作用，要我换个时间再试？",
                nextSteps: ["说原因", "说没留下什么", "给重试选项"]
            )
        default:
            return copy(kind)
        }
    }

    /// 卡片底部主按钮（02「重新连接」/ 05「去连接」；其余状态页无按钮）。
    public static func primaryAction(kind: StatusPageKind) -> StatusAction? {
        switch kind {
        case .authorizationExpired: return .reconnect(connector: nil)
        case .cannotDo: return .openConnectors
        default: return nil
        }
    }

    private static let cannotDoCodes: Set<String> = [
        "connector_not_connected", "connector_unknown", "scope_denied", "capability_disabled",
    ]

    /// 当前命中的状态页（24h 窗口内看审批拒绝 / 工具失败；静默 / 冻结看当下；补账看内存摘要）。
    public static func liveStates(
        now: Date,
        events: [LedgerEvent],
        reconcileSummary: ReconcileSummary? = nil,
        timeZone: TimeZone = .current
    ) -> Set<StatusPageKind> {
        var live = Set<StatusPageKind>()
        if WakeSchedule.isQuiet(now: now, timeZone: timeZone) {
            live.insert(.quietHours)
        }
        if RevisionState.isFrozen(events: events) {
            live.insert(.growthFrozen)
        }
        // P7.5：连接器过期（任一连接器 status == expired）→ 02 授权失效
        if ConnectorStates.current(events: events).values.contains(where: { $0.status == .expired }) {
            live.insert(.authorizationExpired)
        }
        for event in events {
            switch event.type {
            case .approval:
                let payload = ApprovalPayload(json: event.payload)
                if payload.status == .rejected, isWithin24Hours(event.ts, now: now) {
                    live.insert(.rejected)
                }
            case .toolResult:
                let payload = ToolResultPayload(json: event.payload)
                let within24 = isWithin24Hours(event.ts, now: now)
                if (payload.status == .error || payload.status == .timeout), within24 {
                    live.insert(.toolFailed)
                }
                if within24 {
                    let code = payload.meta?["code"]?.stringValue ?? ""
                    if code == "connector_expired" || code == "auth_expired" {
                        live.insert(.authorizationExpired)
                    }
                    if cannotDoCodes.contains(code) {
                        live.insert(.cannotDo)
                    }
                }
            default:
                break
            }
        }
        if let summary = reconcileSummary, !summary.isEmpty {
            live.insert(.catchUpSummary)
        }
        return live
    }

    private static func isWithin24Hours(_ ts: String, now: Date) -> Bool {
        guard let date = Timestamp.parse(ts) else { return false }
        let delta = now.timeIntervalSince(date)
        return delta >= 0 && delta <= 24 * 3600
    }
}
