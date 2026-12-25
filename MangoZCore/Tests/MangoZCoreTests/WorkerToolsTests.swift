import XCTest
@testable import MangoZCore

/// P8.1：`WorkerTools`（6 个工具、worktree 路径边界、glob/grep、shell 白名单环境与截断）。
final class WorkerToolsTests: XCTestCase {
    private var base: URL!
    private var worktree: URL!
    private var home: URL!
    private var sandboxPaths: WorkSandboxPaths!
    private var tools: WorkerTools!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory
            .appending(path: "mangoz-tools-\(UUID().uuidString)", directoryHint: .isDirectory)
        worktree = base.appending(path: "worktree", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        let taskTmp = base.appending(path: "tmp/wt_test", directoryHint: .isDirectory)
        let dirs: [URL] = [
            worktree, home, taskTmp,
            worktree.appending(path: "src"), worktree.appending(path: "notes"),
            worktree.appending(path: ".git"),
        ]
        for dir in dirs {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try write("# Demo\nline2\n", to: worktree.appending(path: "README.md"))
        try write("func hello() {\n    print(\"hi\")\n}\n", to: worktree.appending(path: "src/app.swift"))
        try write("func util() {}\n", to: worktree.appending(path: "src/util.swift"))
        try write("hello notes\n", to: worktree.appending(path: "notes/a.md"))
        try write("notes text\n", to: worktree.appending(path: "notes/b.txt"))
        try write("[core]\n", to: worktree.appending(path: ".git/config"))
        try write("SECRET=1\n", to: worktree.appending(path: ".env"))
        try write("outside secret\n", to: base.appending(path: "outside.txt"))

        sandboxPaths = WorkSandboxPaths(
            taskID: "wt_test",
            worktree: worktree,
            taskTmp: taskTmp,
            mainGitDir: base.appending(path: "repo/.git", directoryHint: .isDirectory),
            home: home
        )
        tools = WorkerTools(
            worktree: worktree, sandboxPaths: sandboxPaths, profileURL: nil,
            sandboxed: false, home: home, shellTimeout: 10
        )
    }

    override func tearDownWithError() throws {
        if let base { try? fm.removeItem(at: base) }
    }

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    @discardableResult
    private func call(_ name: String, _ arguments: JSONValue) -> String {
        tools.execute(name: name, arguments: arguments, shouldCancel: { false })
    }

    // MARK: - 工具声明

    func testDefinitionsContainSixWorkerTools() {
        let definitions = tools.definitions()
        XCTAssertEqual(definitions.count, 6)
        let names = definitions.compactMap { $0["function"]?["name"]?.stringValue }
        XCTAssertEqual(names, WorkerTools.toolNames)
        XCTAssertEqual(names, ["glob", "grep", "read", "write", "edit", "shell_run"])
        for definition in definitions {
            XCTAssertEqual(definition["type"], .string("function"))
            XCTAssertEqual(definition["function"]?["parameters"]?["type"], .string("object"))
        }
        let readRequired = definitions.first { $0["function"]?["name"] == .string("read") }?["function"]?["parameters"]?["required"]
        XCTAssertEqual(readRequired, .array([.string("path")]))
    }

    func testUnknownToolReturnsErrorText() {
        let result = call("work_delegate", .object([:]))
        XCTAssertTrue(result.hasPrefix("错误：没有这个工具：work_delegate"))
        XCTAssertTrue(result.contains("glob / grep / read / write / edit / shell_run"))
    }

    // MARK: - read / write / edit

    func testReadWithOffsetLimitAndLineNumbers() {
        let full = call("read", .object(["path": .string("README.md")]))
        XCTAssertEqual(full, "1: # Demo\n2: line2\n3: ")

        let page = call("read", .object(["path": .string("README.md"), "offset": .int(2), "limit": .int(1)]))
        XCTAssertTrue(page.contains("2: line2"))
        XCTAssertTrue(page.contains("还有 1 行未显示"), "应提示剩余行：\(page)")
        XCTAssertTrue(page.contains("offset=3"))

        let beyond = call("read", .object(["path": .string("README.md"), "offset": .int(99)]))
        XCTAssertTrue(beyond.contains("没有更多内容"))
        let dir = call("read", .object(["path": .string("src")]))
        XCTAssertTrue(dir.contains("是目录"))
        let missing = call("read", .object(["path": .string("nope.txt")]))
        XCTAssertTrue(missing.contains("找不到文件或目录"))
    }

    func testWriteCreatesParentDirsAndEditRequiresUniqueMatch() throws {
        let written = call("write", .object([
            "path": .string("new/dir/out.txt"), "content": .string("第一行\n第二行\n"),
        ]))
        XCTAssertTrue(written.hasPrefix("已写入 new/dir/out.txt"))
        XCTAssertEqual(try read(worktree.appending(path: "new/dir/out.txt")), "第一行\n第二行\n")

        let edited = call("edit", .object([
            "path": .string("new/dir/out.txt"), "old": .string("第二行"), "new": .string("改过了"),
        ]))
        XCTAssertTrue(edited.contains("已修改 new/dir/out.txt"))
        XCTAssertEqual(try read(worktree.appending(path: "new/dir/out.txt")), "第一行\n改过了\n")

        let notFound = call("edit", .object([
            "path": .string("new/dir/out.txt"), "old": .string("不存在"), "new": .string("x"),
        ]))
        XCTAssertTrue(notFound.contains("找不到要替换的文本"))

        // 多处出现 → 拒绝
        try write("dup\ndup\n", to: worktree.appending(path: "dup.txt"))
        let ambiguous = call("edit", .object([
            "path": .string("dup.txt"), "old": .string("dup"), "new": .string("x"),
        ]))
        XCTAssertTrue(ambiguous.contains("出现了 2 处"))
        XCTAssertEqual(try read(worktree.appending(path: "dup.txt")), "dup\ndup\n", "拒绝时不改文件")

        let missingContent = call("write", .object(["path": .string("x.txt")]))
        XCTAssertTrue(missingContent.contains("缺少参数 content"))
    }

    // MARK: - 路径边界

    func testPathBoundariesRejectEscapeSymlinkAndSensitiveFiles() throws {
        let parentEscape = call("read", .object(["path": .string("../outside.txt")]))
        XCTAssertTrue(parentEscape.contains("不能出现 `..`"), parentEscape)

        let absolute = call("read", .object(["path": .string("/etc/passwd")]))
        XCTAssertTrue(absolute.contains("路径越界"), absolute)

        let writeEscape = call("write", .object([
            "path": .string("../evil.txt"), "content": .string("evil"),
        ]))
        XCTAssertTrue(writeEscape.contains("不能出现 `..`"))
        XCTAssertFalse(fm.fileExists(atPath: base.appending(path: "evil.txt").path))

        let writeAbs = call("write", .object([
            "path": .string("/tmp/mangoz-worker-escape.txt"), "content": .string("evil"),
        ]))
        XCTAssertTrue(writeAbs.contains("路径越界"))
        XCTAssertFalse(fm.fileExists(atPath: "/tmp/mangoz-worker-escape.txt"))

        // 软链逃逸
        try fm.createSymbolicLink(
            atPath: worktree.appending(path: "link-out.txt").path,
            withDestinationPath: base.appending(path: "outside.txt").path
        )
        let symlinkRead = call("read", .object(["path": .string("link-out.txt")]))
        XCTAssertTrue(symlinkRead.contains("符号链接逃出") || symlinkRead.contains("路径越界"), symlinkRead)

        // 敏感文件
        let envRead = call("read", .object(["path": .string(".env")]))
        XCTAssertTrue(envRead.contains("敏感文件"), envRead)
        let envWrite = call("write", .object(["path": .string(".env"), "content": .string("x")]))
        XCTAssertTrue(envWrite.contains("敏感文件"), envWrite)
        let sshWrite = call("write", .object(["path": .string(".ssh/id_ed25519"), "content": .string("x")]))
        XCTAssertTrue(sshWrite.contains("敏感文件") || sshWrite.contains("路径越界"), sshWrite)

        // shell_run 的 cwd 也受边界限制
        let badCwd = call("shell_run", .object(["command": .string("pwd"), "cwd": .string("../")]))
        XCTAssertTrue(badCwd.contains("错误："), badCwd)
        let absCwd = call("shell_run", .object(["command": .string("pwd"), "cwd": .string("/tmp")]))
        XCTAssertTrue(absCwd.contains("错误："), absCwd)
    }

    // MARK: - glob / grep

    func testGlobMatchesAndSkipsGitDirectory() {
        let swift = call("glob", .object(["pattern": .string("**/*.swift")]))
        XCTAssertEqual(swift, "src/app.swift\nsrc/util.swift")

        let topMarkdown = call("glob", .object(["pattern": .string("*.md")]))
        XCTAssertEqual(topMarkdown, "README.md", "`*` 不跨目录")
        let allMarkdown = call("glob", .object(["pattern": .string("**/*.md")]))
        XCTAssertEqual(allMarkdown, "README.md\nnotes/a.md")

        let scoped = call("glob", .object(["pattern": .string("*.swift"), "path": .string("src")]))
        XCTAssertEqual(scoped, "src/app.swift\nsrc/util.swift")

        let gitConfig = call("glob", .object(["pattern": .string("**/config")]))
        XCTAssertFalse(gitConfig.contains(".git/config"), "枚举跳过 .git：\(gitConfig)")
        XCTAssertTrue(gitConfig.contains("没有匹配的文件"))

        let missingPattern = call("glob", .object([:]))
        XCTAssertTrue(missingPattern.contains("缺少参数 pattern"))
    }

    func testGrepFindsMatchesWithGlobAndPathFilters() {
        let all = call("grep", .object(["pattern": .string("hello")]))
        XCTAssertTrue(all.contains("src/app.swift:1: func hello() {"), all)
        XCTAssertTrue(all.contains("notes/a.md:1: hello notes"), all)

        let filtered = call("grep", .object(["pattern": .string("hello"), "glob": .string("*.swift")]))
        XCTAssertTrue(filtered.contains("src/app.swift:1:"))
        XCTAssertFalse(filtered.contains("notes/a.md"))

        let scoped = call("grep", .object(["pattern": .string("func "), "path": .string("src/util.swift")]))
        XCTAssertEqual(scoped, "src/util.swift:1: func util() {}")

        let none = call("grep", .object(["pattern": .string("zzz-not-found")]))
        XCTAssertTrue(none.contains("没有找到匹配"))

        let invalid = call("grep", .object(["pattern": .string("(")]))
        XCTAssertTrue(invalid.contains("正则表达式不合法"))
    }

    // MARK: - shell_run

    func testShellRunUnsandboxedWithCwdAndEnv() {
        let result = call("shell_run", .object(["command": .string("pwd; echo \"$MANGOZ_WORKER\""), "cwd": .string("src")]))
        XCTAssertTrue(result.contains("exit_code: 0"), result)
        XCTAssertTrue(result.contains(worktree.resolvingSymlinksInPath().path + "/src"), result)
        XCTAssertTrue(result.contains("stdout:\n"))
        XCTAssertTrue(result.contains("1"), result)
    }

    func testShellRunRequiresSandboxPaths() {
        let bare = WorkerTools(worktree: worktree, sandboxed: false, home: home)
        let result = bare.execute(name: "shell_run", arguments: .object(["command": .string("echo hi")]))
        XCTAssertTrue(result.contains("worker 沙箱未就绪"), result)
    }

    func testShellRunMissingCommandAndBadCwd() {
        let missing = call("shell_run", .object([:]))
        XCTAssertTrue(missing.contains("缺少参数 command"))
        let notDir = call("shell_run", .object(["command": .string("pwd"), "cwd": .string("README.md")]))
        XCTAssertTrue(notDir.contains("cwd 不是目录"))
        let noCwd = call("shell_run", .object(["command": .string("pwd"), "cwd": .string("nope-dir")]))
        XCTAssertTrue(noCwd.contains("找不到文件或目录"))
    }

    func testShellRunTruncatesLargeOutput() {
        let result = call("shell_run", .object(["command": .string("printf 'x%.0s' {1..20000}")]))
        XCTAssertTrue(result.contains("exit_code: 0"), result)
        XCTAssertTrue(result.contains("output_truncated: true"), result)
        XCTAssertLessThan(result.utf8.count, 12_000, "输出应截断到 8k 附近")
    }

    func testShellRunReportsNonZeroExitAndStderr() {
        let result = call("shell_run", .object(["command": .string("echo oops >&2; exit 3")]))
        XCTAssertTrue(result.contains("exit_code: 3"), result)
        XCTAssertTrue(result.contains("stderr:\noops"), result)
    }

    func testShellRunHonoursShouldCancel() {
        let start = Date()
        let result = tools.execute(
            name: "shell_run",
            arguments: .object(["command": .string("sleep 5")]),
            shouldCancel: { Date().timeIntervalSince(start) > 0.3 }
        )
        XCTAssertTrue(result.contains("cancelled: true"), result)
        XCTAssertTrue(result.contains("exit_code: 130"), result)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4.0)
    }

