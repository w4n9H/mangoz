import XCTest
import MangoZKit
@testable import MangoZCore

private final class UsageTestModel: ModelClient, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ModelRequest] = []
    private let reply: String

    init(reply: String = "{}") {
        self.reply = reply
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded.count
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        recorded.append(request)
        lock.unlock()
        return ModelResponse(
            text: reply, finishReason: "stop", usage: TokenUsage(prompt: 100, completion: 20)
        )
    }
}

/// P10.1：预算配置 / 降级标记 / 预算判定（含夜间整理的预算闸接线）。
final class UsageBudgetTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private var root: URL!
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
            .appending(path: "mangoz-usage-budget-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - UsageConfig

    func testConfigJSONRoundTripAndLenientDefaults() {
        let full = UsageConfig(
            dailyTokenBudget: 1_000_000, degradedDay: "2026-12-18",
            reason: UsageConfig.budgetDegradeReason
        )
        XCTAssertEqual(UsageConfig(json: full.json), full)
        XCTAssertEqual(UsageConfig(json: .object([:])), .unlimited, "显式留空保存 = 不设限")
        XCTAssertEqual(UsageConfig(json: .object([:]))?.effectiveBudget, nil)
        XCTAssertNil(UsageConfig(json: .string("nope")))
        XCTAssertNil(UsageConfig(json: .array([])))
        XCTAssertEqual(UsageConfig.defaultConfig.dailyTokenBudget, 1_000_000)
        XCTAssertEqual(UsageConfig.defaultConfig.effectiveBudget, 1_000_000)
        XCTAssertTrue(full.canonicalText.contains("daily_token_budget"))
        XCTAssertEqual(full.canonicalText, (try? LedgerCodec.encodePayloadText(full.json)))
        XCTAssertTrue(full.isDegraded(on: "2026-12-18"))
        XCTAssertFalse(full.isDegraded(on: "2026-12-19"))
        XCTAssertEqual(UsageConfig(dailyTokenBudget: 0).effectiveBudget, nil)
        XCTAssertEqual(UsageConfig(dailyTokenBudget: -5).effectiveBudget, nil)
    }

    func testWithBudgetKeepsOtherFieldsAndNormalizesNonPositive() {
        let degraded = UsageConfig(dailyTokenBudget: 100, degradedDay: "2026-12-18", reason: "daily_token_budget")
        let updated = degraded.withBudget(500_000)
        XCTAssertEqual(updated.dailyTokenBudget, 500_000)
        XCTAssertEqual(updated.degradedDay, "2026-12-18")
        XCTAssertEqual(updated.reason, "daily_token_budget")
        XCTAssertNil(degraded.withBudget(nil).dailyTokenBudget)
        XCTAssertNil(degraded.withBudget(0).dailyTokenBudget)
        XCTAssertNil(degraded.withBudget(-3).dailyTokenBudget)
    }

    // MARK: - UsageBudget 判定

    func testBudgetBoundary() {
        XCTAssertFalse(UsageBudget.isOver(todayTokens: 999_999, budget: 1_000_000), "差 1 token 不算超")
        XCTAssertTrue(UsageBudget.isOver(todayTokens: 1_000_000, budget: 1_000_000), "刚好到上限即超")
        XCTAssertTrue(UsageBudget.isOver(todayTokens: 1_000_001, budget: 1_000_000))
        XCTAssertFalse(UsageBudget.isOver(todayTokens: 99_999_999, budget: nil), "不设限永不超")
        XCTAssertFalse(UsageBudget.isOver(todayTokens: 99_999_999, budget: 0))
    }

    func testChatNeverBlocked() {
        XCTAssertEqual(
            UsageBudget.action(scene: .chat, todayTokens: 5_000_000, budget: 1_000_000, current: nil),
            .allow
        )
    }

    func testProactiveStopsOnlyWhenOver() {
        XCTAssertEqual(
            UsageBudget.action(scene: .proactive, todayTokens: 999_999, budget: 1_000_000),
            .allow
        )
        XCTAssertEqual(
            UsageBudget.action(scene: .proactive, todayTokens: 1_000_000, budget: 1_000_000),
            .skip
        )
        XCTAssertEqual(
            UsageBudget.action(scene: .proactive, todayTokens: 5_000_000, budget: nil),
            .allow
        )
    }

    func testBackgroundDegradeOrder() {
        let m4 = ModelRoute(model: ModelCatalog.m4.requestID, thinking: .medium)
        XCTAssertEqual(
            UsageBudget.action(scene: .background, todayTokens: 2_000_000, budget: 1_000_000, current: m4),
            .degrade(to: ModelRoute(model: ModelCatalog.m31Flash.requestID, thinking: .low)),
            "M4 → M3.1-Flash / low（MiniMax 主线必有 key）"
        )
        let flashMedium = ModelRoute(model: ModelCatalog.m31Flash.requestID, thinking: .medium)
        XCTAssertEqual(
            UsageBudget.action(
                scene: .background, todayTokens: 2_000_000, budget: 1_000_000, current: flashMedium
            ),
            .degrade(to: ModelRoute(model: ModelCatalog.m31Flash.requestID, thinking: .low)),
            "已是 Flash 档：先降思考档"
        )
        let flashHigh = ModelRoute(model: ModelCatalog.deepSeekFlash.requestID, thinking: .high)
        XCTAssertEqual(
            UsageBudget.action(
                scene: .background, todayTokens: 2_000_000, budget: 1_000_000, current: flashHigh
            ),
            .degrade(to: ModelRoute(model: ModelCatalog.deepSeekFlash.requestID, thinking: .low))
        )
        for flash in [
            ModelRoute(model: ModelCatalog.deepSeekFlash.requestID, thinking: .low),
            ModelRoute(model: ModelCatalog.m31Flash.requestID, thinking: .low),
        ] {
            XCTAssertEqual(
                UsageBudget.action(
                    scene: .background, todayTokens: 2_000_000, budget: 1_000_000, current: flash
                ),
                .skip,
                "已是最便宜档：仍超就跳过"
            )
        }
        XCTAssertEqual(
            UsageBudget.action(scene: .background, todayTokens: 2_000_000, budget: 1_000_000, current: nil),
            .skip
        )
        XCTAssertEqual(
            UsageBudget.action(scene: .background, todayTokens: 500_000, budget: 1_000_000, current: m4),
            .allow
        )
        XCTAssertTrue(UsageBudget.isBudgetExhausted(action: .skip))
        XCTAssertFalse(UsageBudget.isBudgetExhausted(action: .allow))
        XCTAssertFalse(UsageBudget.isBudgetExhausted(action: .degrade(to: m4)))
    }

    // MARK: - 配置落库 / 降级标记 / 重建一致

    private struct MetaHarness {
        let log: EventLog
        let writer: LedgerWriter
        let reader: LedgerReader
        let projector: Projector
    }

    private func makeMetaHarness() throws -> MetaHarness {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let writer = LedgerWriter(
            log: log, clock: FixedClock(fixedNow), idGen: IDGen(turn: { "t_0001" })
        )
        let reader = LedgerReader(log: log)
        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        return MetaHarness(log: log, writer: writer, reader: reader, projector: projector)
    }

    func testMarkerWritesOncePerDayAndRebuildsConsistently() async throws {
        let h = try makeMetaHarness()
        defer { h.projector.close() }

        // 全新库（无 meta.usage）→ 默认 100 万 / 天
        XCTAssertEqual(UsageConfig.load(projector: h.projector), .defaultConfig)

        // 首次降级：写一条 config（保留预算 + 当日标记）
        let first = try await UsageDegradeMarker.markIfNeeded(
            writer: h.writer, projector: h.projector, now: fixedNow, timeZone: tz
        )
        XCTAssertNotNil(first)
        let afterFirst = UsageConfig.load(projector: h.projector)
        XCTAssertEqual(afterFirst.dailyTokenBudget, 1_000_000)
        XCTAssertEqual(afterFirst.degradedDay, day)
        XCTAssertEqual(afterFirst.reason, UsageConfig.budgetDegradeReason)
        XCTAssertEqual(
            try h.projector.metaValue("usage"), afterFirst.canonicalText,
            "折库文本 = canonical 文本"
        )

        // 同一天再调：不重复写事件
        let second = try await UsageDegradeMarker.markIfNeeded(
            writer: h.writer, projector: h.projector, now: fixedNow, timeZone: tz
        )
        XCTAssertNil(second)
        let usageEvents = try h.reader.readAll().filter { event in
            guard event.type == .system else { return false }
            let payload = SystemPayload(json: event.payload)
            return payload.op == "config" && payload.key == "usage"
        }
        XCTAssertEqual(usageEvents.count, 1)

        // 次日：新的一天可再写一次（读侧按日期自动失效）
        let nextDay = fixedNow.addingTimeInterval(86_400)
        let third = try await UsageDegradeMarker.markIfNeeded(
            writer: h.writer, projector: h.projector, now: nextDay, timeZone: tz
        )
        XCTAssertNotNil(third)
        XCTAssertEqual(UsageConfig.load(projector: h.projector).degradedDay, "2026-12-19")
        XCTAssertFalse(UsageConfig.load(projector: h.projector).isDegraded(on: day))

        // 预算留空保存（{}）= 不设限：不再写标记
        let unlimited = try await h.writer.appendSystemConfig(key: "usage", value: .object([:]))
        try h.projector.apply(unlimited)
        XCTAssertEqual(UsageConfig.load(projector: h.projector), .unlimited)
        let fourth = try await UsageDegradeMarker.markIfNeeded(
            writer: h.writer, projector: h.projector, now: nextDay, timeZone: tz
        )
        XCTAssertNil(fourth, "不设限时降级标记不写")

        // 重建投影：meta.usage 与重建前逐字一致
        let events = try h.reader.readAll()
        let rebuilt = try Projector(databaseURL: root.appending(path: "rebuilt/mangoz.sqlite"))
        defer { rebuilt.close() }
        try rebuilt.rebuild(from: events, clock: FixedClock(fixedNow))
        XCTAssertEqual(try rebuilt.metaValue("usage"), try h.projector.metaValue("usage"))
        XCTAssertEqual(UsageConfig.load(projector: rebuilt), UsageConfig.load(projector: h.projector))
    }

    // MARK: - 夜间整理预算闸

    private struct NightlyHarness {
        let writer: LedgerWriter
        let reader: LedgerReader
        let projector: Projector
        let meter: UsageMeter
        let model: UsageTestModel
    }

    private func makeNightlyHarness(budget: Int, consumedTokens: Int) async throws -> NightlyHarness {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let writer = LedgerWriter(
            log: log, clock: FixedClock(fixedNow),
            idGen: IDGen(turn: { "t_0001" }, entity: { "\($0)_\(UUID().uuidString.prefix(8))" })
        )
        let reader = LedgerReader(log: log)
        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        let start = try await writer.appendSystem(op: "start")
        try projector.apply(start)
        let user = try await writer.appendUserMessage(text: "今天忙了一天", channel: "s", turn: "t_0001")
        try projector.apply(user)
        let budgetEvent = try await writer.appendSystemConfig(
            key: "usage", value: UsageConfig(dailyTokenBudget: budget).json
        )
        try projector.apply(budgetEvent)
        let meter = UsageMeter(clock: FixedClock(fixedNow), timeZone: tz)
        await meter.hydrateTokens(prompt: consumedTokens, completion: 0)
        let model = UsageTestModel()
        return NightlyHarness(
            writer: writer, reader: reader, projector: projector, meter: meter, model: model
        )
    }

    private func makeOrganizer(_ h: NightlyHarness) -> NightlyOrganizer {
        NightlyOrganizer(
            root: root, writer: h.writer, reader: h.reader, projector: h.projector,
            model: h.model, clock: FixedClock(fixedNow), timeZone: tz,
            idGen: IDGen(turn: { "t_0001" }, entity: { "\($0)_\(UUID().uuidString.prefix(8))" }),
            usageMeter: h.meter
        )
    }

    func testNightlySkipsWhenBudgetExhausted() async throws {
        let h = try await makeNightlyHarness(budget: 1, consumedTokens: 10)
        defer { h.projector.close() }
        let outcome = await makeOrganizer(h).run(day: day)
        guard case .failed(let reason) = outcome.status else {
            return XCTFail("预算超限应跳过夜间整理，实际 \(outcome.status)")
        }
        XCTAssertTrue(reason.contains("预算"))
        XCTAssertEqual(h.model.callCount, 0, "预算超限不调模型")

        let events = try h.reader.readAll()
        let nightly = events.first { event in
            event.type == .nightly && NightlyPayload(json: event.payload).day == day
        }
        XCTAssertEqual(nightly.map { NightlyPayload(json: $0.payload).status }, "failed")
        XCTAssertTrue(
            NightlyPayload(json: nightly?.payload ?? .null).error?.contains("预算") == true
        )
        // 降级标记写在当日（degraded_day = 2026-12-18）
        let config = UsageConfig.load(projector: h.projector)
        XCTAssertTrue(config.isDegraded(on: day))
        XCTAssertEqual(config.dailyTokenBudget, 1)
    }

    func testNightlyDegradesToCheaperFlashWhenPossible() async throws {
        let h = try await makeNightlyHarness(budget: 1, consumedTokens: 10)
        defer { h.projector.close() }
        // 夜间路由设为 M4/medium → 超预算时应降到 M3.1-Flash / low
        let routes = ModelRoutes(
            chat: ModelRoutes.defaults.chat,
            nightly: ModelRoute(model: ModelCatalog.m4.requestID, thinking: .medium),
            heartbeat: ModelRoutes.defaults.heartbeat
        )
        let config = try await h.writer.appendSystemConfig(key: "models", value: routes.json)
        try h.projector.apply(config)

        let outcome = await makeOrganizer(h).run(day: day)
        // 假模型回 "{}" 不是合法情景 JSON → 第一次请求后失败；关键看请求用的降级路由
        guard case .failed = outcome.status else {
            return XCTFail("假模型输出非法，应失败")
        }
        XCTAssertEqual(h.model.callCount, 1)
        XCTAssertEqual(h.model.requests.first?.model, ModelCatalog.m31Flash.requestID)
        XCTAssertEqual(h.model.requests.first?.thinking, .low)
        XCTAssertTrue(UsageConfig.load(projector: h.projector).isDegraded(on: day))
    }

    func testNightlyKeepsRouteWhenUnderBudget() async throws {
        let h = try await makeNightlyHarness(budget: 1_000_000, consumedTokens: 10)
        defer { h.projector.close() }
        _ = await makeOrganizer(h).run(day: day)
        XCTAssertEqual(h.model.callCount, 1)
        XCTAssertEqual(h.model.requests.first?.model, ModelCatalog.deepSeekFlash.requestID)
        XCTAssertEqual(h.model.requests.first?.thinking, .low)
        XCTAssertNil(UsageConfig.load(projector: h.projector).degradedDay)
    }
}
