import XCTest
import MangoZKit
@testable import MangoZCore

/// P10.1：成本可见可设限 —— 用量读模型（`UsageCost`）、预算判定（`UsageBudget`）、
/// 配置与降级标记（`UsageConfig` / `UsageDegradeMarker`）、夜间整理预算闸。
final class UsageCostTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let now = Timestamp.parse("2026-12-18T10:00:00+08:00")!

    private func event(
        _ seq: Int64, _ ts: String, _ type: EventType,
        source: EventSource = .assistant, payload: JSONValue
    ) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts, turn: "t\(seq)", type: type, source: source, payload: payload)
    }

    private func assistant(
        _ seq: Int64, _ ts: String, kind: String = "chat", _ usage: TokenUsage
    ) -> LedgerEvent {
        event(seq, ts, .assistantMessage, payload: AssistantMessagePayload(
            text: "回复", kind: kind, ctxHash: "h", usage: usage
        ).json)
    }

    private func nightly(
        _ seq: Int64, _ ts: String, day: String,
        prompt: Int, completion: Int, status: String = "ok"
    ) -> LedgerEvent {
        event(seq, ts, .nightly, source: .system, payload: NightlyPayload(
            day: day, status: status,
            usage: NightlyUsage(prompt: prompt, completion: completion, calls: 1)
        ).json)
    }

    private func image(_ seq: Int64, _ ts: String, price: Double, ok: Bool = true) -> LedgerEvent {
        event(seq, ts, .toolResult, source: .tool, payload: ToolResultPayload(
            callID: "c\(seq)", tool: "generate_image",
            status: ok ? .ok : .error, content: "", summary: "画图",
            meta: .object(["price_cny": .double(price)])
        ).json)
    }

    private func routeConfig(_ seq: Int64, _ ts: String, _ routes: ModelRoutes) -> LedgerEvent {
        event(seq, ts, .system, source: .user, payload: SystemPayload(
            op: "config", key: "models", value: routes.json
        ).json)
    }

    // MARK: - 空态 / 日周窗口

    func testEmptyReportAndKeys() {
        let report = UsageCost.report(events: [], now: now, timeZone: tz)
        XCTAssertTrue(report.isEmpty)
        XCTAssertEqual(report.today, .empty)
        XCTAssertEqual(report.week, .empty)
        XCTAssertEqual(report.todayKey, Timestamp.dayString(from: now, timeZone: tz))
        XCTAssertEqual(report.weekKey, ISOWeek.key(for: now, timeZone: tz))
        XCTAssertTrue(UsageBucket.empty.isEmpty)
        XCTAssertFalse(UsageBucket(promptTokens: 1).isEmpty)
    }

    // MARK: - 三类归因（对话 / 主动 / 夜间）+ 语义窗口

    func testAttributionAndWindowSplit() {
        let events = [
            // 今天：对话
            assistant(1, "2026-12-18T09:00:00+08:00", kind: "chat",
                      TokenUsage(prompt: 100_000, completion: 10_000)),
            // 今天：主动（proactive）
            assistant(2, "2026-12-18T09:30:00+08:00", kind: "proactive",
                      TokenUsage(prompt: 10_000, completion: 1_000)),
            // 今天：清晨简报也算主动
            assistant(3, "2026-12-18T08:05:00+08:00", kind: "brief",
                      TokenUsage(prompt: 1_000, completion: 100)),
            // 今天：夜间（补跑的那天）
            nightly(4, "2026-12-18T07:00:00+08:00", day: "2026-12-17",
                    prompt: 50_000, completion: 5_000),
            // 今天：生图一张；失败的不算
            image(5, "2026-12-18T09:10:00+08:00", price: 0.143),
            image(6, "2026-12-18T09:11:00+08:00", price: 0.5, ok: false),
            // 本周内昨天：对话（只进周）
            assistant(7, "2026-12-17T20:00:00+08:00", kind: "chat",
                      TokenUsage(prompt: 10_000, completion: 0)),
            // 上周日 23:59：两头都不进（ISO 周一起）
            assistant(8, "2026-12-13T23:59:00+08:00", kind: "chat",
                      TokenUsage(prompt: 999_999, completion: 999_999)),
            // 无 usage 的回复不产生 token
            event(9, "2026-12-18T09:50:00+08:00", .assistantMessage,
                  payload: AssistantMessagePayload(text: "无用量", kind: "chat", ctxHash: "h").json),
        ]
        let report = UsageCost.report(
            events: events, now: now, timeZone: tz,
            usage: TrustUsage(spendCNY: ["generate_image": 0.143, "search": 0.5])
        )

        // 今天：对话 100k/10k；主动 11k/1.1k；夜间 50k/5k
        let today = report.today
        XCTAssertEqual(today.promptTokens, 161_000)
        XCTAssertEqual(today.completionTokens, 16_100)
        XCTAssertEqual(today.conversationTokens, 110_000)
        XCTAssertEqual(today.proactiveTokens, 12_100)
        XCTAssertEqual(today.nightlyTokens, 55_000)
        // M4 快照 5.76 / 23.04：对话 0.8064 → 0.81；主动 0.08064 + 0.008064 = 0.088704 → 0.09；
        // 夜间按 DeepSeek-Flash 0.5 / 2.0：0.025 + 0.01 = 0.035 → 0.04
        XCTAssertEqual(today.conversationCNY, 0.81)
        XCTAssertEqual(today.proactiveCNY, 0.09)
        XCTAssertEqual(today.nightlyCNY, 0.04)
        XCTAssertEqual(today.tokenCNY, 0.93, "token 合计按未舍入原始值相加后再进位：0.8064+0.088704+0.035=0.930104 → 0.93")
        XCTAssertEqual(today.imageCount, 1)
        XCTAssertEqual(today.imageCNY, 0.14)
        XCTAssertEqual(today.otherCNY, 0.5)
        XCTAssertEqual(today.totalCNY, 1.57)
        XCTAssertEqual(today.totalTokens, 177_100)

        // 本周：含昨天那 10k 对话（0.0576 → 对话合计 0.864 → 0.86），不含上周的 999,999
        let week = report.week
        XCTAssertEqual(week.promptTokens, 171_000)
        XCTAssertEqual(week.completionTokens, 16_100)
        XCTAssertEqual(week.conversationTokens, 120_000)
        XCTAssertEqual(week.proactiveTokens, 12_100)
        XCTAssertEqual(week.nightlyTokens, 55_000)
        XCTAssertEqual(week.conversationCNY, 0.86)
        XCTAssertEqual(week.tokenCNY, 0.99, "周 token：0.864+0.088704+0.035=0.987704 → 0.99")
        XCTAssertEqual(week.totalCNY, 1.63)
    }

    // MARK: - 跟随当前路由

    func testEstimateFollowsCurrentRoutes() {
        let routes = ModelRoutes(
            chat: ModelRoute(model: ModelCatalog.deepSeekFlash.requestID, thinking: .low),
            nightly: ModelRoute(model: ModelCatalog.m31Flash.requestID, thinking: .low),
            heartbeat: ModelRoutes.defaults.heartbeat
        )
        let events = [
            routeConfig(1, "2026-12-18T08:00:00+08:00", routes),
            assistant(2, "2026-12-18T09:00:00+08:00", kind: "chat",
                      TokenUsage(prompt: 100_000, completion: 10_000)),
            nightly(3, "2026-12-18T09:30:00+08:00", day: "2026-12-17",
                    prompt: 100_000, completion: 10_000),
        ]
        let report = UsageCost.report(events: events, now: now, timeZone: tz)
        // 对话 DeepSeek-Flash：0.05 + 0.02 = 0.07（与今日一页同一口径）
        XCTAssertEqual(report.today.conversationCNY, 0.07)
        // 夜间 M3.1-Flash：0.108 + 0.0432 = 0.1512 → 0.15
        XCTAssertEqual(report.today.nightlyCNY, 0.15)
        XCTAssertEqual(report.today.tokenCNY, 0.22)
        XCTAssertEqual(report.week, report.today)
    }

    /// P10.5 补（M4a）：调用方只传周窗口事件（不含更早的 models 配置）时，显式传当前路由应与全量事件同数。
    func testRoutesOverrideMatchesRouteEventOutsideWindow() {
        let routes = ModelRoutes(
            chat: ModelRoute(model: ModelCatalog.deepSeekFlash.requestID, thinking: .low),
            nightly: ModelRoute(model: ModelCatalog.m31Flash.requestID, thinking: .low),
            heartbeat: ModelRoutes.defaults.heartbeat
        )
        let routeEvent = routeConfig(1, "2026-12-01T08:00:00+08:00", routes)
        let windowEvents = [
            assistant(10, "2026-12-18T09:00:00+08:00", kind: "chat",
                      TokenUsage(prompt: 100_000, completion: 10_000)),
            nightly(11, "2026-12-18T09:30:00+08:00", day: "2026-12-17",
                    prompt: 100_000, completion: 10_000),
        ]
        let full = UsageCost.report(events: [routeEvent] + windowEvents, now: now, timeZone: tz)
        let windowed = UsageCost.report(events: windowEvents, now: now, timeZone: tz, routes: routes)
        XCTAssertEqual(windowed, full)
        // 不传 routes 且窗口里没有配置事件：回落默认路由（M4），金额与显式路由不同
        let fallback = UsageCost.report(events: windowEvents, now: now, timeZone: tz)
        XCTAssertNotEqual(fallback.today.tokenCNY, full.today.tokenCNY)
    }

    // MARK: - 与今日一页共用一套数字

    func testTodayTotalMatchesTrustPageSpend() {
        let events = [
            assistant(1, "2026-12-18T09:00:00+08:00", kind: "chat",
                      TokenUsage(prompt: 100_000, completion: 10_000)),
            image(2, "2026-12-18T09:10:00+08:00", price: 0.143),
        ]
        let report = UsageCost.report(
            events: events, now: now, timeZone: tz,
            usage: TrustUsage(spendCNY: ["generate_image": 0.143, "other": 1.0])
        )
        let page = TrustPage.build(
            events: events, approvals: [], usage: TrustUsage(spendCNY: ["generate_image": 0.143, "other": 1.0]),
            now: now, timeZone: tz
        )
        let spend = page.spend
        XCTAssertNotNil(spend)
        XCTAssertEqual(spend?.promptTokens, report.today.promptTokens)
        XCTAssertEqual(spend?.completionTokens, report.today.completionTokens)
        XCTAssertEqual(spend?.tokenCNY, report.today.tokenCNY)
        XCTAssertEqual(spend?.imageCNY, report.today.imageCNY)
        XCTAssertEqual(spend?.otherCNY, report.today.otherCNY)
        XCTAssertEqual(spend?.totalCNY, report.today.totalCNY)
    }
}