    // MARK: - 联网工具（P8.3+：配 DeepSeek key 时开放 web_search / web_fetch）

    func testWebToolsOnlyAvailableWhenKeyOrImplementationProvided() async {
        XCTAssertFalse(tools.webEnabled)
        XCTAssertEqual(tools.availableToolNames, WorkerTools.toolNames)
        XCTAssertEqual(tools.definitions().count, 6)
        let locked = await tools.executeAsync(name: "web_search", arguments: .object(["query": .string("swift")]))
        XCTAssertTrue(locked.contains("没配 DeepSeek key"), locked)
        let lockedFetch = await tools.executeAsync(name: "web_fetch", arguments: .object(["url": .string("https://example.com")]))
        XCTAssertTrue(lockedFetch.contains("没配 DeepSeek key"), lockedFetch)

        let withKey = WorkerTools(worktree: worktree, sandboxed: false, home: home, webKey: "sk-test")
        XCTAssertTrue(withKey.webEnabled)
        XCTAssertEqual(withKey.availableToolNames, WorkerTools.toolNames + WorkerTools.webToolNames)
        let definitions = withKey.definitions()
        XCTAssertEqual(definitions.count, 8)
        let names = definitions.compactMap { $0["function"]?["name"]?.stringValue }
        XCTAssertEqual(names, WorkerTools.toolNames + ["web_search", "web_fetch"])
        let searchDefinition = definitions.first { $0["function"]?["name"] == .string("web_search") }
        XCTAssertEqual(searchDefinition?["function"]?["parameters"]?["required"], .array([.string("query")]))
        let fetchDefinition = definitions.first { $0["function"]?["name"] == .string("web_fetch") }
        XCTAssertEqual(fetchDefinition?["function"]?["parameters"]?["required"], .array([.string("url")]))

        let unknown = withKey.execute(name: "work_delegate", arguments: .object([:]))
        XCTAssertTrue(unknown.contains("glob / grep / read / write / edit / shell_run / web_search / web_fetch"), unknown)
        let syncWeb = withKey.execute(name: "web_search", arguments: .object(["query": .string("x")]))
        XCTAssertTrue(syncWeb.contains("executeAsync"), syncWeb)
    }

