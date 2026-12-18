import XCTest
import MangoZKit
@testable import MangoZCore

final class AppSessionTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-session-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func readEvents() throws -> [LedgerEvent] {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        return try LedgerReader(log: log).readAll()
    }

    func testFreshOpenWritesStartSeq1ThenRebuildsProjectionAndShutdownWritesStop() async throws {
        let session = try await AppSession.open(root: root, clock: FixedClock(fixedDate))
        let events = try readEvents()
        XCTAssertEqual(events.map(\.seq), [1, 2])
        XCTAssertEqual(events[0].type, .system)
        XCTAssertEqual(events[0].source, .system)
        XCTAssertEqual(SystemPayload(json: events[0].payload), SystemPayload(op: "start", detail: ""))
        XCTAssertEqual(SystemPayload(json: events[1].payload).op, "rebuild")
        XCTAssertEqual(SystemPayload(json: events[1].payload).detail, "database missing")

        XCTAssertEqual(session.report.startSeq, 1)
        XCTAssertEqual(session.report.repairedBytes, 0)
        XCTAssertEqual(session.report.catchUp.action, .rebuilt(reason: "database missing"))
        XCTAssertEqual(try session.projector.lastSeq(), 2)
        XCTAssertTrue(session.lock.isHeld)

        let stop = try await session.shutdown()
        XCTAssertEqual(stop?.seq, 3)
        XCTAssertEqual(stop.map { SystemPayload(json: $0.payload) }, SystemPayload(op: "stop", detail: ""))
        let again = try await session.shutdown()
        XCTAssertNil(again, "重复 shutdown 不再写 stop")
        XCTAssertFalse(session.lock.isHeld)

        let after = try readEvents()
        XCTAssertEqual(after.map(\.seq), [1, 2, 3])
        XCTAssertEqual(SystemPayload(json: after.last!.payload), SystemPayload(op: "stop", detail: ""))
    }

    func testReopenContinuesSeqAndCatchesUpProjection() async throws {
        let first = try await AppSession.open(root: root, clock: FixedClock(fixedDate))
        let user = try await first.writer.appendUserMessage(text: "早", channel: "s", turn: "t_0001")
        try first.projector.apply(user)
        _ = try await first.shutdown()

        let second = try await AppSession.open(root: root, clock: FixedClock(fixedDate))
        let events = try readEvents()
        XCTAssertEqual(events.map(\.seq), [1, 2, 3, 4, 5])
        XCTAssertEqual(events.map(\.type), [.system, .system, .userMessage, .system, .system])
        XCTAssertEqual(events.map { SystemPayload(json: $0.payload).op }, ["start", "rebuild", "", "stop", "start"])
        XCTAssertEqual(second.report.startSeq, 5)
        XCTAssertEqual(second.report.catchUp.action, .caughtUp(applied: 1))
        XCTAssertEqual(try second.projector.lastSeq(), 5)
        XCTAssertEqual(try second.projector.messages().map(\.text), ["早"])
        _ = try await second.shutdown()
    }

    func testOpenRepairsCorruptTailArchivesBytesAndRecordsStartDetail() async throws {
        try AppPaths.prepare(root: root)
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let valid = LedgerEvent(
            seq: 7,
            ts: "2026-12-18T09:00:00.000+08:00",
            type: .system,
            source: .system,
            payload: SystemPayload(op: "start", detail: "").json
        )
        _ = try log.appendLine(try LedgerCodec.encodeLine(valid))
        let garbage = Data("{\"v\":1,\"seq\":8".utf8)
        let url = log.volumeURL(1)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: garbage)
        try handle.close()

        let session = try await AppSession.open(root: root, clock: FixedClock(fixedDate))
        let events = try readEvents()
        XCTAssertEqual(events.map(\.seq), [7, 8, 9], "seq 接着 7 走，不按行数")
        XCTAssertEqual(
            SystemPayload(json: events[1].payload),
            SystemPayload(op: "start", detail: "repaired tail: \(garbage.count) bytes")
        )
        XCTAssertEqual(session.report.repairedBytes, garbage.count)

        let logsDir = AppPaths.logsDirectory(root: root)
        let archives = try FileManager.default.contentsOfDirectory(atPath: logsDir.path)
            .filter { $0.hasPrefix("ledger-corrupt-") }
        XCTAssertEqual(archives.count, 1)
        let archived = try Data(contentsOf: logsDir.appending(path: archives[0]))
        XCTAssertEqual(archived, garbage)
        _ = try await session.shutdown()
    }

    func testSecondOpenFailsWithAlreadyLockedAndWritesNothing() async throws {
        let first = try await AppSession.open(root: root, clock: FixedClock(fixedDate))
        let before = try readEvents()
        do {
            _ = try await AppSession.open(root: root, clock: FixedClock(fixedDate))
            XCTFail("第二个实例必须拿不到锁")
        } catch let error as InstanceLockError {
            guard case .alreadyLocked = error else {
                return XCTFail("期望 alreadyLocked，得到 \(error)")
            }
        }
        let after = try readEvents()
        XCTAssertEqual(after, before, "抢锁失败不得修尾 / 写 start")
        XCTAssertTrue(first.lock.isHeld)
        _ = try await first.shutdown()
    }
}
