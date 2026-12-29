import XCTest
import MangoZKit
@testable import MangoZCore

private final class SelfNoteTestClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) {
        self.current = date
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class SelfNoteIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var turn = 0
    private var entity = 0

    func nextTurn() -> String {
        lock.lock()
        defer { lock.unlock() }
        turn += 1
        return String(format: "t_%04x", turn)
    }

    func nextEntity(_ prefix: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        entity += 1
        return prefix + String(format: "%04x", entity)
    }
}

/// P11.1：自记对象——`self_note` 事件 / `SelfNotePayload` / schema v5 `self_notes` / Projector / `self_note` 工具 / 上下文注入。
final class SelfNoteTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var work: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var projector: Projector!
    private var reader: LedgerReader!
    private var clock: SelfNoteTestClock!
    private var executor: ToolExecutor!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-selfnote-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        clock = SelfNoteTestClock(fixedDate)
        let ids = SelfNoteIDBox()
        log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(
            log: log, clock: clock,
            idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) })
        )
        projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        reader = LedgerReader(log: log)
        executor = ToolExecutor(
            writer: writer, reader: reader, projector: projector,
            clock: clock, idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) }),
            home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil }, webRetry: .immediate()
        )
    }

    override func tearDownWithError() throws {
        projector?.close()
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: - 目录

    func testCatalogItemIsResidentReadSelfWriteTool() throws {
        let item = try XCTUnwrap(ToolRegistry.catalog.first { $0.spec.name == "self_note" })
        XCTAssertEqual(item.group, "读自己")
        XCTAssertTrue(item.resident)
        XCTAssertEqual(item.availability, .enabled)
        XCTAssertEqual(item.spec.effect, .write)
        XCTAssertEqual(item.spec.gate, .auto)
        XCTAssertEqual(item.spec.timeoutSeconds, 10)
        XCTAssertEqual(
            item.spec.schema.raw["required"]?.arrayValue?.compactMap(\.stringValue), ["action"]
        )
        XCTAssertTrue(ToolRegistry.requestNames(webEnabled: true).contains("self_note"))
        XCTAssertTrue(ToolRegistry.wakeSpecNames(webEnabled: false).contains("self_note"))
        XCTAssertTrue(ToolRegistry.conventions(webEnabled: true).contains("自记 self_note"))
    }

    // MARK: - payload

    func testSelfNotePayloadRoundTripAndLenientDecode() throws {
        let payload = SelfNotePayload(
            op: "add", id: "sn_1", kind: "say", text: "想问他方案咋样了",
            sourceSeqs: [128], expireAt: "2026-12-30T10:00:00.000+08:00"
        )
        XCTAssertEqual(SelfNotePayload(json: payload.json), payload)
        XCTAssertEqual(
            SelfNotePayload(json: .object(["op": .string("close"), "id": .string("sn_1")])),
            SelfNotePayload(op: "close", id: "sn_1")
        )
        // 宽松：未知字段忽略、缺字段给默认
        let loose = SelfNotePayload(json: .object(["op": .string("add"), "id": .string("sn_9"), "extra": .bool(true)]))
        XCTAssertEqual(loose.kind, nil)
        XCTAssertEqual(loose.sourceSeqs, [])
    }

    func testEventTypeEncodesSelfNoteRawValue() throws {
        XCTAssertEqual(EventType.selfNote.rawValue, "self_note")
        let event = LedgerEvent(
            seq: 1, ts: "2026-12-30T09:00:00.000+08:00", type: .selfNote, source: .assistant,
            payload: SelfNotePayload(op: "add", id: "sn_1", kind: "say", text: "嗯", sourceSeqs: [0]).json
        )
        let decoded = try LedgerCodec.decodeLine(try LedgerCodec.encodeLine(event))
        XCTAssertEqual(decoded, event)
    }

    // MARK: - 工具 add

    func testAddWithExplicitSourceSeqsWritesEventAndProjection() async throws {
        let user = try await writer.appendUserMessage(text: "周三要讲 Doris", channel: "s", turn: "t_1")
        try projector.apply(user)
        let execution = try await executor.execute(
            callID: "c_1", tool: "self_note",
            arguments: .object([
                "action": .string("add"),
                "kind": .string("look"),
                "text": .string("查一下周三讲 Doris 能用上的资料"),
                "source_seqs": .array([.int(user.seq)]),
            ]),
            turn: "t_1"
        )
        XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        XCTAssertTrue(execution.content.hasPrefix("self_note_ok · sn_"), execution.content)
        XCTAssertTrue(execution.content.contains("look"), execution.content)

        let notes = try projector.selfNotes()
        XCTAssertEqual(notes.count, 1)
        let note = try XCTUnwrap(notes.first)
        XCTAssertEqual(note.kind, "look")
        XCTAssertEqual(note.text, "查一下周三讲 Doris 能用上的资料")
        XCTAssertEqual(note.sourceSeqs, [user.seq])
        XCTAssertEqual(note.status, "open")
        XCTAssertNil(note.closeReason)
        XCTAssertEqual(note.createdSeq, try XCTUnwrap(execution.resultSeq) - 1, "self_note 事件在 tool_result 前一条")
        let expiry = try XCTUnwrap(note.expireAt.flatMap(Timestamp.parse))
        XCTAssertEqual(expiry.timeIntervalSince(fixedDate), WakeLimits.selfNoteLookTTL, accuracy: 1)

        // 事件本身落在账本里
        let events = try reader.readAll()
        XCTAssertTrue(events.contains { $0.type == .selfNote && $0.source == .assistant })
    }

    func testAddDefaultsSourceSeqToCurrentTurnUserMessage() async throws {
        let turn = "t_anchor"
        let user = try await writer.appendUserMessage(text: "在吗", channel: "s", turn: turn)
        try projector.apply(user)
        let execution = try await executor.execute(
            callID: "c_2", tool: "self_note",
            arguments: .object([
                "action": .string("add"),
                "kind": .string("followup"),
                "text": .string("晚点问问他周末怎么安排"),
            ]),
            turn: turn
        )
        XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        let note = try XCTUnwrap(try projector.selfNotes().first)
        XCTAssertEqual(note.sourceSeqs, [user.seq], "缺省锚点 = 本轮最新 user_message.seq")
        XCTAssertEqual(note.kind, "followup")
        let expiry = try XCTUnwrap(note.expireAt.flatMap(Timestamp.parse))
        XCTAssertEqual(expiry.timeIntervalSince(fixedDate), WakeLimits.selfNoteFollowupTTL, accuracy: 1)
    }

    func testAddDefaultsSourceSeqToWakeFireInWakeTurn() async throws {
        let turn = "t_wake"
        let fire = try await writer.appendWake(
            WakePayload(op: "fire", id: "wk_1", prospectiveID: "p_1"), source: .selfScheduled, turn: turn
        )
        try projector.apply(fire)
        let execution = try await executor.execute(
            callID: "c_wake", tool: "self_note",
            arguments: .object([
                "action": .string("add"),
                "kind": .string("say"),
                "text": .string("突然想说一句"),
            ]),
            turn: turn
        )
        XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        let note = try XCTUnwrap(try projector.selfNotes().first)
        XCTAssertEqual(note.sourceSeqs, [fire.seq], "醒来回合缺省锚点 = 本轮 wake(fire).seq")
        let expiry = try XCTUnwrap(note.expireAt.flatMap(Timestamp.parse))
        XCTAssertEqual(expiry.timeIntervalSince(fixedDate), WakeLimits.selfNoteSayTTL, accuracy: 1)
    }

    func testAddValidationErrors() async throws {
        let user = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_1")
        try projector.apply(user)

        // kind 缺失 / 非法
        let badKind = try await executor.execute(
            callID: "c_k", tool: "self_note",
            arguments: .object(["action": .string("add"), "text": .string("嗯")]), turn: "t_1"
        )
        XCTAssertEqual(badKind.status, .error)
        XCTAssertEqual(badKind.errorKind, .toolInvalidArgs)
        XCTAssertTrue(badKind.message?.contains("self_note_kind_invalid") ?? false, badKind.message ?? "")

        // text 过长（>300）
        let longText = String(repeating: "啊", count: WakeLimits.selfNoteTextMaxLength + 1)
        let tooLong = try await executor.execute(
            callID: "c_t", tool: "self_note",
            arguments: .object([
                "action": .string("add"), "kind": .string("say"), "text": .string(longText),
            ]), turn: "t_1"
        )
        XCTAssertEqual(tooLong.status, .error)
        XCTAssertEqual(tooLong.errorKind, .toolInvalidArgs)
        XCTAssertTrue(tooLong.message?.contains("self_note_text_too_long") ?? false, tooLong.message ?? "")

        // source_seqs 空数组
        let emptySources = try await executor.execute(
            callID: "c_e", tool: "self_note",
            arguments: .object([
                "action": .string("add"), "kind": .string("say"), "text": .string("嗯"),
                "source_seqs": .array([]),
            ]), turn: "t_1"
        )
        XCTAssertEqual(emptySources.status, .error)
        XCTAssertEqual(emptySources.errorKind, .toolInvalidArgs)
        XCTAssertTrue(emptySources.message?.contains("self_note_source_invalid") ?? false, emptySources.message ?? "")

        // 出处不在账本
        let missing = try await executor.execute(
            callID: "c_m", tool: "self_note",
            arguments: .object([
                "action": .string("add"), "kind": .string("say"), "text": .string("嗯"),
                "source_seqs": .array([.int(user.seq), .int(user.seq + 999)]),
            ]), turn: "t_1"
        )
        XCTAssertEqual(missing.status, .error)
        XCTAssertEqual(missing.errorKind, .toolInvalidArgs)
        XCTAssertTrue(missing.message?.contains("self_note_source_invalid") ?? false, missing.message ?? "")

        // 失败的 add 不落 self_notes
        XCTAssertTrue(try projector.selfNotes().isEmpty)
    }

    func testAddDailyCreateLimit() async throws {
        let seed = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_1")
        try projector.apply(seed)
        for index in 0..<WakeLimits.selfNoteDailyCreateLimit {
            let execution = try await executor.execute(
                callID: "c_\(index)", tool: "self_note",
                arguments: .object([
                    "action": .string("add"), "kind": .string("say"), "text": .string("念头 \(index)"),
                ]), turn: "t_1"
            )
            XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        }
        let fifth = try await executor.execute(
            callID: "c_over", tool: "self_note",
            arguments: .object([
                "action": .string("add"), "kind": .string("say"), "text": .string("第五条"),
            ]), turn: "t_1"
        )
        XCTAssertEqual(fifth.status, .error)
        XCTAssertEqual(fifth.errorKind, .toolInvalidArgs)
        XCTAssertTrue(fifth.message?.contains("self_note_limit_exceeded") ?? false, fifth.message ?? "")
        XCTAssertEqual(try projector.selfNotes().count, WakeLimits.selfNoteDailyCreateLimit)
    }

    func testAddOpenLimitAcrossDays() async throws {
        let seed = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_1")
        try projector.apply(seed)
        var index = 0
        func add() async throws -> ToolExecution {
            index += 1
            return try await executor.execute(
                callID: "c_open_\(index)", tool: "self_note",
                arguments: .object([
                    "action": .string("add"), "kind": .string("followup"),
                    "text": .string("念头 \(index)"),
                ]), turn: "t_1"
            )
        }
        // day 0：4 条（daily 上限 4）
        for _ in 0..<4 {
            let execution = try await add()
            XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        }
        // day 1：再 4 条（day 0 的 TTL 72h 未到，仍 open）→ 8 条 open
        clock.advance(24 * 3600)
        for _ in 0..<4 {
            let execution = try await add()
            XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        }
        XCTAssertEqual(try projector.openSelfNotes(now: clock.now()).count, 8)
        // day 2：2 条 → 10 条 open（每日新建 2 < 4）
        clock.advance(24 * 3600)
        for _ in 0..<2 {
            let execution = try await add()
            XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        }
        XCTAssertEqual(try projector.openSelfNotes(now: clock.now()).count, WakeLimits.selfNoteMaxOpen)
        // day 2 第三条：daily 还没到 4，但 open 满 10 → 拒
        let over = try await add()
        XCTAssertEqual(over.status, .error)
        XCTAssertEqual(over.errorKind, .toolInvalidArgs)
        XCTAssertTrue(over.message?.contains("self_note_limit_exceeded") ?? false, over.message ?? "")
        XCTAssertEqual(try projector.openSelfNotes(now: clock.now()).count, WakeLimits.selfNoteMaxOpen)
    }

    // MARK: - 工具 close / list

    func testCloseAndListLifecycle() async throws {
        let seed = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_1")
        try projector.apply(seed)
        let add = try await executor.execute(
            callID: "c_add", tool: "self_note",
            arguments: .object([
                "action": .string("add"), "kind": .string("say"), "text": .string("想问他方案咋样了"),
            ]), turn: "t_1"
        )
        XCTAssertEqual(add.status, .ok, add.message ?? "")
        let id = try XCTUnwrap(try projector.selfNotes().first?.id)

        let openList = try await executor.execute(
            callID: "c_list", tool: "self_note",
            arguments: .object(["action": .string("list")]), turn: nil
        )
        XCTAssertEqual(openList.status, .ok)
        XCTAssertTrue(openList.content.contains(id))
        XCTAssertTrue(openList.content.contains("[say]"))
        XCTAssertTrue(openList.content.contains("想问他方案咋样了"))
        XCTAssertTrue(openList.content.contains("出处 "))

        let close = try await executor.execute(
            callID: "c_close", tool: "self_note",
            arguments: .object([
                "action": .string("close"), "id": .string(id), "reason": .string("spoken"),
            ]), turn: "t_1"
        )
        XCTAssertEqual(close.status, .ok, close.message ?? "")
        XCTAssertTrue(close.content.contains("spoken"), close.content)
        let closed = try XCTUnwrap(try projector.selfNote(id: id))
        XCTAssertEqual(closed.status, "closed")
        XCTAssertEqual(closed.closeReason, "spoken")

        // 重复 close 幂等
        let again = try await executor.execute(
            callID: "c_close_again", tool: "self_note",
            arguments: .object(["action": .string("close"), "id": .string(id)]), turn: "t_1"
        )
        XCTAssertEqual(again.status, .ok)
        XCTAssertTrue(again.content.contains("已经收起"), again.content)

        // list open 空了；list closed 有；list all 也有
        let openAfter = try await executor.execute(
            callID: "c_list_open", tool: "self_note",
            arguments: .object(["action": .string("list"), "status": .string("open")]), turn: nil
        )
        XCTAssertEqual(openAfter.status, .ok)
        XCTAssertEqual(openAfter.content, "没有自记")
        let closedList = try await executor.execute(
            callID: "c_list_closed", tool: "self_note",
            arguments: .object(["action": .string("list"), "status": .string("closed")]), turn: nil
        )
        XCTAssertTrue(closedList.content.contains(id))
        XCTAssertTrue(closedList.content.contains("已收起（spoken）"))

        // close 默认 reason = dropped
        let second = try await executor.execute(
            callID: "c_add2", tool: "self_note",
            arguments: .object([
                "action": .string("add"), "kind": .string("say"), "text": .string("算了不问了"),
            ]), turn: "t_1"
        )
        XCTAssertEqual(second.status, .ok)
        let secondID = try XCTUnwrap(try projector.selfNotes().first { $0.status == "open" }?.id)
        _ = try await executor.execute(
            callID: "c_close2", tool: "self_note",
            arguments: .object(["action": .string("close"), "id": .string(secondID)]), turn: "t_1"
        )
        XCTAssertEqual(try projector.selfNote(id: secondID)?.closeReason, "dropped")

        // close 不存在的 id
        let notFound = try await executor.execute(
            callID: "c_close_missing", tool: "self_note",
            arguments: .object(["action": .string("close"), "id": .string("sn_nope")]), turn: "t_1"
        )
        XCTAssertEqual(notFound.status, .error)
        XCTAssertTrue(notFound.message?.contains("self_note_not_found") ?? false, notFound.message ?? "")
    }

    // MARK: - 过期与投影

    func testExpiredNoteDropsOutOfOpenViewButStaysOpenInTable() async throws {
        let seed = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_1")
        try projector.apply(seed)
        let add = try await executor.execute(
            callID: "c_exp", tool: "self_note",
            arguments: .object([
                "action": .string("add"), "kind": .string("say"), "text": .string("想问的话"),
            ]), turn: "t_1"
        )
        XCTAssertEqual(add.status, .ok, add.message ?? "")
        clock.advance(WakeLimits.selfNoteSayTTL + 60)
        XCTAssertTrue(try projector.openSelfNotes(now: clock.now()).isEmpty)
        let note = try XCTUnwrap(try projector.selfNotes().first)
        XCTAssertEqual(note.status, "open", "过期不改表状态，读模型判失效")
        let list = try await executor.execute(
            callID: "c_list_exp", tool: "self_note",
            arguments: .object(["action": .string("list")]), turn: nil
        )
        XCTAssertEqual(list.content, "没有自记")
    }

    func testProjectorRebuildMatchesIncremental() throws {
        let events: [LedgerEvent] = [
            LedgerEvent(
                seq: 1, ts: "2026-12-30T09:00:00.000+08:00", type: .selfNote, source: .assistant,
                payload: SelfNotePayload(
                    op: "add", id: "sn_1", kind: "say", text: "想问他方案",
                    sourceSeqs: [100], expireAt: "2026-12-31T09:00:00.000+08:00"
                ).json
            ),
            LedgerEvent(
                seq: 2, ts: "2026-12-30T09:05:00.000+08:00", type: .selfNote, source: .assistant,
                payload: SelfNotePayload(op: "close", id: "sn_1", reason: "spoken").json
            ),
        ]
        let incremental = try Projector(databaseURL: base.appending(path: "db/inc.sqlite"))
        for event in events { try incremental.apply(event) }
        let replay = try Projector(databaseURL: base.appending(path: "db/replay.sqlite"))
        try replay.rebuild(from: events, clock: SelfNoteTestClock(fixedDate))
        XCTAssertEqual(try incremental.selfNotes(), try replay.selfNotes())
        let note = try XCTUnwrap(try incremental.selfNotes().first)
        XCTAssertEqual(note.status, "closed")
        XCTAssertEqual(note.closeReason, "spoken")
        XCTAssertEqual(note.sourceSeqs, [100])
    }

    func testCloseOnAlreadyClosedIsIdempotentInProjection() throws {
        let projector = try Projector(databaseURL: base.appending(path: "db/idem.sqlite"))
        let add = SelfNotePayload(
            op: "add", id: "sn_9", kind: "say", text: "嗯", sourceSeqs: [1], expireAt: nil
        ).json
        let events = [
            LedgerEvent(seq: 1, ts: "2026-12-30T09:00:00.000+08:00", type: .selfNote, source: .assistant, payload: add),
            LedgerEvent(
                seq: 2, ts: "2026-12-30T09:01:00.000+08:00", type: .selfNote, source: .assistant,
                payload: SelfNotePayload(op: "close", id: "sn_9", reason: "dropped").json
            ),
            LedgerEvent(
                seq: 3, ts: "2026-12-30T09:02:00.000+08:00", type: .selfNote, source: .assistant,
                payload: SelfNotePayload(op: "close", id: "sn_9", reason: "spoken").json
            ),
        ]
        for event in events { try projector.apply(event) }
        let note = try XCTUnwrap(try projector.selfNote(id: "sn_9"))
        XCTAssertEqual(note.status, "closed")
        XCTAssertEqual(note.closeReason, "dropped", "已关闭行再 close 不覆盖")
    }

    // MARK: - 上下文注入

    func testContextInjectsOpenSelfNotesAtMostFiveAndOmitsWhenEmpty() throws {
        let persona = try TestFixtures.loadPersona()
        let assembler = ContextAssembler(persona: persona)
        let now = fixedDate
        let profile = "# 当前画像\n"

        let empty = assembler.build(
            input: "早", channel: "s", history: [], profile: profile, now: now
        )
        XCTAssertFalse(empty.dynamic.contains("【你留着的自记】"), "没有自记时旧上下文不出现这段")
        XCTAssertEqual(empty.dynamic, "【此刻】\(Timestamp.minuteString(from: now)) · 渠道 S\n\n【用户说】早")

        var notes: [ProjectedSelfNote] = []
        for index in 0..<6 {
            let kind: String = index % 2 == 0 ? "say" : "look"
            let expire: String = "2026-12-31T0\(index):00:00.000+08:00"
            let seq = Int64(100 + index)
            let created = Int64(index + 1)
            notes.append(ProjectedSelfNote(
                id: "sn_\(index)", kind: kind, text: "念头 \(index)",
                sourceSeqs: [seq], status: "open", expireAt: expire,
                createdSeq: created, updatedSeq: created
            ))
        }
        let withNotes = assembler.build(
            input: "早", channel: "s", history: [], profile: profile, now: now, selfNotes: notes
        )
        let expectedBlock = """
        【你留着的自记】（只读；要关就 self_note close）
        - sn_0 [say] 念头 0（出处 100）
        - sn_1 [look] 念头 1（出处 101）
        - sn_2 [say] 念头 2（出处 102）
        - sn_3 [look] 念头 3（出处 103）
        - sn_4 [say] 念头 4（出处 104）
        """
        XCTAssertTrue(withNotes.dynamic.hasSuffix(expectedBlock), withNotes.dynamic)
        XCTAssertFalse(withNotes.dynamic.contains("sn_5"), "最多列 5 条")
        XCTAssertTrue(withNotes.dynamic.contains("【用户说】早"))

        // closed 不进注入
        let closedOnly = assembler.build(
            input: "早", channel: "s", history: [], profile: profile, now: now,
            selfNotes: [ProjectedSelfNote(
                id: "sn_c", kind: "say", text: "收起", sourceSeqs: [1],
                status: "closed", createdSeq: 1, updatedSeq: 2
            )]
        )
        XCTAssertFalse(closedOnly.dynamic.contains("【你留着的自记】"))
    }

    func testOpenSelfNotesSortedByNearestExpiry() throws {
        let projector = try Projector(databaseURL: base.appending(path: "db/sort.sqlite"))
        let now = fixedDate
        let events: [LedgerEvent] = [
            LedgerEvent(
                seq: 1, ts: "2026-12-30T09:00:00.000+08:00", type: .selfNote, source: .assistant,
                payload: SelfNotePayload(
                    op: "add", id: "sn_late", kind: "followup", text: "晚过期",
                    sourceSeqs: [1], expireAt: Timestamp.string(from: now.addingTimeInterval(72 * 3600))
                ).json
            ),
            LedgerEvent(
                seq: 2, ts: "2026-12-30T09:01:00.000+08:00", type: .selfNote, source: .assistant,
                payload: SelfNotePayload(
                    op: "add", id: "sn_soon", kind: "say", text: "早过期",
                    sourceSeqs: [1], expireAt: Timestamp.string(from: now.addingTimeInterval(3600))
                ).json
            ),
        ]
        for event in events { try projector.apply(event) }
        XCTAssertEqual(try projector.openSelfNotes(now: now).map(\.id), ["sn_soon", "sn_late"])
    }
}
