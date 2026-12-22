import XCTest
@testable import MangoZCore

/// P7.2 §4.2 / §4.4 连接器计划：动态档位、scope 检查、幂等键、preview、读回断言与指针校验。
final class ConnectorPlanTests: XCTestCase {
    private let calendar = ConnectorManifests.calendar
    private let mail = ConnectorManifests.mail
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let now: Date = {
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        comps.year = 2026
        comps.month = 12
        comps.day = 17
        comps.hour = 10
        return comps.date!
    }()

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
        let preview = ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.create_event", args: args, now: now, timeZone: tz)
        XCTAssertNotNil(preview)
        XCTAssertEqual(preview?.title, "改日历：新建日程")
        XCTAssertEqual(preview?.lines, ["标题：看牙医", "时间：明天 14:00–15:00", "日历：个人", "备注：带病历"])
        XCTAssertEqual(preview?.effect, "会写进你的日历")

        // 缺字段 / end 不晚于 start / 空白 → nil
        XCTAssertNil(ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.create_event", args: .object(["title": .string("x")]), now: now, timeZone: tz))
        XCTAssertNil(ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.create_event", args: .object([
            "title": .string("x"), "start": .string("2026-12-18T15:00:00+08:00"), "end": .string("2026-12-18T14:00:00+08:00"),
        ]), now: now, timeZone: tz))
        XCTAssertNil(ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.create_event", args: .object([
            "title": .string("   "), "start": .string("a"), "end": .string("b"),
        ]), now: now, timeZone: tz))
    }

    func testPreviewDeleteEvent() {
        let args: JSONValue = .object(["event_id": .string("evt-1"), "title": .string("评审"), "start": .string("2026-12-18T10:00:00+08:00")])
        let preview = ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.delete_event", args: args, now: now, timeZone: tz)
        XCTAssertEqual(preview?.title, "改日历：删除日程")
        XCTAssertEqual(preview?.lines, ["日程：评审", "时间：明天 10:00", "删除后不可撤回"])
        XCTAssertEqual(preview?.effect, "删掉就回不来了（要确认两次）")
        let fallback = ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.delete_event", args: .object(["event_id": .string("evt-1")]), now: now, timeZone: tz)
        XCTAssertEqual(fallback?.lines.first, "日程：evt-1")
        XCTAssertNil(ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.delete_event", args: .object([:]), now: now, timeZone: tz))
    }

    func testPreviewMailSend() {
        let longBody = String(repeating: "嗯", count: 150)
        let args: JSONValue = .object([
            "to": .string("friend@qq.com"), "subject": .string("聚会"), "body": .string(longBody),
        ])
        let preview = ConnectorPlan.makePreview(manifest: mail, tool: "mail.send", args: args, now: now, timeZone: tz)
        XCTAssertEqual(preview?.title, "发邮件")
        XCTAssertEqual(preview?.lines[0], "收件人：friend@qq.com")
        XCTAssertEqual(preview?.lines[1], "主题：聚会")
        XCTAssertTrue(preview?.lines[2].hasPrefix("正文：") ?? false)
        XCTAssertTrue(preview?.lines[2].hasSuffix("…") ?? false)
        XCTAssertEqual(preview?.effect, "发出去收不回")
        // to 不含 @ → nil
        XCTAssertNil(ConnectorPlan.makePreview(manifest: mail, tool: "mail.send", args: .object([
            "to": .string("friend"), "subject": .string("s"), "body": .string("b"),
        ]), now: now, timeZone: tz))
        XCTAssertNil(ConnectorPlan.makePreview(manifest: mail, tool: "mail.send", args: .object([
            "to": .string("a@b.com"), "subject": .string("s"),
        ]), now: now, timeZone: tz))
    }

    func testPreviewUnknownTool() {
        XCTAssertNil(ConnectorPlan.makePreview(manifest: calendar, tool: "nope", args: .object([:]), now: now, timeZone: tz))
        let read = ConnectorPlan.makePreview(manifest: calendar, tool: "calendar.list_events", args: .object([:]), now: now, timeZone: tz)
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

    // MARK: - P7.4 读结果组装 / 指针落表

    func testAssembleReadPointersAndStoredPointerJSON() {
        let state = ConnectorState(
            id: "calendar", status: .connected, scopes: ["calendar.read"], epoch: 3
        )
        let content = "{\"events\":[{\"event_id\":\"evt-1\",\"title\":\"评审\",\"etag\":\"e1\"},{\"event_id\":\"evt-2\",\"etag\":\"e2\",\"url\":\"https://cal/x\"},{\"title\":\"no-id\"}]}"
        let result = ConnectorPlan.assembleRead(
            connector: "calendar", tool: "calendar.list_events", content: content,
            state: state, now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(result.items.count, 3)
        XCTAssertEqual(result.pointers.count, 2)
        let p = result.pointers[0]
        XCTAssertTrue(p.id.hasPrefix("cp_"), p.id)
        XCTAssertEqual(p.id, ConnectorPlan.pointerID(connector: "calendar", externalID: "evt-1"))
        XCTAssertEqual(p.connector, "calendar")
        XCTAssertEqual(p.etag, "e1")
        XCTAssertEqual(p.epoch, 3)
        XCTAssertNil(p.url)
        XCTAssertEqual(result.pointers[1].url, "https://cal/x")

        let json = result.json
        XCTAssertEqual(json["connector"]?.stringValue, "calendar")
        XCTAssertEqual(json["tool"]?.stringValue, "calendar.list_events")
        XCTAssertEqual(json["items"]?.arrayValue?.count, 3)
        XCTAssertEqual(json["pointers"]?.arrayValue?.count, 2)
        XCTAssertFalse(json["observed_at"]?.stringValue?.isEmpty ?? true)
        XCTAssertTrue(result.text.contains("\"observed_at\""), result.text)

        let stored = result.storedPointers[0]
        let ref = try! XCTUnwrap(stored["ref"]?.stringValue)
        XCTAssertEqual(ref, ConnectorPlan.pointerRef(connector: "calendar", epoch: 3, pointerID: p.id))
        let parsed = try! XCTUnwrap(ConnectorPlan.parsePointerRef(ref))
        XCTAssertEqual(parsed.connector, "calendar")
        XCTAssertEqual(parsed.epoch, 3)
        XCTAssertEqual(parsed.id, p.id)
        let cp = try! XCTUnwrap(ConnectorPlan.storedConnectorPointer(
            id: p.id, ref: ref, hash: try! XCTUnwrap(stored["hash"]?.stringValue)
        ))
        XCTAssertEqual(cp, p)
        XCTAssertNil(ConnectorPlan.parsePointerRef("note.txt"))
        XCTAssertNil(ConnectorPlan.parsePointerRef("connector::1:cp_1"))
        XCTAssertNil(ConnectorPlan.storedConnectorPointer(id: "p_1", ref: "note.txt", hash: "h"))

        let mail = ConnectorPlan.assembleRead(
            connector: "mail", tool: "mail.list_unread",
            content: "{\"messages\":[{\"id\":\"101\",\"message_id\":\"<m1@qq>\"}]}",
            state: ConnectorState(id: "mail", status: .connected, scopes: ["mail.read"], epoch: 1),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(mail.items.count, 1)
        XCTAssertEqual(mail.pointers.count, 1)
        XCTAssertEqual(mail.pointers[0].connector, "mail")
        XCTAssertEqual(mail.pointers[0].etag, "<m1@qq>")

        let single = ConnectorPlan.assembleRead(
            connector: "mail", tool: "mail.read",
            content: "{\"id\":\"101\",\"message_id\":\"<m1@qq>\",\"body\":\"hi\"}",
            state: ConnectorState(id: "mail", status: .connected, scopes: ["mail.read"], epoch: 1),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(single.items.count, 1)
        XCTAssertEqual(single.pointers.count, 1)

        let raw = ConnectorPlan.assembleRead(
            connector: "mail", tool: "mail.read", content: "not-json",
            state: ConnectorState(id: "mail", status: .connected, scopes: ["mail.read"], epoch: 1),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertTrue(raw.items.isEmpty)
        XCTAssertTrue(raw.pointers.isEmpty)
        XCTAssertTrue(raw.storedPointers.isEmpty)
    }
}
