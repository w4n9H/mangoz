import XCTest
import MangoZKit
@testable import MangoZCore

private final class NightlyMockModel: ModelClient, @unchecked Sendable {
    typealias Handler = @Sendable (ModelRequest) async throws -> String

    private let lock = NSLock()
    private var recorded: [ModelRequest] = []
    private var _calls = 0
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        recorded.append(request)
        _calls += 1
        lock.unlock()
        let text = try await handler(request)
        return ModelResponse(text: text, finishReason: "stop", usage: TokenUsage(prompt: 100, completion: 20))
    }
}

private final class EntityCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next(prefix: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return prefix + String(format: "%04d", value)
    }
}

final class NightlyTests: XCTestCase {
    private var root: URL!
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let fixedNow: Date = {
        var c = DateComponents()
        c.calendar = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        c.year = 2026; c.month = 12; c.day = 18; c.hour = 23; c.minute = 40
        return c.date!
    }()
    private let day = "2026-12-18"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-nightly-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private struct Harness {
        let root: URL
        let log: EventLog
        let writer: LedgerWriter
        let reader: LedgerReader
        let projector: Projector
        let store: SnapshotStore
        let mock: NightlyMockModel
        let organizer: NightlyOrganizer
    }

    private func harness(handler: @escaping NightlyMockModel.Handler) throws -> Harness {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let writer = LedgerWriter(
            log: log,
            clock: FixedClock(fixedNow),
            idGen: IDGen(turn: { "t_0001" }, entity: { NightlyOrganizerTestsID.next(prefix: $0) })
        )
        let reader = LedgerReader(log: log)
        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        let store = SnapshotStore(directory: AppPaths.snapshotsDirectory(root: root))
        let mock = NightlyMockModel(handler: handler)
        let organizer = NightlyOrganizer(
            root: root, writer: writer, reader: reader, projector: projector,
            model: mock, clock: FixedClock(fixedNow), timeZone: tz,
            idGen: IDGen(turn: { "t_0001" }, entity: { NightlyOrganizerTestsID.next(prefix: $0) })
        )
        return Harness(
            root: root, log: log, writer: writer, reader: reader, projector: projector,
            store: store, mock: mock, organizer: organizer
        )
    }

    /// 用同一套账本 / 投影 / mock，换一个组织者时钟（验证收尾扫描的「7 天后」）。
    private func organizer(_ h: Harness, now: Date) -> NightlyOrganizer {
        NightlyOrganizer(
            root: h.root, writer: h.writer, reader: h.reader, projector: h.projector,
            model: h.mock, clock: FixedClock(now), timeZone: tz,
            idGen: IDGen(turn: { "t_0001" }, entity: { NightlyOrganizerTestsID.next(prefix: $0) })
        )
    }

    /// 种一条「你说 + 我回」的一天（seq1 system / seq2 user / seq3 assistant ctx h1）。
    @discardableResult
    private func seedConversation(_ h: Harness, snapshotHash: String? = "h1", writeSnapshot: Bool = true) async throws -> (userSeq: Int64, assistantSeq: Int64) {
        _ = try await h.writer.appendSystem(op: "start")
        let user = try await h.writer.appendUserMessage(text: "我爱拿铁", channel: "s", turn: "t_0001")
        try h.projector.apply(user)
        if let hash = snapshotHash {
            let document = SnapshotDocument(
                hash: hash, systemVersion: "persona@v0.2+seed@v0.2", model: "MiniMax-M4",
                messages: [
                    ChatMessage(role: "system", content: "sys"),
                    ChatMessage(
                        role: "user",
                        content: "【此刻】2026-12-18 09:00 · 渠道 S\n\n【想起的事】\n- [seq \(user.seq) · 12-18 09:00 · 你说过] 我爱拿铁\n\n【用户说】我爱喝什么"
                    ),
                    ChatMessage(role: "assistant", content: "你爱喝拿铁。"),
                ],
                blocks: []
            )
            if writeSnapshot { _ = try h.store.write(document) }
        }
        let assistant = try await h.writer.appendAssistantMessage(
            text: "你爱喝拿铁。", ctxHash: snapshotHash ?? "", usage: TokenUsage(prompt: 10, completion: 2), turn: "t_0001"
        )
        try h.projector.apply(assistant)
        return (user.seq, assistant.seq)
    }

