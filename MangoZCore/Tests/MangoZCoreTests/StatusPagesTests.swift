import XCTest
@testable import MangoZCore

/// P5.1：8 个状态页固定文案 / 变量化 / 当前态判定（`StatusPages`）。
final class StatusPagesTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func event(_ seq: Int64, _ ts: String, _ type: EventType, payload: JSONValue) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts, turn: nil, type: type, source: .assistant, payload: payload)
    }

    private func growth(_ seq: Int64, _ ts: String, op: String) -> LedgerEvent {
        event(seq, ts, .growth, payload: GrowthPayload(op: op, proposalID: "gp_1").json)
    }

    private func approval(_ seq: Int64, _ ts: String, status: ApprovalStatus) -> LedgerEvent {
        event(seq, ts, .approval, payload: ApprovalPayload(
            id: "appr_1", callID: "c1", callSeq: 1, tool: "email.send",
            preview: ApprovalPreview(title: "发送邮件", lines: [], effect: "external", note: ""),
            status: status, expiresAt: "2026-12-21T10:30:00+08:00", decidedSeq: seq
        ).json)
    }

    private func toolResult(_ seq: Int64, _ ts: String, status: ToolResultStatus) -> LedgerEvent {
        event(seq, ts, .toolResult, payload: ToolResultPayload(
            callID: "c\(seq)", tool: "shell.run", status: status, content: ""
        ).json)
    }

    // MARK: - 1. 8 条固定文案逐字

    func testEightKindsWithExactDefaultCopy() {
        XCTAssertEqual(StatusPageKind.allCases.count, 8)

        let expected: [(StatusPageKind, String, String, [String])] = [
            (.noResult, "查不到",
             "我查了 3 个地方，没找到。要我换个说法再试一次，还是先放着？",
             ["换关键词", "你去问问别人", "算了"]),
            (.authorizationExpired, "连接器失效",
             "日历的授权过期了，我看不了你的日程。重新连一下？",
             ["重新连接", "在此之前不会假装还能查"]),
            (.catchUpSummary, "睡眠回来",
             "你不在的 8 小时里，我补了 2 条到期承诺，其余没事。",
             ["点开看那 2 条", "错过的其他心跳不补"]),
            (.rejected, "你说不",
             "好，这封邮件不发了。我不会换个说法再问一遍。",
             ["一条拒绝记录进账", "这件事结束"]),
            (.cannotDo, "做不到",
             "这件事我没有工具做（没接这个连接器）。想的话，我可以教你怎么连。",
             ["告诉原因", "给出能做的替代"]),
            (.growthFrozen, "成长冻结",
             "成长已冻结：接下来我只会用现在学会的东西。想解冻随时说。",
             ["解冻", "旧记录照常装配"]),
            (.quietHours, "静默时段",
             "现在是静默时段（23:30–08:00），我把要说的话留到明早。",
             ["紧急的只留一条，早上第一条说"]),
            (.toolFailed, "工具失败",
             "这一步没做成（日历拒绝了：时间冲突）。没留下副作用，要我换个时间再试？",
             ["说原因", "说没留下什么", "给重试选项"]),
        ]
        for (kind, title, body, steps) in expected {
            let copy = StatusPages.copy(kind)
            XCTAssertEqual(copy.title, title, "\(kind) title")
            XCTAssertEqual(copy.body, body, "\(kind) body")
            XCTAssertEqual(copy.nextSteps, steps, "\(kind) nextSteps")
            XCTAssertFalse(copy.body.contains("假装成功"))
            XCTAssertFalse(copy.nextSteps.isEmpty, "\(kind) 必须给出下一步")
        }
    }

    // MARK: - 2. 变量化

    func testRenderCatchUpSummarySubstitutesNumbers() {
        let copy = StatusPages.render(.catchUpSummary, context: StatusPageContext(hours: 5, catchUpCount: 3))
        XCTAssertEqual(copy.title, "睡眠回来")
        XCTAssertEqual(copy.body, "你不在的 5 小时里，我补了 3 条到期承诺，其余没事。")
        XCTAssertEqual(copy.nextSteps, ["点开看那 3 条", "错过的其他心跳不补"])
    }

    func testRenderCatchUpSummaryZeroCount() {
        let copy = StatusPages.render(.catchUpSummary, context: StatusPageContext(hours: 2, catchUpCount: 0))
        XCTAssertEqual(copy.body, "你不在的 2 小时里，没有要补的事。")
        XCTAssertEqual(copy.nextSteps, ["错过的其他心跳不补"])
    }

    func testRenderToolFailedSubstitutesReason() {
        let copy = StatusPages.render(.toolFailed, context: StatusPageContext(failureReason: "网络断了"))
        XCTAssertEqual(copy.body, "这一步没做成（网络断了）。没留下副作用，要我换个时间再试？")
        XCTAssertEqual(copy.nextSteps, ["说原因", "说没留下什么", "给重试选项"])
    }

    func testRenderWithoutContextFallsBackToDefaultCopy() {
        for kind in StatusPageKind.allCases {
            XCTAssertEqual(StatusPages.render(kind), StatusPages.copy(kind), "\(kind)")
        }
        // 不可变量化的页：给了上下文也不变
        XCTAssertEqual(
            StatusPages.render(.quietHours, context: StatusPageContext(hours: 3, catchUpCount: 9, failureReason: "x")),
            StatusPages.copy(.quietHours)
        )
    }

    // MARK: - 3. 当前态判定

    func testQuietHoursLiveState() {
        let late = Timestamp.parse("2026-12-21T23:35:00+08:00")!
        let day = Timestamp.parse("2026-12-21T10:00:00+08:00")!
        XCTAssertTrue(StatusPages.liveStates(now: late, events: [], timeZone: tz).contains(.quietHours))
        XCTAssertFalse(StatusPages.liveStates(now: day, events: [], timeZone: tz).contains(.quietHours))
    }

    func testGrowthFrozenLiveStateFollowsLastFreezeUnfreeze() {
        let now = Timestamp.parse("2026-12-21T10:00:00+08:00")!
        let frozen = [growth(1, "2026-12-20T09:00:00+08:00", op: "freeze")]
        let unfrozen = frozen + [growth(2, "2026-12-21T09:00:00+08:00", op: "unfreeze")]
        XCTAssertTrue(StatusPages.liveStates(now: now, events: frozen, timeZone: tz).contains(.growthFrozen))
        XCTAssertFalse(StatusPages.liveStates(now: now, events: unfrozen, timeZone: tz).contains(.growthFrozen))
    }

    func testRejectedLiveStateWithin24Hours() {
        let now = Timestamp.parse("2026-12-21T10:00:00+08:00")!
        let recent = [approval(1, "2026-12-20T12:00:00+08:00", status: .rejected)]
        let old = [approval(1, "2026-12-20T09:59:00+08:00", status: .rejected)]
        let approved = [approval(1, "2026-12-21T09:00:00+08:00", status: .approved)]
        XCTAssertTrue(StatusPages.liveStates(now: now, events: recent, timeZone: tz).contains(.rejected))
        XCTAssertFalse(StatusPages.liveStates(now: now, events: old, timeZone: tz).contains(.rejected))
        XCTAssertFalse(StatusPages.liveStates(now: now, events: approved, timeZone: tz).contains(.rejected))
    }

    func testToolFailedLiveStateWithin24Hours() {
        let now = Timestamp.parse("2026-12-21T10:00:00+08:00")!
        let failed = [toolResult(1, "2026-12-21T09:30:00+08:00", status: .error)]
        let timedOut = [toolResult(1, "2026-12-21T09:30:00+08:00", status: .timeout)]
        let ok = [toolResult(1, "2026-12-21T09:30:00+08:00", status: .ok)]
        let old = [toolResult(1, "2026-12-19T09:30:00+08:00", status: .error)]
        XCTAssertTrue(StatusPages.liveStates(now: now, events: failed, timeZone: tz).contains(.toolFailed))
        XCTAssertTrue(StatusPages.liveStates(now: now, events: timedOut, timeZone: tz).contains(.toolFailed))
        XCTAssertFalse(StatusPages.liveStates(now: now, events: ok, timeZone: tz).contains(.toolFailed))
        XCTAssertFalse(StatusPages.liveStates(now: now, events: old, timeZone: tz).contains(.toolFailed))
    }

    func testCatchUpSummaryLiveStateOnlyWhenReconcileDidSomething() {
        let now = Timestamp.parse("2026-12-21T10:00:00+08:00")!
        let did = ReconcileSummary(absenceHours: 8, duePromises: 2, otherCount: 0)
        let none = ReconcileSummary(absenceHours: 8, duePromises: 0, otherCount: 0)
        XCTAssertTrue(StatusPages.liveStates(now: now, events: [], reconcileSummary: did, timeZone: tz)
            .contains(.catchUpSummary))
        XCTAssertFalse(StatusPages.liveStates(now: now, events: [], reconcileSummary: none, timeZone: tz)
            .contains(.catchUpSummary))
        XCTAssertFalse(StatusPages.liveStates(now: now, events: [], timeZone: tz).contains(.catchUpSummary))
    }

    private func connector(
        _ seq: Int64, _ ts: String, op: String, id: String = "calendar",
        extra: [String: JSONValue] = [:]
    ) -> LedgerEvent {
        var object: [String: JSONValue] = ["connector": .string(id)]
        for (key, value) in extra { object[key] = value }
        return event(seq, ts, .system, payload: SystemPayload(
            op: "connector", detail: "", key: op, value: .object(object)
        ).json)
    }

    private func connectorError(_ seq: Int64, _ ts: String, code: String) -> LedgerEvent {
        event(seq, ts, .toolResult, payload: ToolResultPayload(
            callID: "c\(seq)", tool: "connector.call", status: .error, content: "",
            meta: .object(["code": .string(code)])
        ).json)
    }

    // MARK: - P7.5 连接器状态页 02 / 05 + 主按钮

    func testAuthorizationExpiredLiveStateFromExpiredConnectorOrRecentToolError() {
        let now = Timestamp.parse("2026-12-21T10:00:00+08:00")!
        let expired = [
            connector(1, "2026-12-20T09:00:00+08:00", op: "connect"),
            connector(2, "2026-12-21T09:00:00+08:00", op: "expire", extra: ["reason": .string("poll_failed")]),
        ]
        XCTAssertTrue(StatusPages.liveStates(now: now, events: expired, timeZone: tz)
            .contains(.authorizationExpired))
        // 重新连接（新 epoch）后不再亮 02
        let reconnected = expired + [connector(3, "2026-12-21T09:30:00+08:00", op: "connect")]
        XCTAssertFalse(StatusPages.liveStates(now: now, events: reconnected, timeZone: tz)
            .contains(.authorizationExpired))

        let freshError = [connectorError(1, "2026-12-21T09:30:00+08:00", code: "connector_expired")]
        let authError = [connectorError(1, "2026-12-21T09:30:00+08:00", code: "auth_expired")]
        let oldError = [connectorError(1, "2026-12-19T09:30:00+08:00", code: "connector_expired")]
        XCTAssertTrue(StatusPages.liveStates(now: now, events: freshError, timeZone: tz)
            .contains(.authorizationExpired))
        XCTAssertTrue(StatusPages.liveStates(now: now, events: authError, timeZone: tz)
            .contains(.authorizationExpired))
        XCTAssertFalse(StatusPages.liveStates(now: now, events: oldError, timeZone: tz)
            .contains(.authorizationExpired))
    }

    func testCannotDoLiveStateFromRecentConnectorErrorCodes() {
        let now = Timestamp.parse("2026-12-21T10:00:00+08:00")!
        for code in ["connector_not_connected", "connector_unknown", "scope_denied", "capability_disabled"] {
            let events = [connectorError(1, "2026-12-21T09:30:00+08:00", code: code)]
            XCTAssertTrue(StatusPages.liveStates(now: now, events: events, timeZone: tz).contains(.cannotDo), code)
        }
        let old = [connectorError(1, "2026-12-19T09:30:00+08:00", code: "scope_denied")]
        let ok = [event(1, "2026-12-21T09:30:00+08:00", .toolResult, payload: ToolResultPayload(
            callID: "c1", tool: "connector.call", status: .ok, content: "{}"
        ).json)]
        XCTAssertFalse(StatusPages.liveStates(now: now, events: old, timeZone: tz).contains(.cannotDo))
        XCTAssertFalse(StatusPages.liveStates(now: now, events: ok, timeZone: tz).contains(.cannotDo))
    }

    func testPrimaryActionFor02And05Only() {
        XCTAssertEqual(StatusPages.primaryAction(kind: .authorizationExpired), .reconnect(connector: nil))
        XCTAssertEqual(StatusPages.primaryAction(kind: .authorizationExpired)?.title, "重新连接")
        XCTAssertEqual(StatusPages.primaryAction(kind: .cannotDo), .openConnectors)
        XCTAssertEqual(StatusPages.primaryAction(kind: .cannotDo)?.title, "去连接")
        for kind in StatusPageKind.allCases where kind != .authorizationExpired && kind != .cannotDo {
            XCTAssertNil(StatusPages.primaryAction(kind: kind), "\(kind)")
        }
    }

    func testKindsWithoutAutoLiveStateNeverAppearInLiveStates() {
        let now = Timestamp.parse("2026-12-21T10:00:00+08:00")!
        let events = [
            growth(1, "2026-12-20T09:00:00+08:00", op: "freeze"),
            approval(2, "2026-12-21T09:00:00+08:00", status: .rejected),
            toolResult(3, "2026-12-21T09:10:00+08:00", status: .error),
        ]
        let live = StatusPages.liveStates(
            now: now, events: events,
            reconcileSummary: ReconcileSummary(absenceHours: 8, duePromises: 1, otherCount: 0),
            timeZone: tz
        )
        XCTAssertEqual(live, [.growthFrozen, .rejected, .toolFailed, .catchUpSummary])
        XCTAssertFalse(live.contains(.noResult))
        XCTAssertFalse(live.contains(.authorizationExpired))
        XCTAssertFalse(live.contains(.cannotDo))
    }
}
