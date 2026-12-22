import XCTest
@testable import MangoZCore

/// P7.2 §4.1 连接器 manifest：唯一事实表（日历 / 邮件）与错误码。
final class ConnectorManifestTests: XCTestCase {
    func testManifestCatalog() {
        XCTAssertEqual(ConnectorManifests.all.map(\.id), ["calendar", "mail"])
        XCTAssertEqual(ConnectorManifests.manifest(id: "calendar")?.name, "日历")
        XCTAssertEqual(ConnectorManifests.manifest(id: "mail")?.name, "邮件")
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
}
