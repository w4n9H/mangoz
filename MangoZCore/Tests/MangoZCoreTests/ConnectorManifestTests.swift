import XCTest
@testable import MangoZCore

/// P7.2 §4.1 连接器 manifest：唯一事实表（日历 / 邮件 / 备忘录 / 音乐 / 快捷指令 / Safari / 地图 / 天气）与错误码。
final class ConnectorManifestTests: XCTestCase {
    func testManifestCatalog() {
        XCTAssertEqual(
            ConnectorManifests.all.map(\.id),
            ["calendar", "mail", "notes", "music", "shortcuts", "safari", "maps", "weather"]
        )
        XCTAssertEqual(ConnectorManifests.manifest(id: "calendar")?.name, "日历")
        XCTAssertEqual(ConnectorManifests.manifest(id: "mail")?.name, "邮件")
        XCTAssertEqual(ConnectorManifests.manifest(id: "notes")?.name, "备忘录")
        XCTAssertEqual(ConnectorManifests.manifest(id: "music")?.name, "音乐")
        XCTAssertEqual(ConnectorManifests.manifest(id: "shortcuts")?.name, "快捷指令")
        XCTAssertEqual(ConnectorManifests.manifest(id: "safari")?.name, "Safari")
        XCTAssertEqual(ConnectorManifests.manifest(id: "maps")?.name, "地图")
        XCTAssertEqual(ConnectorManifests.manifest(id: "weather")?.name, "天气")
        for removed in ["reminders", "contacts", "photos", "messages"] {
            XCTAssertNil(ConnectorManifests.manifest(id: removed), removed)
        }
        XCTAssertNil(ConnectorManifests.manifest(id: "wechat"))
        XCTAssertNil(ConnectorManifests.manifest(id: ""))
    }

    func testCalendarManifest() {
        let m = ConnectorManifests.calendar
        XCTAssertEqual(m.auth, .systemPermission)
        XCTAssertEqual(m.scopes.map(\.id), ["calendar.read", "calendar.write"])
        XCTAssertEqual(m.scope("calendar.read")?.title, "查看你未来 60 天日程（只读：不新建、不修改、不删除）")
        XCTAssertEqual(m.scope("calendar.write")?.title, "创建 / 删除日程（每次都要你确认；删除要确认两次）")
        XCTAssertEqual(m.scope("calendar.read")?.isWrite, false)
        XCTAssertEqual(m.scope("calendar.write")?.isWrite, true)
        XCTAssertEqual(m.readScopes, ["calendar.read"])
        XCTAssertEqual(m.writeScopes, ["calendar.write"])
        XCTAssertEqual(m.defaultScopes, ["calendar.read", "calendar.write"])

        XCTAssertEqual(m.tools.map(\.name), ["calendar.list_events", "calendar.create_event", "calendar.delete_event"])
        XCTAssertEqual(m.tool("calendar.list_events")?.effect, .read)
        XCTAssertEqual(m.tool("calendar.list_events")?.scope, "calendar.read")
        XCTAssertEqual(m.tool("calendar.create_event")?.effect, .external)
        XCTAssertEqual(m.tool("calendar.create_event")?.scope, "calendar.write")
        XCTAssertEqual(m.tool("calendar.create_event")?.idempotent, true)
        XCTAssertEqual(m.tool("calendar.create_event")?.irreversible, false)
        XCTAssertEqual(m.tool("calendar.delete_event")?.effect, .irreversible)
        XCTAssertEqual(m.tool("calendar.delete_event")?.irreversible, true)
        XCTAssertNil(m.tool("calendar.nope"))

        XCTAssertEqual(m.events.map(\.id), ["calendar.event_near"])
        XCTAssertEqual(m.events.first?.pollMinutes, 5)
    }

