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
    /// 只从「末条合法 seq > 给定值」的首个卷开始读，早于它的卷整卷跳过（不读全本）。
    public func read(after seq: Int64) throws -> [LedgerEvent] {
        let volumes = log.volumeIndexes()
        guard !volumes.isEmpty else { return [] }
        var startIndex: Int?
        for (offset, index) in volumes.enumerated() {
            if let tail = try lastSeqInVolume(index, tailBytes: 64 * 1024), tail > seq {
                startIndex = offset
                break
            }
        }
        guard let startIndex else { return [] }
        var events: [LedgerEvent] = []
        for index in volumes[startIndex...] {
            for line in try log.readVolume(index) {
                if let event = try? LedgerCodec.decodeLine(line), event.seq > seq {
                    events.append(event)
                }
            }
        }
        return events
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

    /// 只读末卷尾部取最大 seq（账本只追加：末条合法行即最大 seq）。
    /// 末卷尾窗口没有合法行时退到整卷，再退到前一卷；空账返回 nil。
    public func lastSeqFromTail(maxBytes: Int = 256 * 1024) throws -> Int64? {
        for index in log.volumeIndexes().reversed() {
            if let seq = try lastSeqInVolume(index, tailBytes: maxBytes) { return seq }
        }
        return nil
    }

    /// 空账 / 坏尾 / 多卷边界均兼容：先读卷尾窗口，找不到合法行再读整卷。
    private func lastSeqInVolume(_ index: Int, tailBytes: Int) throws -> Int64? {
        for line in try log.readVolumeTail(index, maxBytes: tailBytes).reversed() {
            if let event = try? LedgerCodec.decodeLine(line) { return event.seq }
        }
        for line in try log.readVolume(index).reversed() {
            if let event = try? LedgerCodec.decodeLine(line) { return event.seq }
        }
        return nil
    }

    public func lastSeq() throws -> Int64? {
        try lastSeqFromTail()
    }
}
