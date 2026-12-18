import XCTest
import MangoZKit
@testable import MangoZCore

final class LedgerWriterTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let fixedTS = "2023-11-15T06:13:20.000+08:00"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-ledger-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeLog(maxVolumeBytes: Int64 = 64 * 1024 * 1024) -> EventLog {
        EventLog(directory: AppPaths.ledgerDirectory(root: root), maxVolumeBytes: maxVolumeBytes)
    }

    private func makeWriter(log: EventLog) -> LedgerWriter {
        LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_7f3a" }))
    }

    func testAppendStartsAtSeqOneAndIncrements() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let first = try await writer.appendSystem(op: "start")
        XCTAssertEqual(first.seq, 1)
        XCTAssertEqual(first.v, 1)
        XCTAssertEqual(first.type, .system)
        XCTAssertEqual(first.source, .system)
        XCTAssertEqual(first.ts, Timestamp.string(from: fixedDate))
        XCTAssertNil(first.turn)
        XCTAssertEqual(SystemPayload(json: first.payload), SystemPayload(op: "start", detail: ""))

        let turn = await writer.newTurnID()
        XCTAssertEqual(turn, "t_7f3a")
        let second = try await writer.appendUserMessage(text: "早", channel: "m", turn: turn)
        XCTAssertEqual(second.seq, 2)
        XCTAssertEqual(second.type, .userMessage)
        XCTAssertEqual(second.source, .user)
        XCTAssertEqual(second.turn, "t_7f3a")
        XCTAssertEqual(UserMessagePayload(json: second.payload), UserMessagePayload(text: "早", channel: "m"))

        let snapshot = try await writer.appendContextSnapshot(
            hash: "abc", systemVersion: "p1-draft",
            blocks: [.init(name: "system", tokens: 10)], turn: turn
        )
        XCTAssertEqual(snapshot.seq, 3)
        let reply = try await writer.appendAssistantMessage(
            text: "早。", ctxHash: "abc", usage: TokenUsage(prompt: 20, completion: 4), turn: turn
        )
        XCTAssertEqual(reply.seq, 4)
        XCTAssertEqual(reply.source, .assistant)
        XCTAssertEqual(AssistantMessagePayload(json: reply.payload).usage, TokenUsage(prompt: 20, completion: 4))

        let stored = try LedgerReader(log: log).readAll()
        XCTAssertEqual(stored, [first, second, snapshot, reply])
        let next = await writer.nextSequence
        XCTAssertEqual(next, 5)
    }

    func testResumeUsesMaxSeqNotLineCount() async throws {
        let log = makeLog()
        try FileManager.default.createDirectory(at: AppPaths.ledgerDirectory(root: root), withIntermediateDirectories: true)
        let first = try LedgerCodec.encodeLine(LedgerEvent(seq: 1, ts: fixedTS, type: .system, source: .system))
        let bad = Data("not a json line".utf8)
        let second = try LedgerCodec.encodeLine(LedgerEvent(seq: 2, ts: fixedTS, type: .system, source: .system))
        var raw = Data()
        raw.append(first); raw.append(0x0A)
        raw.append(bad); raw.append(0x0A)
        raw.append(second); raw.append(0x0A)
        try raw.write(to: log.volumeURL(1))

        let writer = makeWriter(log: log)
        let nextSeq = await writer.nextSequence
        XCTAssertEqual(nextSeq, 3)
        let appended = try await writer.appendSystem(op: "start")
        XCTAssertEqual(appended.seq, 3)
    }

    func testResumeAfterUnterminatedBadTailLineReadsLastValidSeq() async throws {
        let log = makeLog()
        try FileManager.default.createDirectory(at: AppPaths.ledgerDirectory(root: root), withIntermediateDirectories: true)
        let first = try LedgerCodec.encodeLine(LedgerEvent(seq: 1, ts: fixedTS, type: .system, source: .system))
        let second = try LedgerCodec.encodeLine(LedgerEvent(seq: 2, ts: fixedTS, type: .system, source: .system))
        var raw = Data()
        raw.append(first); raw.append(0x0A)
        raw.append(second); raw.append(0x0A)
        raw.append(Data(#"{"v":1,"seq":3"#.utf8))
        try raw.write(to: log.volumeURL(1))

        let writer = makeWriter(log: log)
        let nextSeq = await writer.nextSequence
        XCTAssertEqual(nextSeq, 3)

        let repair = try LedgerRepair.repairTail(
            log: log, logsDirectory: AppPaths.logsDirectory(root: root), clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(repair.removedLines, 1)
        XCTAssertEqual(String(decoding: repair.removed, as: UTF8.self), #"{"v":1,"seq":3"#)
        let archive = AppPaths.logsDirectory(root: root)
            .appending(path: "ledger-corrupt-\(Timestamp.fileStamp(from: fixedDate)).log")
        XCTAssertEqual(try Data(contentsOf: archive), repair.removed)

        let stored = try LedgerReader(log: log).readAll()
        XCTAssertEqual(stored.map(\.seq), [1, 2])
        let appended = try await writer.appendSystem(op: "start")
        XCTAssertEqual(appended.seq, 3)
        XCTAssertEqual(try log.readAllLines().count, 3)
    }

    func testRepairTailDoesNotArchiveWhenNothingRemoved() throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let exp = expectation(description: "append")
        Task {
            _ = try await writer.appendSystem(op: "start")
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        let repair = try LedgerRepair.repairTail(
            log: log, logsDirectory: AppPaths.logsDirectory(root: root), clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(repair.removedLines, 0)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: AppPaths.logsDirectory(root: root).path)) ?? []
        XCTAssertTrue(files.isEmpty)
    }

    func testFailedAppendDoesNotAdvanceSeq() async throws {
        let blocker = AppPaths.ledgerDirectory(root: root)
        try Data().write(to: blocker)
        let log = EventLog(directory: blocker)
        let writer = makeWriter(log: log)

        do {
            _ = try await writer.appendSystem(op: "start")
            XCTFail("目录被文件占住，追加必须失败")
        } catch {
            // expected
        }
        let afterFailure = await writer.nextSequence
        XCTAssertEqual(afterFailure, 1)

        try FileManager.default.removeItem(at: blocker)
        let appended = try await writer.appendSystem(op: "start")
        XCTAssertEqual(appended.seq, 1)
    }

    func testReaderSkipsBadInteriorLineAndFiltersBySeq() async throws {
        let log = makeLog()
        try FileManager.default.createDirectory(at: AppPaths.ledgerDirectory(root: root), withIntermediateDirectories: true)
        let e1 = try LedgerCodec.encodeLine(LedgerEvent(seq: 1, ts: fixedTS, type: .system, source: .system))
        let e3 = try LedgerCodec.encodeLine(LedgerEvent(seq: 3, ts: fixedTS, type: .system, source: .system))
        var raw = Data()
        raw.append(e1); raw.append(0x0A)
        raw.append(Data("garbage".utf8)); raw.append(0x0A)
        raw.append(e3); raw.append(0x0A)
        try raw.write(to: log.volumeURL(1))

        let reader = LedgerReader(log: log)
        let result = try reader.readAllWithDiagnostics()
        XCTAssertEqual(result.events.map(\.seq), [1, 3])
        XCTAssertEqual(result.skippedLines, 1)
        XCTAssertEqual(try reader.read(after: 1).map(\.seq), [3])
        XCTAssertEqual(try reader.lastSeq(), 3)
    }

    func testWriterContinuesAcrossVolumeBoundary() async throws {
        let log = makeLog(maxVolumeBytes: 200)
        let writer = makeWriter(log: log)
        for _ in 0..<6 {
            _ = try await writer.appendSystem(op: "start")
        }
        XCTAssertGreaterThan(log.volumeIndexes().count, 1)
        let stored = try LedgerReader(log: log).readAll()
        XCTAssertEqual(stored.map(\.seq), [1, 2, 3, 4, 5, 6])
    }
}
