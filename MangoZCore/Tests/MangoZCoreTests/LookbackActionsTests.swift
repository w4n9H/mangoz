import XCTest
import MangoZKit
@testable import MangoZCore

/// P5.3：主权写入（`LookbackActions`）+ `prospect(reschedule)` 投影 + config 折 `meta.lookback`。
final class LookbackActionsTests: XCTestCase {
    private var root: URL!
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-lookback-actions-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func day(_ hour: Int, _ minute: Int, day: Int = 21) -> String {
        String(format: "2026-12-%02dT%02d:%02d:00.000+08:00", day, hour, minute)
    }

    private func makeStack(
        seed: [LedgerEvent] = []
    ) throws -> (writer: LedgerWriter, projector: Projector, actions: LookbackActions, log: EventLog) {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root), maxVolumeBytes: 64 * 1024 * 1024)
        for event in seed {
            _ = try log.appendLine(try LedgerCodec.encodeLine(event))
        }
        let writer = LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_0001" }))
        let projector = try Projector(databaseURL: root.appending(path: "db/mangoz.sqlite"))
        if !seed.isEmpty {
            try projector.rebuild(from: seed, clock: FixedClock(fixedDate))
        }
        let actions = LookbackActions(writer: writer, projector: projector)
        return (writer, projector, actions, log)
    }

    private func prospect(
        _ seq: Int64, op: String, id: String, kind: String? = "promise", title: String? = nil,
        dueAt: String? = nil, expireAt: String? = nil, note: String? = nil, at: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: at ?? day(10, 0), type: .prospect, source: .user,
            payload: ProspectPayload(
                op: op, id: id, kind: kind, title: title, dueAt: dueAt, expireAt: expireAt, note: note
            ).json
        )
    }

    private func wake(
        _ seq: Int64, op: String, id: String, prospectiveID: String, dueAt: String? = nil,
        reason: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: day(10, 0), type: .wake, source: .assistant,
            payload: WakePayload(
                op: op, id: id, prospectiveID: prospectiveID, source: "self_scheduled",
                because: "盯着 CI", check: "看 CI 跑完没有", dueAt: dueAt ?? day(13, 0),
                reason: reason
            ).json
        )
    }

    private func selfNoteAdd(
        _ seq: Int64, id: String, text: String = "想问他中午吃啥", kind: String = "say"
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: day(9, 30), type: .selfNote, source: .assistant,
            payload: SelfNotePayload(
                op: "add", id: id, kind: kind, text: text,
                sourceSeqs: [1], expireAt: day(23, 0)
            ).json
        )
    }

    private func selfWake(
        _ seq: Int64, id: String, selfNoteID: String, dueAt: String,
        because: String = "想问他中午吃啥"
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: day(10, 0), type: .wake, source: .assistant,
            payload: WakePayload(
                op: "schedule", id: id, prospectiveID: "", source: "self_scheduled",
                because: because, check: "看上下文", dueAt: dueAt,
                ownerKind: WakeOwnerKind.selfNote.rawValue, selfNoteID: selfNoteID
            ).json
        )
    }

    private func person(_ seq: Int64, name: String) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: day(10, 0), type: .growth, source: .nightly,
            payload: GrowthPayload(
                op: "apply", tool: "relationship_propose", proposalID: "gp_\(seq)",
                args: .object(["name": .string(name), "rel": .string("朋友")]), evidence: []
            ).json
        )
    }

    private func fact(
        _ seq: Int64, about: String, topic: String? = nil, statement: String,
        sourceSeq: Int64 = 5, origin: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: day(10, 0), type: .correction, source: .user,
            payload: CorrectionPayload(
                about: about, topic: topic, statement: statement, sourceSeq: sourceSeq, origin: origin
            ).json
        )
    }

    private func episode(
        _ seq: Int64, id: String, title: String, body: String = "摘要",
        fromSeq: Int64 = 1, toSeq: Int64 = 4
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: day(22, 0), type: .episode, source: .nightly,
            payload: EpisodePayload(
                id: id, day: "2026-12-21", title: title, body: body,
                fromSeq: fromSeq, toSeq: toSeq
            ).json
        )
    }

    private func procedure(
        _ seq: Int64, name: String, whenToUse: String = "查日志时",
        steps: [String] = ["先看时间", "再看级别"]
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: day(10, 0), type: .growth, source: .nightly,
            payload: GrowthPayload(
                op: "apply", tool: "procedural_learn", proposalID: "gp_\(seq)",
                args: .object([
                    "name": .string(name),
                    "when_to_use": .string(whenToUse),
                    "steps": .array(steps.map { .string($0) }),
                ])
            ).json
        )
    }

    private func ledgerEventCount(_ log: EventLog) throws -> Int {
        try LedgerReader(log: log).readAll().count
    }

    // MARK: - 完成 / 放弃

    func testCompleteWritesProspectDoneAndCancelsArmedWakes() async throws {
        let stack = try makeStack(seed: [
            prospect(1, op: "add", id: "p_1", title: "交房租", dueAt: day(14, 0)),
            wake(2, op: "schedule", id: "wk_1", prospectiveID: "p_1", dueAt: day(13, 0)),
            wake(3, op: "schedule", id: "wk_2", prospectiveID: "p_1", dueAt: day(13, 30)),
            wake(4, op: "cancel", id: "wk_2", prospectiveID: "p_1", reason: "rescheduled"),
        ])
        let outcome = try await stack.actions.complete(prospectID: "p_1")
        XCTAssertTrue(outcome.refresh)
        XCTAssertEqual(outcome.events.map(\.type), [.wake, .prospect], "先 cancel armed wake，再写 done")
        let cancel = outcome.events[0]
        let cancelPayload = WakePayload(json: cancel.payload)
        XCTAssertEqual(cancelPayload.op, "cancel")
        XCTAssertEqual(cancelPayload.id, "wk_1")
        XCTAssertEqual(cancelPayload.prospectiveID, "p_1")
        XCTAssertEqual(cancelPayload.reason, "prospect_closed")
        XCTAssertEqual(cancel.source, .user)
        let done = outcome.events[1]
        let donePayload = ProspectPayload(json: done.payload)
        XCTAssertEqual(donePayload.op, "done")
        XCTAssertEqual(donePayload.id, "p_1")
        XCTAssertEqual(done.source, .user)
        XCTAssertNotNil(done.turn)
        XCTAssertEqual(cancel.turn, done.turn, "一次操作同一 turn")

        let p = try XCTUnwrap(try stack.projector.prospects().first)
        XCTAssertEqual(p.status, "done")
        XCTAssertEqual(p.closedSeq, done.seq)
        XCTAssertEqual(p.updatedSeq, done.seq)
        XCTAssertEqual(try stack.projector.armedWakes(prospectiveID: "p_1"), [])
        XCTAssertEqual(try stack.projector.wakes().first { $0.id == "wk_1" }?.status, "cancelled")
        XCTAssertEqual(try ledgerEventCount(stack.log), 6)
    }

    func testCompleteRejectsUnknownOrClosedProspectWithoutWriting() async throws {
        let stack = try makeStack(seed: [
            prospect(1, op: "add", id: "p_done", title: "甲"),
            prospect(2, op: "done", id: "p_done"),
            prospect(3, op: "add", id: "p_open", title: "乙"),
        ])
        let beforeSeq = await stack.writer.nextSequence
        let beforeCount = try ledgerEventCount(stack.log)

        do {
            _ = try await stack.actions.complete(prospectID: "p_missing")
            XCTFail("缺前瞻应报错")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .prospectNotFound("p_missing"))
        }
        do {
            _ = try await stack.actions.complete(prospectID: "p_done")
            XCTFail("非 open 应报错")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .prospectNotOpen("p_done"))
        }
        let afterSeq = await stack.writer.nextSequence
        XCTAssertEqual(afterSeq, beforeSeq, "失败不写半条")
        XCTAssertEqual(try ledgerEventCount(stack.log), beforeCount)
        XCTAssertEqual(try stack.projector.prospects().first { $0.id == "p_open" }?.status, "open")
    }

    func testDropWritesNoteAndCancelsWakes() async throws {
        let stack = try makeStack(seed: [
            prospect(1, op: "add", id: "p_1", title: "买杯子"),
            wake(2, op: "schedule", id: "wk_1", prospectiveID: "p_1"),
        ])
        let outcome = try await stack.actions.drop(prospectID: "p_1", note: "改主意了")
        XCTAssertEqual(outcome.events.map(\.type), [.wake, .prospect])
        let dropped = outcome.events[1]
        let payload = ProspectPayload(json: dropped.payload)
        XCTAssertEqual(payload.op, "dropped")
        XCTAssertEqual(payload.id, "p_1")
        XCTAssertEqual(payload.note, "改主意了")
        XCTAssertEqual(dropped.source, .user)
        XCTAssertEqual(WakePayload(json: outcome.events[0].payload).reason, "prospect_closed")

        let p = try XCTUnwrap(try stack.projector.prospects().first)
        XCTAssertEqual(p.status, "dropped")
        XCTAssertEqual(p.closedSeq, dropped.seq)
        XCTAssertEqual(try stack.projector.wakes().first?.status, "cancelled")
    }

    func testDropManyRejectsWholeBatchWhenAnyInvalid() async throws {
        let stack = try makeStack(seed: [
            prospect(1, op: "add", id: "p_1", title: "甲"),
            prospect(2, op: "add", id: "p_2", title: "乙"),
            prospect(3, op: "done", id: "p_2"),
            prospect(4, op: "add", id: "p_3", title: "丙"),
            wake(5, op: "schedule", id: "wk_1", prospectiveID: "p_1"),
        ])
        let beforeSeq = await stack.writer.nextSequence
        let beforeCount = try ledgerEventCount(stack.log)

        do {
            _ = try await stack.actions.dropMany(prospectIDs: ["p_1", "p_2"], note: "一起清掉")
            XCTFail("含非 open 应整批拒绝")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .prospectNotOpen("p_2"))
        }
        do {
            _ = try await stack.actions.dropMany(prospectIDs: ["p_1", "p_x"])
            XCTFail("含不存在应整批拒绝")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .prospectNotFound("p_x"))
        }
        let seqAfterReject = await stack.writer.nextSequence
        XCTAssertEqual(seqAfterReject, beforeSeq, "整批拒绝零写入")
        XCTAssertEqual(try ledgerEventCount(stack.log), beforeCount)
        XCTAssertEqual(try stack.projector.prospects().filter { $0.status == "open" }.map(\.id), ["p_1", "p_3"])
        XCTAssertEqual(try stack.projector.armedWakes(prospectiveID: "p_1").map(\.id), ["wk_1"])

        let outcome = try await stack.actions.dropMany(prospectIDs: ["p_1", "p_3"], note: "一起清掉")
        let prospectEvents = outcome.events.filter { $0.type == .prospect }
        XCTAssertEqual(prospectEvents.compactMap { ProspectPayload(json: $0.payload).id }, ["p_1", "p_3"])
        XCTAssertEqual(prospectEvents.compactMap { ProspectPayload(json: $0.payload).note }, ["一起清掉", "一起清掉"])
        let turns = Set(outcome.events.compactMap(\.turn))
        XCTAssertEqual(turns.count, 1, "同一批同一 turn")
        XCTAssertNotNil(outcome.events.first?.turn)
        XCTAssertEqual(outcome.events.map(\.type), [.wake, .prospect, .prospect])

        let byID = Dictionary(uniqueKeysWithValues: try stack.projector.prospects().map { ($0.id, $0) })
        XCTAssertEqual(byID["p_1"]?.status, "dropped")
        XCTAssertEqual(byID["p_3"]?.status, "dropped")
        XCTAssertEqual(try stack.projector.armedWakes(prospectiveID: "p_1"), [])
    }

    // MARK: - 改期

    func testReschedulePolicyExtendsExpireWhenNewDuePassesIt() {
        let due = day(15, 16)
        let expire = day(15, 25)
        XCTAssertNil(
            ReschedulePolicy.extendedExpire(
                dueAt: day(15, 20), currentDueAt: due, currentExpireAt: expire
            ),
            "新 due 仍在原 expire 内 → 保留原 expire"
        )
        let extended = ReschedulePolicy.extendedExpire(
            dueAt: day(16, 26), currentDueAt: due, currentExpireAt: expire
        )
        XCTAssertEqual(extended.flatMap { Timestamp.parse($0) }, Timestamp.parse(day(17, 26)),
                       "原窗口不足 1 小时按 1 小时顺延")
        let longer = ReschedulePolicy.extendedExpire(
            dueAt: day(19, 0), currentDueAt: day(14, 0), currentExpireAt: day(18, 0)
        )
        XCTAssertEqual(longer.flatMap { Timestamp.parse($0) }, Timestamp.parse(day(23, 0)),
                       "原窗口 4 小时 → 保留 4 小时窗口")
        XCTAssertNil(
            ReschedulePolicy.extendedExpire(dueAt: "明天", currentDueAt: day(14, 0), currentExpireAt: day(18, 0))
        )
    }

    func testRescheduleUpdatesDueAndExpireAndCancelsArmedWakes() async throws {
        let stack = try makeStack(seed: [
            prospect(1, op: "add", id: "p_1", title: "交房租", dueAt: day(14, 0), expireAt: day(18, 0)),
            wake(2, op: "schedule", id: "wk_1", prospectiveID: "p_1", dueAt: day(13, 0)),
            wake(3, op: "schedule", id: "wk_2", prospectiveID: "p_1", dueAt: day(13, 30)),
            prospect(4, op: "add", id: "p_2", title: "取快递", dueAt: day(14, 0), expireAt: day(18, 0)),
        ])
        let outcome = try await stack.actions.reschedule(
            prospectID: "p_1", dueAt: day(16, 0), expireAt: day(20, 0)
        )
        XCTAssertEqual(outcome.events.map(\.type), [.wake, .wake, .prospect])
        let cancelEvents = outcome.events.filter { $0.type == .wake }
        XCTAssertEqual(cancelEvents.compactMap { WakePayload(json: $0.payload).reason }, ["rescheduled", "rescheduled"])
        XCTAssertEqual(cancelEvents.compactMap { WakePayload(json: $0.payload).id }, ["wk_1", "wk_2"])
        let resched = outcome.events[2]
        XCTAssertEqual(ProspectPayload(json: resched.payload).op, "reschedule")
        XCTAssertEqual(ProspectPayload(json: resched.payload).dueAt, day(16, 0))
        XCTAssertEqual(ProspectPayload(json: resched.payload).expireAt, day(20, 0))
        XCTAssertEqual(Set(outcome.events.compactMap(\.turn)).count, 1)

        let p1 = try XCTUnwrap(try stack.projector.prospects().first { $0.id == "p_1" })
        XCTAssertEqual(p1.dueAt, day(16, 0))
        XCTAssertEqual(p1.expireAt, day(20, 0))
        XCTAssertEqual(p1.updatedSeq, resched.seq)
        XCTAssertEqual(p1.status, "open")
        XCTAssertEqual(try stack.projector.armedWakes(prospectiveID: "p_1"), [])

        // 不给 expire_at → 原 expire 保留（COALESCE）
        let outcome2 = try await stack.actions.reschedule(prospectID: "p_2", dueAt: day(17, 0))
        XCTAssertEqual(outcome2.events.map(\.type), [.prospect])
        XCTAssertNil(ProspectPayload(json: outcome2.events[0].payload).expireAt)
        let p2 = try XCTUnwrap(try stack.projector.prospects().first { $0.id == "p_2" })
        XCTAssertEqual(p2.dueAt, day(17, 0))
        XCTAssertEqual(p2.expireAt, day(18, 0), "没给 expire_at 保留原值")
    }

    func testRescheduleRejectsInvalidWithoutWriting() async throws {
        let stack = try makeStack(seed: [
            prospect(1, op: "add", id: "p_1", title: "交房租", dueAt: day(14, 0), expireAt: day(18, 0)),
            wake(2, op: "schedule", id: "wk_1", prospectiveID: "p_1"),
            prospect(3, op: "add", id: "p_done", title: "甲"),
            prospect(4, op: "done", id: "p_done"),
        ])
        let beforeSeq = await stack.writer.nextSequence
        let beforeCount = try ledgerEventCount(stack.log)

        func expect(_ expected: LookbackActionError, _ body: () async throws -> LookbackActionOutcome) async {
            do {
                _ = try await body()
                XCTFail("应报错 \(expected)")
            } catch {
                XCTAssertEqual(error as? LookbackActionError, expected)
            }
        }

        await expect(.prospectNotFound("p_x")) {
            try await stack.actions.reschedule(prospectID: "p_x", dueAt: day(16, 0))
        }
        await expect(.prospectNotOpen("p_done")) {
            try await stack.actions.reschedule(prospectID: "p_done", dueAt: day(16, 0))
        }
        await expect(.invalidDueAt("明天")) {
            try await stack.actions.reschedule(prospectID: "p_1", dueAt: "明天")
        }
        await expect(.invalidExpireAt("下周")) {
            try await stack.actions.reschedule(prospectID: "p_1", dueAt: day(16, 0), expireAt: "下周")
        }
        await expect(.dueNotBeforeExpire(dueAt: day(18, 0), expireAt: day(18, 0))) {
            try await stack.actions.reschedule(prospectID: "p_1", dueAt: day(18, 0))
        }
        await expect(.dueNotBeforeExpire(dueAt: day(19, 0), expireAt: day(18, 0))) {
            try await stack.actions.reschedule(prospectID: "p_1", dueAt: day(19, 0))
        }
        await expect(.dueNotBeforeExpire(dueAt: day(16, 0), expireAt: day(15, 0))) {
            try await stack.actions.reschedule(prospectID: "p_1", dueAt: day(16, 0), expireAt: day(15, 0))
        }

        let seqAfterInvalid = await stack.writer.nextSequence
        XCTAssertEqual(seqAfterInvalid, beforeSeq, "非法改期零写入")
        XCTAssertEqual(try ledgerEventCount(stack.log), beforeCount)
        let p1 = try XCTUnwrap(try stack.projector.prospects().first { $0.id == "p_1" })
        XCTAssertEqual(p1.dueAt, day(14, 0))
        XCTAssertEqual(p1.expireAt, day(18, 0))
        XCTAssertEqual(try stack.projector.armedWakes(prospectiveID: "p_1").map(\.id), ["wk_1"], "wake 未被动")
    }

    // MARK: - 记忆动作

    func testCorrectSupersedesOldFactAndWritesNewFactWithFTS() async throws {
        let stack = try makeStack(seed: [
            person(1, name: "阿哲"),
            fact(2, about: "p_1", topic: "吃", statement: "不吃辣", sourceSeq: 5),
        ])
        let outcome = try await stack.actions.correct(factID: "f_2", statement: "其实吃辣")
        XCTAssertTrue(outcome.refresh)
        XCTAssertEqual(outcome.events.count, 1)
        let event = outcome.events[0]
        XCTAssertEqual(event.type, .correction)
        XCTAssertEqual(event.source, .user)
        let payload = CorrectionPayload(json: event.payload)
        XCTAssertEqual(payload.targetID, "f_2")
        XCTAssertEqual(payload.about, "p_1")
        XCTAssertEqual(payload.topic, "吃")
        XCTAssertEqual(payload.statement, "其实吃辣")
        XCTAssertEqual(payload.sourceSeq, 5)
        XCTAssertEqual(payload.origin, "user_said")

        let old = try XCTUnwrap(try stack.projector.fact(id: "f_2"))
        XCTAssertEqual(old.status, "superseded")
        XCTAssertEqual(old.supersededBy, event.seq)
        let new = try XCTUnwrap(try stack.projector.fact(id: "f_\(event.seq)"))
        XCTAssertEqual(new.about, "p_1")
        XCTAssertEqual(new.topic, "吃")
        XCTAssertEqual(new.statement, "其实吃辣")
        XCTAssertEqual(new.origin, "user_said")
        XCTAssertEqual(new.weight, 1.0)
        XCTAssertEqual(new.sourceSeq, 5)
        XCTAssertEqual(new.status, "active")
        XCTAssertEqual(try stack.projector.facts(about: "p_1").map(\.id), ["f_\(event.seq)"], "旧 fact 不再 active")

        let fts = try stack.projector.readLocked { box in
            try box.rows("SELECT toks, kind, ref_id, seq FROM recall_fts WHERE ref_id = ?;", [.text("f_\(event.seq)")])
        }
        XCTAssertEqual(fts.count, 1, "新 fact 入 FTS")
        XCTAssertEqual(fts.first?[1].stringValue, "person_fact")
        XCTAssertEqual(fts.first?[3].intValue, 5)

        let beforeSeq = await stack.writer.nextSequence
        do {
            _ = try await stack.actions.correct(factID: "f_missing", statement: "x")
            XCTFail("缺 fact 应报错")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .factNotFound("f_missing"))
        }
        let seqAfterMissing = await stack.writer.nextSequence
        XCTAssertEqual(seqAfterMissing, beforeSeq)
    }

    func testPromoteInferenceAndDemotedFactViaCorrection() async throws {
        let stack = try makeStack(seed: [
            fact(2, about: "self", topic: "饮品", statement: "可能喜欢喝茶", sourceSeq: 7, origin: "inference"),
            fact(3, about: "self", topic: "作息", statement: "早起", sourceSeq: 8),
        ])
        let before = try XCTUnwrap(try stack.projector.fact(id: "f_2"))
        XCTAssertEqual(before.origin, "inference")
        XCTAssertEqual(before.weight, 0.4)

        // 推断条 → 确认：同原文 correction，变 user_said 1.0，旧条 superseded
        let infer = try await stack.actions.promote(factID: "f_2")
        XCTAssertTrue(infer.refresh)
        XCTAssertEqual(infer.events.count, 1)
        let event = infer.events[0]
        XCTAssertEqual(event.type, .correction)
        XCTAssertEqual(event.source, .user)
        let payload = CorrectionPayload(json: event.payload)
        XCTAssertEqual(payload.targetID, "f_2")
        XCTAssertEqual(payload.about, "self")
        XCTAssertEqual(payload.topic, "饮品")
        XCTAssertEqual(payload.statement, "可能喜欢喝茶")
        XCTAssertEqual(payload.sourceSeq, 7)
        XCTAssertEqual(payload.origin, "user_said")
        XCTAssertEqual(try stack.projector.fact(id: "f_2")?.status, "superseded")
        let confirmed = try XCTUnwrap(try stack.projector.fact(id: "f_\(event.seq)"))
        XCTAssertEqual(confirmed.origin, "user_said")
        XCTAssertEqual(confirmed.weight, 1.0)
        XCTAssertEqual(confirmed.statement, "可能喜欢喝茶")
        XCTAssertEqual(confirmed.topic, "饮品")
        XCTAssertEqual(confirmed.sourceSeq, 7)
        XCTAssertEqual(confirmed.status, "active")

        // 已是 user_said 1.0：幂等返回，不写事件
        let noop = try await stack.actions.promote(factID: confirmed.id)
        XCTAssertTrue(noop.events.isEmpty)
        XCTAssertFalse(noop.refresh)
        XCTAssertEqual(try stack.projector.fact(id: confirmed.id)?.weight, 1.0)

        // 已降权的 user_said 条 → 提权回 1.0
        let demoted = try await stack.actions.demote(factID: "f_3")
        XCTAssertEqual(try stack.projector.fact(id: "f_3")?.weight, 0.3)
        let restored = try await stack.actions.promote(factID: "f_3")
        XCTAssertEqual(restored.events.count, 1)
        let restoredEvent = restored.events[0]
        XCTAssertGreaterThan(restoredEvent.seq, demoted.events[0].seq)
        XCTAssertEqual(try stack.projector.fact(id: "f_3")?.status, "superseded")
        let restoredFact = try XCTUnwrap(try stack.projector.fact(id: "f_\(restoredEvent.seq)"))
        XCTAssertEqual(restoredFact.origin, "user_said")
        XCTAssertEqual(restoredFact.weight, 1.0)
        XCTAssertEqual(restoredFact.statement, "早起")
        XCTAssertEqual(restoredFact.topic, "作息")
        XCTAssertEqual(restoredFact.sourceSeq, 8)

        // 缺 fact → 报错零写入
        let beforeSeq = await stack.writer.nextSequence
        do {
            _ = try await stack.actions.promote(factID: "f_missing")
            XCTFail("缺 fact 应报错")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .factNotFound("f_missing"))
        }
        let afterSeq = await stack.writer.nextSequence
        XCTAssertEqual(afterSeq, beforeSeq, "失败路径零写入")
    }

    func testDemoteExpireDeleteWriteForgetAndRejectMissing() async throws {
        let stack = try makeStack(seed: [
            person(1, name: "阿哲"),
            fact(2, about: "p_1", topic: "吃", statement: "不吃辣", sourceSeq: 5),
            fact(3, about: "p_1", topic: "玩", statement: "喜欢爬山", sourceSeq: 6),
            fact(4, about: "p_1", topic: "住", statement: "住在杭州", sourceSeq: 7),
        ])

        let demote = try await stack.actions.demote(factID: "f_2")
        XCTAssertEqual(demote.events.count, 1)
        XCTAssertEqual(demote.events[0].type, .forget)
        XCTAssertEqual(demote.events[0].source, .user)
        let demotePayload = ForgetPayload(json: demote.events[0].payload)
        XCTAssertEqual(demotePayload.op, "demote")
        XCTAssertEqual(demotePayload.ids, ["f_2"])
        XCTAssertEqual(try stack.projector.fact(id: "f_2")?.weight, 0.3)

        let expire = try await stack.actions.expire(id: "f_3")
        let expirePayload = ForgetPayload(json: expire.events[0].payload)
        XCTAssertEqual(expirePayload.op, "expire")
        XCTAssertEqual(try stack.projector.fact(id: "f_3")?.status, "expired")

        let delete = try await stack.actions.delete(id: "f_4")
        let deletePayload = ForgetPayload(json: delete.events[0].payload)
        XCTAssertEqual(deletePayload.op, "delete")
        XCTAssertEqual(try stack.projector.fact(id: "f_4")?.status, "deleted")
        XCTAssertTrue(try stack.projector.facts(about: "p_1").allSatisfy { $0.id == "f_2" },
                      "只有 active 的 f_2 留在时间线")
        let fts = try stack.projector.readLocked { box in
            try box.rows("SELECT toks FROM recall_fts WHERE ref_id = ?;", [.text("f_4")])
        }
        XCTAssertTrue(fts.isEmpty, "delete 删该 ref 的 FTS 行")

        let beforeSeq = await stack.writer.nextSequence
        do {
            _ = try await stack.actions.demote(factID: "f_missing")
            XCTFail("缺 fact 应报错")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .factNotFound("f_missing"))
        }
        for id in ["f_missing", "ep_missing"] {
            do {
                _ = try await stack.actions.expire(id: id)
                XCTFail("缺对象应报错")
            } catch {
                XCTAssertEqual(error as? LookbackActionError, .memoryTargetNotFound(id))
            }
            do {
                _ = try await stack.actions.delete(id: id)
                XCTFail("缺对象应报错")
            } catch {
                XCTAssertEqual(error as? LookbackActionError, .memoryTargetNotFound(id))
            }
        }
        let seqAfterFailure = await stack.writer.nextSequence
        XCTAssertEqual(seqAfterFailure, beforeSeq, "失败路径零写入")
    }

    /// P10.2 补丁：用户模型页「情景记忆」段的失效 / 删除复用主权动作（同一套 forget 事件）。
    func testExpireAndDeleteEpisodeThroughActions() async throws {
        let stack = try makeStack(seed: [
            episode(2, id: "ep_1", title: "周六爬山", body: "你和阿哲去爬山"),
            episode(3, id: "ep_2", title: "深夜长谈", body: "你和小满聊到很晚"),
        ])
        XCTAssertEqual(
            try EpisodesBoard.build(projector: stack.projector).episodes.map(\.id), ["ep_2", "ep_1"],
            "按 created_seq 降序"
        )

        let expire = try await stack.actions.expire(id: "ep_1")
        XCTAssertEqual(expire.events.map(\.type), [.forget])
        XCTAssertEqual(expire.events[0].source, .user)
        XCTAssertEqual(ForgetPayload(json: expire.events[0].payload).op, "expire")
        XCTAssertEqual(ForgetPayload(json: expire.events[0].payload).ids, ["ep_1"])
        XCTAssertEqual(try EpisodesBoard.build(projector: stack.projector).episodes.map(\.id), ["ep_2"])

        let delete = try await stack.actions.delete(id: "ep_2")
        XCTAssertEqual(ForgetPayload(json: delete.events[0].payload).op, "delete")
        XCTAssertTrue(try EpisodesBoard.build(projector: stack.projector).isEmpty)
        let fts = try stack.projector.readLocked { box in
            try box.rows("SELECT toks FROM recall_fts WHERE ref_id = ?;", [.text("ep_2")])
        }
        XCTAssertTrue(fts.isEmpty, "delete 删该情景的 FTS 行")
    }

    func testEditProcedureUpdatesFieldsMovesToTopAndReindexes() async throws {
        let stack = try makeStack(seed: [
            procedure(2, name: "查日志三步", whenToUse: "线上报警时", steps: ["看时间", "看级别", "看节点"]),
            procedure(4, name: "发版流程", whenToUse: "发版前", steps: ["跑门禁"]),
        ])
        XCTAssertEqual(
            try ProceduresBoard.build(projector: stack.projector).procedures.map(\.id),
            ["pr_4", "pr_2"], "按 updated_seq 降序"
        )
        let beforeFTS = try stack.projector.readLocked { box in
            try box.rows("SELECT toks FROM recall_fts WHERE kind = 'procedure' AND ref_id = ?;", [.text("pr_2")])
        }
        XCTAssertEqual(beforeFTS.count, 1)

        let outcome = try await stack.actions.editProcedure(
            id: "pr_2",
            name: " 查日志四步 ",
            whenToUse: " 线上报警或 RT 抖动时 ",
            steps: [" 看时间 ", "", " 看级别", "看节点", "看依赖"]
        )
        XCTAssertTrue(outcome.refresh)
        XCTAssertEqual(outcome.events.map(\.type), [.growth])
        let event = outcome.events[0]
        XCTAssertEqual(event.source, .user)
        let payload = GrowthPayload(json: event.payload)
        XCTAssertEqual(payload.op, "apply")
        XCTAssertEqual(payload.tool, "procedural_edit")
        XCTAssertEqual(payload.args.string("procedure_id"), "pr_2")
        XCTAssertEqual(payload.args.string("name"), "查日志四步")

        let board = try ProceduresBoard.build(projector: stack.projector)
        XCTAssertEqual(board.procedures.map(\.id), ["pr_2", "pr_4"], "改后 updated_seq 变大、排到最前")
        let edited = try XCTUnwrap(board.procedures.first)
        XCTAssertEqual(edited.name, "查日志四步")
        XCTAssertEqual(edited.whenToUse, "线上报警或 RT 抖动时")
        XCTAssertEqual(edited.steps, ["看时间", "看级别", "看节点", "看依赖"], "首尾去空白、空行丢掉")
        XCTAssertEqual(edited.updatedSeq, event.seq)
        XCTAssertEqual(edited.id, "pr_2", "原地改，不新建 id")
        XCTAssertEqual(board.procedures.count, 2, "不产生重复习惯")

        let afterFTS = try stack.projector.readLocked { box in
            try box.rows("SELECT toks FROM recall_fts WHERE kind = 'procedure' AND ref_id = ?;", [.text("pr_2")])
        }
        XCTAssertEqual(afterFTS.count, 1, "同一 ref 只有一行 FTS（替换不叠加）")
        XCTAssertNotEqual(
            afterFTS.first?[0].stringValue, beforeFTS.first?[0].stringValue, "FTS 词已按新内容重建"
        )
    }

    func testEditProcedureRejectsMissingOrEmptyNameWithoutWriting() async throws {
        let stack = try makeStack(seed: [
            procedure(2, name: "查日志三步", whenToUse: "线上报警时", steps: ["看时间", "看级别"]),
        ])
        let beforeCount = try ledgerEventCount(stack.log)
        do {
            _ = try await stack.actions.editProcedure(
                id: "pr_404", name: "改个名", whenToUse: "", steps: []
            )
            XCTFail("缺习惯应报错")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .procedureNotFound("pr_404"))
        }
        do {
            _ = try await stack.actions.editProcedure(
                id: "pr_2", name: "   ", whenToUse: "x", steps: ["y"]
            )
            XCTFail("空名应报错")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .emptyProcedureName)
        }
        XCTAssertEqual(try ledgerEventCount(stack.log), beforeCount, "非法不写事件")
        XCTAssertEqual(try ProceduresBoard.build(projector: stack.projector).procedures.count, 1)
    }

    func testDeleteProcedureRemovesFromBoardAndFTS() async throws {
        let stack = try makeStack(seed: [
            procedure(2, name: "查日志三步", whenToUse: "线上报警时", steps: ["看时间"]),
        ])
        let outcome = try await stack.actions.delete(id: "pr_2")
        XCTAssertEqual(outcome.events.map(\.type), [.forget])
        XCTAssertEqual(outcome.events[0].source, .user)
        XCTAssertEqual(ForgetPayload(json: outcome.events[0].payload).op, "delete")
        XCTAssertTrue(try ProceduresBoard.build(projector: stack.projector).isEmpty, "移除后看板为空")
        let fts = try stack.projector.readLocked { box in
            try box.rows("SELECT toks FROM recall_fts WHERE ref_id = ?;", [.text("pr_2")])
        }
        XCTAssertTrue(fts.isEmpty, "delete 删该习惯的 FTS 行")
        do {
            _ = try await stack.actions.editProcedure(id: "pr_2", name: "改个名", whenToUse: "", steps: [])
            XCTFail("已删除的习惯不能再改")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .procedureNotFound("pr_2"))
        }
    }

    // MARK: - 偏好写入

    func testSaveConfigWritesOnlyWhenDifferent() async throws {
        let stack = try makeStack()
        let same = try await stack.actions.saveConfig(.default)
        XCTAssertEqual(same.events, [])
        XCTAssertFalse(same.refresh)
        let seqAfterSame = await stack.writer.nextSequence
        XCTAssertEqual(seqAfterSame, 1, "同值不写事件")
        XCTAssertNil(try stack.projector.metaValue("lookback"))

        let target = LookbackConfig(weekly: false, peopleHidden: false, hiddenPeople: ["p_7"])
        let written = try await stack.actions.saveConfig(target)
        XCTAssertTrue(written.refresh)
        XCTAssertEqual(written.events.count, 1)
        let event = written.events[0]
        XCTAssertEqual(event.type, .system)
        XCTAssertEqual(event.source, .system)
        let payload = SystemPayload(json: event.payload)
        XCTAssertEqual(payload.op, "config")
        XCTAssertEqual(payload.key, "lookback")
        XCTAssertEqual(payload.value, target.json)
        XCTAssertEqual(try stack.projector.metaValue("lookback"), target.canonicalText)
        XCTAssertEqual(LookbackConfig.load(projector: stack.projector), target)

        let seqAfter = await stack.writer.nextSequence
        let again = try await stack.actions.saveConfig(target)
        XCTAssertEqual(again.events, [], "同值再存不写新事件")
        XCTAssertFalse(again.refresh)
        let seqAfterRepeat = await stack.writer.nextSequence
        XCTAssertEqual(seqAfterRepeat, seqAfter)

        let changed = LookbackConfig(weekly: false, peopleHidden: true, hiddenPeople: ["p_7"])
        let written2 = try await stack.actions.saveConfig(changed)
        XCTAssertEqual(written2.events.count, 1)
        XCTAssertEqual(LookbackConfig.load(projector: stack.projector), changed)
        XCTAssertEqual(try stack.projector.metaValue("lookback"), changed.canonicalText)
    }

    func testConfigSurvivesRebuildFromLedger() async throws {
        let stack = try makeStack()
        let config = LookbackConfig(weekly: false, peopleHidden: false, hiddenPeople: ["p_1"])
        _ = try await stack.actions.saveConfig(config)

        let events = try LedgerReader(log: stack.log).readAll()
        let rebuiltURL = root.appending(path: "db/rebuilt.sqlite")
        let rebuilt = try Projector(databaseURL: rebuiltURL)
        try rebuilt.rebuild(from: events, clock: FixedClock(fixedDate))
        XCTAssertEqual(LookbackConfig.load(projector: rebuilt), config, "重建后读回同值")
        XCTAssertEqual(try rebuilt.metaValue("lookback"), config.canonicalText)
        XCTAssertEqual(try rebuilt.metaValue("schema_version"), "5", "schema 跟随当前版本 v5")
    }

    func testOldV4DatabaseWithoutLookbackOpensAndReadsDefault() throws {
        let projector = try Projector(databaseURL: root.appending(path: "db/old.sqlite"))
        try projector.apply([
            LedgerEvent(seq: 1, ts: day(10, 0), type: .system, source: .system,
                        payload: SystemPayload(op: "start").json),
        ])
        XCTAssertEqual(Schema.currentVersion, 5)
        XCTAssertNil(try projector.metaValue("lookback"))
        XCTAssertEqual(LookbackConfig.load(projector: projector), .default)
    }

    // MARK: - Golden / 重建相等

    func testP5EventsIncrementalEqualsReplay() throws {
        let config = LookbackConfig(weekly: false, peopleHidden: false, hiddenPeople: ["p_1"])
        let events: [LedgerEvent] = [
            LedgerEvent(seq: 1, ts: day(9, 0), type: .system, source: .system,
                        payload: SystemPayload(op: "start").json),
            prospect(2, op: "add", id: "p_1", title: "交房租", dueAt: day(14, 0)),
            wake(3, op: "schedule", id: "wk_1", prospectiveID: "p_1", dueAt: day(13, 0)),
            prospect(4, op: "reschedule", id: "p_1", dueAt: day(16, 0), expireAt: day(20, 0)),
            wake(5, op: "cancel", id: "wk_1", prospectiveID: "p_1", reason: "rescheduled"),
            LedgerEvent(seq: 6, ts: day(9, 5), type: .system, source: .system,
                        payload: SystemPayload(op: "config", key: "lookback", value: config.json).json),
            LedgerEvent(seq: 7, ts: day(8, 0, day: 21), turn: "t_wk", type: .assistantMessage,
                        source: .assistant,
                        payload: AssistantMessagePayload(
                            text: "周记", kind: "weekly", ctxHash: "",
                            usage: nil,
                            grounding: .object(["recall_seqs": .array([]),
                                                "evidence_seqs": .array([.int(2)])])
                        ).json),
        ]

        let incremental = try Projector(databaseURL: root.appending(path: "db/inc.sqlite"))
        for event in events { try incremental.apply(event) }
        let incrementalDump = normalized(try incremental.tableDump())

        let replay = try Projector(databaseURL: root.appending(path: "db/replay.sqlite"))
        try replay.rebuild(from: events, clock: FixedClock(fixedDate))
        let replayDump = normalized(try replay.tableDump())

        XCTAssertEqual(incrementalDump, replayDump, "逐步 apply 与整库重放逐表逐行相等")
        XCTAssertEqual(try incremental.metaValue("schema_version"), "5")
        XCTAssertEqual(try incremental.metaValue("lookback"), config.canonicalText)
        let p = try XCTUnwrap(try incremental.prospects().first)
        XCTAssertEqual(p.dueAt, day(16, 0))
        XCTAssertEqual(p.expireAt, day(20, 0))
        XCTAssertEqual(p.status, "open")
        XCTAssertEqual(try incremental.wakes().first?.status, "cancelled")
        let weekly = try XCTUnwrap(try incremental.messages().first { $0.kind == "weekly" })
        XCTAssertEqual(weekly.role, "assistant")
        XCTAssertEqual(weekly.text, "周记")
        XCTAssertEqual(weekly.seq, 7)
    }

    func testRescheduleOnClosedProspectIsIgnoredByProjector() throws {
        let projector = try Projector(databaseURL: root.appending(path: "db/closed.sqlite"))
        try projector.apply([
            prospect(1, op: "add", id: "p_1", title: "甲", dueAt: day(14, 0)),
            prospect(2, op: "done", id: "p_1"),
            prospect(3, op: "reschedule", id: "p_1", dueAt: day(16, 0)),
            prospect(4, op: "reschedule", id: "p_missing", dueAt: day(16, 0)),
        ])
        let p = try XCTUnwrap(try projector.prospects().first)
        XCTAssertEqual(p.status, "done")
        XCTAssertEqual(p.dueAt, day(14, 0), "只改 open 行")
        XCTAssertEqual(p.updatedSeq, 2, "已关闭行不被 reschedule 改")
        XCTAssertEqual(try projector.prospects().count, 1, "不出孤儿")
    }

    // MARK: - P11.4 自唤醒取消（按 wakeID / selfNoteID）

    func testCancelArmedWakeByIDWritesUserCancelAndKeepsNoteOpen() async throws {
        let stack = try makeStack(seed: [
            selfNoteAdd(1, id: "sn_1"),
            selfWake(2, id: "wk_a", selfNoteID: "sn_1", dueAt: day(11, 0)),
            selfWake(3, id: "wk_b", selfNoteID: "sn_1", dueAt: day(12, 0)),
            prospect(4, op: "add", id: "p_1", title: "交房租", dueAt: day(14, 0)),
            wake(5, op: "schedule", id: "wk_p", prospectiveID: "p_1", dueAt: day(13, 0)),
        ])
        let outcome = try await stack.actions.cancelArmedWake(id: "wk_a")
        XCTAssertTrue(outcome.refresh)
        XCTAssertEqual(outcome.events.map(\.type), [.wake])
        let cancel = outcome.events[0]
        let payload = WakePayload(json: cancel.payload)
        XCTAssertEqual(payload.op, "cancel")
        XCTAssertEqual(payload.id, "wk_a")
        XCTAssertEqual(payload.reason, "user_cancelled")
        XCTAssertEqual(payload.ownerKind, WakeOwnerKind.selfNote.rawValue)
        XCTAssertEqual(payload.selfNoteID, "sn_1")
        XCTAssertEqual(cancel.source, .user)
        XCTAssertNotNil(cancel.turn)

        XCTAssertEqual(try stack.projector.wakes().first { $0.id == "wk_a" }?.status, "cancelled")
        XCTAssertEqual(try stack.projector.wakes().first { $0.id == "wk_b" }?.status, "armed")
        XCTAssertEqual(try stack.projector.wakes().first { $0.id == "wk_p" }?.status, "armed")
        XCTAssertEqual(try stack.projector.selfNote(id: "sn_1")?.status, "open", "取消自唤醒不关自记")
        XCTAssertEqual(try ledgerEventCount(stack.log), 6)

        // 已取消 → 幂等零写入
        let before = await stack.writer.nextSequence
        let again = try await stack.actions.cancelArmedWake(id: "wk_a")
        XCTAssertTrue(again.events.isEmpty)
        XCTAssertFalse(again.refresh)
        let after = await stack.writer.nextSequence
        XCTAssertEqual(after, before)
        XCTAssertEqual(try ledgerEventCount(stack.log), 6)
    }

    func testCancelArmedWakesBySelfNoteCancelsOnlyThatNoteAndKeepsProspect() async throws {
        let stack = try makeStack(seed: [
            selfNoteAdd(1, id: "sn_1"),
            selfNoteAdd(2, id: "sn_2", text: "想说昨天那个事"),
            selfWake(3, id: "wk_a", selfNoteID: "sn_1", dueAt: day(11, 0)),
            selfWake(4, id: "wk_b", selfNoteID: "sn_1", dueAt: day(12, 0)),
            selfWake(5, id: "wk_c", selfNoteID: "sn_2", dueAt: day(13, 0)),
            prospect(6, op: "add", id: "p_1", title: "交房租", dueAt: day(14, 0)),
            wake(7, op: "schedule", id: "wk_p", prospectiveID: "p_1", dueAt: day(13, 30)),
        ])
        let outcome = try await stack.actions.cancelArmedWakes(selfNoteID: "sn_1")
        XCTAssertTrue(outcome.refresh)
        XCTAssertEqual(outcome.events.count, 2)
        XCTAssertEqual(outcome.events.compactMap { WakePayload(json: $0.payload).id }, ["wk_a", "wk_b"])
        for event in outcome.events {
            let payload = WakePayload(json: event.payload)
            XCTAssertEqual(payload.op, "cancel")
            XCTAssertEqual(payload.reason, "user_cancelled")
            XCTAssertEqual(payload.ownerKind, WakeOwnerKind.selfNote.rawValue)
            XCTAssertEqual(payload.selfNoteID, "sn_1")
            XCTAssertEqual(event.source, .user)
        }
        XCTAssertEqual(outcome.events[0].turn, outcome.events[1].turn, "一次操作同一 turn")

        XCTAssertEqual(try stack.projector.wakes().first { $0.id == "wk_a" }?.status, "cancelled")
        XCTAssertEqual(try stack.projector.wakes().first { $0.id == "wk_b" }?.status, "cancelled")
        XCTAssertEqual(try stack.projector.wakes().first { $0.id == "wk_c" }?.status, "armed")
        XCTAssertEqual(try stack.projector.wakes().first { $0.id == "wk_p" }?.status, "armed")
        XCTAssertEqual(try stack.projector.selfNote(id: "sn_1")?.status, "open")

        // 没有 armed 了 → 幂等零写入
        let again = try await stack.actions.cancelArmedWakes(selfNoteID: "sn_1")
        XCTAssertTrue(again.events.isEmpty)
        XCTAssertFalse(again.refresh)
    }

    func testCancelArmedWakeRejectsMissingWithoutWriting() async throws {
        let stack = try makeStack(seed: [selfNoteAdd(1, id: "sn_1")])
        let beforeCount = try ledgerEventCount(stack.log)
        let beforeSeq = await stack.writer.nextSequence

        do {
            _ = try await stack.actions.cancelArmedWake(id: "wk_missing")
            XCTFail("缺自唤醒应报错")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .wakeNotFound("wk_missing"))
        }
        do {
            _ = try await stack.actions.cancelArmedWakes(selfNoteID: "sn_missing")
            XCTFail("缺自记应报错")
        } catch {
            XCTAssertEqual(error as? LookbackActionError, .selfNoteNotFound("sn_missing"))
        }
        let afterSeq = await stack.writer.nextSequence
        XCTAssertEqual(afterSeq, beforeSeq, "失败不写半条")
        XCTAssertEqual(try ledgerEventCount(stack.log), beforeCount)
    }

    private func normalized(_ dump: [String: [[SQLValue]]]) -> [String: [[SQLValue]]] {
        var out = dump
        out["meta"] = out["meta"]?.filter { row in
            !(row.count >= 2 && row[0].stringValue == "rebuilt_at")
        }
        return out
    }
}
