import XCTest
@testable import MangoZCore

final class StatusAndTimeTextTests: XCTestCase {
    private let shanghai = TimeZone(secondsFromGMT: 8 * 3600)!

    func testHHMMFromISO() {
        XCTAssertEqual(TimeText.hhmm(fromISO: "2026-12-18T09:31:22.418+08:00"), "09:31")
        XCTAssertEqual(TimeText.hhmm(fromISO: "2026-12-18T23:59:00.000+08:00"), "23:59")
        XCTAssertEqual(TimeText.hhmm(fromISO: "2026-12-18T09:31"), "09:31")
        XCTAssertEqual(TimeText.hhmm(fromISO: ""), "")
        XCTAssertEqual(TimeText.hhmm(fromISO: "2026-12-18"), "")
    }

    func testDayLineUsesISODateOrFallsBackToNow() {
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = shanghai
        comps.year = 2026
        comps.month = 12
        comps.day = 17
        comps.hour = 12
        let now = comps.date!
        XCTAssertEqual(
            TimeText.dayLine(fromISO: "2026-12-18T09:31:22.418+08:00", now: now, timeZone: shanghai),
            "12月18日 · 周五"
        )
        XCTAssertEqual(
            TimeText.dayLine(fromISO: nil, now: now, timeZone: shanghai),
            "12月17日 · 周四"
        )
        // 解析不了 / 长度不够 → 回退 now
        XCTAssertEqual(
            TimeText.dayLine(fromISO: "bad", now: now, timeZone: shanghai),
            "12月17日 · 周四"
        )
    }

    func testAssistantStatusTextsAndAlert() {
        XCTAssertEqual(AssistantStatus.idle.text, "在的")
        XCTAssertEqual(AssistantStatus.writing.text, "在写…")
        XCTAssertEqual(AssistantStatus.failed("超时了").text, "没连上模型：超时了")
        XCTAssertEqual(AssistantStatus.missingKey.text, "还没配 key（打开设置…）")
        XCTAssertEqual(AssistantStatus.offline.text, "离线")

        XCTAssertFalse(AssistantStatus.idle.isAlert)
        XCTAssertFalse(AssistantStatus.writing.isAlert)
        XCTAssertTrue(AssistantStatus.failed("x").isAlert)
        XCTAssertTrue(AssistantStatus.missingKey.isAlert)
        XCTAssertTrue(AssistantStatus.offline.isAlert)
    }

    func testModelClientErrorShortReasons() {
        XCTAssertEqual(ModelClientError.missingKey.shortReason, "还没配 key")
        XCTAssertEqual(ModelClientError.unauthorized(status: 401).shortReason, "key 没通过校验（401）")
        XCTAssertEqual(ModelClientError.rateLimited.shortReason, "被限流了（429）")
        XCTAssertEqual(ModelClientError.server(status: 503, message: "").shortReason, "模型服务出错（HTTP 503）")
        XCTAssertEqual(ModelClientError.server(status: 503, message: "busy").shortReason, "HTTP 503 busy")
        XCTAssertEqual(ModelClientError.http(status: 400, message: "").shortReason, "请求被拒（HTTP 400）")
        XCTAssertEqual(ModelClientError.http(status: 400, message: "bad").shortReason, "HTTP 400 bad")
        XCTAssertEqual(ModelClientError.api(code: 2056, message: "quota").shortReason, "2056 quota")
        XCTAssertEqual(ModelClientError.timeout.shortReason, "超时了")
        XCTAssertEqual(ModelClientError.transport("offline").shortReason, "网络不通")
        XCTAssertEqual(ModelClientError.emptyReply.shortReason, "回了空内容")
        XCTAssertEqual(ModelClientError.invalidResponse("x").shortReason, "响应格式不对")
    }
}
