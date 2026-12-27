import XCTest
import MangoZKit
@testable import MangoZCore

/// P7.9 对话区性能：账本增量读 / 消息窗口查询 / 时间流窗口化依赖的底层接口。
final class IncrementalFeedTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-incremental-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var dbURL: URL {
        root.appending(path: "db/mangoz.sqlite")
    }

    private func makeLog(maxVolumeBytes: Int64 = 64 * 1024 * 1024) -> EventLog {
        EventLog(directory: AppPaths.ledgerDirectory(root: root), maxVolumeBytes: maxVolumeBytes)
    }

    private func makeWriter(_ log: EventLog) -> LedgerWriter {
        LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_0001" }))
    }

    // MARK: - EventLog 游标

    func testEventLogCursorReadsOnlyNewCompleteLines() throws {
        let log = EventLog(directory: root.appending(path: "log"), maxVolumeBytes: 12)
        XCTAssertEqual(try log.appendLine(Data("aaaa".utf8)).volume, 1)

        // 末尾残行（没有 \n 收尾）：不消费，等下次追加把 \n 补上再读
        let url = log.volumeURL(1)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("bb".utf8))
        try handle.close()

        var cursor = EventLog.ReadCursor()
        let first = try log.readLines(from: &cursor)
        XCTAssertEqual(first, [Data("aaaa".utf8)])
        XCTAssertEqual(cursor, EventLog.ReadCursor(volume: 1, offset: 5))
        XCTAssertEqual(try log.readLines(from: &cursor), [], "没有新完整行时不动游标")

        // 追加会先把残行封口（补 \n），再写新行 → 两条完整行一起读出
        try log.appendLine(Data("bbbb".utf8))
        let second = try log.readLines(from: &cursor)
        XCTAssertEqual(second, [Data("bb".utf8), Data("bbbb".utf8)])

        // 写满换卷：游标跨卷继续读
        let third = try log.appendLine(Data("cccc".utf8))
        XCTAssertEqual(third.volume, 2)
        let fourth = try log.appendLine(Data("dddd".utf8))
        _ = fourth
        let rest = try log.readLines(from: &cursor)
        XCTAssertEqual(rest, [Data("cccc".utf8), Data("dddd".utf8)], "跨卷只读新卷的新行")
        XCTAssertEqual(try log.readLines(from: &cursor), [])
    }

    func testEventLogCursorRebuildsWhenTruncated() throws {
        let log = EventLog(directory: root.appending(path: "log2"))
        try log.appendLine(Data("aaaa".utf8))
        try log.appendLine(Data("bbbb".utf8))
        var cursor = EventLog.ReadCursor()
        _ = try log.readLines(from: &cursor)

        // 模拟卷被截短（游标比文件还大）：从卷头重读，不丢行
        let url = log.volumeURL(1)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 5)
        try handle.close()

        XCTAssertEqual(try log.readLines(from: &cursor), [Data("aaaa".utf8)])
    }

    // MARK: - LedgerReader 增量读

    func testLedgerReaderIncrementalReturnsOnlyNewEvents() async throws {
        let log = makeLog()
        let writer = makeWriter(log)
        let reader = LedgerReader(log: log)
        var cursor = LedgerReader.Cursor()

        XCTAssertEqual(try reader.readIncremental(from: &cursor), [])

        let u1 = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_0001")
        let u2 = try await writer.appendUserMessage(text: "在吗", channel: "s", turn: "t_0001")
        let first = try reader.readIncremental(from: &cursor)
        XCTAssertEqual(first.map(\.seq), [u1.seq, u2.seq])
        XCTAssertEqual(cursor.lastSeq, u2.seq)
        XCTAssertEqual(try reader.readIncremental(from: &cursor), [], "没有新行时返回空")

        let reply = try await writer.appendAssistantMessage(
            text: "在。", ctxHash: "h", usage: nil, turn: "t_0001"
        )
        let second = try reader.readIncremental(from: &cursor)
        XCTAssertEqual(second.map(\.seq), [reply.seq])

        // 从头新建游标 = 全量，与 readAll 完全一致
        var fresh = LedgerReader.Cursor()
        XCTAssertEqual(
            try reader.readIncremental(from: &fresh).map(\.seq),
            try reader.readAll().map(\.seq)
        )
        XCTAssertEqual(fresh.lastSeq, try reader.readAll().last?.seq)
    }

    func testLedgerReaderIncrementalSkipsDuplicateSeq() async throws {
        let log = makeLog()
        let writer = makeWriter(log)
        let reader = LedgerReader(log: log)
        let u1 = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_0001")
        // 游标 lastSeq 已到 u1 但位置仍在开头：重读到的 u1 要被 seq 去重挡掉
        var cursor = LedgerReader.Cursor(lastSeq: u1.seq)
        let u2 = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_0001")
        XCTAssertEqual(try reader.readIncremental(from: &cursor).map(\.seq), [u2.seq])
    }

    // MARK: - 投影消息窗口查询

    func testProjectorMessageWindowQueries() async throws {
        let log = makeLog()
        let writer = makeWriter(log)
        let u1 = try await writer.appendUserMessage(text: "m1", channel: "s", turn: "t_0001")
        let a1 = try await writer.appendAssistantMessage(text: "a1", ctxHash: "h", usage: nil, turn: "t_0001")
        let u2 = try await writer.appendUserMessage(text: "m2", channel: "s", turn: "t_0002")
        let a2 = try await writer.appendAssistantMessage(text: "a2", ctxHash: "h", usage: nil, turn: "t_0002")

        let projector = try Projector(databaseURL: dbURL)
        defer { projector.close() }
        for event in try LedgerReader(log: log).readAll() {
            try projector.apply(event)
        }

        XCTAssertEqual(try projector.messagesTail(limit: 2).map(\.seq), [u2.seq, a2.seq])
        XCTAssertEqual(try projector.messagesTail(limit: 10).map(\.seq), [u1.seq, a1.seq, u2.seq, a2.seq])
        XCTAssertEqual(try projector.messagesBefore(seq: u2.seq, limit: 2).map(\.seq), [u1.seq, a1.seq])
        XCTAssertEqual(try projector.messagesBefore(seq: u1.seq, limit: 2), [])
        XCTAssertEqual(try projector.messages(after: a1.seq).map(\.seq), [u2.seq, a2.seq])
        XCTAssertEqual(try projector.messages(after: a2.seq), [])
        XCTAssertTrue(try projector.hasMessages(before: u2.seq))
        XCTAssertFalse(try projector.hasMessages(before: u1.seq))

        // 新落一条：增量查询只拿新的
        let u3 = try await writer.appendUserMessage(text: "m3", channel: "s", turn: "t_0003")
        for event in try LedgerReader(log: log).read(after: a2.seq) {
            try projector.apply(event)
        }
        XCTAssertEqual(try projector.messages(after: a2.seq).map(\.seq), [u3.seq])
        XCTAssertEqual(try projector.messagesTail(limit: 2).map(\.seq), [a2.seq, u3.seq])
    }

    // MARK: - ToolFeed 预算账单重载

    func testToolFeedItemsWithPrecomputedBillsMatchesOriginal() async throws {
        let log = makeLog()
        let writer = makeWriter(log)
        _ = try await writer.appendUserMessage(text: "看看目录", channel: "s", turn: "t_0001")
        let call = try await writer.appendToolCall(
            callID: "c1", tool: "glob", args: .object(["pattern": .string("*.swift")]),
            effect: .read, gate: .auto, turn: "t_0001"
        )
        _ = try await writer.appendToolResult(
            ToolResultPayload(
                callID: "c1", tool: "glob", status: .ok, content: "a.swift", summary: "1 个文件"
            ),
            turn: "t_0001", originSeq: call.seq
        )
        let a1 = try await writer.appendAssistantMessage(text: "看到 1 个文件", ctxHash: "h", usage: nil, turn: "t_0001")

        let projector = try Projector(databaseURL: dbURL)
        defer { projector.close() }
        for event in try LedgerReader(log: log).readAll() {
            try projector.apply(event)
        }
        let events = try LedgerReader(log: log).readAll()
        let messages = try projector.messages()
        let bills = ToolFeed.bills(events: events)
        XCTAssertEqual(bills.count, 1)
        XCTAssertEqual(bills.first?.toolCount, 1)

        let original = ToolFeed.items(events: events, messages: messages, approvals: [])
        let precomputed = ToolFeed.items(
            events: events, messages: messages, approvals: [], bills: bills
        )
        XCTAssertEqual(precomputed, original)

        // 窗口只给最近一条消息对应的事件段时，时间流里不会混入被裁掉的旧消息
        let window = ToolFeed.items(
            events: events, messages: [ProjectedMessage(
                seq: a1.seq, turn: "t_0001", role: "assistant", kind: "chat",
                text: "看到 1 个文件", ts: a1.ts, ctxHash: "h", blob: nil
            )], approvals: [], bills: bills
        )
        XCTAssertEqual(window.count, 2, "一条账单 + 一条消息")
    }
}
