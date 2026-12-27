import XCTest
import MangoZKit

/// P3.3：PathGate 两级判定（授权根 / 硬边界 / 符号链接 / 敏感文件）。
final class PathGateTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var root: URL!
    private var gate: PathGate!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-pathgate-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        root = base.appending(path: "work", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appending(path: "sub", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: "Documents", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: "Library", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: root.appending(path: "note.txt"))
        try Data("out".utf8).write(to: home.appending(path: "Documents/out.md"))
        gate = PathGate(roots: [root], home: home)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func assertInRoot(_ verdict: PathVerdict, file: StaticString = #filePath, line: UInt = #line) {
        guard case .inRoot(let url) = verdict else {
            XCTFail("期望 inRoot，得到 \(verdict)", file: file, line: line)
            return
        }
        XCTAssertTrue(PathGate.isInside(url, root: root.resolvingSymlinksInPath()), file: file, line: line)
    }

    func testReadInsideRootIsInRoot() {
        assertInRoot(gate.check("note.txt", mode: .read))
        assertInRoot(gate.check("sub", mode: .read))
    }

    func testReadOutsideRootIsDenied() {
        let verdict = gate.check(home.appending(path: "Documents/out.md").path, mode: .read)
        guard case .denied(.outsideRoot) = verdict else {
            return XCTFail("期望 outsideRoot denied，得到 \(verdict)")
        }
    }

    func testReadMissingInsideRootDeniedNotFound() {
        let verdict = gate.check("nope.txt", mode: .read)
        guard case .denied(.notFound) = verdict else {
            return XCTFail("期望 notFound，得到 \(verdict)")
        }
    }

    func testWriteInsideRootIsInRootForNewAndExisting() {
        assertInRoot(gate.check("note.txt", mode: .write))
        assertInRoot(gate.check("new/deep/file.txt", mode: .write))
    }

    func testWriteOutsideRootNeedsApproval() {
        let target = home.appending(path: "Documents/out.md").path
        guard case .needsApproval(let url) = gate.check(target, mode: .write) else {
            return XCTFail("出根写应为 needsApproval：\(gate.check(target, mode: .write))")
        }
        XCTAssertEqual(url.lastPathComponent, "out.md")
    }

    func testSensitiveFilesDeniedInsideRoot() throws {
        let fm = FileManager.default
        let files = [".env", ".env.local", ".netrc", "id_rsa.pub", "credentials.json", "key.pem", "a.key", "b.p12", "c.kdbx"]
        for name in files {
            try Data("x".utf8).write(to: root.appending(path: name))
            guard case .denied(.sensitiveFile) = gate.check(name, mode: .read) else {
                return XCTFail("\(name) 应被敏感文件拒绝，得到 \(gate.check(name, mode: .read))")
            }
        }
        try fm.createDirectory(at: root.appending(path: ".ssh", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appending(path: ".ssh/id_rsa"))
        guard case .denied(.sensitiveFile) = gate.check(".ssh/id_rsa", mode: .read) else {
            return XCTFail(".ssh/id_rsa 应被拒")
        }
        try fm.createDirectory(at: root.appending(path: ".git", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appending(path: ".git/config"))
        guard case .denied(.sensitiveFile) = gate.check(".git/config", mode: .write) else {
            return XCTFail(".git/config 应被拒")
        }
    }

    func testForbiddenRootsFilteredAndHardBoundariesDenied() {
        let homeGate = PathGate(
            roots: [home, URL(fileURLWithPath: "/"), home.appending(path: "Library")],
            home: home
        )
        XCTAssertTrue(homeGate.roots.isEmpty, "禁根 / 家目录本身 / Library 不能被当授权根")

        // 显式根内也拦住 home 本身 / Library / 禁根
        let direct = PathGate(roots: [home], home: home)
        XCTAssertTrue(direct.roots.isEmpty)
        let g = PathGate(roots: [root], home: home)
        guard case .denied(.library) = g.check(home.appending(path: "Library/Preferences/x.plist").path, mode: .write) else {
            return XCTFail("~/Library 下应硬拒")
        }
        guard case .denied = g.check(URL(fileURLWithPath: "/System/Library/x").path, mode: .write) else {
            return XCTFail("/System 下应硬拒")
        }
        guard case .denied(.homeDirectory) = g.check(home.path, mode: .write) else {
            return XCTFail("家目录本身应硬拒")
        }
    }

    func testSymlinkEscapeDenied() throws {
        let fm = FileManager.default
        let outside = base.appending(path: "outside.txt")
        try Data("secret".utf8).write(to: outside)
        try fm.createSymbolicLink(at: root.appending(path: "link.txt"), withDestinationURL: outside)
        guard case .denied(.symlinkEscape) = gate.check("link.txt", mode: .read) else {
            return XCTFail("symlink 逃逸读应被拒，得到 \(gate.check("link.txt", mode: .read))")
        }
        guard case .denied(.symlinkEscape) = gate.check("link.txt", mode: .write) else {
            return XCTFail("symlink 逃逸写应被拒，得到 \(gate.check("link.txt", mode: .write))")
        }
        // 中间目录是 symlink 到根外：新文件也算逃逸
        let outsideDir = base.appending(path: "outside-dir", directoryHint: .isDirectory)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appending(path: "dirlink"), withDestinationURL: outsideDir)
        guard case .denied(.symlinkEscape) = gate.check("dirlink/new.txt", mode: .write) else {
            return XCTFail("目录 symlink 逃逸写应被拒，得到 \(gate.check("dirlink/new.txt", mode: .write))")
        }
        // 根内 symlink 指向根内：正常
        try fm.createSymbolicLink(at: root.appending(path: "inlink.txt"), withDestinationURL: root.appending(path: "note.txt"))
        assertInRoot(gate.check("inlink.txt", mode: .read))
    }

    func testZeroRootsReadDeniedWriteNeedsApproval() {
        let empty = PathGate(roots: [], home: home)
        guard case .denied(.outsideRoot) = empty.check(home.appending(path: "Documents/out.md").path, mode: .read) else {
            return XCTFail("0 根时读应 denied")
        }
        guard case .needsApproval = empty.check(home.appending(path: "Documents/out.md").path, mode: .write) else {
            return XCTFail("0 根时出根写 needsApproval")
        }
        guard case .denied = empty.check(home.appending(path: "Library/x").path, mode: .write) else {
            return XCTFail("0 根时 Library 仍硬拒")
        }
    }

    func testResolveReturnsRealPath() throws {
        let url = try gate.resolve("note.txt", mode: .read)
        XCTAssertTrue(url.path.hasSuffix("/work/note.txt"))
        XCTAssertThrowsError(try gate.resolve("../outside.txt", mode: .read))
    }

    // MARK: - P9.1 只读路径判定

    func testCheckReadOnlyInsideRoot() {
        guard case .inRoot(let url) = gate.checkReadOnly("note.txt", cwd: root) else {
            return XCTFail("根内相对路径应 inRoot：\(gate.checkReadOnly("note.txt", cwd: root))")
        }
        XCTAssertTrue(PathGate.isInside(url, root: root.resolvingSymlinksInPath()))
        // 不存在但仍在根内的路径也不降级（命令自己报错即可）
        guard case .inRoot = gate.checkReadOnly("nope.txt", cwd: root) else {
            return XCTFail("根内不存在路径应 inRoot")
        }
    }

    func testCheckReadOnlyOutsideRootNeedsApproval() {
        let outside = home.appending(path: "Documents/out.md").path
        guard case .needsApproval(let url) = gate.checkReadOnly(outside, cwd: root) else {
            return XCTFail("根外非硬边界应 needsApproval：\(gate.checkReadOnly(outside, cwd: root))")
        }
        XCTAssertEqual(url.lastPathComponent, "out.md")
        guard case .needsApproval = gate.checkReadOnly("/etc/hosts", cwd: root) else {
            return XCTFail("/etc/hosts 应 needsApproval")
        }
    }

    func testCheckReadOnlyHardBoundariesDenied() throws {
        let fm = FileManager.default
        try Data("SECRET=1".utf8).write(to: root.appending(path: ".env"))
        guard case .denied(.sensitiveFile) = gate.checkReadOnly(".env", cwd: root) else {
            return XCTFail(".env 应敏感文件拒绝：\(gate.checkReadOnly(".env", cwd: root))")
        }
        guard case .denied(.sensitiveFile) = gate.checkReadOnly("~/.ssh/id_rsa", cwd: root) else {
            return XCTFail("~/.ssh/id_rsa 应敏感文件拒绝")
        }
        guard case .denied(.homeDirectory) = gate.checkReadOnly("~", cwd: root) else {
            return XCTFail("家目录本身应拒绝")
        }
        guard case .denied(.library) = gate.checkReadOnly("~/Library/x.plist", cwd: root) else {
            return XCTFail("~/Library 应拒绝")
        }
        guard case .denied(.forbiddenRoot) = gate.checkReadOnly("/System/Library/x", cwd: root) else {
            return XCTFail("/System 下应拒绝")
        }
        let outside = base.appending(path: "outside.txt")
        try Data("secret".utf8).write(to: outside)
        try fm.createSymbolicLink(at: root.appending(path: "link.txt"), withDestinationURL: outside)
        guard case .denied(.symlinkEscape) = gate.checkReadOnly("link.txt", cwd: root) else {
            return XCTFail("符号链接逃出根应拒绝：\(gate.checkReadOnly("link.txt", cwd: root))")
        }
    }
}
