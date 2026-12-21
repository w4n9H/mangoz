import XCTest
import MangoZKit
@testable import MangoZCore

final class ProjectionTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let fixedTS = "2023-11-15T14:13:20.000+08:00"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-proj-\(UUID().uuidString)", directoryHint: .isDirectory)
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

    private func makeWriter(log: EventLog) -> LedgerWriter {
        LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_0001" }))
    }

    private func ts(_ seq: Int64) -> String {
        String(format: "2026-12-18T09:31:%02d.000+08:00", seq % 60)
    }

    private func systemEvent(_ seq: Int64, op: String = "start") -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts(seq), type: .system, source: .system,
                    payload: SystemPayload(op: op, detail: "detail-\(seq)").json)
    }

    private func userEvent(_ seq: Int64, text: String, turn: String = "t_0001") -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts(seq), turn: turn, type: .userMessage, source: .user,
                    payload: UserMessagePayload(text: text, channel: "s").json)
    }

    private func snapshotEvent(_ seq: Int64, hash: String, turn: String = "t_0001") -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts(seq), turn: turn, type: .contextSnapshot, source: .system,
                    payload: ContextSnapshotPayload(
                        hash: hash, systemVersion: "p1-draft",
                        blocks: [.init(name: "system", tokens: 10), .init(name: "history", tokens: 20)]
                    ).json)
    }

    private func assistantEvent(
        _ seq: Int64, text: String, ctxHash: String, turn: String = "t_0001"
    ) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts(seq), turn: turn, type: .assistantMessage, source: .assistant,
                    payload: AssistantMessagePayload(
                        text: text, kind: "chat", ctxHash: ctxHash,
                        usage: TokenUsage(prompt: 30, completion: 5), grounding: .null
                    ).json)
    }

    /// Golden 对比时把 `meta.rebuilt_at`（重建时刻，非内容）剔掉。
    private func normalized(_ dump: [String: [[SQLValue]]]) -> [String: [[SQLValue]]] {
        var out = dump
        out["meta"] = out["meta"]?.filter { row in
            !(row.count >= 2 && row[0].stringValue == "rebuilt_at")
        }
        return out
    }

    // MARK: - Schema

    func testSchemaV1CreatesNineTablesFTSAndPragmas() throws {
        let projector = try Projector(databaseURL: dbURL)
        let names = try projector.box
            .rows("SELECT name FROM sqlite_master WHERE type IN ('table', 'index') ORDER BY name;")
            .compactMap { $0.first?.stringValue }
        for table in [
            "meta", "events", "messages", "episodes", "facts",
            "people", "procedures", "prospects", "growth_proposals", "recall_fts",
            "approvals", "pointers", "wakes",
        ] {
            XCTAssertTrue(names.contains(table), "缺表 \(table)")
        }
        for index in ["idx_events_type_ts", "idx_events_turn", "idx_messages_turn", "idx_prospects_due", "idx_wakes_due"] {
            XCTAssertTrue(names.contains(index), "缺索引 \(index)")
        }
        XCTAssertEqual(try projector.box.scalar("PRAGMA user_version;").intValue, 4)
        XCTAssertEqual(try projector.box.scalar("PRAGMA journal_mode;").stringValue?.lowercased(), "wal")
        XCTAssertEqual(try projector.box.scalar("PRAGMA foreign_keys;").intValue, 1)
        XCTAssertEqual(try projector.metaValue("schema_version"), "4")
        XCTAssertEqual(try projector.lastSeq(), 0)
        let messageColumns = try projector.box.rows("PRAGMA table_info(messages);")
            .compactMap { $0[1].stringValue }
        XCTAssertTrue(messageColumns.contains("blob"), "v2 的 messages 要有 blob 列")

        let dump = try projector.tableDump()
        for table in ["episodes", "facts", "people", "procedures", "prospects", "growth_proposals", "recall_fts"] {
            XCTAssertEqual(dump[table]?.count, 0, "\(table) 在 P1 应为空表")
        }
    }

    func testSchemaTooNewIsRejected() throws {
        let projector = try Projector(databaseURL: dbURL)
        try projector.box.execute("PRAGMA user_version = 5;")
        projector.close()
        XCTAssertThrowsError(try Projector(databaseURL: dbURL)) { error in
            XCTAssertEqual(error as? ProjectionError, .schemaTooNew(found: 5, supported: 4))
        }
    }

    func testSchemaV1DatabaseMigratesToV2PreservingRows() throws {
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let raw = try SQLiteBox(path: dbURL.path)
        try raw.execute(Schema.v1DDL)
        try raw.execute("PRAGMA user_version = 1;")
        try raw.run("INSERT INTO meta(key, value) VALUES('schema_version', '1');")
        try raw.run("INSERT INTO messages(seq, turn, role, kind, text, ts) VALUES(1, 't_1', 'user', 'chat', '早', ?);",
                    [.text(ts(1))])
        raw.close()

        let projector = try Projector(databaseURL: dbURL)
        XCTAssertEqual(try projector.box.scalar("PRAGMA user_version;").intValue, 4)
        XCTAssertEqual(try projector.metaValue("schema_version"), "4")
        XCTAssertEqual(try projector.messages(), [
            ProjectedMessage(seq: 1, turn: "t_1", role: "user", kind: "chat",
                             text: "早", ts: ts(1), ctxHash: nil, blob: nil),
        ])
        XCTAssertNil(try projector.box.scalar("SELECT blob FROM messages WHERE seq = 1;").stringValue)
        XCTAssertNoThrow(try projector.box.scalar("SELECT blob FROM messages LIMIT 0;"))
        // v1 → v3 新建 approvals / pointers（旧表不动）
        XCTAssertNoThrow(try projector.box.scalar("SELECT id FROM approvals LIMIT 0;"))
        XCTAssertNoThrow(try projector.box.scalar("SELECT id FROM pointers LIMIT 0;"))
    }

    func testSchemaV2DatabaseMigratesToV3PreservingRows() throws {
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let raw = try SQLiteBox(path: dbURL.path)
        try raw.execute(Schema.v1DDL)
        try raw.execute("ALTER TABLE messages ADD COLUMN blob TEXT;")
        try raw.execute("PRAGMA user_version = 2;")
        try raw.run("INSERT INTO meta(key, value) VALUES('schema_version', '2');")
        try raw.run("INSERT INTO messages(seq, turn, role, kind, text, ts, blob) VALUES(2, 't_2', 'user', 'chat', '早', ?, NULL);",
                    [.text(ts(2))])
        raw.close()

        let projector = try Projector(databaseURL: dbURL)
        XCTAssertEqual(try projector.box.scalar("PRAGMA user_version;").intValue, 4)
        XCTAssertEqual(try projector.metaValue("schema_version"), "4")
        XCTAssertEqual(try projector.messages().map(\.text), ["早"])
        XCTAssertEqual(try projector.approvals(), [])
        XCTAssertEqual(try projector.pointers(), [])
    }

    // MARK: - P3.3：tool / approval / pointer / meta 配置

    private func toolCallEvent(
        _ seq: Int64, callID: String = "call_1", tool: String = "read",
        args: JSONValue = .object(["path": .string("README.md")]),
        effect: Effect = .read, gate: GatePolicy = .auto, turn: String = "t_0001"
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(seq), turn: turn, type: .toolCall, source: .tool,
            payload: ToolCallPayload(callID: callID, tool: tool, args: args, effect: effect, gate: gate).json
        )
    }

    private func toolResultEvent(
        _ seq: Int64, callID: String = "call_1", tool: String = "read",
        status: ToolResultStatus = .ok, content: String = "第 1 行", summary: String = "读了 README.md",
        approval: String? = nil, receiptID: String? = nil,
        pointer: JSONValue? = nil, errorKind: ToolErrorKind? = nil, message: String? = nil,
        turn: String = "t_0001"
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(seq), turn: turn, type: .toolResult, source: .tool,
            payload: ToolResultPayload(
                callID: callID, tool: tool, status: status, content: content, summary: summary,
                durationMS: 12, errorKind: errorKind, message: message,
                approval: approval, receiptID: receiptID, pointer: pointer
            ).json
        )
    }

    private func approvalEvent(
        _ seq: Int64, id: String = "appr_1", callID: String = "call_9", callSeq: Int64 = 0,
        tool: String = "write", status: ApprovalStatus = .requested,
        expiresAt: String = "2026-12-18T10:03:10.000+08:00",
        receiptID: String? = nil
    ) -> LedgerEvent {
        let preview = ApprovalPreview(
            title: "写文件 · write",
            lines: ["目标：/tmp/out.txt", "内容：你好"],
            effect: "write",
            note: "在工作区外写文件"
        )
        return LedgerEvent(
            seq: seq, ts: ts(seq), turn: "t_0001", type: .approval, source: .tool,
            payload: ApprovalPayload(
                id: id, callID: callID, callSeq: callSeq, tool: tool, preview: preview,
                status: status, expiresAt: expiresAt, receiptID: receiptID
            ).json
        )
    }

    private func configEvent(_ seq: Int64, key: String, value: JSONValue) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(seq), type: .system, source: .system,
            payload: SystemPayload(op: "config", detail: "", key: key, value: value).json
        )
    }

    func testP33FoldsApprovalsPointersAndMetaConfigs() throws {
        let projector = try Projector(databaseURL: dbURL)
        let events = [
            systemEvent(1),
            toolCallEvent(2, callID: "call_1", tool: "read"),
            toolResultEvent(3, callID: "call_1", tool: "read"),
            toolCallEvent(4, callID: "call_2", tool: "pointer"),
            toolResultEvent(
                5, callID: "call_2", tool: "pointer", content: "记下指针 ptr_1",
                summary: "pin 指针",
                pointer: .object([
                    "id": .string("ptr_1"), "ref": .string("/tmp/note.txt"),
                    "hash": .string("abc123"), "at": .string(ts(5)),
                ])
            ),
            toolCallEvent(6, callID: "call_9", tool: "write", effect: .write, gate: .inWorkspace),
            toolResultEvent(
                7, callID: "call_9", tool: "write", status: .pendingApproval,
                content: "", summary: "等你确认", approval: "appr_1"
            ),
            approvalEvent(8, callSeq: 6),
            approvalEvent(9, status: .approved),
            toolResultEvent(
                10, callID: "call_9", tool: "write", content: "写了 /tmp/out.txt",
                summary: "写了 1 个文件", approval: "appr_1", receiptID: "rcpt_appr_1"
            ),
            configEvent(11, key: "image", value: .object(["quality": .string("best")])),
            configEvent(12, key: "workspace", value: .object(["roots": .array([.string("/Users/x/Desktop")])])),
            // 非法配置忽略（不覆盖既有 meta）
            configEvent(13, key: "image", value: .object(["quality": .string("bogus")])),
            configEvent(14, key: "workspace", value: .object(["roots": .string("nope")])),
        ]
        try projector.apply(events)

        let approvals = try projector.approvals()
        XCTAssertEqual(approvals.count, 1)
        let approval = try XCTUnwrap(approvals.first)
        XCTAssertEqual(approval.id, "appr_1")
        XCTAssertEqual(approval.tool, "write")
        XCTAssertEqual(approval.callSeq, 6)
        XCTAssertEqual(approval.status, "approved")
        XCTAssertEqual(approval.requestedSeq, 8)
        XCTAssertEqual(approval.decidedSeq, 9)
        XCTAssertEqual(approval.receiptID, "rcpt_appr_1")
        XCTAssertEqual(approval.preview.lines, ["目标：/tmp/out.txt", "内容：你好"])

        let pointers = try projector.pointers()
        XCTAssertEqual(pointers.count, 1)
        XCTAssertEqual(pointers.first?.id, "ptr_1")
        XCTAssertEqual(pointers.first?.ref, "/tmp/note.txt")
        XCTAssertEqual(pointers.first?.hash, "abc123")
        XCTAssertEqual(pointers.first?.createdSeq, 5)
        XCTAssertEqual(pointers.first?.updatedSeq, 5)
        XCTAssertEqual(try projector.pointer(id: "ptr_1"), pointers.first)
        XCTAssertNil(try projector.pointer(id: "missing"))

        XCTAssertEqual(try XCTUnwrap(projector.metaValue("image")), #"{"quality":"best"}"#)
        XCTAssertEqual(
            try XCTUnwrap(projector.metaValue("workspace")),
            #"{"roots":["/Users/x/Desktop"]}"#
        )
    }

    func testP33PointerRepinUpdatesRow() throws {
        let projector = try Projector(databaseURL: dbURL)
        try projector.apply([
            toolResultEvent(1, callID: "c1", tool: "pointer", pointer: .object([
                "id": .string("ptr_1"), "ref": .string("/tmp/a"), "hash": .string("h1"), "at": .string(ts(1)),
            ])),
            toolResultEvent(2, callID: "c2", tool: "pointer", pointer: .object([
                "id": .string("ptr_1"), "ref": .string("/tmp/a"), "hash": .string("h2"), "at": .string(ts(2)),
            ])),
        ])
        let pointer = try XCTUnwrap(projector.pointer(id: "ptr_1"))
        XCTAssertEqual(pointer.hash, "h2")
        XCTAssertEqual(pointer.createdSeq, 1)
        XCTAssertEqual(pointer.updatedSeq, 2)
    }

    func testP33GoldenToolEventsMatchFullReplay() throws {
        let events = [
            systemEvent(1),
            userEvent(2, text: "今天有点累"),
            snapshotEvent(3, hash: "ctx-a"),
            assistantEvent(4, text: "那就早点睡。", ctxHash: "ctx-a"),
            toolCallEvent(5, callID: "call_1", tool: "read"),
            toolResultEvent(6, callID: "call_1", tool: "read"),
            approvalEvent(7, callSeq: 5),
            approvalEvent(8, status: .rejected),
            toolResultEvent(9, callID: "call_9", tool: "write", status: .ok, approval: "appr_1",
                            receiptID: "rcpt_appr_1"),
            configEvent(10, key: "image", value: .object(["quality": .string("fast")])),
            configEvent(11, key: "workspace", value: .object(["roots": .array([.string("/tmp/work")])])),
        ]

        let incremental = try Projector(databaseURL: dbURL)
        for event in events { try incremental.apply(event) }
        let incrementalDump = normalized(try incremental.tableDump())

        let replay = try Projector(databaseURL: root.appending(path: "db/replay.sqlite"))
        try replay.rebuild(from: events, clock: FixedClock(fixedDate))
        let replayDump = normalized(try replay.tableDump())

        XCTAssertEqual(incrementalDump, replayDump, "带 tool/approval/config 的事件逐步 apply 与整库重放必须相等")
        XCTAssertEqual(try replay.approvals().first?.status, "rejected")
        XCTAssertEqual(try replay.metaValue("image"), #"{"quality":"fast"}"#)
        XCTAssertEqual(try replay.metaValue("workspace"), #"{"roots":["/tmp/work"]}"#)
    }

    // MARK: - 折叠

    func testApplyFoldsEventsAndMessages() throws {
        let projector = try Projector(databaseURL: dbURL)
        let events = [
            systemEvent(1),
            userEvent(2, text: "早"),
            snapshotEvent(3, hash: "ctx0001"),
            assistantEvent(4, text: "早。", ctxHash: "ctx0001"),
            LedgerEvent(seq: 5, ts: ts(5), type: .wake, source: .timer,
                        payload: .object(["trigger": .string("timer")])),
        ]
        for event in events {
            try projector.apply(event)
        }

        XCTAssertEqual(try projector.lastSeq(), 5)
        XCTAssertEqual(try projector.messages(), [
            ProjectedMessage(seq: 2, turn: "t_0001", role: "user", kind: "chat",
                             text: "早", ts: ts(2), ctxHash: nil),
            ProjectedMessage(seq: 4, turn: "t_0001", role: "assistant", kind: "chat",
                             text: "早。", ts: ts(4), ctxHash: "ctx0001"),
        ])

        let rows = try projector.box.rows(
            "SELECT seq, type, turn, source, origin_seq FROM events ORDER BY seq;"
        )
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(rows.map { $0[0].intValue }, [1, 2, 3, 4, 5])
        XCTAssertEqual(rows.map { $0[1].stringValue }, [
            "system", "user_message", "context_snapshot", "assistant_message", "wake",
        ])
        XCTAssertEqual(rows[1][2].stringValue, "t_0001")
        XCTAssertEqual(rows[1][3].stringValue, "user")
        XCTAssertEqual(rows[4][3].stringValue, "timer")

        // payload 列是可解析的确定性 JSON
        let payloadText = try XCTUnwrap(
            projector.box.scalar("SELECT payload FROM events WHERE seq = 2;").stringValue
        )
        let payload = try JSONDecoder().decode(JSONValue.self, from: Data(payloadText.utf8))
        XCTAssertEqual(UserMessagePayload(json: payload), UserMessagePayload(text: "早", channel: "s"))
    }

    func testApplyIsIdempotent() throws {
        let projector = try Projector(databaseURL: dbURL)
        let events = [
            systemEvent(1), userEvent(2, text: "早"), snapshotEvent(3, hash: "h"),
            assistantEvent(4, text: "早。", ctxHash: "h"),
        ]
        try projector.apply(events)
        let once = try projector.tableDump()
        try projector.apply(events)
        let twice = try projector.tableDump()
        XCTAssertEqual(once, twice)
        XCTAssertEqual(try projector.lastSeq(), 4)
    }

    func testApplyDoesNotMoveLastSeqBackwards() throws {
        let projector = try Projector(databaseURL: dbURL)
        try projector.apply([systemEvent(1), userEvent(2, text: "早")])
        try projector.apply(systemEvent(1))
        XCTAssertEqual(try projector.lastSeq(), 2)
    }

    // MARK: - Golden

    func testGoldenIncrementalApplyEqualsFullReplay() throws {
        let events = [
            systemEvent(1),
            userEvent(2, text: "今天有点累"),
            snapshotEvent(3, hash: "ctx-a"),
            assistantEvent(4, text: "那就早点睡。", ctxHash: "ctx-a"),
            LedgerEvent(seq: 5, ts: ts(5), type: .wake, source: .rhythm,
                        payload: .object(["trigger": .string("rhythm")])),
            userEvent(6, text: "明天九点叫我", turn: "t_0002"),
            snapshotEvent(7, hash: "ctx-b", turn: "t_0002"),
            assistantEvent(8, text: "好。", ctxHash: "ctx-b", turn: "t_0002"),
        ]

        let incremental = try Projector(databaseURL: dbURL)
        for event in events {
            try incremental.apply(event)
        }
        let incrementalDump = normalized(try incremental.tableDump())
        let incrementalMessages = try incremental.messages()

        let replayURL = root.appending(path: "db/replay.sqlite")
        let replay = try Projector(databaseURL: replayURL)
        try replay.rebuild(from: events, clock: FixedClock(fixedDate))
        let replayDump = normalized(try replay.tableDump())

        XCTAssertEqual(incrementalDump, replayDump, "逐步 apply 与整库重放必须逐表逐行相等")
        XCTAssertEqual(incrementalMessages, try replay.messages())
        XCTAssertEqual(incrementalMessages.map(\.seq), [2, 4, 6, 8])
        XCTAssertEqual(try replay.metaValue("rebuilt_at"), Timestamp.string(from: fixedDate))
        XCTAssertEqual(try replay.lastSeq(), 8)
    }

    // MARK: - 启动追平 / 重建

    func testCatchUpAppliesDeltaAndMatchesFullReplay() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let e1 = try await writer.appendSystem(op: "start")
        let e2 = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_0001")
        let e3 = try await writer.appendContextSnapshot(
            hash: "ctx-a", systemVersion: "p1-draft",
            blocks: [.init(name: "system", tokens: 10)], turn: "t_0001"
        )
        let e4 = try await writer.appendAssistantMessage(
            text: "早。", ctxHash: "ctx-a", usage: TokenUsage(prompt: 10, completion: 2), turn: "t_0001"
        )
        let e5 = try await writer.appendUserMessage(text: "再睡五分钟", channel: "m", turn: "t_0002")
        let e6 = try await writer.appendAssistantMessage(
            text: "行。", ctxHash: "ctx-b", usage: nil, turn: "t_0002"
        )

        let projector = try Projector(databaseURL: dbURL)
        try projector.apply([e1, e2, e3])
        XCTAssertEqual(try projector.lastSeq(), 3)
        projector.close()

        let outcome = try await ProjectionSync.catchUp(
            databaseURL: dbURL, reader: LedgerReader(log: log), clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(outcome.action, .caughtUp(applied: 3))
        XCTAssertEqual(outcome.lastSeq, 6)
        XCTAssertEqual(outcome.skippedLines, 0)

        let caughtUp = try Projector(databaseURL: dbURL)
        let caughtUpDump = normalized(try caughtUp.tableDump())

        let replay = try Projector(databaseURL: root.appending(path: "db/replay.sqlite"))
        try replay.rebuild(from: [e1, e2, e3, e4, e5, e6], clock: FixedClock(fixedDate))

        XCTAssertEqual(caughtUpDump, normalized(try replay.tableDump()))
        XCTAssertEqual(try caughtUp.messages().map(\.seq), [2, 4, 5, 6])

        let again = try await ProjectionSync.catchUp(
            databaseURL: dbURL, reader: LedgerReader(log: log), clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(again.action, .upToDate)
        XCTAssertEqual(again.lastSeq, 6)
    }

    func testCatchUpRebuildsWhenDatabaseMissingAndAppendsRebuildEvent() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        _ = try await writer.appendSystem(op: "start")
        _ = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_0001")
        _ = try await writer.appendAssistantMessage(text: "早。", ctxHash: "ctx-a", usage: nil, turn: "t_0001")
        // 先建过一个库，再删掉（模拟手测 4）
        let old = try Projector(databaseURL: dbURL)
        old.close()
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: dbURL.path + suffix)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }

        let outcome = try await ProjectionSync.catchUp(
            databaseURL: dbURL,
            reader: LedgerReader(log: log),
            writer: writer,
            clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(outcome.action, .rebuilt(reason: "database missing"))
        XCTAssertEqual(outcome.lastSeq, 4)

        let ledger = try LedgerReader(log: log).readAll()
        XCTAssertEqual(ledger.map(\.seq), [1, 2, 3, 4])
        XCTAssertEqual(ledger.last?.type, .system)
        let rebuildPayload = SystemPayload(json: ledger.last?.payload ?? .null)
        XCTAssertEqual(rebuildPayload.op, "rebuild")
        XCTAssertEqual(rebuildPayload.detail, "database missing")

        let projector = try Projector(databaseURL: dbURL)
        XCTAssertEqual(try projector.lastSeq(), 4)
        XCTAssertEqual(try projector.messages().map(\.text), ["早", "早。"])
        XCTAssertEqual(try projector.metaValue("rebuilt_at"), Timestamp.string(from: fixedDate))
    }

    func testCatchUpRebuildsWhenDatabaseIsAheadOfLedger() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let e1 = try await writer.appendSystem(op: "start")
        let e2 = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_0001")

        let projector = try Projector(databaseURL: dbURL)
        let phantom = LedgerEvent(seq: 99, ts: ts(99), type: .system, source: .system,
                                  payload: SystemPayload(op: "start").json)
        try projector.apply([e1, e2, phantom])
        XCTAssertEqual(try projector.lastSeq(), 99)
        projector.close()

        let outcome = try await ProjectionSync.catchUp(
            databaseURL: dbURL, reader: LedgerReader(log: log), clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(outcome.action, .rebuilt(reason: "database ahead of ledger (last_seq 99 > ledger max 2)"))
        XCTAssertEqual(outcome.lastSeq, 2)

        let backup = URL(fileURLWithPath: dbURL.path + ".bak")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path), "原库要改名 mangoz.sqlite.bak")

        let rebuilt = try Projector(databaseURL: dbURL)
        XCTAssertEqual(try rebuilt.lastSeq(), 2)
        XCTAssertEqual(try rebuilt.tableDump()["events"]?.compactMap { $0.first?.intValue }, [1, 2])
        XCTAssertEqual(try rebuilt.messages().map(\.seq), [2])
    }

    func testProjectionFailureDoesNotRollbackLedgerAndRecoversOnCatchUp() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try Projector(databaseURL: dbURL)

        let e1 = try await writer.appendSystem(op: "start")
        let e2 = try await writer.appendUserMessage(text: "早", channel: "s", turn: "t_0001")
        try projector.apply([e1, e2])
        XCTAssertEqual(try projector.lastSeq(), 2)

        // 投影挂掉（关库后写必失败）
        projector.close()
        let e3 = try await writer.appendAssistantMessage(
            text: "早。", ctxHash: "ctx-a", usage: nil, turn: "t_0001"
        )
        XCTAssertEqual(e3.seq, 3)
        XCTAssertThrowsError(try projector.apply(e3))

        // 账本不回滚：事件还在
        XCTAssertEqual(try LedgerReader(log: log).readAll().map(\.seq), [1, 2, 3])

        let reopened = try Projector(databaseURL: dbURL)
        XCTAssertEqual(try reopened.lastSeq(), 2, "失败的那次 apply 不能推进 last_seq")
        reopened.close()

        let outcome = try await ProjectionSync.catchUp(
            databaseURL: dbURL, reader: LedgerReader(log: log), clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(outcome.action, .caughtUp(applied: 1))
        XCTAssertEqual(outcome.lastSeq, 3)

        let final = try Projector(databaseURL: dbURL)
        XCTAssertEqual(try final.lastSeq(), 3)
        XCTAssertEqual(try final.messages().map(\.seq), [2, 3])
    }
}
