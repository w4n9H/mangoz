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

    func testReadableTimeLabelsForApprovalPreviews() {
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = shanghai
        comps.year = 2026
        comps.month = 12
        comps.day = 22
        comps.hour = 10
        let now = comps.date!
        // 今天 / 明天 / 其他 / 跨年
        XCTAssertEqual(TimeText.readable("2026-12-22T09:05:00+08:00", now: now, timeZone: shanghai), "今天 09:05")
        XCTAssertEqual(TimeText.readable("2026-12-23T15:00:00+08:00", now: now, timeZone: shanghai), "明天 15:00")
        XCTAssertEqual(TimeText.readable("2026-12-25T09:00:00+08:00", now: now, timeZone: shanghai), "12月25日 09:00")
        XCTAssertEqual(TimeText.readable("2027-01-03T09:00:00+08:00", now: now, timeZone: shanghai), "2027年1月3日 09:00")
        // 解析不了 / 空串原样
        XCTAssertEqual(TimeText.readable("bad", now: now, timeZone: shanghai), "bad")
        XCTAssertEqual(TimeText.readable("", now: now, timeZone: shanghai), "")
        // 同日区间收成一段
        XCTAssertEqual(
            TimeText.readableRange(
                from: "2026-12-23T15:00:00+08:00", to: "2026-12-23T16:00:00+08:00",
                now: now, timeZone: shanghai
            ),
            "明天 15:00–16:00"
        )
        // 跨日两端各带日期
        XCTAssertEqual(
            TimeText.readableRange(
                from: "2026-12-23T23:30:00+08:00", to: "2026-12-24T00:30:00+08:00",
                now: now, timeZone: shanghai
            ),
            "明天 23:30 ~ 后天 00:30"
        )
        // 任一端解析不了 → 保留原串（不吞数据）
        XCTAssertEqual(
            TimeText.readableRange(
                from: "bad", to: "2026-12-23T16:00:00+08:00",
                now: now, timeZone: shanghai
            ),
            "bad ~ 2026-12-23T16:00:00+08:00"
        )
        // 模型偶尔给不带时区的本地时间（如 2026-12-24T10:00:00）→ 按传进时区当本地时间
        XCTAssertEqual(
            TimeText.readableRange(
                from: "2026-12-24T10:00:00", to: "2026-12-24T11:00:00",
                now: now, timeZone: shanghai
            ),
            "后天 10:00–11:00"
        )
        XCTAssertEqual(
            TimeText.readable("2026-12-24T10:00:00", now: now, timeZone: shanghai),
            "后天 10:00"
        )
        XCTAssertEqual(
            TimeText.readable("2026-12-24 10:00", now: now, timeZone: shanghai),
            "后天 10:00"
        )
        XCTAssertEqual(
            TimeText.readable("2026-12-24T10:00", now: now, timeZone: shanghai),
            "后天 10:00"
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
