import XCTest
@testable import MangoZCore

/// 工具命名历史兼容（2026-12-24 统一下划线）：旧账本里带点号的工具名读出来折算成现行名字。
final class ToolNamesTests: XCTestCase {
    func testLegacyDottedNamesMapToUnderscore() {
        XCTAssertEqual(ToolNames.canonical("shell.run"), "shell_run")
        XCTAssertEqual(ToolNames.canonical("web.search"), "web_search")
        XCTAssertEqual(ToolNames.canonical("style.note"), "style_note")
        XCTAssertEqual(ToolNames.canonical("connector.call"), "connector_call")
        XCTAssertEqual(ToolNames.canonical("job.status"), "job_status")
        XCTAssertEqual(ToolNames.canonical("work.delegate"), "work_delegate")
        XCTAssertEqual(ToolNames.canonical("user_model.propose"), "user_model_propose")
    }

    func testCurrentAndUnknownNamesPassThrough() {
        XCTAssertEqual(ToolNames.canonical("shell_run"), "shell_run")
        XCTAssertEqual(ToolNames.canonical("glob"), "glob")
        XCTAssertEqual(ToolNames.canonical("not.a.known.tool"), "not.a.known.tool")
        XCTAssertEqual(ToolNames.canonical(""), "")
    }

    func testEveryLegacyNameMapsToAnUnderscoreName() {
        for (legacy, current) in ToolNames.legacyToCurrent {
            XCTAssertTrue(legacy.contains("."), "旧名应带点号：\(legacy)")
            XCTAssertFalse(current.contains("."), "现行名不应带点号：\(current)")
            XCTAssertEqual(current, legacy.replacingOccurrences(of: ".", with: "_"))
            XCTAssertEqual(ToolNames.canonical(legacy), current)
        }
    }

    func testLegacyPayloadDecodeIsCanonical() {
        let call = ToolCallPayload(json: .object([
            "call_id": .string("c1"), "tool": .string("shell.run"),
            "args": .object([:]), "effect": .string("read"), "gate": .string("auto"),
        ]))
        XCTAssertEqual(call.tool, "shell_run")

        let result = ToolResultPayload(json: .object([
            "call_id": .string("c1"), "tool": .string("web.search"),
            "status": .string("ok"), "content": .string("x"),
            "summary": .string(""), "duration_ms": .int(1),
        ]))
        XCTAssertEqual(result.tool, "web_search")

        let approval = ApprovalPayload(json: .object([
            "id": .string("a1"), "call_id": .string("c1"), "call_seq": .int(1),
            "tool": .string("prospective.add"), "preview": .object([:]),
            "status": .string("requested"), "expires_at": .string("2026-12-25T00:00:00Z"),
        ]))
        XCTAssertEqual(approval.tool, "prospective_add")

        let growth = GrowthPayload(json: .object([
            "op": .string("apply"), "tool": .string("style.note"),
            "proposal_id": .string("gp_1"),
        ]))
        XCTAssertEqual(growth.tool, "style_note")
    }

    func testToolFeedTitleAcceptsLegacyName() {
        XCTAssertEqual(
            ToolFeed.title(
                tool: "style.note",
                args: .object(["trait": .string("回复精简")]),
                summary: "", message: nil, status: .ok, meta: nil
            ),
            "记下默契：回复精简"
        )
        XCTAssertEqual(
            ToolFeed.title(
                tool: "shell.run",
                args: .object(["command": .string("ls")]),
                summary: "exit 0", message: nil, status: .ok, meta: nil
            ),
            "跑了 ls"
        )
    }

    func testRevisionBoardLabelAcceptsLegacyName() {
        XCTAssertEqual(RevisionBoard.label(for: "style.note"), "风格")
        XCTAssertEqual(RevisionBoard.label(for: "user_model.propose"), "用户模型")
        XCTAssertEqual(
            RevisionBoard.summary(tool: "style.note", args: .object(["trait": .string("称呼")])),
            "记下一条默契：称呼"
        )
    }
}
