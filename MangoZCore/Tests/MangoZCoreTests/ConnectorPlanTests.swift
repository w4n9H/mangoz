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

    // MARK: - 声明式审批卡（新连接器）

    func testDeclarativePreviews() {
        let maps = ConnectorManifests.maps
        let search = ConnectorPlan.makePreview(
            manifest: maps, tool: "maps.search",
            args: .object(["query": .string("  咖啡店 ")]), now: now, timeZone: tz
        )
        XCTAssertEqual(search?.title, "在地图搜地点")
        XCTAssertEqual(search?.lines, ["搜什么：咖啡店"])
        XCTAssertEqual(search?.effect, "会打开地图 App 搜索这个地点")
        XCTAssertNil(ConnectorPlan.makePreview(
            manifest: maps, tool: "maps.search",
            args: .object([:]), now: now, timeZone: tz
        ))
        let directions = ConnectorPlan.makePreview(
            manifest: maps, tool: "maps.directions",
            args: .object(["to": .string("天安门"), "mode": .string("walking")]),
            now: now, timeZone: tz
        )
        XCTAssertEqual(directions?.title, "在地图规划路线")
        XCTAssertEqual(directions?.lines, ["终点：天安门", "方式：walking"])
        XCTAssertNil(ConnectorPlan.makePreview(
            manifest: maps, tool: "maps.directions",
            args: .object(["from": .string("家")]), now: now, timeZone: tz
        ))

        let notes = ConnectorManifests.notes
        let longBody = String(repeating: "字", count: 200)
        let note = ConnectorPlan.makePreview(
            manifest: notes, tool: "notes.create",
            args: .object(["title": .string("会议纪要"), "body": .string(longBody)]),
            now: now, timeZone: tz
        )
        XCTAssertEqual(note?.title, "改备忘录：新建备忘录")
        XCTAssertEqual(note?.lines.count, 2)
        XCTAssertTrue(note?.lines[1].hasSuffix("…") ?? false)
        XCTAssertTrue(note?.lines[1].hasPrefix("正文：") ?? false)

        let shortcuts = ConnectorManifests.shortcuts
        let run = ConnectorPlan.makePreview(
            manifest: shortcuts, tool: "shortcuts.run",
            args: .object(["name": .string("早上好")]), now: now, timeZone: tz
        )
        XCTAssertEqual(run?.title, "运行快捷指令")
        XCTAssertEqual(run?.lines, ["快捷指令：早上好"])
        XCTAssertNil(ConnectorPlan.makePreview(
            manifest: shortcuts, tool: "shortcuts.run",
            args: .object([:]), now: now, timeZone: tz
        ))

        let safari = ConnectorManifests.safari
        let open = ConnectorPlan.makePreview(
            manifest: safari, tool: "safari.open_url",
            args: .object(["url": .string("https://example.com/page")]),
            now: now, timeZone: tz
        )
        XCTAssertEqual(open?.title, "在 Safari 打开网页")
        XCTAssertEqual(open?.lines, ["网址：https://example.com/page"])
        XCTAssertEqual(open?.effect, "会在 Safari 里打开这个网页")
        XCTAssertNil(ConnectorPlan.makePreview(
            manifest: safari, tool: "safari.open_url",
            args: .object([:]), now: now, timeZone: tz
        ))

        // 无字段的写动作（音乐播放控制）也能出卡
        let music = ConnectorManifests.music
        let play = ConnectorPlan.makePreview(
            manifest: music, tool: "music.playpause", args: .object([:]), now: now, timeZone: tz
        )
        XCTAssertEqual(play?.title, "控制音乐：播放 / 暂停")
        XCTAssertEqual(play?.lines, [])
        XCTAssertEqual(play?.effect, "会切换音乐播放状态")
        let song = ConnectorPlan.makePreview(
            manifest: music, tool: "music.play",
            args: .object(["query": .string("晴天"), "artist": .string("周杰伦")]),
            now: now, timeZone: tz
        )
        XCTAssertEqual(song?.title, "控制音乐：点歌播放")
        XCTAssertEqual(song?.lines, ["歌名 / 关键词：晴天", "歌手：周杰伦"])
        XCTAssertEqual(song?.effect, "会切到这首歌并开始播放")
        XCTAssertNil(ConnectorPlan.makePreview(
            manifest: music, tool: "music.play", args: .object([:]), now: now, timeZone: tz
        ))

        // 歌单：批量 songs 数组按「歌手 - 歌名」渲染到审批卡
        let create = ConnectorPlan.makePreview(
            manifest: music, tool: "music.create_playlist",
            args: .object([
                "name": .string("跑步歌单"),
                "songs": .array([
                    .object(["query": .string("晴天"), "artist": .string("周杰伦")]),
                    .string("七里香"),
                ]),
            ]),
            now: now, timeZone: tz
        )
        XCTAssertEqual(create?.title, "音乐歌单：新建歌单")
        XCTAssertEqual(create?.lines, ["歌单名：跑步歌单", "要加的歌：周杰伦 - 晴天、七里香"])
        XCTAssertEqual(create?.effect, "会在「音乐」里新建歌单；带了歌曲会一并加进去")
        let emptyCreate = ConnectorPlan.makePreview(
            manifest: music, tool: "music.create_playlist",
            args: .object(["name": .string("空歌单")]), now: now, timeZone: tz
        )
        XCTAssertEqual(emptyCreate?.lines, ["歌单名：空歌单"])
        XCTAssertNil(ConnectorPlan.makePreview(
            manifest: music, tool: "music.create_playlist",
            args: .object(["name": .string("坏参数"), "songs": .array([.int(1)])]),
            now: now, timeZone: tz
        ))
        XCTAssertNil(ConnectorPlan.makePreview(
            manifest: music, tool: "music.create_playlist", args: .object([:]), now: now, timeZone: tz
        ))
        let addSongs = ConnectorPlan.makePreview(
            manifest: music, tool: "music.add_to_playlist",
            args: .object([
                "playlist": .string("跑步歌单"),
                "songs": .array([.object(["query": .string("晴天"), "artist": .string("周杰伦")])]),
            ]),
            now: now, timeZone: tz
        )
        XCTAssertEqual(addSongs?.title, "音乐歌单：往歌单加歌")
        XCTAssertEqual(addSongs?.lines, ["歌单：跑步歌单", "要加的歌：周杰伦 - 晴天"])
        XCTAssertNil(ConnectorPlan.makePreview(
            manifest: music, tool: "music.add_to_playlist",
            args: .object(["playlist": .string("跑步歌单")]), now: now, timeZone: tz
        ))
        let deletePlaylist = ConnectorPlan.makePreview(
            manifest: music, tool: "music.delete_playlist",
            args: .object(["playlist": .string("跑步歌单")]), now: now, timeZone: tz
        )
        XCTAssertEqual(deletePlaylist?.title, "音乐歌单：删除歌单")
        XCTAssertEqual(deletePlaylist?.lines, ["歌单：跑步歌单"])
        XCTAssertEqual(deletePlaylist?.note, "第一次确认后还会再问一次，第二次批准才删除")
    }

    func testConnectorTemplateRender() {
        let item: JSONValue = .object([
            "title": .string("交水费"),
            "due": .string("2026-12-18T10:30:00+08:00"),
            "start": .string("2026-12-18T11:00:00+08:00"),
            "from": .string("张三"),
            "subject": .string("周会"),
        ])
        XCTAssertEqual(
            ConnectorTemplate.render("{time} {title}", item: item, timeZone: tz),
            "11:00 交水费"
        )
        XCTAssertEqual(
            ConnectorTemplate.render("日历：{title}", item: item, timeZone: tz),
            "日历：交水费"
        )
        XCTAssertEqual(
            ConnectorTemplate.render("{due} {title}", item: item, timeZone: tz),
            "10:30 交水费"
        )
        XCTAssertEqual(
            ConnectorTemplate.render("{from}：{subject}", item: item, timeZone: tz),
            "张三：周会"
        )
        XCTAssertEqual(
            ConnectorTemplate.render("{due} {title}", item: .object(["title": .string("无到期")]), timeZone: tz),
            "无到期"
        )
        XCTAssertEqual(ConnectorTemplate.clockLabel(nil, timeZone: tz), "—")
    }
}