    func testMailManifest() {
        let m = ConnectorManifests.mail
        XCTAssertEqual(m.auth, .password)
        XCTAssertEqual(m.scope("mail.read")?.title, "读取收件箱里最近的邮件（只读：不发信、不删除、不点链接）")
        XCTAssertEqual(m.scope("mail.write")?.title, "代你发邮件（每次都要你确认，发完给回执）")
        XCTAssertEqual(m.defaultScopes, ["mail.read", "mail.write"])
        XCTAssertEqual(m.tools.map(\.name), ["mail.list_unread", "mail.search", "mail.read", "mail.send"])
        for name in ["mail.list_unread", "mail.search", "mail.read"] {
            XCTAssertEqual(m.tool(name)?.effect, .read, name)
            XCTAssertEqual(m.tool(name)?.scope, "mail.read", name)
            XCTAssertEqual(m.tool(name)?.irreversible, false, name)
        }
        XCTAssertEqual(m.tool("mail.send")?.effect, .external)
        XCTAssertEqual(m.tool("mail.send")?.scope, "mail.write")
        XCTAssertEqual(m.tool("mail.send")?.idempotent, true)
        XCTAssertEqual(m.events.map(\.id), ["mail.new_message"])
        XCTAssertEqual(m.events.first?.pollMinutes, 10)
    }

    func testManifestCodableRoundtrip() throws {
        for m in ConnectorManifests.all {
            let data = try JSONEncoder().encode(m)
            let back = try JSONDecoder().decode(ConnectorManifest.self, from: data)
            XCTAssertEqual(back, m)
        }
    }

    func testErrorCodesAndMessages() {
        let codes = ConnectorErrorCode.allCases.map(\.rawValue)
        for expected in [
            "connector_unknown", "connector_not_connected", "connector_expired",
            "scope_denied", "args_invalid", "unknown_tool", "connector_write_failed",
            "write_unverified", "capability_disabled", "connector_timeout",
        ] {
            XCTAssertTrue(codes.contains(expected), expected)
        }
        for code in ConnectorErrorCode.allCases {
            XCTAssertFalse(code.message.isEmpty, code.rawValue)
        }
        XCTAssertEqual(ConnectorErrorCode.connectorExpired.message, "连接器授权过期了，重新连一下；在此之前不会假装还能查。")
    }


    func testSystemConnectorManifestsAreSelfConsistent() {
        for manifest in ConnectorManifests.all {
            XCTAssertFalse(manifest.id.isEmpty)
            XCTAssertFalse(manifest.name.isEmpty)
            // manifest 声明的工具 / 事件 / 快照都必须引用自己声明的 scope
            let scopeIDs = Set(manifest.scopes.map(\.id))
            XCTAssertFalse(manifest.tools.isEmpty, manifest.id)
            for tool in manifest.tools {
                XCTAssertTrue(tool.name.hasPrefix(manifest.id + "."), "\(manifest.id): \(tool.name)")
                XCTAssertTrue(scopeIDs.contains(tool.scope), "\(manifest.id): \(tool.scope)")
                if tool.effect != .read, manifest.id != "calendar", manifest.id != "mail" {
                    XCTAssertNotNil(tool.preview, "\(tool.name) 写动作应有声明式审批卡")
                }
            }
            for event in manifest.events {
                if let poll = event.poll {
                    let tool = manifest.tool(poll.tool)
                    XCTAssertEqual(tool?.effect, .read, "\(manifest.id): 轮询必须用只读工具")
                    XCTAssertFalse(poll.idKeys.isEmpty, manifest.id)
                    XCTAssertFalse(poll.batchTemplate.isEmpty, manifest.id)
                }
            }
            if let snapshot = manifest.snapshot {
                XCTAssertTrue(scopeIDs.contains(snapshot.scope), manifest.id)
                XCTAssertEqual(manifest.tool(snapshot.tool)?.effect, .read, manifest.id)
            }
        }
    }

