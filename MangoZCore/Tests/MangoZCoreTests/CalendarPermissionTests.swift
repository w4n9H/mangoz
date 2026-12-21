import XCTest
import EventKit
@testable import MangoZCore

/// 系统日历权限提示口径：已拒绝 / 受限时给出「去系统设置」指引；未决定 / 已授权不拦。
final class CalendarPermissionTests: XCTestCase {
    func testDeniedOrRestrictedGivesSettingsMessage() {
        for status in [EKAuthorizationStatus.denied, .restricted] {
            let message = CalendarPermissionCopy.blockedMessage(for: status)
            XCTAssertEqual(message, CalendarPermissionCopy.deniedMessage)
            XCTAssertTrue(message?.contains("系统设置") == true)
            XCTAssertTrue(message?.contains("日历") == true)
            XCTAssertTrue(message?.contains("重新连接") == true)
        }
    }

    func testFullAccessAndNotDeterminedNotBlocked() {
        XCTAssertNil(CalendarPermissionCopy.blockedMessage(for: .fullAccess))
        XCTAssertNil(CalendarPermissionCopy.blockedMessage(for: .notDetermined))
        XCTAssertNil(CalendarPermissionCopy.blockedMessage(for: .writeOnly))
    }

    func testNotGrantedMessagePointsToSettings() {
        XCTAssertTrue(CalendarPermissionCopy.notGrantedMessage.contains("系统设置"))
        XCTAssertTrue(CalendarPermissionCopy.notGrantedMessage.contains("重新连接"))
    }
}
