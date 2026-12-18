import XCTest
@testable import MangoZCore

final class SettingsKeyTests: XCTestCase {
    func testAPIKeyStateTextsAndAlert() {
        XCTAssertEqual(APIKeyState.configured.text, "已配")
        XCTAssertEqual(APIKeyState.missing.text, "未配")
        XCTAssertEqual(APIKeyState.rejected.text, "校验失败")
        XCTAssertFalse(APIKeyState.configured.isAlert)
        XCTAssertFalse(APIKeyState.missing.isAlert)
        XCTAssertTrue(APIKeyState.rejected.isAlert)
    }

    func testSaveEmptyKeyRejectedWithoutTouchingKeychain() {
        XCTAssertThrowsError(try MiniMaxKeychain.saveAPIKey("  \n ")) { error in
            XCTAssertEqual(error as? MiniMaxKeychain.KeychainError, .emptyKey)
        }
    }
}
