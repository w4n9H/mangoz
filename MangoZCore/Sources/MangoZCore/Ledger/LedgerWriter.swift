import Foundation
import MangoZKit

/// 唯一写入口（actor，一次只进一条）。
///
/// 取号规矩（技术方案① §05）：启动从最后一卷的合法尾行读 `max(seq)`，之后 `nextSeq += 1`；
/// **不按行数推**。写盘成功（`EventLog.appendLine` 返回）才推进 `nextSeq`。
public actor LedgerWriter {
    private let log: EventLog
    private let clock: Clock
    private let idGen: IDGen
    private var nextSeq: Int64

    public init(
        log: EventLog,
        clock: Clock = SystemClock(),
        idGen: IDGen = IDGen()
    ) {
        self.log = log
        self.clock = clock
        self.idGen = idGen
        let last = (try? LedgerReader(log: log).lastSeq()) ?? nil
        self.nextSeq = (last ?? 0) + 1
    }

    /// 下一条将要用的 seq（测试 / 诊断用）。
    public var nextSequence: Int64 { nextSeq }

    public var lastSequence: Int64 { nextSeq - 1 }

    public func newTurnID() -> String {
        idGen.turnID()
    }

    @discardableResult
    public func append(
        type: EventType,
        source: EventSource,
        turn: String? = nil,
        originSeq: Int64? = nil,
        payload: JSONValue
    ) throws -> LedgerEvent {
        let event = LedgerEvent(
            seq: nextSeq,
            ts: Timestamp.string(from: clock.now()),
            turn: turn,
            type: type,
            source: source,
            originSeq: originSeq,
            payload: payload
        )
        let line = try LedgerCodec.encodeLine(event)
        _ = try log.appendLine(line)
        nextSeq += 1
        return event
    }

    // MARK: P1 四类事件的便捷入口

    @discardableResult
    public func appendSystem(op: String, detail: String = "") throws -> LedgerEvent {
        try append(type: .system, source: .system, payload: SystemPayload(op: op, detail: detail).json)
    }

    /// P2b：配置变更事件 `system(op:"config", key:…, value:…)`（旧行不动，追加一行）。
    @discardableResult
    public func appendSystemConfig(key: String, value: JSONValue) throws -> LedgerEvent {
        try append(
            type: .system, source: .system,
            payload: SystemPayload(op: "config", detail: "", key: key, value: value).json
        )
    }

    @discardableResult
    public func appendUserMessage(
        text: String,
        channel: String,
        turn: String,
        blob: BlobRef? = nil,
        askId: String? = nil
    ) throws -> LedgerEvent {
        try append(
            type: .userMessage,
            source: .user,
            turn: turn,
            payload: UserMessagePayload(text: text, channel: channel, blob: blob, askId: askId).json
        )
    }

    // MARK: P3 tool / approval 事件

    @discardableResult
    public func appendToolCall(
        callID: String,
        tool: String,
        args: JSONValue,
        effect: Effect,
        gate: GatePolicy,
        turn: String? = nil,
        originSeq: Int64? = nil
    ) throws -> LedgerEvent {
        try append(
            type: .toolCall, source: .tool, turn: turn, originSeq: originSeq,
            payload: ToolCallPayload(
                callID: callID, tool: tool, args: args, effect: effect, gate: gate
            ).json
        )
    }

    @discardableResult
    public func appendToolResult(
        _ payload: ToolResultPayload,
        turn: String? = nil,
        originSeq: Int64? = nil
    ) throws -> LedgerEvent {
        try append(
            type: .toolResult, source: .tool, turn: turn, originSeq: originSeq,
            payload: payload.json
        )
    }

    @discardableResult
    public func appendApproval(
        _ payload: ApprovalPayload,
        turn: String? = nil,
        originSeq: Int64? = nil
    ) throws -> LedgerEvent {
        try append(
            type: .approval, source: .tool, turn: turn, originSeq: originSeq,
            payload: payload.json
        )
    }

    @discardableResult
    public func appendContextSnapshot(
        hash: String,
        systemVersion: String,
        blocks: [ContextSnapshotPayload.Block],
        turn: String,
        originSeq: Int64? = nil
    ) throws -> LedgerEvent {
        try append(
            type: .contextSnapshot,
            source: .system,
            turn: turn,
            originSeq: originSeq,
            payload: ContextSnapshotPayload(hash: hash, systemVersion: systemVersion, blocks: blocks).json
        )
    }

    @discardableResult
    public func appendAssistantMessage(
        text: String,
        ctxHash: String,
        usage: TokenUsage?,
        turn: String,
        originSeq: Int64? = nil,
        kind: String = "chat",
        grounding: JSONValue = .null,
        thinkingCount: Int? = nil,
        latencyMs: Int? = nil
    ) throws -> LedgerEvent {
        try append(
            type: .assistantMessage,
            source: .assistant,
            turn: turn,
            originSeq: originSeq,
            payload: AssistantMessagePayload(
                text: text, kind: kind, ctxHash: ctxHash, usage: usage,
                grounding: grounding, thinkingCount: thinkingCount, latencyMs: latencyMs
            ).json
        )
    }

    // MARK: P2 六类事件（P2 §5）

    @discardableResult
    public func appendEpisode(
        id: String,
        day: String,
        title: String,
        body: String,
        fromSeq: Int64,
        toSeq: Int64
    ) throws -> LedgerEvent {
        try append(
            type: .episode,
            source: .nightly,
            payload: EpisodePayload(
                id: id, day: day, title: title, body: body, fromSeq: fromSeq, toSeq: toSeq
            ).json
        )
    }

    @discardableResult
    public func appendNightly(_ payload: NightlyPayload) throws -> LedgerEvent {
        try append(type: .nightly, source: .nightly, payload: payload.json)
    }

    @discardableResult
    public func appendGrowth(
        op: String,
        tool: String = "",
        proposalID: String = "",
        args: JSONValue = .object([:]),
        evidence: [Int64] = [],
        reason: String? = nil,
        source: EventSource = .nightly
    ) throws -> LedgerEvent {
        try append(
            type: .growth,
            source: source,
            payload: GrowthPayload(
                op: op, tool: tool, proposalID: proposalID, args: args,
                evidence: evidence, reason: reason
            ).json
        )
    }

    // MARK: P6 onboarding / 漂移探针

    /// 写一条 `system(op:"onboarding", key:"answers", value:<OnboardingAnswers JSON>)`，来源 `.onboarding`。
    @discardableResult
    public func appendOnboarding(_ answers: OnboardingAnswers) throws -> LedgerEvent {
        try append(
            type: .system, source: .onboarding,
            payload: SystemPayload(
                op: "onboarding", detail: "", key: "answers", value: answers.json
            ).json
        )
    }

    /// 写一条 `system(op:"drift", key:"probe", value:<DriftProbeReport JSON>)`，来源 `.system`。
    @discardableResult
    public func appendDriftReport(_ report: DriftProbeReport) throws -> LedgerEvent {
        try append(
            type: .system, source: .system,
            payload: SystemPayload(
                op: "drift", detail: "", key: "probe", value: report.json
            ).json
        )
    }

    /// P7.3：连接器状态事件 `system(op:"connector", key:<op>, value:)`（source 默认 system）。
    @discardableResult
    public func appendConnector(
        op: String,
        connector: String,
        value: JSONValue,
        source: EventSource = .system
    ) throws -> LedgerEvent {
        var object = value.objectValue ?? [:]
        if object["connector"] == nil { object["connector"] = .string(connector) }
        return try append(
            type: .system, source: source,
            payload: SystemPayload(op: "connector", detail: "", key: op, value: .object(object)).json
        )
    }

    /// P7.3：评估事件 `system(op:"eval", key:<scorecard|profile|policy|feedback|redline|shadow>, value:)`。
    @discardableResult
    public func appendEval(
        key: String,
        value: JSONValue,
        source: EventSource = .system
    ) throws -> LedgerEvent {
        try append(
            type: .system, source: source,
            payload: SystemPayload(op: "eval", detail: "", key: key, value: value).json
        )
    }

    /// P8：工作台事件 `system(op:"work", key:<task|config|seen>, value:)`（schema 仍 v4）。
    @discardableResult
    public func appendWork(
        key: String,
        value: JSONValue,
        source: EventSource = .system
    ) throws -> LedgerEvent {
        try append(
            type: .system, source: source,
            payload: SystemPayload(op: "work", detail: "", key: key, value: value).json
        )
    }

    @discardableResult
    public func appendProspect(
        op: String,
        id: String,
        kind: String? = nil,
        title: String? = nil,
        dueAt: String? = nil,
        expireAt: String? = nil,
        note: String? = nil,
        source: EventSource = .nightly
    ) throws -> LedgerEvent {
        try append(
            type: .prospect,
            source: source,
            payload: ProspectPayload(
                op: op, id: id, kind: kind, title: title,
                dueAt: dueAt, expireAt: expireAt, note: note
            ).json
        )
    }

    // MARK: P11 自记事件

    @discardableResult
    public func appendSelfNote(
        op: String,
        id: String,
        kind: String? = nil,
        text: String? = nil,
        sourceSeqs: [Int64] = [],
        expireAt: String? = nil,
        reason: String? = nil,
        source: EventSource = .assistant,
        turn: String? = nil,
        originSeq: Int64? = nil
    ) throws -> LedgerEvent {
        try append(
            type: .selfNote, source: source, turn: turn, originSeq: originSeq,
            payload: SelfNotePayload(
                op: op, id: id, kind: kind, text: text,
                sourceSeqs: sourceSeqs, expireAt: expireAt, reason: reason
            ).json
        )
    }

    // MARK: P4 wake / decision 事件

    @discardableResult
    public func appendWake(
        _ payload: WakePayload,
        source: EventSource = .assistant,
        turn: String? = nil,
        originSeq: Int64? = nil
    ) throws -> LedgerEvent {
        try append(
            type: .wake, source: source, turn: turn, originSeq: originSeq,
            payload: payload.json
        )
    }

    @discardableResult
    public func appendDecision(
        _ payload: DecisionPayload,
        source: EventSource = .assistant,
        turn: String? = nil,
        originSeq: Int64? = nil
    ) throws -> LedgerEvent {
        try append(
            type: .decision, source: source, turn: turn, originSeq: originSeq,
            payload: payload.json
        )
    }

    @discardableResult
    public func appendForget(op: String, ids: [String], source: EventSource = .user) throws -> LedgerEvent {
        try append(type: .forget, source: source, payload: ForgetPayload(op: op, ids: ids).json)
    }

    @discardableResult
    public func appendCorrection(
        targetID: String? = nil,
        about: String? = nil,
        topic: String? = nil,
        statement: String,
        sourceSeq: Int64,
        origin: String? = nil,
        source: EventSource = .user
    ) throws -> LedgerEvent {
        try append(
            type: .correction,
            source: source,
            payload: CorrectionPayload(
                targetID: targetID, about: about, topic: topic,
                statement: statement, sourceSeq: sourceSeq, origin: origin
            ).json
        )
    }
}

/// 启动时的坏尾行修复 + 留档：坏字节原样写进 `logs/ledger-corrupt-<ts>.log`，再截掉。
public enum LedgerRepair {
    @discardableResult
    public static func repairTail(
        log: EventLog,
        logsDirectory: URL,
        clock: Clock = SystemClock()
    ) throws -> EventLog.TailRepair {
        let outcome = try log.repairTail { LedgerCodec.isValidLine($0) }
        guard outcome.removedLines > 0 else { return outcome }
        try FileManager.default.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        let name = "ledger-corrupt-\(Timestamp.fileStamp(from: clock.now())).log"
        let archive = logsDirectory.appending(path: name)
        try outcome.removed.write(to: archive)
        return outcome
    }
}
