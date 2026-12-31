import Foundation

/// 醒来注入里的「接下来已约的自唤醒」一行（P11 §5.4；纯数据，由调度器现读投影填入）。
public struct UpcomingWake: Equatable, Sendable {
    public let id: String
    public let timeLabel: String
    public let ownerKind: WakeOwnerKind
    public let ownerRef: String
    public let ownerText: String?
    public let because: String
    public let dueAt: Date

    public init(
        id: String,
        timeLabel: String,
        ownerKind: WakeOwnerKind = .prospect,
        ownerRef: String = "",
        ownerText: String? = nil,
        because: String = "",
        dueAt: Date
    ) {
        self.id = id
        self.timeLabel = timeLabel
        self.ownerKind = ownerKind
        self.ownerRef = ownerRef
        self.ownerText = ownerText
        self.because = because
        self.dueAt = dueAt
    }
}

/// 醒来回合的每轮层注入（P4 §9.1）：并入 `current` 块，不改稳定层与七块名。
/// `user_message` 回合为 nil，上下文字节与 P3 完全一致。
public struct WakeInjection: Equatable, Sendable {
    public let path: WakePath
    public let wakeID: String?
    /// 触发源账本 seq：`self_scheduled` → `wake(schedule)` 事件 seq；`prospective_due` → 前瞻创建 seq。
    public let originSeq: Int64?
    /// 本次 `wake(fire)` 事件 seq（快照 `origin_seq` 用）。
    public let fireSeq: Int64?
    public let because: String
    public let check: String
    /// 门 3 允许的候选证据 seq（如前瞻 `source_seq`）；本轮工具结果 seq 由 runtime 追加。
    public let evidenceSeqs: [Int64]
    /// 静默时段 / `on_ready: quiet`：只读检查，不写 `assistant_message`。
    public let quietOnly: Bool
    /// 其它路径的补充说明（如到期前瞻标题 / connector 标题）。
    public let detail: String
    /// 承诺唤醒的归属前瞻 id（`self_scheduled` / `prospective_due`；写进注入头，模型续约时照着填）。
    public let prospectiveID: String?
    /// P11：归属（`prospect` 缺省 / `self_note`）与触发自记（自记身份 / 内容）。
    public let ownerKind: WakeOwnerKind
    public let selfNoteID: String?
    public let selfNoteKind: String?
    public let selfNoteText: String?
    /// 接下来已约的自唤醒 + 今日各额度用量（渲染「【接下来已约的自唤醒】」/「【今日额度】」）。
    public let upcoming: [UpcomingWake]
    public let selfWakeUsedToday: Int
    /// 今日随口说（share）已用 / 当日额度（按主动档位派生）。
    public let shareUsedToday: Int
    public let shareLimitToday: Int
    /// 今日新建自记数 / 每日新建上限。
    public let selfNoteCreatedToday: Int
    public let selfNoteDailyLimit: Int

    public init(
        path: WakePath,
        wakeID: String? = nil,
        originSeq: Int64? = nil,
        fireSeq: Int64? = nil,
        because: String = "",
        check: String = "",
        evidenceSeqs: [Int64] = [],
        quietOnly: Bool = false,
        detail: String = "",
        prospectiveID: String? = nil,
        ownerKind: WakeOwnerKind = .prospect,
        selfNoteID: String? = nil,
        selfNoteKind: String? = nil,
        selfNoteText: String? = nil,
        upcoming: [UpcomingWake] = [],
        selfWakeUsedToday: Int = 0,
        shareUsedToday: Int = 0,
        shareLimitToday: Int = WakeLimits.shareDailyLimit(
            forProactiveLimit: WakeLimits.proactiveSpeakDailyLimit
        ),
        selfNoteCreatedToday: Int = 0,
        selfNoteDailyLimit: Int = WakeLimits.selfNoteDailyCreateLimit
    ) {
        self.path = path
        self.wakeID = wakeID
        self.originSeq = originSeq
        self.fireSeq = fireSeq
        self.because = because
        self.check = check
        self.evidenceSeqs = evidenceSeqs
        self.quietOnly = quietOnly
        self.detail = detail
        self.prospectiveID = prospectiveID
        self.ownerKind = ownerKind
        self.selfNoteID = selfNoteID
        self.selfNoteKind = selfNoteKind
        self.selfNoteText = selfNoteText
        self.upcoming = upcoming
        self.selfWakeUsedToday = selfWakeUsedToday
        self.shareUsedToday = shareUsedToday
        self.shareLimitToday = shareLimitToday
        self.selfNoteCreatedToday = selfNoteCreatedToday
        self.selfNoteDailyLimit = selfNoteDailyLimit
    }