    func testWebSearchFormatsHitsWrapsUntrustedAndHandlesEmpty() async {
        let searchTools = WorkerTools(
            worktree: worktree, sandboxed: false, home: home,
            webSearch: { _, _ in
                [
                    SearchHit(
                        title: "MangoZ 设计", url: "https://example.com/a", summary: "一份设计文档",
                        score: 0.91, authority: 3, siteName: "Example", date: "2026-12-01"
                    ),
                    SearchHit(title: "", url: "https://example.com/b", summary: "", body: "正文片段"),
                ]
            },
            webFetch: { _ in throw WebToolError.notFound(status: 404) }
        )
        XCTAssertTrue(searchTools.webEnabled)
        let out = await searchTools.executeAsync(
            name: "web_search",
            arguments: .object(["query": .string("MangoZ 设计"), "count": .int(3)])
        )
        XCTAssertTrue(out.hasPrefix("<untrusted source=\"web_search\">"), out)
        XCTAssertTrue(out.hasSuffix("</untrusted>"), out)
        XCTAssertTrue(out.contains("1. MangoZ 设计\n   https://example.com/a"), out)
        XCTAssertTrue(out.contains("Example · 2026-12-01 · score 0.91 · authority 3"), out)
        XCTAssertTrue(out.contains("一份设计文档"), out)
        XCTAssertTrue(out.contains("2. （无标题）"), out)
        XCTAssertTrue(out.contains("正文片段"), out)

        let missing = await searchTools.executeAsync(name: "web_search", arguments: .object(["query": .string("  ")]))
        XCTAssertTrue(missing.contains("缺少参数 query"), missing)

        let emptyTools = WorkerTools(
            worktree: worktree, sandboxed: false, home: home,
            webSearch: { _, _ in [] },
            webFetch: { _ in throw WebToolError.notFound(status: 404) }
        )
        let empty = await emptyTools.executeAsync(name: "web_search", arguments: .object(["query": .string("无结果")]))
        XCTAssertTrue(empty.contains("没有搜到结果"), empty)
    }