    private func isTask(_ request: ModelRequest, _ name: String) -> Bool {
        request.messages.last?.content.contains("【任务：\(name)】") ?? false
    }

    /// 标准 mock：情景 / 提案 / 抽检可按需返回。
    private func standardHandler(
        episodes: String = #"{"episodes":[{"title":"聊拿铁","body":"她说爱喝拿铁。","from_seq":2,"to_seq":2}]}"#,
        proposals: String = #"{"proposals":[{"tool":"user_model.propose","args":{"topic":"咖啡","statement":"爱喝拿铁"},"evidence":[2]}]}"#,
        audit: String = #"{"items":[{"seq":2,"unsupported":0,"citations_ok":true}]}"#
    ) -> NightlyMockModel.Handler {
        { request in
            let content = request.messages.last?.content ?? ""
            if content.contains("【任务：压情景】") { return episodes }
            if content.contains("【任务：拟提案】") { return proposals }
            if content.contains("【任务：抽检】") { return audit }
            XCTFail("未知夜间请求：\(content.prefix(20))")
            return "{}"
        }
    }

    // MARK: - 幂等 / 失败

    func testSameDaySecondRunWritesNoNewEvents() async throws {
        let h = try harness(handler: standardHandler())
        try await seedConversation(h)
        _ = try await h.writer.appendEpisode(id: "ep_seed", day: day, title: "旧情景", body: "已有", fromSeq: 2, toSeq: 2)
        for value in try h.reader.readAll() { try h.projector.apply(value) }

        let first = await h.organizer.run(day: day)
        XCTAssertEqual(first.status, .ok)
        let afterFirst = try h.reader.readAll()
        XCTAssertEqual(afterFirst.last?.type, .nightly)
        let callsAfterFirst = h.mock.callCount

        let second = await h.organizer.run(day: day)
        XCTAssertEqual(second.status, .alreadyDone)
        XCTAssertEqual(try h.reader.readAll().count, afterFirst.count, "同 day 第二次不写任何新事件")
        XCTAssertEqual(h.mock.callCount, callsAfterFirst, "幂等路径不调模型")
    }

    func testFailedNightlySkipsAutoRetryButForceRetries() async throws {
        final class Toggle: @unchecked Sendable {
            private let lock = NSLock()
            private var fail = true
            func shouldFail() -> Bool {
                lock.lock(); defer { lock.unlock() }
                let value = fail
                fail = false
                return value
            }
        }
        let toggle = Toggle()
        let base = standardHandler()
        let h = try harness { request in
            if toggle.shouldFail() {
                throw ModelClientError.server(status: 500, message: "boom")
            }
            return try await base(request)
        }
        try await seedConversation(h)

        let failed = await h.organizer.run(day: day)
        guard case .failed = failed.status else {
            return XCTFail("应为 failed，实际 \(failed.status)")
        }
        let ledger = try h.reader.readAll()
        let nightly = try XCTUnwrap(ledger.last { $0.type == .nightly })
        let payload = NightlyPayload(json: nightly.payload)
        XCTAssertEqual(payload.status, "failed")
        XCTAssertEqual(payload.error, "HTTP 500 boom")

        let auto = await h.organizer.runIfDue(now: fixedNow)
        XCTAssertEqual(auto.status, .notDue, "failed 后自动路径不重跑")
        let afterAuto = try h.reader.readAll()
        XCTAssertEqual(afterAuto.filter { $0.type == .nightly }.count, 1)

        let forced = await h.organizer.run(day: day, force: true)
        XCTAssertEqual(forced.status, .ok)
        let final = try h.reader.readAll()
        XCTAssertEqual(final.filter { $0.type == .nightly }.map { NightlyPayload(json: $0.payload).status }, ["failed", "ok"])
    }