    /// 注入 `current` 块的三～四行（设计 §6 的醒来模板）；自记 / 已约清单按需追加。
    public var rendered: String {
        var lines: [String] = []
        var head = "【你为什么醒】\(path.rawValue)"
        if ownerKind == .selfNote, let selfNoteID {
            let kindLabel = selfNoteKind.map { " [\($0)]" } ?? ""
            head += " · 自记 \(selfNoteID)\(kindLabel)"
        } else if let prospectiveID, !prospectiveID.isEmpty {
            head += " · 承诺 \(prospectiveID)"
        }
        if let originSeq {
            head += " · 账本 seq \(originSeq)"
        }
        let trimmedBecause = because.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBecause.isEmpty {
            head += "：\(trimmedBecause)"
        }
        lines.append(head)

        let trimmedCheck = check.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCheck.isEmpty {
            lines.append("【这次要做的】check: \(trimmedCheck)")
        } else if !trimmedDetail.isEmpty {
            lines.append("【这次要做的】\(trimmedDetail)")
        } else if ownerKind == .selfNote {
            lines.append("【这次要做的】\(Self.selfNoteTask(selfNoteKind))")
        } else {
            lines.append("【这次要做的】\(Self.defaultTask(path))")
        }
        if ownerKind == .selfNote, let selfNoteText, !selfNoteText.isEmpty {
            let sources = evidenceSeqs.map(String.init).joined(separator: ",")
            lines.append("【来自你的自记】\(selfNoteText)（由头 seq \(sources)）")
        }
        lines.append("【约束】\(constraint)")
        lines.append(quietOnly
            ? "【门禁】静默时段只读检查，不写消息"
            : "【门禁】可开口；有结果且说得出处才说")
        lines.append(quotaLine)
        if !upcoming.isEmpty {
            lines.append(upcomingBlock)
        }
        return lines.joined(separator: "\n")
    }

    /// 今日额度一行（无论有没有已约自唤醒都渲染）。
    public var quotaLine: String {
        "【今日额度】自唤醒 \(selfWakeUsedToday) / \(WakeLimits.selfWakeDailyLimit)"
            + " · 随口说 \(shareUsedToday) / \(shareLimitToday)"
            + " · 自记新记 \(selfNoteCreatedToday) / \(selfNoteDailyLimit)"
    }

