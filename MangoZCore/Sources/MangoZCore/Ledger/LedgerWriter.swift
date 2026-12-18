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

    @discardableResult
    public func appendUserMessage(text: String, channel: String, turn: String) throws -> LedgerEvent {
        try append(
            type: .userMessage,
            source: .user,
            turn: turn,
            payload: UserMessagePayload(text: text, channel: channel).json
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
        grounding: JSONValue = .null
    ) throws -> LedgerEvent {
        try append(
            type: .assistantMessage,
            source: .assistant,
            turn: turn,
            originSeq: originSeq,
            payload: AssistantMessagePayload(
                text: text, kind: kind, ctxHash: ctxHash, usage: usage, grounding: grounding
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
