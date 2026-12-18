import Foundation
import MangoZKit

/// 启动/重建时把投影追平到账本（技术方案① §05/§06）：
/// - 库不存在 / 缺 meta → 建库全量重放（`rebuilt`）；
/// - `meta.last_seq < 账本 max(seq)` → 从 `last_seq` 起补放差额（`caughtUp`）；
/// - `meta.last_seq > 账本 max(seq)`（库比账新）→ 原库改名 `mangoz.sqlite.bak`，全量重放（`rebuilt`）；
/// - 追平后 `rebuilt` 追加一条 `system(op=rebuild, detail: 原因)`（有 writer 时）。
public enum ProjectionSync {
    public enum Action: Equatable, Sendable {
        case upToDate
        case caughtUp(applied: Int)
        case rebuilt(reason: String)
    }

    public struct Outcome: Equatable, Sendable {
        public let action: Action
        public let lastSeq: Int64
        public let skippedLines: Int
    }

    public static func catchUp(
        databaseURL: URL,
        reader: LedgerReader,
        writer: LedgerWriter? = nil,
        clock: Clock = SystemClock()
    ) async throws -> Outcome {
        let read = try reader.readAllWithDiagnostics()
        let events = read.events.sorted { $0.seq < $1.seq }
        let ledgerMax = events.last?.seq ?? 0
        let dbExists = FileManager.default.fileExists(atPath: databaseURL.path)

        var rebuiltReason: String?
        var appliedDelta = 0
        var projector: Projector

        if !dbExists {
            projector = try Projector(databaseURL: databaseURL)
            if ledgerMax > 0 {
                try projector.rebuild(from: events, clock: clock)
                rebuiltReason = "database missing"
            }
        } else {
            projector = try Projector(databaseURL: databaseURL)
            let last = try projector.lastSeq() ?? 0
            if last > ledgerMax {
                projector.close()
                _ = try moveDatabaseAside(databaseURL: databaseURL)
                projector = try Projector(databaseURL: databaseURL)
                try projector.rebuild(from: events, clock: clock)
                rebuiltReason = "database ahead of ledger (last_seq \(last) > ledger max \(ledgerMax))"
            } else if !projector.hadLastSeqAtOpen && ledgerMax > 0 {
                try projector.rebuild(from: events, clock: clock)
                rebuiltReason = "meta missing"
            } else if last < ledgerMax {
                let delta = events.filter { $0.seq > last }
                try projector.apply(delta)
                appliedDelta = delta.count
            }
        }

        let skipped = read.skippedLines
        if let reason = rebuiltReason {
            if let writer {
                let event = try await writer.appendSystem(op: "rebuild", detail: reason)
                try projector.apply(event)
            }
            let finalLast = try projector.lastSeq() ?? ledgerMax
            projector.close()
            return Outcome(action: .rebuilt(reason: reason), lastSeq: finalLast, skippedLines: skipped)
        }

        let finalLast = try projector.lastSeq() ?? 0
        projector.close()
        if appliedDelta > 0 {
            return Outcome(action: .caughtUp(applied: appliedDelta), lastSeq: finalLast, skippedLines: skipped)
        }
        return Outcome(action: .upToDate, lastSeq: finalLast, skippedLines: skipped)
    }

    /// 手动重建投影（右键「重建投影」，P2 §7）：读全量 → 清库重放 → 追加
    /// `system(op:"rebuild", detail:"manual")` 并折库。不调模型。
    @discardableResult
    public static func rebuildManual(
        databaseURL: URL,
        reader: LedgerReader,
        writer: LedgerWriter,
        clock: Clock = SystemClock()
    ) async throws -> LedgerEvent {
        let events = try reader.readAll().sorted { $0.seq < $1.seq }
        let projector = try Projector(databaseURL: databaseURL)
        do {
            try projector.rebuild(from: events, clock: clock)
            let event = try await writer.appendSystem(op: "rebuild", detail: "manual")
            try projector.apply(event)
            projector.close()
            return event
        } catch {
            projector.close()
            throw error
        }
    }

    /// 原库改名 `mangoz.sqlite.bak`（带 -wal / -shm 一并清掉），返回备份路径。
    @discardableResult
    static func moveDatabaseAside(databaseURL: URL) throws -> URL {
        let backup = databaseURL.deletingLastPathComponent()
            .appending(path: databaseURL.lastPathComponent + ".bak")
        let fm = FileManager.default
        if fm.fileExists(atPath: backup.path) {
            try fm.removeItem(at: backup)
        }
        try fm.moveItem(at: databaseURL, to: backup)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: databaseURL.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try fm.removeItem(at: sidecar)
            }
        }
        return backup
    }
}