    func testSystemConnectorAuthKinds() {
        XCTAssertEqual(ConnectorManifests.notes.auth, .automation)
        XCTAssertEqual(ConnectorManifests.music.auth, .automation)
        XCTAssertEqual(ConnectorManifests.shortcuts.auth, .automation)
        XCTAssertEqual(ConnectorManifests.safari.auth, .automation)
        XCTAssertEqual(ConnectorManifests.maps.auth, .local)
        XCTAssertEqual(ConnectorManifests.weather.auth, .local)
        XCTAssertEqual(ConnectorManifests.notes.tool("notes.create")?.idempotent, true)
        XCTAssertEqual(ConnectorManifests.music.tools.map(\.name), ["music.now_playing", "music.search", "music.playlists", "music.playlist_tracks", "music.play", "music.playpause", "music.next", "music.previous", "music.create_playlist", "music.add_to_playlist", "music.remove_from_playlist", "music.delete_playlist"])
        XCTAssertEqual(ConnectorManifests.music.tool("music.playlists")?.effect, .read)
        XCTAssertEqual(ConnectorManifests.music.tool("music.playlist_tracks")?.effect, .read)
        XCTAssertEqual(ConnectorManifests.music.tool("music.playlists")?.scope, "music.read")
        XCTAssertEqual(ConnectorManifests.music.tool("music.create_playlist")?.effect, .external)
        XCTAssertEqual(ConnectorManifests.music.tool("music.add_to_playlist")?.effect, .external)
        XCTAssertEqual(ConnectorManifests.music.tool("music.remove_from_playlist")?.effect, .external)
        XCTAssertEqual(ConnectorManifests.music.tool("music.create_playlist")?.scope, "music.control")
        XCTAssertEqual(ConnectorManifests.music.tool("music.delete_playlist")?.effect, .irreversible)
        XCTAssertEqual(ConnectorManifests.music.tool("music.delete_playlist")?.irreversible, true)
        XCTAssertTrue(ConnectorManifests.music.tool("music.create_playlist")?.argsHint?.contains("name") == true)
        XCTAssertTrue(ConnectorManifests.music.tool("music.add_to_playlist")?.argsHint?.contains("songs") == true)
        XCTAssertNil(ConnectorManifests.music.tool("music.now_playing")?.argsHint)
        XCTAssertEqual(ConnectorManifests.shortcuts.tools.map(\.name), ["shortcuts.list", "shortcuts.run"])
        XCTAssertEqual(ConnectorManifests.safari.tools.map(\.name), ["safari.list_tabs", "safari.current_page", "safari.open_url"])
        XCTAssertEqual(ConnectorManifests.safari.tool("safari.open_url")?.effect, .external)
        XCTAssertEqual(ConnectorManifests.safari.tool("safari.open_url")?.scope, "safari.write")
        XCTAssertTrue(ConnectorManifests.safari.events.isEmpty)
        XCTAssertEqual(ConnectorManifests.maps.tools.map(\.name), ["maps.search", "maps.directions"])
        XCTAssertEqual(ConnectorManifests.maps.tool("maps.search")?.effect, .external)
        XCTAssertEqual(ConnectorManifests.maps.tool("maps.directions")?.scope, "maps.open")
        XCTAssertEqual(ConnectorManifests.maps.scope("maps.open")?.isWrite, true)
        XCTAssertTrue(ConnectorManifests.maps.events.isEmpty)
        XCTAssertEqual(ConnectorManifests.weather.tools.map(\.name), ["weather.current", "weather.forecast"])
        for name in ["weather.current", "weather.forecast"] {
            XCTAssertEqual(ConnectorManifests.weather.tool(name)?.effect, .read, name)
            XCTAssertEqual(ConnectorManifests.weather.tool(name)?.scope, "weather.read", name)
        }
        XCTAssertEqual(ConnectorManifests.weather.scopes.map(\.id), ["weather.read"])
        XCTAssertTrue(ConnectorManifests.weather.events.isEmpty)
        XCTAssertNil(ConnectorManifests.weather.snapshot)
    }
}