    /// 接下来已约的自唤醒（无则空串）。
    public var upcomingBlock: String {
        guard !upcoming.isEmpty else { return "" }
        var lines = [
            "【接下来已约的自唤醒】（用 wake_manage 可改/可取消）"
        ]
        for item in upcoming {
            let owner = item.ownerKind == .selfNote ? "自记" : "承诺"
            var line = "- \(item.id)  \(item.timeLabel) \(owner) \(item.ownerRef)"
            if let text = item.ownerText, !text.isEmpty {
                line += "「\(Self.truncate(text, limit: 30))」"
            }
            if !item.because.isEmpty {
                line += "· 因为\(Self.truncate(item.because, limit: 40))"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private var constraint: String {
        if ownerKind == .selfNote {
            if selfNoteKind == "look" {
                return "只读检查（read / web_search / web_fetch）；真查到值得说的才说，带链接或出处；查不到就 silent 或再约；不写工作区；自记是你自己的，不用向用户提起"
            }
            return "只读检查；有由头才说（用自记的出处）；像随口说一句，不写汇报、不列点、不编；不想说/没意思就 silent；觉得后面约得太频繁可用 wake_manage 取消；自记是你自己的，不用向用户提起"
        }
        if path == .selfScheduled, let prospectiveID, !prospectiveID.isEmpty {
            return Self.selfScheduledConstraint(prospectiveID: prospectiveID)
        }
        return Self.constraint(path)
    }

    /// 承诺唤醒的约束：直接写出当前承诺 id（2026-12-31：不再让模型自己猜）。
    private static func selfScheduledConstraint(prospectiveID: String) -> String {
        "只读检查；有结果才说；没结果且还要追，就再次调用 wake_schedule 沿用本次承诺（prospective_id=\(prospectiveID)，省略也默认沿用）"
    }

    private static func selfNoteTask(_ kind: String?) -> String {
        if kind == "look" {
            return "按自记内容去查（只读）；查到有结论才说，说不出就 silent 或再约"
        }
        return "按自记的内容看要不要说；说出处；不想说就 silent"
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        if text.count <= limit { return text }
        return String(text.prefix(limit)) + "…"
    }

    private static func defaultTask(_ path: WakePath) -> String {
        switch path {
        case .userMessage: "按你刚说的话办事"
        case .connectorEvent: "看这条连接器事件相不相关"
        case .prospectiveDue: "把到期的事摆出来，确认该不该提醒"
        case .selfScheduled: "按约好的 check 看一次"
        case .heartbeat: "轻巡查：到期前瞻 / 未交付事件 / 说好今天问的"
        case .dayRhythmMorning: "汇总今天：到期承诺、昨夜提案、待你确认的卡"
        case .dayRhythmNight: "夜间整理（不开口）"
        }
    }

    private static func constraint(_ path: WakePath) -> String {
        switch path {
        case .selfScheduled:
            "只读检查；有结果才说；没结果且还要追，就再次调用 wake_schedule（同一 prospective_id）"
        case .dayRhythmNight:
            "只读 / 整理；永远不写 assistant_message"
        case .userMessage:
            "正常回复；说得出处"
        default:
            "只读检查；有结果才说；说不出一处就沉默"
        }
    }
}

/// 醒来回合请求（`AgentRuntime.runWake`，P4.5）。
public struct WakeRunRequest: Equatable, Sendable {
    public let turn: String
    public let wakeID: String
    /// 本次 `wake(fire)` 事件 seq。
    public let wakeSeq: Int64
    /// 主动消息 kind：`proactive` / `brief`（仅 speak 时写）。
    public let kind: String
    public let channel: String
    public let injection: WakeInjection
    /// P7.5 影子周（W2）：跑完整回合生成候选，但不写 `assistant_message`（候选由调度器落 `shadow`）。
    public let shadow: Bool

    public init(
        turn: String,
        wakeID: String,
        wakeSeq: Int64,
        kind: String = "proactive",
        channel: String = "wake",
        injection: WakeInjection,
        shadow: Bool = false
    ) {
        self.turn = turn
        self.wakeID = wakeID
        self.wakeSeq = wakeSeq
        self.kind = kind
        self.channel = channel
        self.injection = injection
        self.shadow = shadow
    }
}

/// 醒来回合结果（P4.5）：`speak` 时已写 `assistant_message`；`quiet` 时只带结果文本。
public struct WakeRunOutcome: Equatable, Sendable {
    public let turn: String
    public let snapshotSeq: Int64
    public let ctxHash: String
    public let reply: String?
    public let assistantSeq: Int64?
    public let kind: String?
    public let resultText: String?
    public let evidenceSeqs: [Int64]
    public let toolSeqs: [Int64]
    public let usage: TokenUsage
    public let pendingApprovalID: String?
    /// 门 3 未过（未写 `assistant_message`，已写 `decision(gate:"evidence", passed:false)`）。
    public let evidenceRejected: Bool
    public let decisionSeq: Int64?
    /// P11.2：本回合依据的自记（非自记回合为 nil）。
    public let selfNoteID: String?

    public init(
        turn: String,
        snapshotSeq: Int64,
        ctxHash: String,
        reply: String? = nil,
        assistantSeq: Int64? = nil,
        kind: String? = nil,
        resultText: String? = nil,
        evidenceSeqs: [Int64] = [],
        toolSeqs: [Int64] = [],
        usage: TokenUsage = TokenUsage(),
        pendingApprovalID: String? = nil,
        evidenceRejected: Bool = false,
        decisionSeq: Int64? = nil,
        selfNoteID: String? = nil
    ) {
        self.turn = turn
        self.snapshotSeq = snapshotSeq
        self.ctxHash = ctxHash
        self.reply = reply
        self.assistantSeq = assistantSeq
        self.kind = kind
        self.resultText = resultText
        self.evidenceSeqs = evidenceSeqs
        self.toolSeqs = toolSeqs
        self.usage = usage
        self.pendingApprovalID = pendingApprovalID
        self.evidenceRejected = evidenceRejected
        self.decisionSeq = decisionSeq
        self.selfNoteID = selfNoteID
    }
}

/// 调度器调起醒来回合的窄口（`AgentRuntime` 实现；测试可注入假实现）。
public protocol WakeRunning: Sendable {
    func runWake(_ request: WakeRunRequest) async throws -> WakeRunOutcome
    /// 用户插话抢占（P4.5）：取消正在跑的醒来回合（尚未写后果的取消，已写后果的收尾）。
    func cancelWake() async
}

public extension WakeRunning {
    func cancelWake() async {}
}