    func testFrozenSkipsProposalModelCallButStillWritesEpisodes() async throws {
        let h = try harness(handler: standardHandler(proposals: #"{"proposals":[]}"#))
        try await seedConversation(h)
        let frozen = try await h.writer.appendGrowth(op: "freeze", source: .user)
        try h.projector.apply(frozen)

        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        let promptTypes = h.mock.requests.map { $0.messages.last?.content.contains("【任务：拟提案】") ?? false }
        XCTAssertFalse(promptTypes.contains(true), "冻结不调拟提案模型")
        XCTAssertEqual(h.mock.requests.filter { isTask($0, "压情景") }.count, 1)
        let ledger = try h.reader.readAll()
        XCTAssertEqual(ledger.filter { $0.type == .episode }.count, 1)
        XCTAssertTrue(ledger.filter { $0.type == .growth && GrowthPayload(json: $0.payload).op == "propose" }.isEmpty)
        let payload = NightlyPayload(json: try XCTUnwrap(ledger.last { $0.type == .nightly }).payload)
        XCTAssertEqual(payload.proposals, 0)
        XCTAssertEqual(payload.episodes, 1)
    }

    func testProposalsTruncatedToThree() async throws {
        let four = """
        {"proposals":[
          {"tool":"user_model.propose","args":{"topic":"咖啡","statement":"爱喝拿铁"},"evidence":[2]},
          {"tool":"style.note","args":{"trait":"说话","note":"先结论","conf":"explicit"},"evidence":[2]},
          {"tool":"procedural.learn","args":{"name":"周报","when_to_use":"写周报","steps":["先结论"]},"evidence":[2]},
          {"tool":"relationship.propose","args":{"name":"阿哲","rel":"朋友"},"evidence":[2]}
        ]}
        """
        let h = try harness(handler: standardHandler(proposals: four))
        try await seedConversation(h)
        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        let ledger = try h.reader.readAll()
        let proposals = ledger.filter { $0.type == .growth && GrowthPayload(json: $0.payload).op == "propose" }
        XCTAssertEqual(proposals.count, 3, "多于 3 条只取前 3")
        let payload = NightlyPayload(json: try XCTUnwrap(ledger.last { $0.type == .nightly }).payload)
        XCTAssertEqual(payload.proposals, 3)
        let rows = try h.projector.readLocked { box in
            try box.rows("SELECT status FROM growth_proposals;")
        }
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.allSatisfy { $0[0].stringValue == "proposed" })
        // 只提案不生效：facts 表仍空
        let facts = try h.projector.readLocked { box in try box.scalar("SELECT COUNT(*) FROM facts;").intValue }
        XCTAssertEqual(facts, 0)
    }

    func testOwnWordsAndInvalidConfOriginProposalsDropped() async throws {
        let proposals = """
        {"proposals":[
          {"tool":"style.note","args":{"trait":"说话","note":"先结论","conf":"explicit"},"evidence":[3]},
          {"tool":"user_model.propose","args":{"topic":"咖啡","statement":"爱喝拿铁","origin":"guess"},"evidence":[2]},
          {"tool":"style.note","args":{"trait":"说话","note":"先结论","conf":"maybe"},"evidence":[2]},
          {"tool":"prospective.add","args":{},"evidence":[2]},
          {"tool":"user_model.propose","args":{"topic":"咖啡","statement":"爱喝拿铁","origin":"inference"},"evidence":[2]}
        ]}
        """
        let h = try harness(handler: standardHandler(proposals: proposals))
        try await seedConversation(h)
        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        let ledger = try h.reader.readAll()
        let written = ledger.filter { $0.type == .growth && GrowthPayload(json: $0.payload).op == "propose" }
        XCTAssertEqual(written.count, 1, "自己话 / 非法 conf / 非法 origin / 空参数都被丢")
        let payload = GrowthPayload(json: written[0].payload)
        XCTAssertEqual(payload.tool, "user_model.propose")
        XCTAssertEqual(payload.args["origin"]?.stringValue, "inference")
        XCTAssertEqual(NightlyPayload(json: try XCTUnwrap(ledger.last { $0.type == .nightly }).payload).proposals, 1)
    }

    func testNightlyProposalsDecideAcceptAndReject() async throws {
        let proposals = """
        {"proposals":[
          {"tool":"user_model.propose","args":{"topic":"咖啡","statement":"爱喝拿铁"},"evidence":[2]},
          {"tool":"relationship.propose","args":{"name":"阿哲","rel":"朋友"},"evidence":[2]}
        ]}
        """
        let h = try harness(handler: standardHandler(proposals: proposals))
        try await seedConversation(h)
        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        let stored = try h.projector.growthProposals()
        XCTAssertEqual(stored.count, 2)
        XCTAssertTrue(stored.allSatisfy { $0.status == "proposed" })
        let ids = Dictionary(uniqueKeysWithValues: stored.map { ($0.tool, $0.id) })
        let actions = GrowthActions(
            writer: h.writer, reader: h.reader, projector: h.projector,
            clock: FixedClock(fixedNow),
            idGen: IDGen(turn: { "t_0001" }, entity: { NightlyOrganizerTestsID.next(prefix: $0) }),
            timeZone: tz
        )
        let acceptID = try XCTUnwrap(ids["user_model.propose"])
        let rejectID = try XCTUnwrap(ids["relationship.propose"])
        let accepted = try await actions.decide(proposalID: acceptID, accept: true)
        XCTAssertEqual(accepted.status, "accepted")
        let rejected = try await actions.decide(proposalID: rejectID, accept: false)
        XCTAssertEqual(rejected.status, "rejected")
        XCTAssertEqual(try h.projector.growthProposal(id: acceptID)?.status, "accepted")
        XCTAssertEqual(try h.projector.growthProposal(id: rejectID)?.status, "rejected")
        let facts = try h.projector.readLocked { box in
            try box.scalar("SELECT COUNT(*) FROM facts;").intValue
        }
        XCTAssertEqual(facts, 1, "只接受的那条生效")
    }

    func testNightlyFinishSweepsExpiredProposalsEvenFrozen() async throws {
        let proposals = """
        {"proposals":[
          {"tool":"user_model.propose","args":{"topic":"咖啡","statement":"爱喝拿铁"},"evidence":[2]},
          {"tool":"relationship.propose","args":{"name":"阿哲","rel":"朋友"},"evidence":[2]}
        ]}
        """
        let h = try harness(handler: standardHandler(proposals: proposals))
        try await seedConversation(h)
        let first = await h.organizer.run(day: day)
        XCTAssertEqual(first.status, .ok)
        let stored = try h.projector.growthProposals()
        XCTAssertEqual(stored.count, 2)
        XCTAssertTrue(stored.allSatisfy { $0.status == "proposed" })

        // 冻结后 7 天整再跑夜间（空的一天）：收尾扫描仍把过期提案标 expired
        let freeze = try await h.writer.appendGrowth(op: "freeze", source: .user)
        try h.projector.apply(freeze)
        let late = organizer(h, now: fixedNow.addingTimeInterval(7 * 86_400))
        let outcome = await late.run(day: "2026-12-19")
        XCTAssertEqual(outcome.status, .ok)
        XCTAssertEqual(h.mock.callCount, 3, "空的一天不调模型")
        let statuses = try h.projector.growthProposals().map { $0.status }
        XCTAssertEqual(statuses, ["expired", "expired"])
        let ledger = try h.reader.readAll()
        let rejects = ledger.filter {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "reject"
        }
        XCTAssertEqual(rejects.count, 2)
        XCTAssertTrue(rejects.allSatisfy {
            GrowthPayload(json: $0.payload).reason == "expired" && $0.source == .system
        })
        // 再跑一天：幂等零新 reject
        let later = organizer(h, now: fixedNow.addingTimeInterval(8 * 86_400))
        _ = await later.run(day: "2026-12-20")
        let rejectCount = try h.reader.readAll().filter {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "reject"
        }.count
        XCTAssertEqual(rejectCount, 2, "已过期不重复写")
    }

    func testNightlyFinishDoesNotExpireSixDayOldProposal() async throws {
        let h = try harness(handler: standardHandler())
        try await seedConversation(h)
        let first = await h.organizer.run(day: day)
        XCTAssertEqual(first.status, .ok)
        let ids = try h.projector.growthProposals().map { $0.id }
        XCTAssertEqual(ids.count, 1)
        let early = organizer(h, now: fixedNow.addingTimeInterval(6 * 86_400 + 23 * 3_600))
        let outcome = await early.run(day: "2026-12-19")
        XCTAssertEqual(outcome.status, .ok)
        XCTAssertEqual(try h.projector.growthProposal(id: ids[0])?.status, "proposed")
    }

    func testInvalidOrOrphanEvidenceProposalsDropped() async throws {
        let proposals = """
        {"proposals":[
          {"tool":"user_model.propose","args":{"topic":"无证据","statement":"x"}},
          {"tool":"user_model.propose","args":{"topic":"孤儿","statement":"y"},"evidence":[999]},
          {"tool":"question.ask","args":{"question":"?"},"evidence":[2]},
          {"tool":"user_model.propose","args":{},"evidence":[2]},
          {"tool":"style.note","args":{"trait":"说话","note":"先结论","conf":"explicit"},"evidence":[2]}
        ]}
        """
        let h = try harness(handler: standardHandler(proposals: proposals))
        try await seedConversation(h)
        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        let ledger = try h.reader.readAll()
        let written = ledger.filter { $0.type == .growth && GrowthPayload(json: $0.payload).op == "propose" }
        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(GrowthPayload(json: written[0].payload).tool, "style.note")
        XCTAssertEqual(GrowthPayload(json: written[0].payload).evidence, [2])
        XCTAssertEqual(NightlyPayload(json: try XCTUnwrap(ledger.last { $0.type == .nightly }).payload).proposals, 1)
    }

    func testExistingEpisodeSkipsEpisodeModelCall() async throws {
        let h = try harness(handler: standardHandler())
        try await seedConversation(h)
        let existing = try await h.writer.appendEpisode(
            id: "ep_existing", day: day, title: "已有情景", body: "不重压", fromSeq: 2, toSeq: 2
        )
        try h.projector.apply(existing)

        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        XCTAssertEqual(h.mock.requests.filter { isTask($0, "压情景") }.count, 0, "当天已有 episode 不调情景模型")
        let ledger = try h.reader.readAll()
        XCTAssertEqual(ledger.filter { $0.type == .episode }.count, 1)
        XCTAssertEqual(NightlyPayload(json: try XCTUnwrap(ledger.last { $0.type == .nightly }).payload).episodes, 1)
    }

    func testProposalModelFailureLeavesNoPartialProposals() async throws {
        let h = try harness { request in
            let content = request.messages.last?.content ?? ""
            if content.contains("【任务：压情景】") {
                return #"{"episodes":[{"title":"聊拿铁","body":"她说爱喝拿铁。","from_seq":2,"to_seq":2}]}"#
            }
            if content.contains("【任务：拟提案】") {
                return "这不是 JSON"
            }
            return "{}"
        }
        try await seedConversation(h)
        let outcome = await h.organizer.run(day: day)
        guard case .failed = outcome.status else {
            return XCTFail("应失败")
        }
        let ledger = try h.reader.readAll()
        XCTAssertEqual(ledger.filter { $0.type == .growth }.count, 0, "失败不留半截提案")
        let payload = NightlyPayload(json: try XCTUnwrap(ledger.last { $0.type == .nightly }).payload)
        XCTAssertEqual(payload.status, "failed")
        XCTAssertEqual(payload.proposals, 0)
        XCTAssertEqual(payload.episodes, 1, "此前已写的情景保留")
        XCTAssertTrue(payload.error?.contains("提案 JSON 不合法") ?? false)
    }

    // MARK: - 到期 / due

    func testExpireScanAndDueList() async throws {
        let h = try harness(handler: standardHandler())
        _ = try await h.writer.appendSystem(op: "start")
        let user = try await h.writer.appendUserMessage(text: "我爱拿铁", channel: "s", turn: "t_0001")
        try h.projector.apply(user)
        let adds: [(String, String?, String?)] = [
            ("p_exp", "2026-12-18T10:00:00.000+08:00", "2026-12-18T08:00:00.000+08:00"),
            ("p_due", "2026-12-18T20:00:00.000+08:00", nil),
            ("p_later", "2026-12-19T10:00:00.000+08:00", nil),
            ("p_none", nil, nil),
        ]
        for (id, due, expire) in adds {
            let event = try await h.writer.appendProspect(
                op: "add", id: id, kind: "promise", title: id, dueAt: due, expireAt: expire, source: .tool
            )
            try h.projector.apply(event)
        }

        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        let ledger = try h.reader.readAll()
        let expirations = ledger.filter {
            $0.type == .prospect && ProspectPayload(json: $0.payload).op == "expire"
        }
        XCTAssertEqual(expirations.count, 1)
        XCTAssertEqual(ProspectPayload(json: expirations[0].payload).id, "p_exp")
        let statuses = try h.projector.readLocked { box in
            try box.rows("SELECT id, status FROM prospects ORDER BY id;")
        }
        let byID = Dictionary(uniqueKeysWithValues: statuses.map { ($0[0].stringValue ?? "", $0[1].stringValue ?? "") })
        XCTAssertEqual(byID["p_exp"], "expired")
        XCTAssertEqual(byID["p_due"], "open")
        let payload = NightlyPayload(json: try XCTUnwrap(ledger.last { $0.type == .nightly }).payload)
        XCTAssertEqual(payload.due, ["p_due"])
    }

    // MARK: - 抽检 / audit / usage

    func testAuditAggregatesSnapshotMissingAndGradesIntoAudit() async throws {
        let h = try harness { request in
            let content = request.messages.last?.content ?? ""
            if content.contains("【任务：压情景】") {
                return #"{"episodes":[{"title":"聊拿铁","body":"她说爱喝拿铁。","from_seq":2,"to_seq":3}]}"#
            }
            if content.contains("【任务：拟提案】") {
                return #"{"proposals":[]}"#
            }
            if content.contains("【任务：抽检】") {
                return #"{"items":[{"seq":3,"unsupported":2,"citations_ok":true},{"seq":4,"unsupported":1,"citations_ok":false}]}"#
            }
            return "{}"
        }
        _ = try await h.writer.appendSystem(op: "start")
        let user = try await h.writer.appendUserMessage(text: "我爱拿铁", channel: "s", turn: "t_0001")
        try h.projector.apply(user)
        // 第 1 条 assistant 有快照；第 2 条有快照但判分 citations_ok=false；第 3 条缺快照
        _ = try h.store.write(SnapshotDocument(
            hash: "hash_a", systemVersion: "persona@v0.2+seed@v0.2", model: "MiniMax-M4",
            messages: [ChatMessage(role: "user", content: "【此刻】x\n\n【想起的事】\n- [seq 2 · 12-18 09:00 · 你说过] 我爱拿铁\n\n【用户说】我爱喝什么")],
            blocks: []
        ))
        _ = try h.store.write(SnapshotDocument(
            hash: "hash_b", systemVersion: "persona@v0.2+seed@v0.2", model: "MiniMax-M4",
            messages: [ChatMessage(role: "user", content: "【此刻】x\n\n【用户说】再问一句")],
            blocks: []
        ))
        for (text, hash) in [("回复一", "hash_a"), ("回复二", "hash_b"), ("回复三", "hash_missing")] {
            let event = try await h.writer.appendAssistantMessage(
                text: text, ctxHash: hash, usage: TokenUsage(prompt: 5, completion: 2), turn: "t_0001"
            )
            try h.projector.apply(event)
        }

        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        let ledger = try h.reader.readAll()
        let payload = NightlyPayload(json: try XCTUnwrap(ledger.last { $0.type == .nightly }).payload)
        XCTAssertEqual(payload.audit, NightlyAudit(checked: 3, unsupported: 3, citationsWrong: 1, snapshotMissing: 1))
        XCTAssertEqual(payload.status, "ok")
        XCTAssertEqual(payload.usage, NightlyUsage(prompt: 300, completion: 60, calls: 3))
        // 抽检 prompt 带了快照里的召回 seq
        let auditRequest = try XCTUnwrap(h.mock.requests.first { isTask($0, "抽检") })
        let prompt = auditRequest.messages.last?.content ?? ""
        XCTAssertTrue(prompt.contains("seq 3"))
        XCTAssertTrue(prompt.contains("[2]"))
        XCTAssertEqual(auditRequest.model, "DeepSeek-Flash", "默认 nightly 路由（P2b）")
        XCTAssertEqual(auditRequest.thinking, .low)
        XCTAssertEqual(auditRequest.sampling, MiniMaxClient.defaultSampling)
        XCTAssertFalse(auditRequest.stream)
    }

    func testEmptyDayWritesOkWithoutModelCalls() async throws {
        let h = try harness(handler: standardHandler())
        _ = try await h.writer.appendSystem(op: "start")
        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        XCTAssertEqual(h.mock.callCount, 0)
        let ledger = try h.reader.readAll()
        let payload = NightlyPayload(json: try XCTUnwrap(ledger.last { $0.type == .nightly }).payload)
        XCTAssertEqual(payload.status, "ok")
        XCTAssertEqual(payload.proposals, 0)
        XCTAssertEqual(payload.episodes, 0)
        XCTAssertEqual(payload.usage, NightlyUsage())
        XCTAssertEqual(payload.audit, NightlyAudit())
        XCTAssertEqual(payload.due, [])
    }

    // MARK: - 触发判定

    func testNightlyScheduleDueDayBoundaries() throws {
        func date(_ d: Int, _ hour: Int, _ minute: Int) -> Date {
            var c = DateComponents()
            c.calendar = Calendar(identifier: .gregorian)
            c.timeZone = tz
            c.year = 2026; c.month = 12; c.day = d; c.hour = hour; c.minute = minute
            return c.date!
        }
        let biz = LedgerEvent(
            seq: 2, ts: "2026-12-18T10:00:00.000+08:00", type: .userMessage, source: .user,
            payload: UserMessagePayload(text: "早", channel: "s").json
        )
        let systemOnly = LedgerEvent(seq: 1, ts: "2026-12-18T09:00:00.000+08:00", type: .system, source: .system,
                                     payload: SystemPayload(op: "start").json)

        // 23:30 之前 → 候选昨天（12-17 无业务 → nil）
        XCTAssertNil(NightlySchedule.dueDay(now: date(18, 20, 0), events: [systemOnly, biz], timeZone: tz))
        XCTAssertNil(NightlySchedule.dueDay(now: date(18, 23, 29), events: [systemOnly, biz], timeZone: tz))
        // 23:30 之后（含）→ 候选今天
        XCTAssertEqual(NightlySchedule.dueDay(now: date(18, 23, 30), events: [systemOnly, biz], timeZone: tz), "2026-12-18")
        XCTAssertEqual(NightlySchedule.dueDay(now: date(18, 23, 31), events: [systemOnly, biz], timeZone: tz), "2026-12-18")
        // 次日 20:00 仍可补跑昨天 12-18
        XCTAssertEqual(NightlySchedule.dueDay(now: date(19, 20, 0), events: [systemOnly, biz], timeZone: tz), "2026-12-18")
        // 无业务事件（只有 system）→ nil
        XCTAssertNil(NightlySchedule.dueDay(now: date(18, 23, 40), events: [systemOnly], timeZone: tz))
        // 已有 ok / failed → nil
        let ok = LedgerEvent(seq: 9, ts: "2026-12-18T23:40:00.000+08:00", type: .nightly, source: .nightly,
                             payload: NightlyPayload(day: "2026-12-18", status: "ok").json)
        XCTAssertNil(NightlySchedule.dueDay(now: date(18, 23, 50), events: [systemOnly, biz, ok], timeZone: tz))
        let failed = LedgerEvent(seq: 9, ts: "2026-12-18T23:40:00.000+08:00", type: .nightly, source: .nightly,
                                 payload: NightlyPayload(day: "2026-12-18", status: "failed", error: "x").json)
        XCTAssertNil(NightlySchedule.dueDay(now: date(18, 23, 50), events: [systemOnly, biz, failed], timeZone: tz))
    }

    func testDueDaysListsMissedDaysOldestFirstWithinWindow() throws {
        func date(_ d: Int, _ hour: Int, _ minute: Int) -> Date {
            var c = DateComponents()
            c.calendar = Calendar(identifier: .gregorian)
            c.timeZone = tz
            c.year = 2026; c.month = 12; c.day = d; c.hour = hour; c.minute = minute
            return c.date!
        }
        func biz(_ seq: Int64, _ ts: String) -> LedgerEvent {
            LedgerEvent(
                seq: seq, ts: ts, type: .userMessage, source: .user,
                payload: UserMessagePayload(text: "早", channel: "s").json
            )
        }
        let ok17 = LedgerEvent(
            seq: 9, ts: "2026-12-17T23:40:00.000+08:00", type: .nightly, source: .nightly,
            payload: NightlyPayload(day: "2026-12-17", status: "ok").json
        )
        let events = [
            biz(2, "2026-12-16T10:00:00.000+08:00"),
            biz(3, "2026-12-17T10:00:00.000+08:00"),
            biz(4, "2026-12-18T10:00:00.000+08:00"),
            ok17,
        ]
        // 12-20 10:00：最后一个候选日是 12-19；倒看 7 天 → 12-16 / 12-18（12-17 已 ok）
        XCTAssertEqual(
            NightlySchedule.dueDays(now: date(20, 10, 0), events: events, timeZone: tz),
            ["2026-12-16", "2026-12-18"],
            "多日漏掉的按旧 → 新列出，已有 ok 的跳过"
        )
        // 窗口只看最近 2 个候选日 → 只剩 12-18
        XCTAssertEqual(
            NightlySchedule.dueDays(now: date(20, 10, 0), events: events, timeZone: tz, maxDays: 2),
            ["2026-12-18"]
        )
        // 单日旧口径只认候选日（昨天 12-19 无业务 → nil）
        XCTAssertNil(NightlySchedule.dueDay(now: date(20, 10, 0), events: events, timeZone: tz))
        // 23:30 后 candidate 含今天
        XCTAssertEqual(
            NightlySchedule.dueDays(now: date(18, 23, 30), events: events, timeZone: tz),
            ["2026-12-16", "2026-12-18"]
        )
    }

    // MARK: - P2b.3 夜间路由

    /// 三次调用（情景 / 提案 / 抽检）都按配置的 nightly 路由与思考档；改 chat 不影响 nightly。
    func testNightlyCallsFollowConfiguredRoute() async throws {
        let h = try harness(handler: standardHandler())
        _ = try await seedConversation(h)

        var routes = ModelRoutes.defaults
        routes[.chat] = ModelRoute(model: "MiniMax-M3.1-Flash", thinking: .max)
        routes[.nightly] = ModelRoute(model: "MiniMax-M4", thinking: .high)
        let event = try await h.writer.appendSystemConfig(key: "models", value: routes.json)
        try h.projector.apply(event)

        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        XCTAssertEqual(h.mock.callCount, 3)
        for request in h.mock.requests {
            XCTAssertEqual(request.model, "MiniMax-M4")
            XCTAssertEqual(request.thinking, .high)
            XCTAssertEqual(request.sampling, MiniMaxClient.defaultSampling)
            XCTAssertFalse(request.stream)
        }
        XCTAssertEqual(ModelRoutes.load(projector: h.projector), routes)
    }

    func testNightlyDefaultsUseDeepSeekFlashLowWithoutConfig() async throws {
        let h = try harness(handler: standardHandler())
        _ = try await seedConversation(h)

        let outcome = await h.organizer.run(day: day)
        XCTAssertEqual(outcome.status, .ok)
        XCTAssertEqual(h.mock.callCount, 3)
        for request in h.mock.requests {
            XCTAssertEqual(request.model, "DeepSeek-Flash")
            XCTAssertEqual(request.thinking, .low)
            XCTAssertEqual(request.sampling, MiniMaxClient.defaultSampling)
        }
    }

    // MARK: - 夜间补跑：漏了不止昨天

    func testMissedOlderDayIsBackfilledOnNextOpen() async throws {
        let h = try harness(handler: standardHandler())
        try await seedConversation(h)

        var c = DateComponents()
        c.calendar = Calendar(identifier: .gregorian)
        c.timeZone = tz
        c.year = 2026; c.month = 12; c.day = 20; c.hour = 10; c.minute = 0
        let later = c.date!

        let outcome = await h.organizer.runIfDue(now: later)
        XCTAssertEqual(outcome.day, "2026-12-18", "隔了一天以上打开也能补更早漏掉的业务日")
        XCTAssertEqual(outcome.status, .ok)
        let ledger = try h.reader.readAll()
        let nightly = try XCTUnwrap(ledger.last { $0.type == .nightly })
        XCTAssertEqual(NightlyPayload(json: nightly.payload).day, "2026-12-18")
        XCTAssertEqual(NightlyPayload(json: nightly.payload).status, "ok")
    }
}

/// 全局递增的实体 id 计数器（测试内确定性）。
private enum NightlyOrganizerTestsID {
    private static let lock = NSLock()
    private static var value = 0
    static func next(prefix: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return prefix + String(format: "%04d", value)
    }
}
