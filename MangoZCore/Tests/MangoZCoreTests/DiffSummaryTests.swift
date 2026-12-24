import XCTest
@testable import MangoZCore

/// P8.1：`DiffSummary`（numstat + `-U3` 解析、重命名 / 二进制 / 新文件 / 截断）。
final class DiffSummaryTests: XCTestCase {
    func testEmptySummary() {
        let summary = DiffSummary()
        XCTAssertTrue(summary.isEmpty)
        XCTAssertEqual(summary.filesChanged, 0)
        XCTAssertEqual(summary.additions, 0)
        XCTAssertEqual(summary.deletions, 0)
        XCTAssertEqual(summary.statLine, "当前没有文件改动")
        XCTAssertEqual(summary.chineseStatLine, "没有产出文件改动")
        XCTAssertEqual(summary.render(), DiffSummary.emptyStatText)
        XCTAssertEqual(DiffSummary.emptyStatText, "当前没有文件改动")
    }

    func testParseNumstatAndDiffCountsNumstatWinsOverHunks() {
        let numstat = """
        3\t1\tsrc/a.swift
        -\t-\tassets/logo.png
        """
        let diff = """
        diff --git a/src/a.swift b/src/a.swift
        index 1111111..2222222 100644
        --- a/src/a.swift
        +++ b/src/a.swift
        @@ -1,3 +1,5 @@
         line1
        -old
        +new1
        +new2
        +new3
        @@ -10,2 +12,2 @@
         a
        -b
        +c
        diff --git a/assets/logo.png b/assets/logo.png
        index 3333333..4444444 100644
        Binary files a/assets/logo.png and b/assets/logo.png differ
        """
        let summary = DiffSummary.parse(numstat: numstat, diff: diff)
        XCTAssertEqual(summary.filesChanged, 2)
        XCTAssertEqual(summary.additions, 3, "数字以 numstat 为准")
        XCTAssertEqual(summary.deletions, 1)
        XCTAssertEqual(summary.statLine, "2 files changed, +3 −1")
        XCTAssertEqual(summary.chineseStatLine, "2 个文件 +3 −1")
        XCTAssertEqual(summary.changedPaths, ["src/a.swift", "assets/logo.png"])

        let swift = summary.files[0]
        XCTAssertEqual(swift.path, "src/a.swift")
        XCTAssertEqual(swift.additions, 3)
        XCTAssertEqual(swift.deletions, 1)
        XCTAssertFalse(swift.binary)
        XCTAssertEqual(swift.hunks.count, 2)
        XCTAssertEqual(swift.hunks[0].header, "@@ -1,3 +1,5 @@")
        XCTAssertEqual(swift.hunks[0].lines, [" line1", "-old", "+new1", "+new2", "+new3"])
        XCTAssertEqual(swift.hunks[1].header, "@@ -10,2 +12,2 @@")
        XCTAssertEqual(swift.hunks[1].lines, [" a", "-b", "+c"])

        let png = summary.files[1]
        XCTAssertTrue(png.binary)
        XCTAssertEqual(png.additions, 0)
        XCTAssertEqual(png.deletions, 0)
        XCTAssertTrue(png.hunks.isEmpty)

        let rendered = summary.render()
        XCTAssertTrue(rendered.hasPrefix("2 files changed, +3 −1"))
        XCTAssertTrue(rendered.contains("src/a.swift (+3 −1)"))
        XCTAssertTrue(rendered.contains("@@ -1,3 +1,5 @@"))
        XCTAssertTrue(rendered.contains("(binary file)"))
    }

    func testNewFileAndNoNewlineMarker() {
        let numstat = "2\t0\tnew.txt\n"
        let diff = """
        diff --git a/new.txt b/new.txt
        new file mode 100644
        index 0000000..aaaaaaa
        --- /dev/null
        +++ b/new.txt
        @@ -0,0 +1,3 @@
        +one
        +two
        \\ No newline at end of file
        """
        let summary = DiffSummary.parse(numstat: numstat, diff: diff)
        XCTAssertEqual(summary.filesChanged, 1)
        XCTAssertEqual(summary.files[0].path, "new.txt")
        XCTAssertNil(summary.files[0].oldPath)
        XCTAssertEqual(summary.additions, 2)
        XCTAssertEqual(summary.deletions, 0)
        XCTAssertEqual(summary.files[0].hunks[0].lines, ["+one", "+two"], "\\ No newline 行不算改动行")
    }

    func testRenameNumstatPathNormalizationAndDiffPaths() {
        XCTAssertEqual(
            DiffSummary.normalizedNumstatPath("src/{old => new}/x.swift"),
            "src/new/x.swift"
        )
        XCTAssertEqual(DiffSummary.normalizedNumstatPath("old/a.swift => new/b.swift"), "new/b.swift")
        XCTAssertEqual(DiffSummary.normalizedNumstatPath("plain/path.swift"), "plain/path.swift")

        let numstat = "0\t0\tsrc/{old => new}/x.swift\n"
        let diff = """
        diff --git a/src/old/x.swift b/src/new/x.swift
        similarity index 100%
        rename from src/old/x.swift
        rename to src/new/x.swift
        """
        let summary = DiffSummary.parse(numstat: numstat, diff: diff)
        XCTAssertEqual(summary.filesChanged, 1)
        XCTAssertEqual(summary.files[0].path, "src/new/x.swift", "diff 无 +++ 时用 numstat 归一路径补条目")
        XCTAssertEqual(summary.additions, 0)
        XCTAssertEqual(summary.deletions, 0)
    }

    func testNumstatOnlyFilesAreAppended() {
        let numstat = "0\t0\tchmod.sh\n1\t1\tb.txt\n"
        let diff = """
        diff --git a/b.txt b/b.txt
        --- a/b.txt
        +++ b/b.txt
        @@ -1 +1 @@
        -x
        +y
        """
        let summary = DiffSummary.parse(numstat: numstat, diff: diff)
        XCTAssertEqual(summary.files.map(\.path), ["b.txt", "chmod.sh"])
        XCTAssertEqual(summary.files[1].additions, 0)
        XCTAssertEqual(summary.files[1].deletions, 0)
    }

    func testHunkFallbackWhenNumstatMissing() {
        let diff = """
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1,2 +1,3 @@
         keep
        -drop
        +add1
        +add2
        """
        let summary = DiffSummary.parse(numstat: "", diff: diff)
        XCTAssertEqual(summary.filesChanged, 1)
        XCTAssertEqual(summary.files[0].additions, 2, "缺 numstat 时按 hunk +/- 数")
        XCTAssertEqual(summary.files[0].deletions, 1)
        XCTAssertEqual(summary.statLine, "1 files changed, +2 −1")
    }

    func testRenderTruncatesLongDiff() {
        let longLine = String(repeating: "x", count: 200)
        let summary = DiffSummary(files: [
            DiffFile(
                path: "big.txt", additions: 1, deletions: 0,
                hunks: [DiffHunk(header: "@@ -0,0 +1 @@", lines: ["+" + longLine])]
            )
        ])
        let rendered = summary.render(maxChars: 60)
        XCTAssertTrue(rendered.contains("已截断"))
        XCTAssertTrue(rendered.contains("完整内容在工作台查看"))
    }
}
