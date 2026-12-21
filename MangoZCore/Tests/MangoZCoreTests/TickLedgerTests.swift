import XCTest
import MangoZKit
@testable import MangoZCore

/// P4.2：侧账 `ticks.jsonl`（追加 / 读回 / 7 天轮转 / 2 MB 裁剪 / 坏行容忍 / 写失败不致命）。
final class TickLedgerTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private var root: URL!

    private final class TestClock: Clock, @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ date: Date) { current = date }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func set(_ date: Date) {
            lock.lock()
            defer { lock.unlock() }
            current = date
        }
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = tz
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        return components.date!
    }

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-ticks-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        root = nil
        super.tearDown()
    }

    // MARK: - 追加与读回

    func testAppendAndReadRoundTripWithLedgerSeq() throws {
        let clock = TestClock(date(2026, 12, 21, 10, 0, 3))
        let ledger = TickLedger(root: root, clock: clock, timeZone: tz)
        let acted = ledger.append(
            kind: .heartbeat, slot: "10:00", decision: .acted,
            why: "gate.all_pass", ms: 38, wakeID: "wk_12345678", ledgerSeq: 123
        )
        let silent = ledger.append(
            kind: .dayRhythmNight, slot: "-", decision: .nightly,
            why: "nightly.ok", ms: 5
        )

        XCTAssertEqual(acted.ts, "2026-12-21T10:00:03.000+08:00")
        XCTAssertEqual(silent.ts, "2026-12-21T10:00:03.000+08:00")
        XCTAssertNil(silent.ledgerSeq)
        XCTAssertNil(silent.wakeID)

        let records = ledger.read()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0], acted)
        XCTAssertEqual(records[1], silent)
        XCTAssertEqual(records[0].kind, .heartbeat)
        XCTAssertEqual(records[0].decision, .acted)
        XCTAssertEqual(records[0].why, "gate.all_pass")
        XCTAssertEqual(records[0].ms, 38)
        XCTAssertEqual(records[0].wakeID, "wk_12345678")
        XCTAssertEqual(records[0].ledgerSeq, 123)
        XCTAssertEqual(records[1].decision, .nightly)

        // 落盘一行一个 JSON，键名与 §8.3 一致；沉默行不写可选键
        let text = try String(contentsOf: ledger.file, encoding: .utf8)
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        let first = try JSONDecoder().decode(JSONValue.self, from: Data(lines[0].utf8))
        XCTAssertEqual(first["kind"]?.stringValue, "heartbeat")
        XCTAssertEqual(first["slot"]?.stringValue, "10:00")
        XCTAssertEqual(first["decision"]?.stringValue, "acted")
        XCTAssertEqual(first["why"]?.stringValue, "gate.all_pass")
        XCTAssertEqual(first["ms"]?.intValue, 38)
        XCTAssertEqual(first["wake_id"]?.stringValue, "wk_12345678")
        XCTAssertEqual(first["ledger_seq"]?.intValue, 123)
        let second = try JSONDecoder().decode(JSONValue.self, from: Data(lines[1].utf8))
        XCTAssertNil(second["wake_id"])
        XCTAssertNil(second["ledger_seq"])
    }

    // MARK: - 7 天轮转

    func testEightDayOldLinesArePrunedAndRecentKept() {
        let clock = TestClock(date(2026, 12, 13, 9, 0))
        let ledger = TickLedger(root: root, clock: clock, timeZone: tz)
        // 12-12 = 9 天前（相对 12-21），12-15 = 6 天前（窗口内），12-20 = 昨天
        for (ts, why) in [
            ("2026-12-12T09:00:00.000+08:00", "old_9d"),
            ("2026-12-13T09:00:00.000+08:00", "old_8d"),
            ("2026-12-15T09:00:00.000+08:00", "keep_6d"),
            ("2026-12-20T09:00:00.000+08:00", "keep_1d"),
        ] {
            ledger.append(TickRecord(
                ts: ts, kind: .heartbeat, slot: "09:00", decision: .silent,
                why: why, ms: 1
            ))
        }
        XCTAssertEqual(ledger.read().count, 4)

        clock.set(date(2026, 12, 21, 8, 0))
        ledger.append(
            kind: .dayRhythmMorning, slot: "-", decision: .silent,
            why: "gate.empty_brief", ms: 2
        )

        let whys = ledger.read().map(\.why)
        XCTAssertEqual(whys, ["keep_6d", "keep_1d", "gate.empty_brief"],
                       "8 天前被清、最近 7 个本地日（含今天）保留")
    }

    // MARK: - 2 MB 裁剪

    func testOverTwoMegabytesTrimsOldestLines() throws {
        let now = date(2026, 12, 21, 14, 0)
        let ledger = TickLedger(root: root, clock: TestClock(now), timeZone: tz)
        try FileManager.default.createDirectory(
            at: ledger.file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let bigWhy = String(repeating: "x", count: 100_000)
        var lines: [String] = []
        for i in 0..<35 {
            let record = TickRecord(
                ts: "2026-12-21T13:\(String(format: "%02d", i % 60)):00.000+08:00",
                kind: .heartbeat, slot: "13:00", decision: .silent,
                why: "\(i)-\(bigWhy)", ms: i
            )
            lines.append(try TickRecord.encodeLine(record))
        }
        try (lines.joined(separator: "\n") + "\n").write(
            to: ledger.file, atomically: true, encoding: .utf8
        )
        let before = try FileManager.default.attributesOfItem(atPath: ledger.file.path)[.size] as? Int ?? 0
        XCTAssertGreaterThan(before, TickLedger.maxBytes)

        ledger.prune(now: now)

        let after = try FileManager.default.attributesOfItem(atPath: ledger.file.path)[.size] as? Int ?? 0
        XCTAssertLessThanOrEqual(after, TickLedger.maxBytes, "裁到 2 MB 以内")
        let records = ledger.read()
        XCTAssertFalse(records.isEmpty)
        XCTAssertEqual(records.last?.ms, 34, "最新一行保留")
        XCTAssertTrue(records.allSatisfy { $0.ms >= 15 }, "只丢最旧的行")
    }

    // MARK: - 坏行容忍

    func testBadLinesAreSkippedOnRead() throws {
        let clock = TestClock(date(2026, 12, 21, 10, 0))
        let ledger = TickLedger(root: root, clock: clock, timeZone: tz)
        ledger.append(kind: .heartbeat, slot: "10:00", decision: .silent, why: "gate.no_thing", ms: 3)
        let good = try String(contentsOf: ledger.file, encoding: .utf8)
        let messed = good + "{not json\n" + "{\"ts\":\"2026-12-21T10:00:00.000+08:00\",\"kind\":\"nope\"}\n"
            + good
        try messed.write(to: ledger.file, atomically: true, encoding: .utf8)
        let records = ledger.read()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.map(\.why), ["gate.no_thing", "gate.no_thing"])
    }

    // MARK: - 写失败不致命

    func testAppendFailureIsNonFatal() throws {
        // 根路径本身是个普通文件 → 建目录 / 写文件都会失败，但不能抛到调用方
        let blocker = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-ticks-blocker-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let ledger = TickLedger(root: blocker, clock: TestClock(date(2026, 12, 21, 10, 0)), timeZone: tz)
        ledger.append(kind: .heartbeat, slot: "10:00", decision: .silent, why: "gate.no_thing", ms: 1)
        ledger.prune(now: date(2026, 12, 21, 10, 0))
        XCTAssertTrue(ledger.read().isEmpty)
    }

    func testDeletedFileIsRecreatedOnNextAppend() throws {
        let ledger = TickLedger(root: root, clock: TestClock(date(2026, 12, 21, 10, 0)), timeZone: tz)
        ledger.append(kind: .heartbeat, slot: "10:00", decision: .silent, why: "gate.no_thing", ms: 1)
        XCTAssertEqual(ledger.read().count, 1)
        try FileManager.default.removeItem(at: ledger.file)
        XCTAssertTrue(ledger.read().isEmpty, "侧账被删照常，不崩")

        ledger.append(kind: .heartbeat, slot: "10:30", decision: .acted, why: "gate.all_pass", ms: 9, ledgerSeq: 77)
        let records = ledger.read()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].slot, "10:30")
        XCTAssertEqual(records[0].ledgerSeq, 77)
    }

    func testKindRejectsUserMessageAndUnknownOnDecode() {
        let json: JSONValue = .object([
            "ts": .string("2026-12-21T10:00:00.000+08:00"),
            "kind": .string("user_message"),
            "slot": .string("-"),
            "decision": .string("silent"),
            "why": .string("x"),
            "ms": .int(1),
        ])
        XCTAssertNil(TickRecord(json: json), "user_message 不是她的醒来，不进侧账")
    }
}
