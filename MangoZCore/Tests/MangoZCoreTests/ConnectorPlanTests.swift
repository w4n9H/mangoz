import XCTest
@testable import MangoZCore

/// P7.2 §4.2 / §4.4 连接器计划：动态档位、scope 检查、幂等键、preview、读回断言与指针校验。
final class ConnectorPlanTests: XCTestCase {
    private let calendar = ConnectorManifests.calendar
    private let mail = ConnectorManifests.mail

    func testResolveEffect() {
        XCTAssertEqual(ConnectorPlan.resolveEffect(manifest: calendar, tool: "calendar.list_events"), .read)
        XCTAssertEqual(ConnectorPlan.resolveEffect(manifest: calendar, tool: "calendar.create_event"), .external)
        XCTAssertEqual(ConnectorPlan.resolveEffect(manifest: calendar, tool: "calendar.delete_event"), .irreversible)
        XCTAssertEqual(ConnectorPlan.resolveEffect(manifest: mail, tool: "mail.read"), .read)
        XCTAssertEqual(ConnectorPlan.resolveEffect(manifest: mail, tool: "mail.send"), .external)
        XCTAssertNil(ConnectorPlan.resolveEffect(manifest: mail, tool: "calendar.list_events"))
    }

    func testIdempotencyKey() {
        XCTAssertEqual(ConnectorPlan.idempotencyKey(callSeq: 42), "cc_42")
        XCTAssertEqual(ConnectorPlan.idempotencyKey(callSeq: 0), "cc_0")
    }

    func testMissingScope() {
        let state = ConnectorState(id: "calendar", status: .connected, scopes: ["calendar.read"], epoch: 1)
        XCTAssertNil(ConnectorPlan.missingScope(manifest: calendar, tool: "calendar.list_events", state: state))
        XCTAssertEqual(ConnectorPlan.missingScope(manifest: calendar, tool: "calendar.create_event", state: state), "calendar.write")
        XCTAssertEqual(ConnectorPlan.missingScope(manifest: calendar, tool: "calendar.delete_event", state: state), "calendar.write")
        XCTAssertNil(ConnectorPlan.missingScope(manifest: calendar, tool: "unknown", state: state))
        var full = state
        full.scopes.append("calendar.write")
        XCTAssertNil(ConnectorPlan.missingScope(manifest: calendar, tool: "calendar.create_event", state: full))
    }

