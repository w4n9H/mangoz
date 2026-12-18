import Foundation
import MangoZKit

/// 一次进程生命周期的落盘句柄。启动顺序按 P1 §6 串行：
/// 抢 `.lock` → 修尾行（留档 `logs/ledger-corrupt-*.log`）→ 读尾取号 → 追加 `system(start)`
/// → 开 `mangoz.sqlite` 并追平投影。任一步失败都会释放锁。
public final class AppSession: @unchecked Sendable {
    public struct BootReport: Equatable, Sendable {
        /// 本次启动修掉的坏尾字节数（0 = 没坏尾）
        public let repairedBytes: Int
        public let catchUp: ProjectionSync.Outcome
        public let startSeq: Int64
    }

    public let root: URL
    public let lock: InstanceLock
    public let log: EventLog
    public let writer: LedgerWriter
    public let reader: LedgerReader
    public let projector: Projector
    public let report: BootReport

    private let stateLock = NSLock()
    private var stopped = false

    private init(
        root: URL,
        lock: InstanceLock,
        log: EventLog,
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        report: BootReport
    ) {
        self.root = root
        self.lock = lock
        self.log = log
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.report = report
    }

    public static func open(
        root: URL,
        clock: Clock = SystemClock(),
        idGen: IDGen = IDGen()
    ) async throws -> AppSession {
        // P3.1：工具目录启动校验（重名 / schema / gate 与 effect 相容 / 禁名）；不合法不抢锁、不写账
        try ToolRegistry.assert()
        try AppPaths.prepare(root: root)
        let lock = try InstanceLock(url: AppPaths.lockFile(root: root))
        do {
            let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
            let repaired = try LedgerRepair.repairTail(
                log: log,
                logsDirectory: AppPaths.logsDirectory(root: root),
                clock: clock
            )
            let writer = LedgerWriter(log: log, clock: clock, idGen: idGen)
            let detail = repaired.removed.isEmpty
                ? ""
                : "repaired tail: \(repaired.removed.count) bytes"
            let start = try await writer.appendSystem(op: "start", detail: detail)
            let reader = LedgerReader(log: log)
            let dbURL = AppPaths.databaseURL(root: root)
            let catchUp = try await ProjectionSync.catchUp(
                databaseURL: dbURL,
                reader: reader,
                writer: writer,
                clock: clock
            )
            let projector = try Projector(databaseURL: dbURL)
            return AppSession(
                root: root,
                lock: lock,
                log: log,
                writer: writer,
                reader: reader,
                projector: projector,
                report: BootReport(
                    repairedBytes: repaired.removed.count,
                    catchUp: catchUp,
                    startSeq: start.seq
                )
            )
        } catch {
            lock.release()
            throw error
        }
    }

    /// 退出：追加 `system(stop)` 并折进投影，关库、放锁。重复调用返回 nil。
    @discardableResult
    public func shutdown() async throws -> LedgerEvent? {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return nil
        }
        stopped = true
        stateLock.unlock()
        defer {
            projector.close()
            lock.release()
        }
        let stop = try await writer.appendSystem(op: "stop")
        try? projector.apply(stop)
        return stop
    }
}
