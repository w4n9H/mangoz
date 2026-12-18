import XCTest
import MangoZKit
@testable import MangoZCore

final class AppPathsTests: XCTestCase {
    func testDefaultRootIsDotMangozUnderHome() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let expected = home.appending(path: ".mangoz", directoryHint: .isDirectory)
        XCTAssertEqual(AppPaths.defaultRoot.standardizedFileURL.path, expected.standardizedFileURL.path)
        XCTAssertEqual(AppPaths.defaultRoot.lastPathComponent, ".mangoz")
        XCTAssertTrue(AppPaths.defaultRoot.isFileURL)
    }

    func testCoreLinksKit() {
        XCTAssertEqual(MangoZKitIdentity.module, "MangoZKit")
    }
}
