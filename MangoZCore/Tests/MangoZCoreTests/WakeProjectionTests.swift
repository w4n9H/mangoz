import XCTest
import MangoZKit
@testable import MangoZCore

/// P4.3：唤醒事件 payload、来源枚举、投影 v4（wakes 表）与重建相等。
final class WakeProjectionTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let ts = "2026-12-21T10:00:00.000+08:00"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-wake-proj-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var dbURL: URL { root.appending(path: "db/mangoz.sqlite") }

    // MARK: - payload 编解码

    func testWakePayloadRoundTripAndLenientDecode() throws {
        let payload = WakePayload(
            op: "schedule",
            id: "wk_00000001",
            prospectiveID: "p_00000001",
            source: "self_scheduled",
            because: "盯着 CI",
            check: "看 CI 跑完没有",
            dueAt: "2026-12-21T10:30:00.000+08:00",
            expireAt: "2026-12-21T13:30:00.000+08:00",
            onReady: "speak",
            maxFires: 3,
            fires: 0,
            baseInterval: 1800,
            result: nil,
            evidence: [10, 11],
            approvedOverflow: true,
            reason: "superseded"
        )
        XCTAssertEqual(WakePayload(json: payload.json), payload)
        XCTAssertEqual(payload.json["prospective_id"], .string("p_00000001"))
        XCTAssertEqual(payload.json["approved_overflow"], .bool(true))
        XCTAssertEqual(payload.json["evidence"], .array([.int(10), .int(11)]))

        // 宽松：缺字段给默认、未知字段忽略
        let loose = WakePayload(json: .object([
            "op": .string("fire"),
            "id": .string("wk_1"),
            "unknown": .string("ignored"),
        ]))
        XCTAssertEqual(loose.op, "fire")
        XCTAssertEqual(loose.id, "wk_1")
        XCTAssertNil(loose.prospectiveID)
        XCTAssertEqual(loose.evidence, [])
        XCTAssertNil(loose.approvedOverflow)

        let empty = WakePayload(json: .object([:]))
        XCTAssertEqual(empty.op, "")
        XCTAssertEqual(empty.id, "")
    }

    func testDecisionPayloadRoundTripAndLenientDecode() {
        let payload = DecisionPayload(
            gate: "evidence", passed: false, reason: "no_source",
            wakeID: "wk_00000001", evidence: [10], deferredUntil: "2026-12-22T08:00:00.000+08:00"
        )
        XCTAssertEqual(DecisionPayload(json: payload.json), payload)
        XCTAssertEqual(payload.json["wake_id"], .string("wk_00000001"))
        XCTAssertEqual(payload.json["deferred_until"], .string("2026-12-22T08:00:00.000+08:00"))

        let loose = DecisionPayload(json: .object([
            "gate": .string("can_speak"),
            "passed": .bool(false),
            "reason": .string("quiet"),
        ]))
        XCTAssertEqual(loose.gate, "can_speak")
        XCTAssertFalse(loose.passed)
        XCTAssertEqual(loose.reason, "quiet")
        XCTAssertNil(loose.wakeID)
        XCTAssertEqual(loose.evidence, [])
        XCTAssertNil(loose.deferredUntil)
    }

    func testEventSourceAddsTwoWakeSourcesWithoutChangingOldRawValues() {
        XCTAssertEqual(EventSource.prospectiveDue.rawValue, "prospective_due")
        XCTAssertEqual(EventSource.selfScheduled.rawValue, "self_scheduled")
        let old: [EventSource: String] = [
            .user: "user", .assistant: "assistant", .tool: "tool", .timer: "timer",
            .connector: "connector", .heartbeat: "heartbeat", .rhythm: "rhythm",
            .nightly: "nightly", .system: "system",
        ]
        for (source, raw) in old {
            XCTAssertEqual(source.rawValue, raw)
        }
    }

    // MARK: - Schema v4

    func testSchemaV4HasWakesTableAndIndex() throws {
        let projector = try Projector(databaseURL: dbURL)
        XCTAssertEqual(Schema.currentVersion, 5)
        XCTAssertEqual(try projector.box.scalar("PRAGMA user_version;").intValue, 5)
        XCTAssertEqual(try projector.metaValue("schema_version"), "5")
        let names = try projector.box
            .rows("SELECT name FROM sqlite_master WHERE type IN ('table', 'index') ORDER BY name;")
            .compactMap { $0.first?.stringValue }
        XCTAssertTrue(names.contains("wakes"))
        XCTAssertTrue(names.contains("idx_wakes_due"))
        XCTAssertTrue(names.contains("self_notes"))
        XCTAssertTrue(names.contains("idx_self_notes_open"))
        XCTAssertTrue(names.contains("idx_wakes_owner"))
        let columns = try projector.box.rows("PRAGMA table_info(wakes);")
            .compactMap { $0[1].stringValue }
        XCTAssertEqual(columns, [
            "id", "prospective_id", "because", "check_text", "due_at", "expire_at",
            "on_ready", "max_fires", "fires", "base_interval", "status",
            "created_seq", "fired_seq", "result", "updated_seq",
            "owner_kind", "self_note_id",
        ])
        XCTAssertTrue(try projector.wakes().isEmpty)
        XCTAssertTrue(try projector.armedWakes().isEmpty)
    }

    func testSchemaV3DatabaseMigratesToV4PreservingRows() throws {
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let raw = try SQLiteBox(path: dbURL.path)
        try raw.execute(Schema.v1DDL)
        try raw.execute("ALTER TABLE messages ADD COLUMN blob TEXT;")
        try raw.execute(Schema.v3DDL)
        try raw.run("INSERT INTO meta(key, value) VALUES('schema_version', '3');")
        try raw.run("INSERT INTO messages(seq, turn, role, kind, text, ts) VALUES(7, 't_7', 'user', 'chat', '早', ?);",
                    [.text(ts)])
        try raw.execute("PRAGMA user_version = 3;")
        raw.close()

        let projector = try Projector(databaseURL: dbURL)
        XCTAssertEqual(try projector.box.scalar("PRAGMA user_version;").intValue, 5)
        XCTAssertEqual(try projector.metaValue("schema_version"), "5")
        XCTAssertEqual(try projector.messages().map(\.text), ["早"], "旧行不动")
        XCTAssertTrue(try projector.wakes().isEmpty, "v3 库直接升空 wakes 表")
        XCTAssertTrue(try projector.selfNotes().isEmpty, "v3 库直接升空 self_notes 表")
    }

    func testSchemaV4DatabaseMigratesToV5WithOwnerDefaults() throws {
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let raw = try SQLiteBox(path: dbURL.path)
        try raw.execute(Schema.v1DDL)
        try raw.execute("ALTER TABLE messages ADD COLUMN blob TEXT;")
        try raw.execute(Schema.v3DDL)
        try raw.execute(Schema.v4DDL)
        try raw.run("INSERT INTO meta(key, value) VALUES('schema_version', '4');")
        try raw.run("""
            INSERT INTO wakes(id, prospective_id, because, check_text, due_at, expire_at, on_ready,
                max_fires, fires, base_interval, status, created_seq, updated_seq)
            VALUES('wk_old', 'p_1', '旧理由', '旧检查', ?, NULL, 'speak', 3, 0, 1800, 'armed', 1, 1);
            """, [.text(ts)])
        try raw.execute("PRAGMA user_version = 4;")
        raw.close()

        let projector = try Projector(databaseURL: dbURL)
        XCTAssertEqual(try projector.box.scalar("PRAGMA user_version;").intValue, 5)
        XCTAssertEqual(try projector.metaValue("schema_version"), "5")
        let wakes = try projector.wakes()
        XCTAssertEqual(wakes.count, 1)
        XCTAssertEqual(wakes.first?.id, "wk_old")
        XCTAssertEqual(wakes.first?.ownerKind, "prospect", "旧 wakes 行升级后默认 owner_kind=prospect")
        XCTAssertNil(wakes.first?.selfNoteID)
        XCTAssertTrue(try projector.selfNotes().isEmpty)
    }

    // MARK: - 折叠

    private func wakeEvent(
        _ seq: Int64,
        op: String,
        id: String = "wk_00000001",
        prospectiveID: String? = "p_00000001",
        dueAt: String? = nil,
        expireAt: String? = "2026-12-21T13:30:00.000+08:00",
        onReady: String? = nil,
        maxFires: Int? = nil,
        baseInterval: Int? = nil,
        result: String? = nil,
        reason: String? = nil,
        source: EventSource = .assistant
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .wake, source: source,
            payload: WakePayload(
                op: op, id: id, prospectiveID: prospectiveID,
                source: source.rawValue, because: "盯着 CI", check: "看 CI 跑完没有",
                dueAt: dueAt ?? "2026-12-21T10:30:00.000+08:00",
                expireAt: expireAt, onReady: onReady, maxFires: maxFires,
                baseInterval: baseInterval, result: result, reason: reason
            ).json
        )
    }

    func testWakeScheduleFireDoneExpiredCancelAndResultFold() throws {
        let projector = try Projector(databaseURL: dbURL)
        try projector.apply([
            wakeEvent(1, op: "schedule", id: "wk_1", dueAt: "2026-12-21T11:00:00.000+08:00",
                      onReady: "quiet", maxFires: 2, baseInterval: 1800),
            wakeEvent(2, op: "schedule", id: "wk_2", dueAt: "2026-12-21T10:30:00.000+08:00"),
            wakeEvent(3, op: "schedule", id: "wk_3", dueAt: "2026-12-21T12:00:00.000+08:00"),
            wakeEvent(4, op: "schedule", id: "wk_4", dueAt: "2026-12-21T12:30:00.000+08:00"),
            wakeEvent(5, op: "schedule", id: "wk_5", dueAt: "2026-12-21T13:00:00.000+08:00"),
        ])

        XCTAssertEqual(try projector.armedWakes().map(\.id), ["wk_2", "wk_1", "wk_3", "wk_4", "wk_5"],
                       "armed 按 due_at 升序")

        let created = try XCTUnwrap(projector.wakes().first { $0.id == "wk_1" })
        XCTAssertEqual(created.prospectiveID, "p_00000001")
        XCTAssertEqual(created.because, "盯着 CI")
        XCTAssertEqual(created.check, "看 CI 跑完没有")
        XCTAssertEqual(created.dueAt, "2026-12-21T11:00:00.000+08:00")
        XCTAssertEqual(created.expireAt, "2026-12-21T13:30:00.000+08:00")
        XCTAssertEqual(created.onReady, "quiet")
        XCTAssertEqual(created.maxFires, 2)
        XCTAssertEqual(created.fires, 0)
        XCTAssertEqual(created.baseInterval, 1800)
        XCTAssertEqual(created.status, "armed")
        XCTAssertEqual(created.createdSeq, 1)
        XCTAssertNil(created.firedSeq)
        XCTAssertNil(created.result)

        try projector.apply([
            wakeEvent(6, op: "fire", id: "wk_1"),
            wakeEvent(7, op: "result", id: "wk_1", result: "CI 绿了"),
            wakeEvent(8, op: "fire", id: "wk_2"),
            wakeEvent(9, op: "done", id: "wk_2", result: "有结果"),
            wakeEvent(10, op: "fire", id: "wk_3"),
            wakeEvent(11, op: "expired", id: "wk_3"),
            wakeEvent(12, op: "cancel", id: "wk_4", reason: "superseded"),
        ])

        let after = Dictionary(uniqueKeysWithValues: try projector.wakes().map { ($0.id, $0) })
        XCTAssertEqual(after["wk_1"]?.status, "done", "fired + result 收口为 done")
        XCTAssertEqual(after["wk_1"]?.fires, 1)
        XCTAssertEqual(after["wk_1"]?.firedSeq, 6)
        XCTAssertEqual(after["wk_1"]?.result, "CI 绿了")
        XCTAssertEqual(after["wk_1"]?.updatedSeq, 7)

        XCTAssertEqual(after["wk_2"]?.status, "done")
        XCTAssertEqual(after["wk_2"]?.fires, 1)
        XCTAssertEqual(after["wk_2"]?.result, "有结果")
        XCTAssertEqual(after["wk_2"]?.updatedSeq, 9)

        XCTAssertEqual(after["wk_3"]?.status, "expired")
        XCTAssertEqual(after["wk_3"]?.fires, 1)
        XCTAssertEqual(after["wk_3"]?.updatedSeq, 11)

        XCTAssertEqual(after["wk_4"]?.status, "cancelled")
        XCTAssertEqual(after["wk_4"]?.fires, 0)
        XCTAssertEqual(after["wk_4"]?.updatedSeq, 12)

        XCTAssertEqual(after["wk_5"]?.status, "armed")
        XCTAssertEqual(try projector.armedWakes().map(\.id), ["wk_5"])
    }

    func testWakeResultDoesNotTouchArmedRow() throws {
        let projector = try Projector(databaseURL: dbURL)
        try projector.apply([
            wakeEvent(1, op: "schedule", id: "wk_1"),
            wakeEvent(2, op: "result", id: "wk_1", result: "quiet 结果"),
        ])
        let wake = try XCTUnwrap(projector.wakes().first)
        XCTAssertEqual(wake.status, "armed", "只对已 fired 行回填 result")
        XCTAssertNil(wake.result)
        XCTAssertEqual(wake.updatedSeq, 1)
    }

    func testDecisionOnlyGoesToEventsNotTables() throws {
        let projector = try Projector(databaseURL: dbURL)
        let decision = LedgerEvent(
            seq: 1, ts: ts, type: .decision, source: .assistant,
            payload: DecisionPayload(
                gate: "evidence", passed: false, reason: "no_source", wakeID: "wk_1", evidence: [10]
            ).json
        )
        try projector.apply(decision)
        XCTAssertTrue(try projector.wakes().isEmpty)
        let row = try XCTUnwrap(projector.box.rows(
            "SELECT type, payload FROM events WHERE seq = 1;"
        ).first)
        XCTAssertEqual(row[0].stringValue, "decision")
        let payload = try JSONDecoder().decode(JSONValue.self, from: Data((row[1].stringValue ?? "").utf8))
        XCTAssertEqual(payload["gate"]?.stringValue, "evidence")
        XCTAssertEqual(payload["passed"]?.boolValue, false)
    }

    // MARK: - Golden / 重建相等

    func testWakeIncrementalApplyEqualsFullReplayAndRebuild() throws {
        let events: [LedgerEvent] = [
            LedgerEvent(seq: 1, ts: ts, type: .system, source: .system,
                        payload: SystemPayload(op: "start").json),
            LedgerEvent(seq: 2, ts: ts, type: .userMessage, source: .user,
                        payload: UserMessagePayload(text: "盯着 CI", channel: "s").json),
            wakeEvent(3, op: "schedule", id: "wk_1"),
            LedgerEvent(seq: 4, ts: ts, type: .prospect, source: .assistant,
                        payload: ProspectPayload(op: "add", id: "p_1", kind: "promise", title: "CI").json),
            wakeEvent(5, op: "fire", id: "wk_1", source: .selfScheduled),
            wakeEvent(6, op: "done", id: "wk_1", result: "CI 绿了"),
            LedgerEvent(seq: 7, ts: ts, type: .decision, source: .selfScheduled,
                        payload: DecisionPayload(gate: "can_speak", passed: false, reason: "quiet",
                                                 wakeID: "wk_1").json),
        ]

        let incremental = try Projector(databaseURL: dbURL)
        for event in events { try incremental.apply(event) }
        let incrementalDump = normalized(try incremental.tableDump())

        let replayURL = root.appending(path: "db/replay.sqlite")
        let replay = try Projector(databaseURL: replayURL)
        try replay.rebuild(from: events, clock: FixedClock(fixedDate))
        let replayDump = normalized(try replay.tableDump())

        XCTAssertEqual(incrementalDump, replayDump, "逐步 apply 与整库重放必须逐表逐行相等")
        incremental.close()

        // 删库重建 == 重放
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: dbURL.path + suffix)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        let rebuilt = try Projector(databaseURL: dbURL)
        try rebuilt.rebuild(from: events, clock: FixedClock(fixedDate))
        XCTAssertEqual(normalized(try rebuilt.tableDump()), replayDump)
        XCTAssertEqual(try rebuilt.wakes().map(\.id), ["wk_1"])
    }

    private func normalized(_ dump: [String: [[SQLValue]]]) -> [String: [[SQLValue]]] {
        var out = dump
        out["meta"] = out["meta"]?.filter { row in
            !(row.count >= 2 && row[0].stringValue == "rebuilt_at")
        }
        return out
    }
}