    func testPreviewCreateEvent() {
        let args: JSONValue = .object([
            "title": .string("  看牙医 "),
            "start": .string("2026-12-18T14:00:00+08:00"),
            "end": .string("2026-12-18T15:00:00+08:00"),
            "calendar": .string("个人"),
            "notes": .string("带病历"),
        ])
        let preview = ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.create_event", args: args)
        XCTAssertNotNil(preview)
        XCTAssertEqual(preview?.title, "改日历：新建日程")
        XCTAssertEqual(preview?.lines, ["标题：看牙医", "时间：2026-12-18T14:00:00+08:00 ~ 2026-12-18T15:00:00+08:00", "日历：个人", "备注：带病历"])
        XCTAssertEqual(preview?.effect, "会写进你的日历")

        // 缺字段 / end 不晚于 start / 空白 → nil
        XCTAssertNil(ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.create_event", args: .object(["title": .string("x")])))
        XCTAssertNil(ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.create_event", args: .object([
            "title": .string("x"), "start": .string("2026-12-18T15:00:00+08:00"), "end": .string("2026-12-18T14:00:00+08:00"),
        ])))
        XCTAssertNil(ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.create_event", args: .object([
            "title": .string("   "), "start": .string("a"), "end": .string("b"),
        ])))
    }

    func testPreviewDeleteEvent() {
        let args: JSONValue = .object(["event_id": .string("evt-1"), "title": .string("评审"), "start": .string("2026-12-18T10:00:00+08:00")])
        let preview = ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.delete_event", args: args)
        XCTAssertEqual(preview?.title, "改日历：删除日程")
        XCTAssertEqual(preview?.lines, ["日程：评审", "时间：2026-12-18T10:00:00+08:00", "删除后不可撤回"])
        XCTAssertEqual(preview?.effect, "删掉就回不来了（要确认两次）")
        let fallback = ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.delete_event", args: .object(["event_id": .string("evt-1")]))
        XCTAssertEqual(fallback?.lines.first, "日程：evt-1")
        XCTAssertNil(ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.delete_event", args: .object([:])))
    }

    func testPreviewMailSend() {
        let longBody = String(repeating: "嗯", count: 150)
        let args: JSONValue = .object([
            "to": .string("friend@qq.com"), "subject": .string("聚会"), "body": .string(longBody),
        ])
        let preview = ConnectorPlan.makePreview(manifest: mail, tool: "mail.send", args: args)
        XCTAssertEqual(preview?.title, "发邮件")
        XCTAssertEqual(preview?.lines[0], "收件人：friend@qq.com")
        XCTAssertEqual(preview?.lines[1], "主题：聚会")
        XCTAssertTrue(preview?.lines[2].hasPrefix("正文：") ?? false)
        XCTAssertTrue(preview?.lines[2].hasSuffix("…") ?? false)
        XCTAssertEqual(preview?.effect, "发出去收不回")
        // to 不含 @ → nil
        XCTAssertNil(ConnectorPlan.makePreview(manifest: mail, tool: "mail.send", args: .object([
            "to": .string("friend"), "subject": .string("s"), "body": .string("b"),
        ])))
        XCTAssertNil(ConnectorPlan.makePreview(manifest: mail, tool: "mail.send", args: .object([
            "to": .string("a@b.com"), "subject": .string("s"),
        ])))
    }

    func testPreviewUnknownTool() {
        XCTAssertNil(ConnectorPlan.makePreview(manifest: calendar, tool: "nope", args: .object([:])))
        let read = ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.list_events", args: .object([:]))
        XCTAssertEqual(read?.effect, "只读")
    }

    func testReadbackMatches() {
        let expected: JSONValue = .object([
            "event_id": .string("evt-1"), "title": .string("评审"), "start": .string("2026-12-18T10:00:00+08:00"),
        ])
        XCTAssertTrue(ConnectorPlan.readbackMatches(expected: expected, actual: expected))
        XCTAssertTrue(ConnectorPlan.readbackMatches(
            expected: .object(["event_id": .string("evt-1")]),
            actual: .object(["event_id": .string("evt-1"), "title": .string("x")])
        ))
        XCTAssertFalse(ConnectorPlan.readbackMatches(expected: expected, actual: .object(["event_id": .string("evt-2")])))
        XCTAssertFalse(ConnectorPlan.readbackMatches(
            expected: expected,
            actual: .object(["event_id": .string("evt-1"), "title": .string("别的")])
        ))
        XCTAssertFalse(ConnectorPlan.readbackMatches(
            expected: expected,
            actual: .object(["event_id": .string("evt-1"), "title": .string("评审"), "start": .string("other")])
        ))
        XCTAssertFalse(ConnectorPlan.readbackMatches(expected: expected, actual: .null))
    }

    func testReadbackGone() {
        XCTAssertTrue(ConnectorPlan.readbackGone(nil))
        XCTAssertTrue(ConnectorPlan.readbackGone(.object(["exists": .bool(false)])))
        XCTAssertFalse(ConnectorPlan.readbackGone(.object(["exists": .bool(true)])))
        XCTAssertFalse(ConnectorPlan.readbackGone(.object(["event_id": .string("evt-1")])))
    }

    func testConnectorPointerVerify() {
        let p = ConnectorPointer(id: "cal:evt-1", connector: "calendar", etag: "e1", epoch: 2, url: "https://x")
        let json = p.json
        XCTAssertEqual(ConnectorPointer(json: json), p)
        XCTAssertNil(ConnectorPointer(json: .object(["id": .string("x")])))
        XCTAssertNil(ConnectorPointer(json: .object(["id": .string(""), "connector": .string("calendar"), "etag": .string("e"), "epoch": .int(1)])))

        XCTAssertEqual(p.verify(epoch: 2, currentEtag: "e1"), .ok)
        XCTAssertEqual(p.verify(epoch: 3, currentEtag: "e1"), .revoked)
        XCTAssertEqual(p.verify(epoch: 2, currentEtag: "e2"), .stale)
        XCTAssertEqual(p.verify(epoch: 2, currentEtag: nil), .stale)

        let connected = ConnectorState(id: "calendar", status: .connected, scopes: ["calendar.read"], epoch: 2)
        XCTAssertEqual(p.verify(state: connected, currentEtag: "e1"), .ok)
        XCTAssertEqual(p.verify(state: nil, currentEtag: "e1"), .revoked)
        var expired = connected
        expired.status = .expired
        XCTAssertEqual(p.verify(state: expired, currentEtag: "e1"), .revoked)
        var newer = connected
        newer.epoch = 3
        XCTAssertEqual(p.verify(state: newer, currentEtag: "e1"), .revoked)
    }
}
