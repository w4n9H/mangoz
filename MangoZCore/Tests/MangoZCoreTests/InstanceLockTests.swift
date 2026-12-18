import XCTest
@testable import MangoZCore

final class InstanceLockTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-lock-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testSecondAcquireFailsUntilReleased() throws {
        let url = AppPaths.lockFile(root: root)
        let first = try InstanceLock(url: url)
        XCTAssertTrue(first.isHeld)

        XCTAssertThrowsError(try InstanceLock(url: url)) { error in
            XCTAssertEqual(error as? InstanceLockError, .alreadyLocked(path: url.path))
        }

        first.release()
        XCTAssertFalse(first.isHeld)
        let second = try InstanceLock(url: url)
        XCTAssertTrue(second.isHeld)
        second.release()
    }

    func testReleaseIsIdempotent() throws {
        let lock = try InstanceLock(url: AppPaths.lockFile(root: root))
        lock.release()
        lock.release()
        XCTAssertFalse(lock.isHeld)
    }
}
