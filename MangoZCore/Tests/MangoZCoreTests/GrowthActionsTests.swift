import XCTest
import MangoZKit
@testable import MangoZCore

private final class GrowthActionsTestClock: Clock, @unchecked Sendable {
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

private final class GrowthActionsIDBox: @unchecked Sendable {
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

/// P6.4：`GrowthActions` 修订动作封装——自动修订 / 确认提案 / 面板决定 / 冻结翻转 / 7 天过期扫描。
final class GrowthActionsTests: XCTestCase {
    private var root: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var reader: LedgerReader!
    private var projector: Projector!
    private var clock: GrowthActionsTestClock!
    private var actions: GrowthActions!
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    /// 2026-12-21（周一）10:00 +08，位于 ISO 2026-W52。
    private let fixedDate: Date = {
        var c = DateComponents()
        c.calendar = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        c.year = 2026; c.month = 12; c.day = 21; c.hour = 10; c.minute = 0; c.second = 0
        return c.date!
    }()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-growth-actions-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        clock = GrowthActionsTestClock(fixedDate)
        let ids = GrowthActionsIDBox()
        log = EventLog(directory: root.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(
            log: log, clock: clock,
            idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) })
        )
        reader = LedgerReader(log: log)
        projector = try Projector(databaseURL: root.appending(path: "db/mangoz.sqlite"))
        actions = GrowthActions(
            writer: writer, reader: reader, projector: projector,
            clock: clock, idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) }),
            timeZone: tz
        )
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 夹具

    /// 写 `system(start)` + 两条用户消息（seq 2 / 3），并投影。
    @discardableResult
    private func seedUsers() async throws -> [Int64] {
        let start = try await writer.appendSystem(op: "start")
        try projector.apply(start)
        var seqs: [Int64] = []
        for text in ["我爱拿铁", "早上来一杯"] {
            let event = try await writer.appendUserMessage(
                text: text, channel: "s", turn: await writer.newTurnID()
            )
            try projector.apply(event)
            seqs.append(event.seq)
        }
        return seqs
    }

    private func growthEvents() throws -> [(event: LedgerEvent, payload: GrowthPayload)] {
        try reader.readAll().filter { $0.type == .growth }
            .map { ($0, GrowthPayload(json: $0.payload)) }
    }

    private func factCount() throws -> Int {
        try projector.readLocked { box -> Int in
            Int(try box.scalar("SELECT COUNT(*) FROM facts;").intValue ?? -1)
        }
    }

    private func styleArgs(conf: String = "explicit") -> JSONValue {
        .object([
            "trait": .string("回复简短"),
            "note": .string("默认一两句"),
            "conf": .string(conf),
        ])
    }

    private func userModelArgs(origin: String? = nil) -> JSONValue {
        var object: [String: JSONValue] = [
            "topic": .string("咖啡"),
            "statement": .string("爱喝拿铁"),
        ]
        if let origin { object["origin"] = .string(origin) }
        return .object(object)
    }

    /// 本 ISO 周造 `count` 条自动修订 `growth(apply)`（占掉周预算）。
    private func seedAutoApplies(_ count: Int) async throws {
        for index in 0..<count {
            let event = try await writer.appendGrowth(
                op: "apply", tool: "style.note", proposalID: "gp_seed\(index)",
                args: styleArgs(), evidence: [2], source: .assistant
            )
            try projector.apply(event)
        }
    }

    /// 直接写一条 `growth(propose)`（不经过校验）；返回提案 ID。
    @discardableResult
    private func seedProposal(
        id: String, tool: String, args: JSONValue, evidence: [Int64]
    ) async throws -> String {
        let event = try await writer.appendGrowth(
            op: "propose", tool: tool, proposalID: id,
            args: args, evidence: evidence, source: .assistant
        )
        try projector.apply(event)
        return id
    }

    private func freezeDirect() async throws {
        let event = try await writer.appendGrowth(
            op: "freeze", tool: "growth.freeze",
            args: .object(["frozen": .bool(true)]), source: .user
        )
        try projector.apply(event)
    }

    private func assertThrows<T>(
        _ expected: GrowthActionError,
        file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> T
    ) async {
        do {
            _ = try await body()
            XCTFail("应抛 \(expected)", file: file, line: line)
        } catch let error as GrowthActionError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("未知错误：\(error)", file: file, line: line)
        }
    }

    // MARK: - recordAuto

    func testRecordAutoWritesProposeAndApply() async throws {
        try await seedUsers()

        let result = try await actions.recordAuto(
            tool: "style.note", args: styleArgs(), evidence: [2]
        )
        XCTAssertTrue(result.proposalID.hasPrefix("gp_"))
        XCTAssertEqual(result.status, "accepted")
        XCTAssertTrue(result.applied)
        XCTAssertEqual(result.events.map { GrowthPayload(json: $0.payload).op }, ["propose", "apply"])

        let logged = try growthEvents()
        XCTAssertEqual(logged.count, 2)
        XCTAssertEqual(logged.map { $0.payload.op }, ["propose", "apply"])
        for item in logged {
            XCTAssertEqual(item.payload.tool, "style.note")
            XCTAssertEqual(item.payload.proposalID, result.proposalID)
            XCTAssertEqual(item.payload.evidence, [2])
            XCTAssertEqual(item.event.source, .assistant)
        }
        let stored = try XCTUnwrap(try projector.growthProposal(id: result.proposalID))
        XCTAssertEqual(stored.status, "accepted")
        XCTAssertEqual(try factCount(), 1, "生效后写入一条事实")
    }

    func testRecordAutoObservedNeedsTwoUserSeqs() async throws {
        try await seedUsers()
        // 默认 observed 且只有 1 条 user seq 证据 → 拒（零写入）
        await assertThrows(.invalidProposal(.invalidArgs("单次对话不生效：再观察一次，或等你明说"))) {
            try await actions.recordAuto(tool: "style.note", args: self.styleArgs(conf: "observed"), evidence: [2])
        }
        XCTAssertTrue(try growthEvents().isEmpty)
        // 两条 user 证据 → 生效
        let ok = try await actions.recordAuto(
            tool: "style.note", args: styleArgs(conf: "observed"), evidence: [2, 3]
        )
        XCTAssertTrue(ok.applied)
        XCTAssertEqual(ok.events.count, 2)
    }

    func testRecordAutoRejectsNonAutoToolAndBadEvidence() async throws {
        try await seedUsers()
        await assertThrows(.invalidProposal(.invalidArgs("不是自动修订工具：user_model.propose"))) {
            try await actions.recordAuto(tool: "user_model.propose", args: self.userModelArgs(), evidence: [2])
        }
        await assertThrows(.invalidProposal(.noEvidence)) {
            try await actions.recordAuto(tool: "style.note", args: self.styleArgs(), evidence: [])
        }
        await assertThrows(.invalidProposal(.evidenceNotFound(999))) {
            try await actions.recordAuto(tool: "style.note", args: self.styleArgs(), evidence: [999])
        }
        XCTAssertTrue(try growthEvents().isEmpty, "校验失败不留半截事件")
        XCTAssertEqual(try factCount(), 0)
    }

    func testRecordAutoFrozenRejectsWithoutWrites() async throws {
        try await seedUsers()
        try await freezeDirect()
        await assertThrows(.frozen) {
            try await actions.recordAuto(tool: "style.note", args: self.styleArgs(), evidence: [2])
        }
        XCTAssertEqual(try growthEvents().filter { GrowthPayload(json: $0.event.payload).op != "freeze" }.count, 0)
    }

    func testRecordAutoOverBudgetWritesProposalRejectBudgetAndThrows() async throws {
        try await seedUsers()
        try await seedAutoApplies(3)

        await assertThrows(.budgetExhausted) {
            try await actions.recordAuto(tool: "style.note", args: self.styleArgs(), evidence: [2])
        }
        let logged = try growthEvents()
        let ops = logged.map { $0.payload.op }
        XCTAssertEqual(ops, ["apply", "apply", "apply", "propose", "reject"])
        let propose = logged[3].payload
        let reject = logged[4].payload
        XCTAssertEqual(propose.tool, "style.note")
        XCTAssertEqual(reject.proposalID, propose.proposalID)
        XCTAssertEqual(reject.reason, "budget")
        let stored = try XCTUnwrap(try projector.growthProposal(id: propose.proposalID))
        XCTAssertEqual(stored.status, "rejected")
        XCTAssertEqual(try factCount(), 3, "超预算提案不生效")
    }

    func testRecordAutoUsageMeterBlocksBeforeWeeklyLimit() async throws {
        try await seedUsers()
        // meter 自定义周上限 1：第 2 次账本未满 3 但 meter 拒绝 → 超预算
        let meter = UsageMeter(
            clock: clock, timeZone: tz,
            policies: [UsageMeter.autoRevisionKind: UsagePolicy(limit: 1, period: .week)]
        )
        let ids = GrowthActionsIDBox()
        let gated = GrowthActions(
            writer: writer, reader: reader, projector: projector,
            clock: clock, idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) }),
            timeZone: tz, usageMeter: meter
        )
        let first = try await gated.recordAuto(tool: "style.note", args: styleArgs(), evidence: [2])
        XCTAssertTrue(first.applied)

        await assertThrows(.budgetExhausted) {
            try await gated.recordAuto(tool: "style.note", args: self.styleArgs(), evidence: [2])
        }
        let logged = try growthEvents()
        XCTAssertEqual(logged.map { $0.payload.op }, ["propose", "apply", "propose", "reject"])
        XCTAssertEqual(logged.last?.payload.reason, "budget")
        XCTAssertEqual(try factCount(), 1)
    }

    // MARK: - recordConfirmedProposal

    func testRecordConfirmedProposalOnlyWritesProposed() async throws {
        try await seedUsers()
        let result = try await actions.recordConfirmedProposal(
            tool: "user_model.propose", args: userModelArgs(), evidence: [2], callSeq: 7
        )
        XCTAssertEqual(result.proposalID, "gp_7")
        XCTAssertEqual(result.status, "proposed")
        XCTAssertFalse(result.applied)
        XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(GrowthPayload(json: result.events[0].payload).op, "propose")
        XCTAssertEqual(try projector.growthProposal(id: "gp_7")?.status, "proposed")
        XCTAssertEqual(try factCount(), 0, "只提案不生效")
    }

    func testRecordConfirmedProposalRejectsBadToolAndFrozen() async throws {
        try await seedUsers()
        await assertThrows(.invalidProposal(.invalidArgs("不是确认型修订工具：style.note"))) {
            try await actions.recordConfirmedProposal(
                tool: "style.note", args: self.styleArgs(), evidence: [2], callSeq: 7
            )
        }
        await assertThrows(.invalidProposal(.invalidArgs("origin 只能是 user_said 或 inference"))) {
            try await actions.recordConfirmedProposal(
                tool: "user_model.propose", args: self.userModelArgs(origin: "guess"), evidence: [2], callSeq: 8
            )
        }
        try await freezeDirect()
        await assertThrows(.frozen) {
            try await actions.recordConfirmedProposal(
                tool: "user_model.propose", args: self.userModelArgs(), evidence: [2], callSeq: 9
            )
        }
        XCTAssertNil(try projector.growthProposal(id: "gp_9"))
    }

    // MARK: - applyConfirmed

    func testApplyConfirmedAppliesProposalOnce() async throws {
        try await seedUsers()
        _ = try await actions.recordConfirmedProposal(
            tool: "user_model.propose", args: userModelArgs(), evidence: [2], callSeq: 7
        )
        let applied = try await actions.applyConfirmed(proposalID: "gp_7", callSeq: 7)
        XCTAssertEqual(applied.status, "accepted")
        XCTAssertTrue(applied.applied)
        XCTAssertEqual(applied.events.count, 1)
        XCTAssertEqual(GrowthPayload(json: applied.events[0].payload).op, "apply")
        XCTAssertEqual(try projector.growthProposal(id: "gp_7")?.status, "accepted")
        XCTAssertEqual(try factCount(), 1)

        await assertThrows(.alreadyDecided("accepted")) {
            try await actions.applyConfirmed(proposalID: "gp_7", callSeq: 7)
        }
        await assertThrows(.notProposed("gp_404")) {
            try await actions.applyConfirmed(proposalID: "gp_404")
        }
    }

    func testApplyConfirmedFrozenRejects() async throws {
        try await seedUsers()
        _ = try await actions.recordConfirmedProposal(
            tool: "user_model.propose", args: userModelArgs(), evidence: [2], callSeq: 7
        )
        try await freezeDirect()
        await assertThrows(.frozen) {
            try await actions.applyConfirmed(proposalID: "gp_7", callSeq: 7)
        }
        XCTAssertEqual(try projector.growthProposal(id: "gp_7")?.status, "proposed")
        XCTAssertEqual(try factCount(), 0)
    }

    func testApplyConfirmedAutoProposalOverBudgetRejects() async throws {
        try await seedUsers()
        try await seedAutoApplies(3)
        try await seedProposal(
            id: "gp_auto", tool: "style.note", args: styleArgs(conf: "explicit"), evidence: [2]
        )
        await assertThrows(.budgetExhausted) {
            try await actions.applyConfirmed(proposalID: "gp_auto")
        }
        XCTAssertEqual(try growthEvents().last?.payload.reason, "budget")
        XCTAssertEqual(try projector.growthProposal(id: "gp_auto")?.status, "rejected")
        XCTAssertEqual(try factCount(), 3)
    }

    // MARK: - rejectProposal

    func testRejectProposalMapsExpiredAndIsIdempotent() async throws {
        try await seedUsers()
        try await seedProposal(id: "gp_7", tool: "user_model.propose", args: userModelArgs(), evidence: [2])
        let expired = try await actions.rejectProposal(proposalID: "gp_7", reason: "expired")
        XCTAssertEqual(expired.status, "expired")
        XCTAssertFalse(expired.applied)
        XCTAssertEqual(expired.events.count, 1)
        XCTAssertEqual(GrowthPayload(json: expired.events[0].payload).reason, "expired")
        XCTAssertEqual(expired.events[0].source, .user)
        XCTAssertEqual(try projector.growthProposal(id: "gp_7")?.status, "expired")

        let countBefore = try growthEvents().count
        let again = try await actions.rejectProposal(proposalID: "gp_7", reason: "user_rejected")
        XCTAssertEqual(again.status, "expired")
        XCTAssertTrue(again.events.isEmpty)
        XCTAssertEqual(try growthEvents().count, countBefore, "已决定不重复写")

        try await seedProposal(id: "gp_8", tool: "user_model.propose", args: userModelArgs(), evidence: [2])
        let rejected = try await actions.rejectProposal(proposalID: "gp_8", reason: "user_rejected")
        XCTAssertEqual(rejected.status, "rejected")
        XCTAssertEqual(try projector.growthProposal(id: "gp_8")?.status, "rejected")

        await assertThrows(.notProposed("gp_404")) {
            try await actions.rejectProposal(proposalID: "gp_404", reason: "x")
        }
    }

    // MARK: - decide

    func testDecideAcceptAndReject() async throws {
        try await seedUsers()
        try await seedProposal(id: "gp_7", tool: "user_model.propose", args: userModelArgs(), evidence: [2])
        let accepted = try await actions.decide(proposalID: "gp_7", accept: true)
        XCTAssertEqual(accepted.status, "accepted")
        XCTAssertTrue(accepted.applied)
        XCTAssertEqual(accepted.events.map { GrowthPayload(json: $0.payload).op }, ["apply"])
        XCTAssertEqual(try projector.growthProposal(id: "gp_7")?.status, "accepted")
        XCTAssertEqual(try factCount(), 1)

        await assertThrows(.alreadyDecided("accepted")) {
            try await actions.decide(proposalID: "gp_7", accept: false)
        }

        try await seedProposal(id: "gp_8", tool: "user_model.propose", args: userModelArgs(), evidence: [2])
        let rejected = try await actions.decide(proposalID: "gp_8", accept: false)
        XCTAssertEqual(rejected.status, "rejected")
        XCTAssertFalse(rejected.applied)
        let reason = try XCTUnwrap(GrowthPayload(json: rejected.events[0].payload).reason)
        XCTAssertEqual(reason, "user_rejected")
        XCTAssertEqual(try projector.growthProposal(id: "gp_8")?.status, "rejected")

        await assertThrows(.alreadyDecided("rejected")) {
            try await actions.decide(proposalID: "gp_8", accept: true)
        }
        await assertThrows(.notProposed("gp_404")) {
            try await actions.decide(proposalID: "gp_404", accept: true)
        }
    }

    func testDecideRefusesWhileOpenApprovalCard() async throws {
        try await seedUsers()
        _ = try await actions.recordConfirmedProposal(
            tool: "user_model.propose", args: userModelArgs(), evidence: [2], callSeq: 7
        )
        let approval = try await writer.appendApproval(
            ApprovalPayload(
                id: "ap_7", callID: "call_7", callSeq: 7, tool: "user_model.propose",
                preview: ApprovalPreview(title: "记下关于你", lines: ["咖啡"], effect: "写一条事实", note: ""),
                status: .requested, expiresAt: "2026-12-21T10:30:00.000+08:00"
            )
        )
        try projector.apply(approval)

        await assertThrows(.hasOpenCard("gp_7")) {
            try await actions.decide(proposalID: "gp_7", accept: true)
        }
        XCTAssertEqual(try projector.growthProposal(id: "gp_7")?.status, "proposed")
        XCTAssertEqual(try factCount(), 0)
    }

    func testDecideAcceptRespectsFreezeAndBudget() async throws {
        try await seedUsers()
        try await seedProposal(id: "gp_auto", tool: "style.note", args: styleArgs(conf: "explicit"), evidence: [2])
        try await seedAutoApplies(3)
        await assertThrows(.budgetExhausted) {
            try await actions.decide(proposalID: "gp_auto", accept: true)
        }
        XCTAssertEqual(try growthEvents().last?.payload.reason, "budget")
        XCTAssertEqual(try projector.growthProposal(id: "gp_auto")?.status, "rejected")

        try await seedProposal(id: "gp_9", tool: "user_model.propose", args: userModelArgs(), evidence: [2])
        try await freezeDirect()
        await assertThrows(.frozen) {
            try await actions.decide(proposalID: "gp_9", accept: true)
        }
        XCTAssertEqual(try projector.growthProposal(id: "gp_9")?.status, "proposed")
    }

    // MARK: - setFrozen

    func testSetFrozenWritesOnlyOnFlip() async throws {
        try await seedUsers()
        let on = try await actions.setFrozen(true, reason: "用户冻结")
        XCTAssertTrue(on)
        var logged = try growthEvents()
        XCTAssertEqual(logged.count, 1)
        XCTAssertEqual(logged[0].payload.op, "freeze")
        XCTAssertEqual(logged[0].payload.tool, "growth.freeze")
        XCTAssertEqual(logged[0].payload.args, .object(["frozen": .bool(true)]))
        XCTAssertEqual(logged[0].payload.reason, "用户冻结")
        XCTAssertTrue(RevisionState.isFrozen(events: try reader.readAll()))

        let same = try await actions.setFrozen(true)
        XCTAssertFalse(same)
        XCTAssertEqual(try growthEvents().count, 1, "同状态不重复写")

        let off = try await actions.setFrozen(false)
        XCTAssertTrue(off)
        XCTAssertFalse(RevisionState.isFrozen(events: try reader.readAll()))
        let offAgain = try await actions.setFrozen(false)
        XCTAssertFalse(offAgain)
        logged = try growthEvents()
        XCTAssertEqual(logged.map { $0.payload.op }, ["freeze", "unfreeze"])
        XCTAssertEqual(logged[1].payload.args, .object(["frozen": .bool(false)]))
    }

    // MARK: - sweepExpired

    func testSweepExpiredSixDaysNoOpThenSevenDaysExpiresOnce() async throws {
        try await seedUsers()
        try await seedProposal(id: "gp_7", tool: "user_model.propose", args: userModelArgs(), evidence: [2])

        // 6 天 23 小时：未满 7 天
        clock.advance(6 * 86_400 + 23 * 3_600)
        let early = try await actions.sweepExpired()
        XCTAssertTrue(early.isEmpty)
        XCTAssertEqual(try projector.growthProposal(id: "gp_7")?.status, "proposed")

        // 满 7 天整：写 reject(reason:"expired", source:.system)
        clock.advance(3_600)
        let expired = try await actions.sweepExpired()
        XCTAssertEqual(expired.count, 1)
        let payload = GrowthPayload(json: expired[0].payload)
        XCTAssertEqual(payload.op, "reject")
        XCTAssertEqual(payload.proposalID, "gp_7")
        XCTAssertEqual(payload.reason, "expired")
        XCTAssertEqual(expired[0].source, .system)
        XCTAssertEqual(try projector.growthProposal(id: "gp_7")?.status, "expired")

        // 再扫幂等：零新事件
        let countBefore = try growthEvents().count
        let again = try await actions.sweepExpired()
        XCTAssertTrue(again.isEmpty)
        XCTAssertEqual(try growthEvents().count, countBefore)
    }

    func testSweepExpiredLeavesDecidedProposals() async throws {
        try await seedUsers()
        try await seedProposal(id: "gp_a", tool: "user_model.propose", args: userModelArgs(), evidence: [2])
        try await seedProposal(id: "gp_r", tool: "user_model.propose", args: userModelArgs(), evidence: [2])
        try await seedProposal(id: "gp_o", tool: "user_model.propose", args: userModelArgs(), evidence: [2])
        _ = try await actions.decide(proposalID: "gp_a", accept: true)
        _ = try await actions.decide(proposalID: "gp_r", accept: false)

        clock.advance(8 * 86_400)
        let written = try await actions.sweepExpired()
        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(GrowthPayload(json: written[0].payload).proposalID, "gp_o")
        XCTAssertEqual(try projector.growthProposal(id: "gp_a")?.status, "accepted")
        XCTAssertEqual(try projector.growthProposal(id: "gp_r")?.status, "rejected")
        XCTAssertEqual(try projector.growthProposal(id: "gp_o")?.status, "expired")
    }

    func testSweepExpiredExplicitNowOverridesClock() async throws {
        try await seedUsers()
        try await seedProposal(id: "gp_7", tool: "user_model.propose", args: userModelArgs(), evidence: [2])
        let later = fixedDate.addingTimeInterval(7 * 86_400)
        let early = try await actions.sweepExpired(now: fixedDate)
        XCTAssertTrue(early.isEmpty)
        let written = try await actions.sweepExpired(now: later)
        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(written[0].source, .system)
    }
}