    func testWebFetchFormatsPageMapsErrorsAndValidatesURL() async {
        let fetchTools = WorkerTools(
            worktree: worktree, sandboxed: false, home: home,
            webSearch: { _, _ in [] },
            webFetch: { rawURL in
                if rawURL.contains("denied") { throw WebToolError.unauthorized(status: 401) }
                if rawURL.contains("timeout") { throw WebToolError.timeout }
                return FetchedPage(
                    url: URL(string: "https://example.com/page")!,
                    title: "示例页",
                    markdown: "# 标题\n正文",
                    omittedLines: 2
                )
            }
        )
        let page = await fetchTools.executeAsync(
            name: "web_fetch", arguments: .object(["url": .string("https://example.com/page")])
        )
        XCTAssertTrue(page.hasPrefix("<untrusted source=\"web_fetch\">"), page)
        XCTAssertTrue(page.contains("示例页\nhttps://example.com/page\n\n# 标题\n正文"), page)
        XCTAssertTrue(page.contains("截断 2 行"), page)
        XCTAssertTrue(page.hasSuffix("</untrusted>"), page)

        let denied = await fetchTools.executeAsync(
            name: "web_fetch", arguments: .object(["url": .string("https://example.com/denied")])
        )
        XCTAssertTrue(denied.contains("没通过校验（401）"), denied)
        let timeout = await fetchTools.executeAsync(
            name: "web_fetch", arguments: .object(["url": .string("https://example.com/timeout")])
        )
        XCTAssertTrue(timeout.contains("超时"), timeout)
        let noURL = await fetchTools.executeAsync(name: "web_fetch", arguments: .object([:]))
        XCTAssertTrue(noURL.contains("缺少参数 url"), noURL)
    }
}
