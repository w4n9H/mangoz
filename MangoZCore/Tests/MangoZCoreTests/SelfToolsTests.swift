import XCTest
import MangoZKit
@testable import MangoZCore

/// P3.3：读自己 4 项（`ledger.read` / `narrative.recall` / `narrative.project` / `pointer`）。
final class SelfToolsTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var work: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var projector: Projector!
    private var reader: LedgerReader!
    private var executor: ToolExecutor!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-self-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: work.appending(path: "note.txt"))

        log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        let clock = FixedClock(fixedDate)
        writer = LedgerWriter(log: log, clock: clock, idGen: IDGen(turn: { "t_0001" }))
        projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        reader = LedgerReader(log: log)
        executor = ToolExecutor(
            writer: writer, reader: reader, projector: projector, clock: clock,
            idGen: IDGen(turn: { "t_0001" }, entity: { $0 + "0000abcd" }),
            home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil }, webRetry: .immediate()
        )
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func execute(_ tool: String, _ args: JSONValue, callID: String = "call_1") async throws -> ToolExecution {
        try await executor.execute(callID: callID, tool: tool, arguments: args, turn: "t_0001")
    }

    /// 写一条事件并同步折叠到投影（执行器自己会折；这里只为造种子数据）。
    private func appendAndApply(_ event: LedgerEvent) throws {
        try projector.apply(event)
    }

    // MARK: - ledger.read

    func testLedgerReadReturnsEventsInSeqOrderAndHonorsLimit() async throws {
        let start = try await writer.appendSystem(op: "start")
        let user = try await writer.appendUserMessage(text: "我爱拿铁", channel: "m", turn: "t_0001")
        let note = try await writer.appendSystem(op: "note", detail: "第二条")
        try appendAndApply(start)
        try appendAndApply(user)
        try appendAndApply(note)

        let limited = try await execute("ledger.read", .object(["from_seq": .int(1), "limit": .int(2)]), callID: "c1")
        XCTAssertEqual(limited.status, .ok)
        XCTAssertTrue(limited.content.contains("#1 [system"), limited.content)
        XCTAssertTrue(limited.content.contains("#2 [user_message"), limited.content)
        XCTAssertFalse(limited.content.contains("#3 [system"), limited.content)
        XCTAssertTrue(limited.summary.contains("读到 2 条事件"), limited.summary)
        XCTAssertFalse(limited.modelContent.contains("<untrusted"), "自己账本不包 untrusted")

        let range = try await execute("ledger.read", .object(["from_seq": .int(2), "to_seq": .int(2)]), callID: "c2")
        XCTAssertEqual(range.status, .ok)
        XCTAssertTrue(range.content.contains("#2 [user_message"), range.content)
        XCTAssertFalse(range.content.contains("#1 [system"), range.content)
        XCTAssertFalse(range.content.contains("#3 [system"), range.content)
    }

    // MARK: - narrative.recall

    func testNarrativeRecallFindsProjectedMemoryWithSeq() async throws {
        let user = try await writer.appendUserMessage(text: "我爱拿铁", channel: "m", turn: "t_0001")
        try appendAndApply(user)

        let execution = try await execute("narrative.recall", .object(["query": .string("拿铁")]))
        XCTAssertEqual(execution.status, .ok)
        XCTAssertTrue(execution.content.contains("seq 1"), execution.content)
        XCTAssertTrue(execution.content.contains("我爱拿铁"), execution.content)
        XCTAssertTrue(execution.content.contains("user_said"), execution.content)
        XCTAssertTrue(execution.content.contains("证据"), execution.content)
        XCTAssertTrue(execution.summary.contains("想起"), execution.summary)

        let miss = try await execute("narrative.recall", .object(["query": .string("zzzz-not-there")]), callID: "c2")
        XCTAssertEqual(miss.status, .ok)
        XCTAssertTrue(miss.content.contains("没有想起"), miss.content)
    }

    // MARK: - narrative.project

    func testNarrativeProjectReadsFactsPeopleProspects() async throws {
        let user = try await writer.appendUserMessage(text: "我喜欢喝拿铁", channel: "m", turn: "t_0001")
        try appendAndApply(user)
        let fact = try await writer.appendCorrection(
            topic: "饮品", statement: "爱喝拿铁", sourceSeq: user.seq, origin: "user_said"
        )
        try appendAndApply(fact)
        let prospect = try await writer.appendProspect(
            op: "add", id: "p_1", kind: "promise", title: "周末还书", dueAt: "2026-12-20"
        )
        try appendAndApply(prospect)
        let relationship = try await writer.appendGrowth(
            op: "apply", tool: "relationship.propose", proposalID: "gp_1",
            args: .object([
                "name": .string("小林"), "rel": .string("朋友"), "privacy": .string("normal"),
            ]), evidence: [user.seq]
        )
        try appendAndApply(relationship)

        let facts = try await execute("narrative.project", .object(["table": .string("facts")]), callID: "c1")
        XCTAssertEqual(facts.status, .ok)
        XCTAssertTrue(facts.content.contains("爱喝拿铁"), facts.content)
        XCTAssertTrue(facts.content.contains("饮品"), facts.content)
        XCTAssertTrue(facts.content.contains("about=self"), facts.content)
        XCTAssertTrue(facts.summary.contains("facts：1 条"), facts.summary)

        let filtered = try await execute("narrative.project", .object([
            "table": .string("facts"), "query": .string("拿铁"),
        ]), callID: "c2")
        XCTAssertTrue(filtered.content.contains("爱喝拿铁"), filtered.content)
        let notFound = try await execute("narrative.project", .object([
            "table": .string("facts"), "query": .string("根本没有"),
        ]), callID: "c3")
        XCTAssertEqual(notFound.status, .ok)
        XCTAssertTrue(notFound.content.contains("没有记录"), notFound.content)

        let people = try await execute("narrative.project", .object(["table": .string("people")]), callID: "c4")
        XCTAssertTrue(people.content.contains("小林"), people.content)
        XCTAssertTrue(people.content.contains("朋友"), people.content)

        let prospects = try await execute("narrative.project", .object(["table": .string("prospects")]), callID: "c5")
        XCTAssertTrue(prospects.content.contains("周末还书"), prospects.content)
        XCTAssertTrue(prospects.content.contains("open"), prospects.content)

        let episodes = try await execute("narrative.project", .object(["table": .string("episodes")]), callID: "c6")
        XCTAssertEqual(episodes.status, .ok)
        XCTAssertTrue(episodes.content.contains("没有记录"), episodes.content)
    }

    // MARK: - pointer

    func testPointerPinRecordsHashAndVerifyDetectsChange() async throws {
        let pin = try await execute("pointer", .object([
            "action": .string("pin"), "ref": .string("note.txt"),
        ]), callID: "c1")
        XCTAssertEqual(pin.status, .ok, pin.message ?? "")
        XCTAssertTrue(pin.content.contains("已记下指针"), pin.content)
        XCTAssertTrue(pin.summary.contains("记下指针"), pin.summary)

        let resultEvent = try XCTUnwrap(try reader.readAll().last)
        let resultPayload = ToolResultPayload(json: resultEvent.payload)
        let pointer = try XCTUnwrap(resultPayload.pointer)
        let object = try XCTUnwrap(pointer.objectValue)
        let id = try XCTUnwrap(object["id"]?.stringValue)
        XCTAssertTrue(id.hasPrefix("p_"), id)
        XCTAssertEqual(object["ref"]?.stringValue, "note.txt")
        XCTAssertEqual(
            object["hash"]?.stringValue,
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
            "sha256(\"hello\")"
        )

        let pointers = try projector.pointers()
        XCTAssertEqual(pointers.count, 1)
        XCTAssertEqual(pointers.first?.id, id)
        XCTAssertEqual(pointers.first?.ref, "note.txt")
        XCTAssertEqual(pointers.first?.createdSeq, resultEvent.seq)
        XCTAssertEqual(pointers.first?.updatedSeq, resultEvent.seq)

        let unchanged = try await execute("pointer", .object([
            "action": .string("verify"), "id": .string(id),
        ]), callID: "c2")
        XCTAssertEqual(unchanged.status, .ok, unchanged.message ?? "")
        XCTAssertTrue(unchanged.content.contains("\"ok\":true"), unchanged.content)
        XCTAssertTrue(unchanged.content.contains("\"changed\":false"), unchanged.content)
        XCTAssertTrue(unchanged.summary.contains("没变"), unchanged.summary)

        try Data("hello world".utf8).write(to: work.appending(path: "note.txt"))
        let changed = try await execute("pointer", .object([
            "action": .string("verify"), "id": .string(id),
        ]), callID: "c3")
        XCTAssertEqual(changed.status, .ok, changed.message ?? "")
        XCTAssertTrue(changed.content.contains("\"ok\":false"), changed.content)
        XCTAssertTrue(changed.content.contains("\"changed\":true"), changed.content)
        XCTAssertTrue(changed.summary.contains("变了"), changed.summary)
    }

    func testPointerVerifyReportsMissingFileAndMissingPointer() async throws {
        let pin = try await execute("pointer", .object([
            "action": .string("pin"), "ref": .string("note.txt"),
        ]), callID: "c1")
        let resultEvent = try XCTUnwrap(try reader.readAll().last)
        let pointer = try XCTUnwrap(ToolResultPayload(json: resultEvent.payload).pointer)
        let id = try XCTUnwrap(pointer["id"]?.stringValue)

        try FileManager.default.removeItem(at: work.appending(path: "note.txt"))
        let deleted = try await execute("pointer", .object([
            "action": .string("verify"), "id": .string(id),
        ]), callID: "c2")
        XCTAssertEqual(deleted.status, .ok, deleted.message ?? "")
        XCTAssertTrue(deleted.content.contains("\"ok\":false"), deleted.content)
        XCTAssertTrue(deleted.content.contains("\"changed\":true"), deleted.content)
        XCTAssertTrue(deleted.content.contains("missing"), deleted.content)

        let unknown = try await execute("pointer", .object([
            "action": .string("verify"), "id": .string("p_missing"),
        ]), callID: "c3")
        XCTAssertEqual(unknown.status, .ok)
        XCTAssertTrue(unknown.content.contains("\"ok\":false"), unknown.content)
        XCTAssertTrue(unknown.content.contains("\"changed\":true"), unknown.content)
        XCTAssertTrue(unknown.content.contains("missing"), unknown.content)

        // 没 pin 成功不应留下指针
        XCTAssertEqual(try projector.pointers().count, 1)
        XCTAssertEqual(pin.status, .ok)
    }

    func testPointerPinValidatesRefAndPath() async throws {
        let noRef = try await execute("pointer", .object(["action": .string("pin")]), callID: "c1")
        XCTAssertEqual(noRef.status, .error)
        XCTAssertEqual(noRef.errorKind, .toolInvalidArgs)
        XCTAssertTrue(noRef.message?.contains("ref") ?? false, noRef.message ?? "")

        let outside = home.appending(path: "outside.txt")
        try Data("outside".utf8).write(to: outside)
        let escape = try await execute("pointer", .object([
            "action": .string("pin"), "ref": .string(outside.path),
        ]), callID: "c2")
        XCTAssertEqual(escape.status, .denied)

        let missing = try await execute("pointer", .object([
            "action": .string("pin"), "ref": .string("nope.txt"),
        ]), callID: "c3")
        XCTAssertEqual(missing.status, .error)
        XCTAssertEqual(missing.errorKind, .toolFailed)
        XCTAssertTrue(try projector.pointers().isEmpty)
    }

    // MARK: - pointer（P7.4 连接器指针）

    func testPointerVerifyConnectorPointerRevokesOnEpochChange() async throws {
        let connect = try await writer.appendConnector(
            op: "connect", connector: "calendar",
            value: .object([
                "status": .string("connected"),
                "scopes": .array([.string("calendar.read")]),
                "epoch": .int(1),
            ])
        )
        try appendAndApply(connect)
        let cp = ConnectorPointer(id: "cp_abc123", connector: "calendar", etag: "100", epoch: 1)
        let stored = ConnectorPlan.storedPointerJSON(cp, at: Timestamp.string(from: fixedDate))
        let row = LedgerEvent(
            seq: 999, ts: Timestamp.string(from: fixedDate), type: .toolResult, source: .tool,
            payload: ToolResultPayload(
                callID: "c_conn", tool: "connector.call", status: .ok, content: "{}",
                pointer: stored
            ).json
        )
        try appendAndApply(row)
        XCTAssertEqual(try projector.pointers().count, 1)
        XCTAssertEqual(try projector.pointers().first?.ref, "connector:calendar:1:cp_abc123")

        let ok = try await execute(
            "pointer", .object(["action": .string("verify"), "id": .string("cp_abc123")]), callID: "c_verify_ok"
        )
        XCTAssertEqual(ok.status, .ok)
        XCTAssertEqual(ok.summary, "指针没变")
        XCTAssertTrue(ok.content.contains("\"ok\":true"), ok.content)
        XCTAssertTrue(ok.content.contains("\"connector\":\"calendar\""), ok.content)

        // 撤销写权限 / 撤回 → epoch += 1 → 旧连接器指针作废
        let revoke = try await writer.appendConnector(
            op: "revoke_scope", connector: "calendar",
            value: .object(["scope": .string("calendar.read")])
        )
        try appendAndApply(revoke)
        let revoked = try await execute(
            "pointer", .object(["action": .string("verify"), "id": .string("cp_abc123")]), callID: "c_verify_revoked"
        )
        XCTAssertEqual(revoked.status, .ok)
        XCTAssertEqual(revoked.summary, "指针已作废")
        XCTAssertTrue(revoked.content.contains("\"ok\":false"), revoked.content)
        XCTAssertTrue(revoked.content.contains("\"reason\":\"revoked\""), revoked.content)

        // 断开后同样 revoked
        let disconnect = try await writer.appendConnector(op: "revoke", connector: "calendar", value: .object([:]))
        try appendAndApply(disconnect)
        let again = try await execute(
            "pointer", .object(["action": .string("verify"), "id": .string("cp_abc123")]), callID: "c_verify_revoked2"
        )
        XCTAssertEqual(again.summary, "指针已作废")
    }
}
