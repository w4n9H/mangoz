import Foundation

/// 证据 / 提案 / 冻结门错误（`ToolExecutor` 映射为 tool_result errorKind，见 P6 §5.2）。
public enum GrowthGateError: Error, Equatable, Sendable {
    case noEvidence
    case evidenceNotFound(Int64)
    case evidenceIsOwnWords(Int64)
    case invalidArgs(String)
    case frozen
    case budgetExhausted
    case notProposed
    case alreadyDecided(String)
}

/// 统一证据门 / 提案校验 / 冻结门 / 自动修订周预算（纯函数，读账本事件）。
public enum GrowthGate {
    /// 7 个修订工具（与 `ToolRegistry` 自我修订组一致；`growth_freeze` 已砍，冻结走设置开关）。
    public static let revisionToolNames: [String] = [
        "style_note", "procedural_learn", "question_ask",
        "prospective_add", "relationship_propose", "user_model_propose",
        "memory_merge",
    ]
    /// 会写 `growth(propose)` 的 7 个工具（不含 `growth_freeze`；`question_ask` 另走问询卡不落提案）。
    public static let proposalToolNames: [String] = [
        "style_note", "procedural_learn", "question_ask",
        "prospective_add", "relationship_propose", "user_model_propose",
        "memory_merge",
    ]
    /// 需确认卡的 4 个修订工具。
    public static let confirmToolNames: [String] = [
        "prospective_add", "relationship_propose", "user_model_propose", "memory_merge",
    ]
    /// 自动修订周预算计数的工具（`style_note` + `procedural_learn` 合计）。
    public static let autoRevisionToolNames: [String] = ["style_note", "procedural_learn"]
    /// 自动修订周预算上限：3 条 / ISO 周。
    public static let autoRevisionWeeklyLimit = 3
    /// 可用作证据的事件类型：原始来源 / 用户主权 / 工具回执。
    public static let evidenceAllowedTypes: Set<EventType> = [
        .userMessage, .toolResult, .correction, .approval, .prospect, .wake, .forget,
    ]

    // MARK: - 证据

    /// ≥1 条；每条 seq 必须存在于账本；不能是她自己的话（`assistant_message` / `tool_call`）
    /// 或派生 / 管理事件（`growth` / `episode` / `nightly` / `decision` / `context_snapshot` / `system`）。
    public static func validateEvidence(_ seqs: [Int64], events: [LedgerEvent]) -> GrowthGateError? {
        guard !seqs.isEmpty else { return .noEvidence }
        var bySeq: [Int64: LedgerEvent] = [:]
        bySeq.reserveCapacity(events.count)
        for event in events { bySeq[event.seq] = event }
        for seq in seqs {
            guard let event = bySeq[seq] else { return .evidenceNotFound(seq) }
            if !evidenceAllowedTypes.contains(event.type) {
                return .evidenceIsOwnWords(seq)
            }
        }
        return nil
    }

    // MARK: - 提案校验

    /// `style_note` 的 `conf`：缺省 `observed`；非法值 nil。
    public static func styleConf(args: JSONValue) -> String? {
        guard let raw = args["conf"] else { return "observed" }
        guard let value = raw.stringValue, value == "observed" || value == "explicit" else { return nil }
        return value
    }

    /// `user_model_propose` 的 `origin`：缺省 `user_said`；非法值 nil。
    public static func userModelOrigin(args: JSONValue) -> String? {
        guard let raw = args["origin"] else { return "user_said" }
        guard let value = raw.stringValue, value == "user_said" || value == "inference" else { return nil }
        return value
    }

    /// 工具 ∈ 7 个可提案工具（不含 `growth_freeze`）；args 非空对象；证据过门；
    /// `style_note` 另守「单次对话不生效」（observed 需 ≥2 条不同 `user_message` seq）；
    /// `user_model_propose` 只认 `origin ∈ {user_said, inference}`；
    /// `memory_merge` 守 `ids`（1–20 条互不重复的 `f_…`）+ 非空 `topic` / `statement`。
    public static func validateProposal(
        tool: String, args: JSONValue, evidence: [Int64], events: [LedgerEvent]
    ) -> GrowthGateError? {
        guard proposalToolNames.contains(tool) else {
            return .invalidArgs("不是可提案的修订工具：\(tool)")
        }
        guard let object = args.objectValue, !object.isEmpty else {
            return .invalidArgs("参数不能为空")
        }
        if let error = validateEvidence(evidence, events: events) { return error }

        switch tool {
        case "style_note":
            guard let conf = styleConf(args: args) else {
                return .invalidArgs("conf 只能是 observed 或 explicit")
            }
            if conf == "observed" {
                var userSeqs: Set<Int64> = []
                let allowed = Dictionary(uniqueKeysWithValues: events.map { ($0.seq, $0.type) })
                for seq in evidence where allowed[seq] == .userMessage {
                    userSeqs.insert(seq)
                }
                guard userSeqs.count >= 2 else {
                    return .invalidArgs("单次对话不生效：再观察一次，或等你明说")
                }
            }
        case "user_model_propose":
            guard userModelOrigin(args: args) != nil else {
                return .invalidArgs("origin 只能是 user_said 或 inference")
            }
        case "memory_merge":
            let ids = (args["ids"]?.arrayValue ?? []).compactMap(\.stringValue)
            guard (1...20).contains(ids.count), Set(ids).count == ids.count,
                  ids.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                return .invalidArgs("ids 需要 1–20 条互不重复的事实 id（如 f_12）")
            }
            guard !args.string("topic").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .invalidArgs("topic 不能为空")
            }
            guard !args.string("statement").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .invalidArgs("statement 不能为空")
            }
        default:
            break
        }
        return nil
    }

    // MARK: - 冻结门

    /// 冻结时 7 个修订工具一律 `frozen`（解冻在设置「成长」页开关，不走工具）。
    public static func freezeError(
        events: [LedgerEvent], tool: String, args: JSONValue
    ) -> GrowthGateError? {
        guard RevisionState.isFrozen(events: events) else { return nil }
        return .frozen
    }

    // MARK: - 自动修订周预算

    /// 当前 ISO 周内 `growth(apply, tool ∈ {style_note, procedural_learn})` 条数。
    public static func autoRevisionUsedThisWeek(
        events: [LedgerEvent], now: Date, timeZone: TimeZone = .current
    ) -> Int {
        let window = ISOWeek.window(containing: now, timeZone: timeZone)
        var count = 0
        for event in events where event.type == .growth {
            guard let ts = Timestamp.parse(event.ts), ts >= window.start, ts < window.end else { continue }
            let payload = GrowthPayload(json: event.payload)
            if payload.op == "apply", autoRevisionToolNames.contains(payload.tool) {
                count += 1
            }
        }
        return count
    }

    /// `autoRevisionUsedThisWeek >= 3` → 第 4 条起超预算。
    public static func autoRevisionOverBudget(
        events: [LedgerEvent], now: Date, timeZone: TimeZone = .current
    ) -> Bool {
        autoRevisionUsedThisWeek(events: events, now: now, timeZone: timeZone) >= autoRevisionWeeklyLimit
    }

    // MARK: - 提案 ID

    /// 工具路径的提案 ID：`gp_<callSeq>`（`callSeq` = 首次 `tool_call` 的 seq）；夜间仍 `gp_<entityID>`。
    public static func proposalID(callSeq: Int64) -> String {
        "gp_\(callSeq)"
    }
}
