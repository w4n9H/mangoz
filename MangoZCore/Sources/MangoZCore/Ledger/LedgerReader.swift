import Foundation
import MangoZKit

/// 只读账本：按卷顺序读出合法事件，坏行跳过（不因一行坏掉而中断）。
public struct LedgerReader: Sendable {
    public let log: EventLog

    public init(log: EventLog) {
        self.log = log
    }

    public struct ReadResult: Equatable, Sendable {
        public let events: [LedgerEvent]
        public let skippedLines: Int
    }

    public func readAll() throws -> [LedgerEvent] {
        try readAllWithDiagnostics().events
    }

    public func readAllWithDiagnostics() throws -> ReadResult {
        var events: [LedgerEvent] = []
        var skipped = 0
        for line in try log.readAllLines() {
            if let event = try? LedgerCodec.decodeLine(line) {
                events.append(event)
            } else {
                skipped += 1
            }
        }
        return ReadResult(events: events, skippedLines: skipped)
    }

    /// 追平投影用：`seq > 给定值` 的事件（按 seq 升序）。
    public func read(after seq: Int64) throws -> [LedgerEvent] {
        try readAll().filter { $0.seq > seq }
    }

    /// 增量读游标（只追加账本的读进度）。
    public struct Cursor: Equatable, Sendable {
        public var position: EventLog.ReadCursor
        /// 已读到的事件最大 seq（用于去重；0 表示还没读过）
        public var lastSeq: Int64

        public init(position: EventLog.ReadCursor = .init(), lastSeq: Int64 = 0) {
            self.position = position
            self.lastSeq = lastSeq
        }
    }

    /// 增量读：只读 `cursor` 之后新落盘的完整行，只返回 `seq > cursor.lastSeq` 的事件（升序），并推进游标。
    /// 账本只追加，轮询刷新时不用再重读 / 重解码整本账。
    public func readIncremental(from cursor: inout Cursor) throws -> [LedgerEvent] {
        let lines = try log.readLines(from: &cursor.position)
        guard !lines.isEmpty else { return [] }
        var events: [LedgerEvent] = []
        for line in lines {
            guard let event = try? LedgerCodec.decodeLine(line),
                  event.seq > cursor.lastSeq else { continue }
            events.append(event)
            cursor.lastSeq = max(cursor.lastSeq, event.seq)
        }
        return events
    }

    public func lastSeq() throws -> Int64? {
        try readAll().map(\.seq).max()
    }
}
