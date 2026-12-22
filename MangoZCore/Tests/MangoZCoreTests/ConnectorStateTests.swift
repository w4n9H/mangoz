import XCTest
@testable import MangoZCore

/// P7.2 §4.4 / §8 连接器状态机：从 `system(op:"connector")` 事件现读重建。
final class ConnectorStateTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func connector(_ seq: Int64, action: String, _ value: JSONValue, ts: String = "2026-12-15T10:00:00.000+08:00") -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .system, source: .system,
            payload: SystemPayload(op: "connector", key: action, value: value).json
        )
    }

    private func connect(
        _ seq: Int64, _ id: String = "calendar", scopes: [String] = ["calendar.read"],
        epoch: Int = 1, ts: String = "2026-12-15T10:00:00.000+08:00"
    ) -> LedgerEvent {
        connector(seq, action: "connect", .object([
            "connector": .string(id),
            "status": .string("connected"),
            "scopes": .array(scopes.map { .string($0) }),
            "epoch": .int(Int64(epoch)),
        ]), ts: ts)
    }

    func testEmptyEvents() {
        XCTAssertTrue(ConnectorStates.current(events: []).isEmpty)
    }

    func testConnectAndDefaultScopes() {
        let events = [
            connector(1, action: "connect", .object(["connector": .string("mail"), "status": .string("connected"), "epoch": .int(1)])),
        ]
        let states = ConnectorStates.current(events: events)
        let mail = states["mail"]
        XCTAssertEqual(mail?.status, .connected)
        XCTAssertEqual(mail?.scopes, ["mail.read", "mail.write"], "未写 scopes 时用 manifest 默认读写全部")
        XCTAssertEqual(mail?.epoch, 1)
        XCTAssertEqual(mail?.connectedAt, "2026-12-15T10:00:00.000+08:00")
        XCTAssertEqual(mail?.updatedAt, "2026-12-15T10:00:00.000+08:00")
        XCTAssertEqual(mail?.isConnected, true)
        XCTAssertTrue(mail?.hasScope("mail.read") ?? false)
        XCTAssertTrue(mail?.hasScope("mail.write") ?? false)
    }

    func testGrantSubscribeRevokeScopeRevoke() {
        var events = [connect(1, scopes: ["calendar.read"]), connect(1, scopes: ["calendar.read"], epoch: 1)]
        // 去掉重复 seq 的影响：用递增 seq
        events = [connect(1)]
        events.append(connector(2, action: "grant", .object(["connector": .string("calendar"), "scope": .string("calendar.write")])))
        events.append(connector(3, action: "subscribe", .object(["connector": .string("calendar"), "event": .string("calendar.event_near")])))
        events.append(connector(4, action: "seen", .object(["connector": .string("calendar"), "ids": .array([.string("a"), .string("b"), .string("a")])])))
        var state = ConnectorStates.current(events: events)["calendar"]!
        XCTAssertEqual(state.scopes, ["calendar.read", "calendar.write"])
        XCTAssertEqual(state.subscribed, ["calendar.event_near"])
        XCTAssertEqual(state.seen, ["a", "b"])
        XCTAssertEqual(state.epoch, 1)

        events.append(connector(5, action: "revoke_scope", .object(["connector": .string("calendar"), "scope": .string("calendar.write")])))
        state = ConnectorStates.current(events: events)["calendar"]!
        XCTAssertEqual(state.scopes, ["calendar.read"])
        XCTAssertEqual(state.epoch, 2, "撤销写权限 epoch +1")
        XCTAssertEqual(state.status, .connected)

        events.append(connector(6, action: "revoke", .object(["connector": .string("calendar")])))
        state = ConnectorStates.current(events: events)["calendar"]!
        XCTAssertEqual(state.status, .revoked)
        XCTAssertTrue(state.scopes.isEmpty)
        XCTAssertTrue(state.subscribed.isEmpty)
        XCTAssertEqual(state.epoch, 3)
    }

    func testConnectResultDeniedAndError() {
        let events = [
            connector(1, action: "connect_result", .object([
                "connector": .string("calendar"), "status": .string("denied"), "reason": .string("用户拒绝系统日历权限"),
            ])),
            connector(2, action: "error", .object(["connector": .string("mail"), "code": .string("connector_timeout")])),
        ]
        let states = ConnectorStates.current(events: events)
        XCTAssertEqual(states["calendar"]?.status, .revoked)
        XCTAssertEqual(states["calendar"]?.lastError, "用户拒绝系统日历权限")
        XCTAssertEqual(states["mail"]?.lastError, "connector_timeout")
        XCTAssertNotEqual(states["mail"]?.status, .connected)
    }

    func testExpireAndReconnectEpoch() {
        var events = [connect(1, "mail", scopes: ["mail.read"], epoch: 1)]
        events.append(connector(2, action: "expire", .object(["connector": .string("mail"), "reason": .string("连续 3 次失败")])))
        var state = ConnectorStates.current(events: events)["mail"]!
        XCTAssertEqual(state.status, .expired)
        XCTAssertEqual(state.lastError, "连续 3 次失败")
        // 重连：epoch +1，seen 清空
        events.append(connector(3, action: "connect", .object([
            "connector": .string("mail"), "status": .string("connected"),
            "scopes": .array([.string("mail.read")]), "epoch": .int(2),
        ])))
        state = ConnectorStates.current(events: events)["mail"]!
        XCTAssertEqual(state.status, .connected)
        XCTAssertEqual(state.epoch, 2, "每次 connect 都 epoch += 1")
        XCTAssertEqual(state.scopes, ["mail.read"])
        XCTAssertNil(state.lastError)
    }

    func testGrantRestoresExpiredStatus() {
        let events = [
            connect(1, "mail", scopes: ["mail.read"]),
            connector(2, action: "expire", .object(["connector": .string("mail")])),
            connector(3, action: "grant", .object(["connector": .string("mail"), "scope": .string("mail.write")])),
        ]
        let state = ConnectorStates.current(events: events)["mail"]!
        XCTAssertEqual(state.status, .connected)
        XCTAssertEqual(state.scopes, ["mail.read", "mail.write"])
        XCTAssertNil(state.lastError)
    }

    func testSeenDedupAndCapAt200() {
        var events = [connect(1, "calendar")]
        let many = (0..<150).map { JSONValue.string("id-\($0)") }
        events.append(connector(2, action: "seen", .object(["connector": .string("calendar"), "ids": .array(many)])))
        events.append(connector(3, action: "seen", .object(["connector": .string("calendar"), "ids": .array(many)])))
        var state = ConnectorStates.current(events: events)["calendar"]!
        XCTAssertEqual(state.seen.count, 150, "重复 id 去重")
        let more = (150..<260).map { JSONValue.string("id-\($0)") }
        events.append(connector(4, action: "seen", .object(["connector": .string("calendar"), "ids": .array(more)])))
        state = ConnectorStates.current(events: events)["calendar"]!
        XCTAssertEqual(state.seen.count, ConnectorStates.seenLimit)
        XCTAssertEqual(state.seen.last, "id-259", "保留最近 200")
        XCTAssertFalse(state.seen.contains("id-0"))
    }

    func testEffectiveScopes() {
        XCTAssertEqual(ConnectorStates.effectiveScopes(connector: "calendar", tool: "calendar.create_event"), ["calendar.write"])
        XCTAssertEqual(ConnectorStates.effectiveScopes(connector: "mail", tool: "mail.send"), ["mail.write"])
        XCTAssertEqual(ConnectorStates.effectiveScopes(connector: "calendar", tool: "mail.send"), [])
        XCTAssertEqual(ConnectorStates.effectiveScopes(connector: "nope", tool: "x"), [])
    }

    func testCanonicalJSONRoundtrip() {
        let events = [connect(1), connector(2, action: "grant", .object(["connector": .string("calendar"), "scope": .string("calendar.write")]))]
        let state = ConnectorStates.current(events: events)["calendar"]!
        let canonical = state.canonicalJSON
        XCTAssertTrue(canonical.contains("\"epoch\":1"))
        let back = ConnectorState.decode(canonicalJSON: canonical)
        XCTAssertEqual(back, state)
        XCTAssertNil(ConnectorState.decode(canonicalJSON: "{\"id\":\"\"}"))
        XCTAssertNil(ConnectorState.decode(canonicalJSON: "not json"))
    }

    func testUpdatedAtTracksLatestEvent() {
        let events = [
            connect(1, ts: "2026-12-15T10:00:00.000+08:00"),
            connector(2, action: "seen", .object(["connector": .string("calendar"), "ids": .array([.string("x")])]), ts: "2026-12-16T11:00:00.000+08:00"),
        ]
        let state = ConnectorStates.current(events: events)["calendar"]!
        XCTAssertEqual(state.updatedAt, "2026-12-16T11:00:00.000+08:00")
        XCTAssertEqual(state.connectedAt, "2026-12-15T10:00:00.000+08:00")
    }
}
