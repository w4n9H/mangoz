import XCTest
@testable import MangoZCore

/// P8.1：交底 prompt 模板 + `WorkPrompt`。
final class HandoffPromptTests: XCTestCase {
    func testBuildWithAllFields() {
        let prompt = HandoffPrompt.build(
            prompt: "实现登录接口",
            diffStat: "2 files changed, +10 −3",
            lastResult: "被用户停止",
            instruction: "顺便补单测"
        )
        XCTAssertEqual(prompt, """
        [接续任务] 你接手一个未完成的编码任务，在当前分支上接着干，不要重做已有改动。
        原任务单：实现登录接口
        当前改动（git diff --stat）：2 files changed, +10 −3
        上次结果：被用户停止
        新增要求：顺便补单测
        """)
    }

    func testBuildFallsBackForEmptyValues() {
        let prompt = HandoffPrompt.build(prompt: "改 README", diffStat: "  ", lastResult: "", instruction: nil)
        XCTAssertTrue(prompt.contains("不要重做已有改动"))
        XCTAssertTrue(prompt.contains("当前改动（git diff --stat）：当前没有文件改动"))
        XCTAssertTrue(prompt.contains("上次结果：上次被中断"))
        XCTAssertTrue(prompt.contains("新增要求：无"))

        let whitespace = HandoffPrompt.build(prompt: "x", diffStat: "", lastResult: "  ", instruction: "   \n ")
        XCTAssertTrue(whitespace.contains("新增要求：无"))
        XCTAssertTrue(whitespace.contains("原任务单：x"))
    }

    func testDiffStatText() {
        XCTAssertEqual(HandoffPrompt.diffStatText(filesChanged: 0, additions: 0, deletions: 0), "当前没有文件改动")
        XCTAssertEqual(HandoffPrompt.diffStatText(filesChanged: 3, additions: 86, deletions: 12), "3 files changed, +86 −12")
        XCTAssertEqual(HandoffPrompt.diffStatText(DiffSummary()), "当前没有文件改动")
        let summary = DiffSummary(files: [DiffFile(path: "a.swift", additions: 4, deletions: 1)])
        XCTAssertEqual(HandoffPrompt.diffStatText(summary), "1 files changed, +4 −1")
        XCTAssertEqual(HandoffPrompt.emptyChangesText, "当前没有文件改动")
    }

    func testSystemPromptGeneralOnly() {
        let general = WorkPrompt.systemPrompt()
        XCTAssertEqual(general, WorkPrompt.systemPrompt(role: WorkPrompt.generalRole))
        XCTAssertTrue(general.contains("不要执行 git push"))
        XCTAssertTrue(general.contains("不要向用户提问"))
        XCTAssertTrue(general.contains("git add -A && git commit"))
        XCTAssertTrue(general.contains("glob / grep / read / write / edit / shell_run"))
        XCTAssertEqual(WorkPrompt.systemPrompt(role: "unknown-role"), general, "P8.1 只有 general 分支")
    }

    func testTaskPrompt() {
        XCTAssertEqual(WorkPrompt.taskPrompt(title: "修 bug", prompt: "修掉崩溃"), "任务：修 bug\n\n修掉崩溃")
        XCTAssertEqual(WorkPrompt.taskPrompt(title: "  ", prompt: "只给正文"), "只给正文")
        XCTAssertEqual(WorkPrompt.taskPrompt(title: "只有标题", prompt: "  "), "任务：只有标题\n\n")
    }
}
