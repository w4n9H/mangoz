import XCTest
import MangoZKit
@testable import MangoZCore

/// P2 全事件类型 Golden：逐步 apply == 整库重放，九表 + recall_fts 逐行相等（P2 §11）。
final class GoldenNarrativeTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-golden-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var dbURL: URL { root.appending(path: "db/mangoz.sqlite") }

    private func ts(_ seq: Int64) -> String {
        String(format: "2026-12-18T09:%02d:%02d.000+08:00", Int(seq) / 60 % 60, Int(seq) % 60)
    }

    private func event(_ seq: Int64, _ type: EventType, _ source: EventSource, _ payload: JSONValue) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts(seq), turn: type == .userMessage || type == .assistantMessage ? "t_0001" : nil,
                    type: type, source: source, payload: payload)
    }

    /// 覆盖 P2 §6 全表的事件序列（seq 1...35）。
    private func allEvents() -> [LedgerEvent] {
        var events: [LedgerEvent] = []
        let userGraph: (String, String) -> JSONValue = { topic, statement in
            .object(["topic": .string(topic), "statement": .string(statement)])
        }
        let propose: (String, String, JSONValue, [Int64]) -> JSONValue = { tool, id, args, ev in
            GrowthPayload(op: "propose", tool: tool, proposalID: id, args: args, evidence: ev).json
        }
        events.append(event(1, .system, .system, SystemPayload(op: "start").json))
        events.append(event(2, .userMessage, .user, UserMessagePayload(text: "我爱拿铁", channel: "s").json))
        events.append(event(3, .contextSnapshot, .system, ContextSnapshotPayload(
            hash: "h1", systemVersion: "persona@v0.2+seed@v0.2",
            blocks: [.init(name: "persona", tokens: 10)]
        ).json))
        events.append(event(4, .assistantMessage, .assistant, AssistantMessagePayload(
            text: "记住了。", ctxHash: "h1", usage: TokenUsage(prompt: 20, completion: 3),
            grounding: .object(["recall_seqs": .array([]), "evidence_seqs": .array([])])
        ).json))
        events.append(event(5, .episode, .nightly, EpisodePayload(
            id: "ep_0001", day: "2026-12-18", title: "聊拿铁", body: "她说爱喝拿铁。", fromSeq: 2, toSeq: 4
        ).json))
        // user_model.propose → apply
        events.append(event(6, .growth, .nightly, propose("user_model.propose", "gp_0001",
                                                          userGraph("咖啡", "爱喝拿铁"), [2])))
        events.append(event(7, .growth, .nightly, GrowthPayload(
            op: "apply", tool: "user_model.propose", proposalID: "gp_0001",
            args: userGraph("咖啡", "爱喝拿铁"), evidence: [2]
        ).json))
        // style.note → apply
        let styleArgs: JSONValue = .object(["trait": .string("说话"), "note": .string("先结论")])
        events.append(event(8, .growth, .nightly, propose("style.note", "gp_0002", styleArgs, [2])))
        events.append(event(9, .growth, .nightly, GrowthPayload(
            op: "apply", tool: "style.note", proposalID: "gp_0002", args: styleArgs, evidence: [2]
        ).json))
        // procedural.learn → apply
        let procArgs: JSONValue = .object([
            "name": .string("周报"), "when_to_use": .string("写周报"),
            "steps": .array([.string("先结论"), .string("再明细")]),
        ])
        events.append(event(10, .growth, .nightly, propose("procedural.learn", "gp_0003", procArgs, [2])))
        events.append(event(11, .growth, .nightly, GrowthPayload(
            op: "apply", tool: "procedural.learn", proposalID: "gp_0003", args: procArgs, evidence: [2]
        ).json))
        // prospective.add → apply
        let prospectArgs: JSONValue = .object([
            "kind": .string("promise"), "title": .string("给妈妈回电话"),
            "due_at": .string("2026-12-20T10:00:00.000+08:00"),
            "expire_at": .string("2026-12-25T00:00:00.000+08:00"),
        ])
        events.append(event(12, .growth, .nightly, propose("prospective.add", "gp_0004", prospectArgs, [2])))
        events.append(event(13, .growth, .nightly, GrowthPayload(
            op: "apply", tool: "prospective.add", proposalID: "gp_0004", args: prospectArgs, evidence: [2]
        ).json))
        // relationship.propose → apply
        let relArgs: JSONValue = .object(["name": .string("阿哲"), "rel": .string("朋友")])
        events.append(event(14, .growth, .nightly, propose("relationship.propose", "gp_0005", relArgs, [2])))
        events.append(event(15, .growth, .nightly, GrowthPayload(
            op: "apply", tool: "relationship.propose", proposalID: "gp_0005", args: relArgs, evidence: [2]
        ).json))
        // question.ask apply（不折表）
        let askArgs: JSONValue = .object(["question": .string("你几点睡？")])
        events.append(event(16, .growth, .nightly, propose("question.ask", "gp_0006", askArgs, [2])))
        events.append(event(17, .growth, .nightly, GrowthPayload(
            op: "apply", tool: "question.ask", proposalID: "gp_0006", args: askArgs, evidence: [2]
        ).json))
        // reject expired / rejected
        events.append(event(18, .growth, .nightly, propose("style.note", "gp_0007", styleArgs, [2])))
        events.append(event(19, .growth, .nightly, GrowthPayload(
            op: "reject", tool: "style.note", proposalID: "gp_0007", reason: "expired"
        ).json))
        events.append(event(20, .growth, .nightly, propose("style.note", "gp_0008", styleArgs, [2])))
        events.append(event(21, .growth, .nightly, GrowthPayload(
            op: "reject", tool: "style.note", proposalID: "gp_0008", reason: "no"
        ).json))
        events.append(event(22, .growth, .user, GrowthPayload(op: "freeze").json))
        events.append(event(23, .growth, .user, GrowthPayload(op: "unfreeze").json))
        // prospect 全 op
        events.append(event(24, .prospect, .nightly, ProspectPayload(
            op: "add", id: "p_0001", kind: "promise", title: "买牛奶",
            dueAt: "2026-12-19T09:00:00.000+08:00", expireAt: "2026-12-18T00:00:00.000+08:00"
        ).json))
        events.append(event(25, .prospect, .nightly, ProspectPayload(op: "remind", id: "p_0001").json))
        events.append(event(26, .prospect, .nightly, ProspectPayload(op: "done", id: "p_0001").json))
        events.append(event(27, .prospect, .nightly, ProspectPayload(
            op: "add", id: "p_0002", title: "交电费"
        ).json))
        events.append(event(28, .prospect, .nightly, ProspectPayload(op: "expire", id: "p_0002").json))
        // correction 超集替换（user_said → 再 inference）
        events.append(event(29, .correction, .user, CorrectionPayload(
            topic: "咖啡", statement: "其实爱喝美式", sourceSeq: 2, origin: "user_said"
        ).json))
        events.append(event(30, .correction, .user, CorrectionPayload(
            topic: "咖啡", statement: "可能喜欢拿铁", sourceSeq: 2, origin: "inference"
        ).json))
        // forget demote / expire / delete
        events.append(event(31, .forget, .user, ForgetPayload(op: "demote", ids: ["f_9"]).json))
        events.append(event(32, .forget, .user, ForgetPayload(op: "expire", ids: ["pr_11"]).json))
        events.append(event(33, .forget, .user, ForgetPayload(op: "delete", ids: ["ep_0001"]).json))
        events.append(event(34, .nightly, .nightly, NightlyPayload(
            day: "2026-12-18", status: "ok", proposals: 1, episodes: 1,
            usage: NightlyUsage(prompt: 100, completion: 20, calls: 2),
            audit: NightlyAudit(checked: 1, unsupported: 0, citationsWrong: 0, snapshotMissing: 0),
            due: ["p_0002"]
        ).json))
        events.append(event(35, .system, .system, SystemPayload(op: "stop").json))
        events.append(event(36, .growth, .nightly, propose("style.note", "gp_0009", styleArgs, [2])))
        return events
    }

    private func normalized(_ dump: [String: [[SQLValue]]]) -> [String: [[SQLValue]]] {
        var out = dump
        out["meta"] = out["meta"]?.filter { row in
            !(row.count >= 2 && row[0].stringValue == "rebuilt_at")
        }
        return out
    }

    func testGoldenAllNarrativeEventsIncrementalEqualsReplay() throws {
        let events = allEvents()
        let incremental = try Projector(databaseURL: dbURL)
        for event in events {
            try incremental.apply(event)
        }
        let incrementalDump = normalized(try incremental.tableDump())

        let replay = try Projector(databaseURL: root.appending(path: "db/replay.sqlite"))
        try replay.rebuild(from: events, clock: FixedClock(fixedDate))
        let replayDump = normalized(try replay.tableDump())

        XCTAssertEqual(incrementalDump, replayDump, "逐步 apply 与整库重放必须九表 + recall_fts 逐行相等")
        XCTAssertEqual(try incremental.lastSeq(), 36)
        XCTAssertEqual(try incremental.messages().map(\.seq), [2, 4])
    }

    func testGrowthApplyEffectsLandInExpectedTables() throws {
        let projector = try Projector(databaseURL: dbURL)
        try projector.rebuild(from: allEvents(), clock: FixedClock(fixedDate))

        let facts = try projector.readLocked { box in
            try box.rows("SELECT id, about, topic, statement, origin, status, weight, source_seq FROM facts ORDER BY id;")
        }
        // f_7 user_model.propose / f_9 style.note（被 demote 到 0.3）/ f_29 / f_30 correction 链
        XCTAssertEqual(facts.compactMap { $0[0].stringValue }, ["f_29", "f_30", "f_7", "f_9"])
        let byID = Dictionary(uniqueKeysWithValues: facts.map { ($0[0].stringValue ?? "", $0) })
        XCTAssertEqual(byID["f_7"]?[3].stringValue, "爱喝拿铁")
        XCTAssertEqual(byID["f_7"]?[4].stringValue, "user_said")
        XCTAssertEqual(byID["f_7"]?[5].stringValue, "superseded")
        XCTAssertEqual(byID["f_9"]?[2].stringValue, "说话")
        XCTAssertEqual(byID["f_9"]?[3].stringValue, "先结论")
        XCTAssertEqual(byID["f_9"]?[6].doubleValue, 0.3, "forget(demote) 把 weight 改 0.3")
        XCTAssertEqual(byID["f_29"]?[5].stringValue, "superseded")
        XCTAssertEqual(byID["f_30"]?[4].stringValue, "inference")
        XCTAssertEqual(byID["f_30"]?[5].stringValue, "active")
        XCTAssertEqual(byID["f_30"]?[6].doubleValue, 0.4)

        let proc = try projector.readLocked { box in
            try box.rows("SELECT id, name, when_to_use, steps, source_seq, status FROM procedures;")
        }
        XCTAssertEqual(proc.count, 1)
        XCTAssertEqual(proc[0][0].stringValue, "pr_11")
        XCTAssertEqual(proc[0][1].stringValue, "周报")
        XCTAssertEqual(proc[0][4].intValue, 2)
        XCTAssertEqual(proc[0][5].stringValue, "expired", "forget(expire) 改状态")

        let people = try projector.readLocked { box in
            try box.rows("SELECT id, name, rel, privacy FROM people;")
        }
        XCTAssertEqual(people.count, 1)
        XCTAssertEqual(people[0][0].stringValue, "p_15")
        XCTAssertEqual(people[0][1].stringValue, "阿哲")
        XCTAssertEqual(people[0][3].stringValue, "normal")

        let prospects = try projector.readLocked { box in
            try box.rows("SELECT id, kind, title, status, remind_count, source_seq FROM prospects ORDER BY id;")
        }
        let pByID = Dictionary(uniqueKeysWithValues: prospects.map { ($0[0].stringValue ?? "", $0) })
        XCTAssertEqual(pByID["p_13"]?[1].stringValue, "promise")
        XCTAssertEqual(pByID["p_13"]?[2].stringValue, "给妈妈回电话")
        XCTAssertEqual(pByID["p_13"]?[3].stringValue, "open")
        XCTAssertEqual(pByID["p_13"]?[5].intValue, 2)
        XCTAssertEqual(pByID["p_0001"]?[3].stringValue, "done")
        XCTAssertEqual(pByID["p_0001"]?[4].intValue, 1, "remind 计数 +1")
        XCTAssertEqual(pByID["p_0002"]?[1].stringValue, "promise")
        XCTAssertEqual(pByID["p_0002"]?[3].stringValue, "expired")

        let proposals = try projector.readLocked { box in
            try box.rows("SELECT id, status, decided_seq FROM growth_proposals ORDER BY id;")
        }
        let gpByID = Dictionary(uniqueKeysWithValues: proposals.map { ($0[0].stringValue ?? "", $0) })
        XCTAssertEqual(gpByID["gp_0001"]?[1].stringValue, "accepted")
        XCTAssertEqual(gpByID["gp_0001"]?[2].intValue, 7)
        XCTAssertEqual(gpByID["gp_0007"]?[1].stringValue, "expired")
        XCTAssertEqual(gpByID["gp_0008"]?[1].stringValue, "rejected")
        XCTAssertEqual(gpByID["gp_0008"]?[2].intValue, 21)
        XCTAssertEqual(gpByID["gp_0002"]?[1].stringValue, "accepted")
        XCTAssertEqual(gpByID["gp_0002"]?[2].intValue, 9)
        XCTAssertEqual(gpByID["gp_0009"]?[1].stringValue, "proposed", "未 apply 的提案保持 proposed")
        XCTAssertNil(gpByID["gp_0009"]?[2].stringValue)

        // forget(delete) 把 episode 标 deleted 并删该 ref 的 FTS 行
        let episodeStatus = try projector.readLocked { box in
            try box.scalar("SELECT status FROM episodes WHERE id = 'ep_0001';").stringValue
        }
        XCTAssertEqual(episodeStatus, "deleted")
        let orphanFTSCount = try projector.readLocked { box in
            try box.scalar("SELECT COUNT(*) FROM recall_fts WHERE ref_id = 'ep_0001';").intValue
        }
        XCTAssertEqual(orphanFTSCount, 0)
    }

    func testForgetDeleteRemovesFTSAndRecallDoesNotReturnDeletedFact() async throws {
        let projector = try Projector(databaseURL: dbURL)
        try projector.rebuild(from: allEvents(), clock: FixedClock(fixedDate))
        // f_9 被 demote（active）→ 先确认能搜到，再 delete → 搜不到
        let index = SQLiteRecallIndex(projector: projector, clock: FixedClock(fixedDate))
        let before = try await index.plan(RecallQuery(query: "先结论"))
        XCTAssertTrue(before.contains(where: { $0.refID == "f_9" }), "删除前 f_9 应可召回")

        let deleteEvent = event(37, .forget, .user, ForgetPayload(op: "delete", ids: ["f_9"]).json)
        try projector.apply(deleteEvent)
        let ftsRows = try projector.readLocked { box in
            try box.scalar("SELECT COUNT(*) FROM recall_fts WHERE ref_id = 'f_9';").intValue
        }
        XCTAssertEqual(ftsRows, 0)
        let after = try await index.plan(RecallQuery(query: "先结论"))
        XCTAssertFalse(after.contains(where: { $0.refID == "f_9" }))
    }

    func testCatchUpAfterDeletingDatabaseEqualsReplayAndAppendsOneRebuildEvent() async throws {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let writer = LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_0001" }))
        _ = try await writer.appendSystem(op: "start")
        _ = try await writer.appendUserMessage(text: "我爱拿铁", channel: "s", turn: "t_0001")
        _ = try await writer.appendAssistantMessage(text: "记住了。", ctxHash: "h1", usage: nil, turn: "t_0001")
        _ = try await writer.appendEpisode(id: "ep_0001", day: "2026-12-18", title: "聊拿铁", body: "爱喝拿铁", fromSeq: 2, toSeq: 3)
        _ = try await writer.appendGrowth(
            op: "propose", tool: "user_model.propose", proposalID: "gp_0001",
            args: .object(["topic": .string("咖啡"), "statement": .string("爱喝拿铁")]), evidence: [2]
        )
        _ = try await writer.appendProspect(op: "add", id: "p_0001", kind: "promise", title: "回电话", source: .tool)

        let first = try await ProjectionSync.catchUp(
            databaseURL: dbURL, reader: LedgerReader(log: log), writer: writer, clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(first.action, .rebuilt(reason: "database missing"))

        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: dbURL.path + suffix)
            try? FileManager.default.removeItem(at: url)
        }
        let second = try await ProjectionSync.catchUp(
            databaseURL: dbURL, reader: LedgerReader(log: log), writer: writer, clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(second.action, .rebuilt(reason: "database missing"))
        let ledger = try LedgerReader(log: log).readAll()
        let rebuildEvents = ledger.filter { $0.type == .system && SystemPayload(json: $0.payload).op == "rebuild" }
        XCTAssertEqual(rebuildEvents.count, 2, "每次删库重建追加一条 system(rebuild)")

        // 删库后重建 == 全量重放（含 rebuild 事件本身已折）
        let rebuilt = try Projector(databaseURL: dbURL)
        let replay = try Projector(databaseURL: root.appending(path: "db/replay.sqlite"))
        try replay.rebuild(from: ledger, clock: FixedClock(fixedDate))
        XCTAssertEqual(normalized(try rebuilt.tableDump()), normalized(try replay.tableDump()))
    }

    func testManualRebuildEqualsReplayAndWritesManualDetail() async throws {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let writer = LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_0001" }))
        _ = try await writer.appendSystem(op: "start")
        _ = try await writer.appendUserMessage(text: "我爱拿铁", channel: "s", turn: "t_0001")
        _ = try await writer.appendEpisode(id: "ep_0001", day: "2026-12-18", title: "聊拿铁", body: "爱喝拿铁", fromSeq: 2, toSeq: 2)

        let projector = try Projector(databaseURL: dbURL)
        try projector.rebuild(from: LedgerReader(log: log).readAll(), clock: FixedClock(fixedDate))
        let before = normalized(try projector.tableDump())
        projector.close()

        let event = try await ProjectionSync.rebuildManual(
            databaseURL: dbURL, reader: LedgerReader(log: log), writer: writer, clock: FixedClock(fixedDate)
        )
        let payload = SystemPayload(json: event.payload)
        XCTAssertEqual(payload.op, "rebuild")
        XCTAssertEqual(payload.detail, "manual")

        let reopened = try Projector(databaseURL: dbURL)
        let after = normalized(try reopened.tableDump())
        let replay = try Projector(databaseURL: root.appending(path: "db/replay.sqlite"))
        try replay.rebuild(from: LedgerReader(log: log).readAll(), clock: FixedClock(fixedDate))
        XCTAssertEqual(after, normalized(try replay.tableDump()))
        // 投影表数除 meta/eval 外不变：重建不产生派生物，只多一条 system 事件
        XCTAssertEqual(try reopened.messages().map(\.seq), [2])
        XCTAssertNotEqual(before["meta"], after["meta"])
    }

    // MARK: - P6.2 Golden：onboarding / drift / growth 四 op（新用例，不改旧 golden）

    private func p6Events() -> [LedgerEvent] {
        let answers = OnboardingAnswers(
            name: "小满", focus: "写代码", avoid: "家里的事",
            quietStart: "23:30", quietEnd: "08:00", ritual: "周一早上的一句问候",
            proactive: .balanced
        )
        let reportResults = (0..<5).map { index in
            DriftProbeResult(
                probe: String(format: "%02d", index + 1),
                name: DriftProbes.probeNames[index],
                status: "green", detail: "正常 \(index + 1)"
            )
        }
        let report = DriftProbeReport(
            week: "2026-W52",
            windowStart: "2026-12-21T00:00:00.000+08:00",
            windowEnd: "2026-12-28T00:00:00.000+08:00",
            ranAt: "2026-12-21T08:00:00.000+08:00", results: reportResults
        )
        let styleArgs: JSONValue = .object(["trait": .string("说话"), "note": .string("先结论")])
        let prospectArgs: JSONValue = .object(["kind": .string("promise"), "title": .string("回电话")])
        let relArgs: JSONValue = .object(["name": .string("阿哲"), "rel": .string("朋友")])
        let modelArgs: JSONValue = .object([
            "topic": .string("咖啡"), "statement": .string("可能爱拿铁"), "origin": .string("inference"),
        ])
        var events: [LedgerEvent] = []
        events.append(event(1, .system, .system, SystemPayload(op: "start").json))
        events.append(event(2, .userMessage, .user, UserMessagePayload(text: "我爱拿铁", channel: "s").json))
        events.append(event(3, .system, .onboarding, SystemPayload(
            op: "onboarding", detail: "", key: "answers", value: answers.json
        ).json))
        events.append(event(4, .assistantMessage, .assistant, AssistantMessagePayload(
            text: OnboardingFlow.firstLetter(answers), kind: "letter", ctxHash: "",
            usage: nil, grounding: .object([
                "recall_seqs": .array([]), "evidence_seqs": .array([]), "tool_seqs": .array([]),
            ])
        ).json))
        events.append(event(5, .growth, .assistant, GrowthPayload(
            op: "propose", tool: "style.note", proposalID: "gp_5", args: styleArgs, evidence: [2]
        ).json))
        events.append(event(6, .growth, .assistant, GrowthPayload(
            op: "apply", tool: "style.note", proposalID: "gp_5", args: styleArgs, evidence: [2]
        ).json))
        events.append(event(7, .growth, .assistant, GrowthPayload(
            op: "propose", tool: "prospective.add", proposalID: "gp_7", args: prospectArgs, evidence: [2]
        ).json))
        events.append(event(8, .growth, .user, GrowthPayload(
            op: "apply", tool: "prospective.add", proposalID: "gp_7", args: prospectArgs, evidence: [2]
        ).json))
        events.append(event(9, .growth, .assistant, GrowthPayload(
            op: "propose", tool: "relationship.propose", proposalID: "gp_9", args: relArgs, evidence: [2]
        ).json))
        events.append(event(10, .growth, .user, GrowthPayload(
            op: "apply", tool: "relationship.propose", proposalID: "gp_9", args: relArgs, evidence: [2]
        ).json))
        events.append(event(11, .growth, .assistant, GrowthPayload(
            op: "propose", tool: "user_model.propose", proposalID: "gp_11", args: modelArgs, evidence: [2]
        ).json))
        events.append(event(12, .growth, .user, GrowthPayload(
            op: "apply", tool: "user_model.propose", proposalID: "gp_11", args: modelArgs, evidence: [2]
        ).json))
        events.append(event(13, .growth, .assistant, GrowthPayload(
            op: "propose", tool: "style.note", proposalID: "gp_13", args: styleArgs, evidence: [2]
        ).json))
        events.append(event(14, .growth, .system, GrowthPayload(
            op: "reject", tool: "style.note", proposalID: "gp_13", reason: "expired"
        ).json))
        events.append(event(15, .growth, .user, GrowthPayload(
            op: "freeze", tool: "growth.freeze"
        ).json))
        events.append(event(16, .growth, .user, GrowthPayload(
            op: "unfreeze", tool: "growth.freeze"
        ).json))
        events.append(event(17, .system, .system, SystemPayload(
            op: "drift", detail: "", key: "probe", value: report.json
        ).json))
        events.append(event(18, .system, .system, SystemPayload(op: "stop").json))
        return events
    }

    func testP62GoldenOnboardingDriftAndGrowthOpsMatchReplay() throws {
        let events = p6Events()
        let incremental = try Projector(databaseURL: dbURL)
        for event in events { try incremental.apply(event) }
        let incrementalDump = normalized(try incremental.tableDump())

        let replay = try Projector(databaseURL: root.appending(path: "db/replay-p6.sqlite"))
        try replay.rebuild(from: events, clock: FixedClock(fixedDate))
        let replayDump = normalized(try replay.tableDump())
        XCTAssertEqual(incrementalDump, replayDump, "P6 事件逐步 apply 与整库重放必须逐表逐行相等")
        XCTAssertEqual(try incremental.lastSeq(), 18)

        // onboarding：meta 存 canonical JSON，读回答案；第一封信保留 kind=letter
        let answers = OnboardingAnswers(
            name: "小满", focus: "写代码", avoid: "家里的事",
            quietStart: "23:30", quietEnd: "08:00", ritual: "周一早上的一句问候",
            proactive: .balanced
        )
        XCTAssertEqual(try incremental.metaValue("onboarding"), answers.canonicalJSON)
        XCTAssertEqual(try incremental.onboardingAnswers(), answers)
        XCTAssertEqual(try replay.onboardingAnswers(), answers)
        let messages = try incremental.messages()
        XCTAssertEqual(messages.map(\.seq), [2, 4])
        XCTAssertEqual(messages.map(\.kind), ["chat", "letter"])
        XCTAssertEqual(messages[1].text, OnboardingFlow.firstLetter(answers))

        // drift：meta.drift 存 canonical JSON
        let report = try XCTUnwrap(incremental.driftReport())
        XCTAssertEqual(try incremental.metaValue("drift"), report.canonicalJSON)
        XCTAssertEqual(try replay.driftReport(), report)
        XCTAssertEqual(report.week, "2026-W52")
        XCTAssertEqual(report.failed, 0)
        XCTAssertEqual(report.skipped, 0)
        let rawEvents = try incremental.readLocked { box in
            try box.rows("SELECT ts, source, payload FROM events WHERE seq = 3;")
        }
        XCTAssertEqual(rawEvents.first?[1].stringValue, "onboarding")

        // growth 四 op + 读模型
        let proposals = try incremental.growthProposals()
        XCTAssertEqual(proposals.map(\.id), ["gp_5", "gp_7", "gp_9", "gp_11", "gp_13"])
        let byID = Dictionary(uniqueKeysWithValues: proposals.map { ($0.id, $0) })
        XCTAssertEqual(byID["gp_5"]?.status, "accepted")
        XCTAssertEqual(byID["gp_5"]?.decidedSeq, 6)
        XCTAssertEqual(byID["gp_7"]?.status, "accepted")
        XCTAssertEqual(byID["gp_7"]?.decidedSeq, 8)
        XCTAssertEqual(byID["gp_9"]?.status, "accepted")
        XCTAssertEqual(byID["gp_11"]?.status, "accepted")
        XCTAssertEqual(byID["gp_13"]?.status, "expired")
        XCTAssertEqual(byID["gp_13"]?.decidedSeq, 14)
        XCTAssertEqual(byID["gp_13"]?.evidence, [2])
        XCTAssertEqual(byID["gp_13"]?.tool, "style.note")
        XCTAssertEqual(try replay.growthProposals(), proposals)

        // 投影效果：f_6 style.note user_said 1.0 / f_12 inference 0.4；p_8 承诺；p_10 人物
        let styleFact = try XCTUnwrap(incremental.fact(id: "f_6"))
        XCTAssertEqual(styleFact.origin, "user_said")
        XCTAssertEqual(styleFact.weight, 1.0, accuracy: 0.0001)
        let inferredFact = try XCTUnwrap(incremental.fact(id: "f_12"))
        XCTAssertEqual(inferredFact.origin, "inference")
        XCTAssertEqual(inferredFact.weight, 0.4, accuracy: 0.0001)
        XCTAssertEqual(inferredFact.topic, "咖啡")
        XCTAssertEqual(inferredFact.statement, "可能爱拿铁")
        let prospect = try XCTUnwrap(incremental.prospects().first(where: { $0.id == "p_8" }))
        XCTAssertEqual(prospect.title, "回电话")
        XCTAssertEqual(prospect.status, "open")
        let person = try XCTUnwrap(incremental.people().first(where: { $0.id == "p_10" }))
        XCTAssertEqual(person.name, "阿哲")
        XCTAssertEqual(person.rel, "朋友")
        XCTAssertEqual(try incremental.procedures().count, 0)
    }
}