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
            "approvals", "pointers", "wakes", "self_notes",
        ] {
            XCTAssertTrue(names.contains(table), "缺表 \(table)")
        }
        for index in ["idx_events_type_ts", "idx_events_turn", "idx_messages_turn", "idx_prospects_due", "idx_wakes_due", "idx_self_notes_open", "idx_wakes_owner"] {
            XCTAssertTrue(names.contains(index), "缺索引 \(index)")
        }
        XCTAssertEqual(try projector.box.scalar("PRAGMA user_version;").intValue, 5)
        XCTAssertEqual(try projector.box.scalar("PRAGMA journal_mode;").stringValue?.lowercased(), "wal")
        XCTAssertEqual(try projector.box.scalar("PRAGMA foreign_keys;").intValue, 1)
        XCTAssertEqual(try projector.metaValue("schema_version"), "5")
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
        try projector.box.execute("PRAGMA user_version = 6;")
        projector.close()
        XCTAssertThrowsError(try Projector(databaseURL: dbURL)) { error in
            XCTAssertEqual(error as? ProjectionError, .schemaTooNew(found: 6, supported: 5))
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
        XCTAssertEqual(try projector.box.scalar("PRAGMA user_version;").intValue, 5)
        XCTAssertEqual(try projector.metaValue("schema_version"), "5")
        XCTAssertEqual(try projector.messages(), [
            ProjectedMessage(seq: 1, turn: "t_1", role: "user", kind: "chat",
                             text: "早", ts: ts(1), ctxHash: nil, blob: nil),
        ])
        XCTAssertNil(try projector.box.scalar("SELECT blob FROM messages WHERE seq = 1;").stringValue)
        XCTAssertNoThrow(try projector.box.scalar("SELECT blob FROM messages LIMIT 0;"))
        // v1 → v3 新建 approvals / pointers（旧表不动）
        XCTAssertNoThrow(try projector.box.scalar("SELECT id FROM approvals LIMIT 0;"))
        XCTAssertNoThrow(try projector.box.scalar("SELECT id FROM pointers LIMIT 0;"))
        // v5 新建 self_notes（旧表不动）
        XCTAssertNoThrow(try projector.box.scalar("SELECT id FROM self_notes LIMIT 0;"))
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
        XCTAssertEqual(try projector.box.scalar("PRAGMA user_version;").intValue, 5)
        XCTAssertEqual(try projector.metaValue("schema_version"), "5")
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

    // MARK: - P6.2：onboarding / drift meta 与 growth 读模型

    private func sampleDriftReport(ranAt: String = "2026-12-21T08:00:00.000+08:00") -> DriftProbeReport {
        let results = (0..<5).map { index in
            DriftProbeResult(
                probe: String(format: "%02d", index + 1),
                name: DriftProbes.probeNames[index],
                status: "green", detail: "正常 \(index + 1)"
            )
        }
        return DriftProbeReport(
            week: "2026-W52",
            windowStart: "2026-12-21T00:00:00.000+08:00",
            windowEnd: "2026-12-28T00:00:00.000+08:00",
            ranAt: ranAt, results: results
        )
    }

    private func onboardingSystemEvent(_ seq: Int64, answers: OnboardingAnswers) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(seq), type: .system, source: .onboarding,
            payload: SystemPayload(op: "onboarding", detail: "", key: "answers", value: answers.json).json
        )
    }

    private func driftSystemEvent(_ seq: Int64, report: DriftProbeReport) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(seq), type: .system, source: .system,
            payload: SystemPayload(op: "drift", detail: "", key: "probe", value: report.json).json
        )
    }

    func testP62WriterAppendsOnboardingAndDriftReportEvents() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let start = try await writer.appendSystem(op: "start")
        XCTAssertEqual(start.seq, 1)

        let answers = OnboardingAnswers(
            name: "小满", focus: "写代码", avoid: "家里的事",
            quietStart: "23:30", quietEnd: "08:00", ritual: "周一早上的一句问候",
            proactive: .balanced
        )
        let onboarding = try await writer.appendOnboarding(answers)
        XCTAssertEqual(onboarding.seq, 2)
        XCTAssertEqual(onboarding.type, .system)
        XCTAssertEqual(onboarding.source, .onboarding)
        XCTAssertNil(onboarding.turn)
        let onboardingPayload = SystemPayload(json: onboarding.payload)
        XCTAssertEqual(onboardingPayload.op, "onboarding")
        XCTAssertEqual(onboardingPayload.detail, "")
        XCTAssertEqual(onboardingPayload.key, "answers")
        XCTAssertEqual(onboardingPayload.value, answers.json)

        let report = sampleDriftReport()
        let drift = try await writer.appendDriftReport(report)
        XCTAssertEqual(drift.seq, 3)
        XCTAssertEqual(drift.type, .system)
        XCTAssertEqual(drift.source, .system)
        let driftPayload = SystemPayload(json: drift.payload)
        XCTAssertEqual(driftPayload.op, "drift")
        XCTAssertEqual(driftPayload.detail, "")
        XCTAssertEqual(driftPayload.key, "probe")
        XCTAssertEqual(driftPayload.value, report.json)

        let lines = try LedgerReader(log: log).readAll()
        XCTAssertEqual(lines.map(\.seq), [1, 2, 3])
        XCTAssertEqual(lines[1], onboarding)
        XCTAssertEqual(lines[2], drift)
    }

    func testP62SystemOnboardingAndDriftFoldIntoMeta() throws {
        let projector = try Projector(databaseURL: dbURL)
        XCTAssertNil(try projector.onboardingAnswers())
        XCTAssertNil(try projector.driftReport())
        XCTAssertNil(try projector.metaValue("onboarding"))
        XCTAssertNil(try projector.metaValue("drift"))

        let first = OnboardingAnswers(
            name: "小满", focus: "写代码", avoid: "家里的事",
            quietStart: "23:30", quietEnd: "08:00", ritual: "周一早上的一句问候",
            proactive: .quiet
        )
        let second = OnboardingAnswers(
            name: "阿满", quietStart: "22:00", quietEnd: "07:00",
            proactive: .active, skipped: ["focus", "avoid", "ritual"]
        )
        let report = sampleDriftReport()
        let invalidReport = DriftProbeReport(
            week: "2026-W52",
            windowStart: "2026-12-21T00:00:00.000+08:00",
            windowEnd: "2026-12-28T00:00:00.000+08:00",
            ranAt: "2026-12-22T08:00:00.000+08:00",
            results: Array(report.results.prefix(4))
        )
        let events = [
            systemEvent(1),
            onboardingSystemEvent(2, answers: first),
            // 编辑保存：最新一条覆盖 meta
            onboardingSystemEvent(3, answers: second),
            // 非法 onboarding / 错 key / 非对象 → 忽略，保留旧 meta
            LedgerEvent(seq: 4, ts: ts(4), type: .system, source: .onboarding,
                        payload: SystemPayload(op: "onboarding", detail: "", key: "answers",
                                               value: .string("broken")).json),
            LedgerEvent(seq: 5, ts: ts(5), type: .system, source: .onboarding,
                        payload: SystemPayload(op: "onboarding", detail: "", key: "other",
                                               value: first.json).json),
            LedgerEvent(seq: 6, ts: ts(6), type: .system, source: .onboarding,
                        payload: SystemPayload(op: "onboarding", detail: "", key: "answers").json),
            driftSystemEvent(7, report: report),
            // 4 行非法报告 / 错 key 忽略
            driftSystemEvent(8, report: invalidReport),
            LedgerEvent(seq: 9, ts: ts(9), type: .system, source: .system,
                        payload: SystemPayload(op: "drift", detail: "", key: "other",
                                               value: report.json).json),
        ]
        try projector.apply(events)

        let onboardingText = try XCTUnwrap(projector.metaValue("onboarding"))
        XCTAssertEqual(onboardingText, second.canonicalJSON)
        XCTAssertEqual(try projector.onboardingAnswers(), second)
        let driftText = try XCTUnwrap(projector.metaValue("drift"))
        XCTAssertEqual(driftText, report.canonicalJSON)
        XCTAssertEqual(try projector.driftReport(), report)

        // 逐字节键序稳定（键排序、无多余空格）
        XCTAssertTrue(onboardingText.hasPrefix(#"{"answer_length":"concise","name":"阿满","presence":"adaptive","proactive":"active","quiet_end":"07:00","quiet_start":"22:00","reply_style":"conclusion_first","skipped":["avoid","focus","ritual"]}"#))
        XCTAssertTrue(driftText.hasPrefix(#"{"failed":0,"ran_at":"2026-12-21T08:00:00.000+08:00","results":[{"detail":"正常 1","name":"还会拒绝吗","probe":"01","status":"green"},"#))

        // 重新打开仍是同一 meta
        projector.close()
        let reopened = try Projector(databaseURL: dbURL)
        XCTAssertEqual(try reopened.onboardingAnswers(), second)
        XCTAssertEqual(try reopened.driftReport(), report)
    }

    func testP62GrowthProposalsReadAPI() throws {
        let projector = try Projector(databaseURL: dbURL)
        let styleArgs: JSONValue = .object(["trait": .string("说话"), "note": .string("先结论")])
        let prospectArgs: JSONValue = .object(["kind": .string("promise"), "title": .string("回电话")])
        let modelArgs: JSONValue = .object(["topic": .string("咖啡"), "statement": .string("可能爱拿铁"), "origin": .string("inference")])
        func growth(_ seq: Int64, _ payload: GrowthPayload) -> LedgerEvent {
            LedgerEvent(seq: seq, ts: ts(seq), type: .growth, source: .nightly, payload: payload.json)
        }
        let events = [
            systemEvent(1),
            growth(2, GrowthPayload(op: "propose", tool: "style_note", proposalID: "gp_2",
                                    args: styleArgs, evidence: [1])),
            growth(3, GrowthPayload(op: "propose", tool: "prospective_add", proposalID: "gp_3",
                                    args: prospectArgs, evidence: [1, 2])),
            growth(4, GrowthPayload(op: "apply", tool: "prospective_add", proposalID: "gp_3",
                                    args: prospectArgs, evidence: [1, 2])),
            growth(5, GrowthPayload(op: "propose", tool: "user_model_propose", proposalID: "gp_5",
                                    args: modelArgs, evidence: [1])),
            growth(6, GrowthPayload(op: "reject", tool: "user_model_propose", proposalID: "gp_5",
                                    reason: "expired")),
            growth(7, GrowthPayload(op: "propose", tool: "style_note", proposalID: "gp_7",
                                    args: styleArgs, evidence: [1])),
            growth(8, GrowthPayload(op: "reject", tool: "style_note", proposalID: "gp_7",
                                    reason: "budget")),
            growth(9, GrowthPayload(op: "propose", tool: "style_note", proposalID: "gp_9",
                                    args: styleArgs, evidence: [1])),
        ]
        try projector.apply(events)

        let proposals = try projector.growthProposals()
        XCTAssertEqual(proposals.map(\.id), ["gp_2", "gp_3", "gp_5", "gp_7", "gp_9"])
        XCTAssertEqual(proposals[0].tool, "style_note")
        XCTAssertEqual(proposals[0].args, styleArgs)
        XCTAssertEqual(proposals[0].evidence, [1])
        XCTAssertEqual(proposals[0].status, "proposed")
        XCTAssertEqual(proposals[0].createdSeq, 2)
        XCTAssertNil(proposals[0].decidedSeq)

        XCTAssertEqual(proposals[1].tool, "prospective_add")
        XCTAssertEqual(proposals[1].args, prospectArgs)
        XCTAssertEqual(proposals[1].evidence, [1, 2])
        XCTAssertEqual(proposals[1].status, "accepted")
        XCTAssertEqual(proposals[1].createdSeq, 3)
        XCTAssertEqual(proposals[1].decidedSeq, 4)

        XCTAssertEqual(proposals[2].status, "expired")
        XCTAssertEqual(proposals[2].decidedSeq, 6)
        XCTAssertEqual(proposals[3].status, "rejected")
        XCTAssertEqual(proposals[3].decidedSeq, 8)
        XCTAssertEqual(proposals[4].status, "proposed")
        XCTAssertNil(proposals[4].decidedSeq)

        XCTAssertEqual(try projector.growthProposal(id: "gp_5"), proposals[2])
        XCTAssertEqual(try projector.growthProposal(id: "gp_9"), proposals[4])
        XCTAssertNil(try projector.growthProposal(id: "missing"))
    }

    func testP62UserModelProposeOriginInferenceWeight() throws {
        let projector = try Projector(databaseURL: dbURL)
        func growth(_ seq: Int64, tool: String, args: JSONValue) -> LedgerEvent {
            LedgerEvent(seq: seq, ts: ts(seq), type: .growth, source: .assistant,
                        payload: GrowthPayload(op: "apply", tool: tool, proposalID: "gp_\(seq)",
                                               args: args, evidence: [1]).json)
        }
        let events = [
            systemEvent(1),
            growth(2, tool: "user_model_propose", args: .object([
                "topic": .string("咖啡"), "statement": .string("可能爱拿铁"), "origin": .string("inference"),
            ])),
            growth(3, tool: "user_model_propose", args: .object([
                "topic": .string("茶"), "statement": .string("爱喝龙井"),
            ])),
            growth(4, tool: "user_model_propose", args: .object([
                "topic": .string("猫"), "statement": .string("养了猫"), "origin": .string("user_said"),
            ])),
            growth(5, tool: "style_note", args: .object([
                "trait": .string("说话"), "note": .string("先结论"), "origin": .string("inference"),
            ])),
            growth(6, tool: "user_model_propose", args: .object([
                "topic": .string("狗"), "statement": .string("怕狗"), "origin": .string("bogus"),
            ])),
        ]
        try projector.apply(events)

        let inference = try XCTUnwrap(projector.fact(id: "f_2"))
        XCTAssertEqual(inference.topic, "咖啡")
        XCTAssertEqual(inference.statement, "可能爱拿铁")
        XCTAssertEqual(inference.origin, "inference")
        XCTAssertEqual(inference.weight, 0.4, accuracy: 0.0001)
        XCTAssertEqual(inference.about, "self")

        let defaultOrigin = try XCTUnwrap(projector.fact(id: "f_3"))
        XCTAssertEqual(defaultOrigin.origin, "user_said")
        XCTAssertEqual(defaultOrigin.weight, 1.0, accuracy: 0.0001)

        let explicit = try XCTUnwrap(projector.fact(id: "f_4"))
        XCTAssertEqual(explicit.origin, "user_said")
        XCTAssertEqual(explicit.weight, 1.0, accuracy: 0.0001)

        let style = try XCTUnwrap(projector.fact(id: "f_5"))
        XCTAssertEqual(style.origin, "user_said")
        XCTAssertEqual(style.weight, 1.0, accuracy: 0.0001)
        XCTAssertEqual(style.topic, "说话")
        XCTAssertEqual(style.statement, "先结论")

        let bogus = try XCTUnwrap(projector.fact(id: "f_6"))
        XCTAssertEqual(bogus.origin, "user_said")
        XCTAssertEqual(bogus.weight, 1.0, accuracy: 0.0001)
    }
    // MARK: - P7.3 连接器 / 评估投影

    private func connectorEvent(_ seq: Int64, _ action: String, _ value: JSONValue) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(seq), type: .system, source: .system,
            payload: SystemPayload(op: "connector", detail: "", key: action, value: value).json
        )
    }

    private func evalEvent(_ seq: Int64, _ key: String, _ value: JSONValue) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(seq), type: .system, source: .system,
            payload: SystemPayload(op: "eval", detail: "", key: key, value: value).json
        )
    }

    private func sampleCard(week: String = "2026-W51") -> Scorecard {
        Scorecard(
            week: week,
            windowStart: "2026-12-14T00:00:00.000+08:00",
            windowEnd: "2026-12-21T00:00:00.000+08:00",
            generatedAt: "2026-12-22T10:00:00.000+08:00",
            truth: TrustScore(unsourcedClaims: 0, unsourcedDays: 0, sampleSize: 8),
            voice: VoiceScore(proactiveOpens: 2, usefulMarks: 1, chattyMarks: 0, acceptanceRate: 1),
            userTurns: 12
        )
    }

    func testP73ConnectorEventsFoldIntoMetaAndMatchPureState() throws {
        let projector = try Projector(databaseURL: dbURL)
        XCTAssertEqual(try projector.connectorStates(), [:])
        let events: [LedgerEvent] = [
            systemEvent(1),
            connectorEvent(2, "connect", .object([
                "connector": .string("calendar"), "status": .string("connected"),
                "scopes": .array([.string("calendar.read")]), "epoch": .int(1),
            ])),
            connectorEvent(3, "grant", .object(["connector": .string("calendar"), "scope": .string("calendar.write")])),
            connectorEvent(4, "subscribe", .object(["connector": .string("calendar"), "event": .string("calendar.event_near")])),
            connectorEvent(5, "seen", .object(["connector": .string("calendar"), "ids": .array([.string("a"), .string("b"), .string("a")])])),
            connectorEvent(6, "expire", .object(["connector": .string("mail"), "reason": .string("连续 3 次失败")])),
            connectorEvent(7, "revoke_scope", .object(["connector": .string("calendar"), "scope": .string("calendar.write")])),
            connectorEvent(8, "revoke", .object(["connector": .string("mail")])),
            // 非法值忽略
            connectorEvent(9, "connect", .object(["connector": .string("")])),
        ]
        try projector.apply(events)

        let states = try projector.connectorStates()
        XCTAssertEqual(states, ConnectorStates.current(events: events))
        let calendar = try XCTUnwrap(states["calendar"])
        XCTAssertEqual(calendar.status, .connected)
        XCTAssertEqual(calendar.scopes, ["calendar.read"])
        XCTAssertEqual(calendar.subscribed, ["calendar.event_near"])
        XCTAssertEqual(calendar.seen, ["a", "b"])
        XCTAssertEqual(calendar.epoch, 2)
        let mail = try XCTUnwrap(states["mail"])
        XCTAssertEqual(mail.status, .revoked)
        XCTAssertEqual(mail.scopes, [])

        let meta = try XCTUnwrap(try projector.metaValue("connectors"))
        XCTAssertTrue(meta.hasPrefix("{"))

        // rebuild 重放与增量 apply 一致
        let rebuilt = try Projector(databaseURL: root.appending(path: "db/rebuild-connectors.sqlite"))
        try rebuilt.rebuild(from: events)
        XCTAssertEqual(try rebuilt.connectorStates(), states)
    }

    func testP73EvalEventsFoldIntoMetaAndReadAPIs() throws {
        let projector = try Projector(databaseURL: dbURL)
        XCTAssertNil(try projector.scorecard())
        XCTAssertEqual(try projector.evalFeedback(), [])
        XCTAssertEqual(try projector.evalProfile(), .steady)
        XCTAssertEqual(try projector.evalPolicy(), .empty)
        XCTAssertEqual(try projector.evalRedlines(), [])
        XCTAssertNil(try projector.evalShadow())

        let card = sampleCard()
        let cardValue = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(card))
        let policy1 = EvalPolicy(proactiveDailyLimit: 2, thresholdVersion: "v1")
        let policy2 = EvalPolicy(quietStart: "22:00", quietEnd: "07:00")
        let red01 = RedlineRecord(id: "red01", action: "pause_proactive", week: "2026-W51", at: ts(9))
        let red01dup = RedlineRecord(id: "red01", action: "pause_proactive", week: "2026-W51", at: ts(10), detail: "updated")
        let red04 = RedlineRecord(id: "red04", action: "halve_daily_limit", week: "2026-W51", at: ts(11))
        let shadow: JSONValue = .object([
            "wake_id": .string("wk_1"), "path": .string("heartbeat"), "at": .string(ts(12)),
            "summary": .string("候选一句"), "why": .string("shadow.open"),
        ])
        let events: [LedgerEvent] = [
            systemEvent(1),
            evalEvent(2, "scorecard", cardValue),
            evalEvent(3, "profile", .object(["stage": .string("w2"), "reason": .string("manual"), "changed_at": .string(ts(3))])),
            evalEvent(4, "policy", policy1.json),
            evalEvent(5, "policy", policy2.json),
            evalEvent(6, "feedback", EvalFeedback(week: "2026-W51", targetSeq: 7, kind: .useful, at: ts(6)).json),
            evalEvent(7, "feedback", EvalFeedback(week: "2026-W50", targetSeq: 8, kind: .chatty, at: ts(7), note: "太长").json),
            evalEvent(8, "redline", red01.json),
            evalEvent(9, "redline", red01dup.json),
            evalEvent(10, "redline", red04.json),
            evalEvent(11, "shadow", shadow),
            // 非法值忽略、保留旧 meta
            evalEvent(12, "scorecard", .object(["week": .string("bad")])),
            evalEvent(13, "profile", .object(["stage": .string("w9")])),
            evalEvent(14, "policy", .array([])),
            evalEvent(15, "feedback", .object(["week": .string("")])),
            evalEvent(16, "redline", .object(["id": .string(""), "week": .string("2026-W51")])),
            evalEvent(17, "shadow", .string("not-object")),
        ]
        try projector.apply(events)

        XCTAssertEqual(try projector.scorecard(), card)
        XCTAssertEqual(try projector.evalProfile(), .w2)
        // policy 是按出现顺序合并（后者局部覆盖前者，未写键保留）
        let policy = try projector.evalPolicy()
        XCTAssertEqual(policy.proactiveDailyLimit, 2)
        XCTAssertEqual(policy.quietStart, "22:00")
        XCTAssertEqual(policy.quietEnd, "07:00")
        XCTAssertEqual(policy.thresholdVersion, "v1")

        let feedback = try projector.evalFeedback()
        XCTAssertEqual(feedback.map(\.targetSeq), [7, 8])
        XCTAssertEqual(try projector.evalFeedback(week: "2026-W51").map(\.targetSeq), [7])
        XCTAssertEqual(try projector.evalFeedback(week: "2026-W50").first?.note, "太长")

        // 同周同 id 红线幂等替换，不重复
        let redlines = try projector.evalRedlines()
        XCTAssertEqual(redlines.map(\.id), ["red01", "red04"])
        XCTAssertEqual(redlines[0].detail, "updated")

        XCTAssertEqual(try projector.evalShadow(), shadow)

        // rebuild 一致（meta.eval 逐字段）
        let rebuilt = try Projector(databaseURL: root.appending(path: "db/rebuild-eval.sqlite"))
        try rebuilt.rebuild(from: events)
        XCTAssertEqual(try rebuilt.scorecard(), card)
        XCTAssertEqual(try rebuilt.evalProfile(), .w2)
        XCTAssertEqual(try rebuilt.evalPolicy(), policy)
        XCTAssertEqual(try rebuilt.evalFeedback(), feedback)
        XCTAssertEqual(try rebuilt.evalRedlines(), redlines)
        XCTAssertEqual(try rebuilt.evalShadow(), shadow)
        XCTAssertEqual(
            try rebuilt.metaValue("eval"),
            try projector.metaValue("eval"),
            "同一批事件 meta.eval 字节一致"
        )
    }

    func testP77EvalPolicyResetClearsPolicy() throws {
        let projector = try Projector(databaseURL: dbURL)
        let policy = EvalPolicy(quietStart: "22:00", quietEnd: "07:00", proactiveDailyLimit: 2)
        let events: [LedgerEvent] = [
            systemEvent(1),
            evalEvent(2, "policy", policy.json),
            evalEvent(3, "policy", EvalPolicy.resetPatch),
        ]
        try projector.apply(events)
        XCTAssertEqual(try projector.evalPolicy(), .empty, "reset 清空当前 policy")
        let rebuilt = try Projector(databaseURL: root.appending(path: "db/rebuild-eval-reset.sqlite"))
        try rebuilt.rebuild(from: events)
        XCTAssertEqual(try rebuilt.evalPolicy(), .empty, "rebuild 后 reset 同样生效")
    }

    func testP73FeedbackCapped200AndRedlinesCapped20() throws {
        let projector = try Projector(databaseURL: dbURL)
        var events: [LedgerEvent] = [systemEvent(1)]
        var seq: Int64 = 2
        for i in 0..<205 {
            events.append(evalEvent(seq, "feedback", EvalFeedback(
                week: "2026-W51", targetSeq: Int64(i), kind: .useful, at: ts(seq)
            ).json))
            seq += 1
        }
        for i in 0..<25 {
            events.append(evalEvent(seq, "redline", RedlineRecord(
                id: "r\(i)", action: "a", week: "2026-W51", at: ts(seq)
            ).json))
            seq += 1
        }
        try projector.apply(events)
        let feedback = try projector.evalFeedback()
        XCTAssertEqual(feedback.count, 200)
        XCTAssertEqual(feedback.first?.targetSeq, 5, "丢最旧 5 条")
        XCTAssertEqual(feedback.last?.targetSeq, 204)
        let redlines = try projector.evalRedlines()
        XCTAssertEqual(redlines.count, 20)
        XCTAssertEqual(redlines.first?.id, "r5")
        XCTAssertEqual(redlines.last?.id, "r24")
    }

    func testP73EvalPolicyOverlaysRelationPreferences() throws {
        let projector = try Projector(databaseURL: dbURL)
        let now = try XCTUnwrap(Timestamp.parse("2026-12-18T10:00:00.000+08:00"))
        let answers = OnboardingAnswers(
            quietStart: "22:00", quietEnd: "07:00", proactive: .quiet,
            skipped: ["name", "focus", "avoid", "ritual"]
        )
        let events: [LedgerEvent] = [
            systemEvent(1),
            onboardingSystemEvent(2, answers: answers),
            evalEvent(3, "policy", EvalPolicy(proactivePausedUntil: now.addingTimeInterval(3600)).json),
        ]
        try projector.apply(events)
        let paused = RelationPreferences.current(projector: projector, now: now)
        XCTAssertEqual(paused.proactiveDailyLimit, 0, "paused 期间日上限 0")
        XCTAssertEqual(paused.quietStartMinute, 22 * 60, "未覆盖静默时段沿用 onboarding")
        XCTAssertEqual(paused.quietEndMinute, 7 * 60)

        // 暂停过期后恢复 onboarding 上限，但 policy 的日上限仍取更小
        let later = now.addingTimeInterval(7200)
        XCTAssertEqual(RelationPreferences.current(projector: projector, now: later).proactiveDailyLimit, 1)

        try projector.apply(evalEvent(4, "policy", EvalPolicy(quietStart: "23:30", quietEnd: "08:00", proactiveDailyLimit: 5).json))
        let overlaid = RelationPreferences.current(projector: projector, now: later)
        XCTAssertEqual(overlaid.quietStartMinute, 23 * 60 + 30)
        XCTAssertEqual(overlaid.quietEndMinute, 8 * 60)
        XCTAssertEqual(overlaid.proactiveDailyLimit, 1, "取 onboarding 1 与 policy 5 的更小")
    }

    func testP73WriterAppendConnectorAndEval() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        _ = try await writer.appendSystem(op: "start")
        let connect = try await writer.appendConnector(
            op: "connect", connector: "mail",
            value: .object([
                "status": .string("connected"),
                "scopes": .array([.string("mail.read")]),
                "epoch": .int(1),
            ])
        )
        let payload = SystemPayload(json: connect.payload)
        XCTAssertEqual(payload.op, "connector")
        XCTAssertEqual(payload.key, "connect")
        XCTAssertEqual(payload.value?.string("connector"), "mail")
        XCTAssertEqual(connect.type, .system)
        XCTAssertEqual(connect.source, .system)

        let eval = try await writer.appendEval(
            key: "profile", value: .object(["stage": .string("w3"), "changed_at": .string(ts(3))]),
            source: .assistant
        )
        XCTAssertEqual(SystemPayload(json: eval.payload).op, "eval")
        XCTAssertEqual(SystemPayload(json: eval.payload).key, "profile")
        XCTAssertEqual(eval.source, .assistant)

        let projector = try Projector(databaseURL: dbURL)
        try projector.apply(try LedgerReader(log: log).readAll())
        XCTAssertEqual(try projector.connectorStates()["mail"]?.scopes, ["mail.read"])
        XCTAssertEqual(try projector.evalProfile(), .w3)
    }

}
