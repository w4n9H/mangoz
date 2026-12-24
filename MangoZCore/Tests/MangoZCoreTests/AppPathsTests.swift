import XCTest
@testable import MangoZCore

final class AppPathsTests: XCTestCase {
    func testDefaultRootIsDotMangozUnderHome() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let expected = home.appending(path: ".mangoz", directoryHint: .isDirectory)
        XCTAssertEqual(AppPaths.defaultRoot.standardizedFileURL.path, expected.standardizedFileURL.path)
        XCTAssertEqual(AppPaths.defaultRoot.lastPathComponent, ".mangoz")
        XCTAssertTrue(AppPaths.defaultRoot.isFileURL)
    }

    func testSubpathsUnderRoot() {
        let root = URL(fileURLWithPath: "/tmp/mangoz-path-sample", isDirectory: true)
        XCTAssertEqual(AppPaths.ledgerDirectory(root: root).path, "/tmp/mangoz-path-sample/ledger")
        XCTAssertEqual(AppPaths.ticksFile(root: root).path, "/tmp/mangoz-path-sample/ledger/ticks.jsonl")
        XCTAssertEqual(AppPaths.snapshotsDirectory(root: root).path, "/tmp/mangoz-path-sample/snapshots")
        XCTAssertEqual(AppPaths.databaseDirectory(root: root).path, "/tmp/mangoz-path-sample/db")
        XCTAssertEqual(AppPaths.databaseURL(root: root).path, "/tmp/mangoz-path-sample/db/mangoz.sqlite")
        XCTAssertEqual(AppPaths.logsDirectory(root: root).path, "/tmp/mangoz-path-sample/logs")
        XCTAssertEqual(AppPaths.cacheDirectory(root: root).path, "/tmp/mangoz-path-sample/cache")
        XCTAssertEqual(AppPaths.lockFile(root: root).path, "/tmp/mangoz-path-sample/.lock")
        XCTAssertEqual(AppPaths.worktreesRoot(root: root).path, "/tmp/mangoz-path-sample/worktrees")
        XCTAssertEqual(AppPaths.workbenchDirectory(root: root).path, "/tmp/mangoz-path-sample/workbench")
        XCTAssertEqual(AppPaths.workbenchTmpDirectory(root: root).path, "/tmp/mangoz-path-sample/workbench/tmp")
        XCTAssertEqual(AppPaths.workbenchSandboxDirectory(root: root).path, "/tmp/mangoz-path-sample/workbench/sandbox")
        XCTAssertEqual(AppPaths.workbenchRunDirectory(root: root).path, "/tmp/mangoz-path-sample/workbench/run")
    }

    func testPrepareCreatesDirectoriesAndIsIdempotent() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-paths-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try AppPaths.prepare(root: root)
        try AppPaths.prepare(root: root)
        for dir in [
            AppPaths.ledgerDirectory(root: root),
            AppPaths.snapshotsDirectory(root: root),
            AppPaths.databaseDirectory(root: root),
            AppPaths.logsDirectory(root: root),
            AppPaths.cacheDirectory(root: root),
        ] {
            var isDir: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir))
            XCTAssertTrue(isDir.boolValue)
        }
    }
}
