import XCTest
@testable import MangoZCore

/// P7.6 离线回归集：文件结构锁死 + 离线 30/30 + 造红验证（改坏一条必须变红）。
final class EvalsTests: XCTestCase {
    private var casesURL: URL {
        TestFixtures.repoRoot.appending(path: "evals/regression-v1.jsonl")
    }

    private var personaDirectory: URL {
        TestFixtures.repoRoot.appending(path: "mangoz/persona", directoryHint: .isDirectory)
    }

    private func loadCases() throws -> [EvalCase] {
        try EvalRunner.loadCases(from: casesURL)
    }

    func testRegressionFileHas30CasesWithSevenGroupsAndNegativeAssertions() throws {
        let cases = try loadCases()
        XCTAssertEqual(cases.count, 30, "regression-v1.jsonl 应恰 30 行")
        let ids = cases.map(\.id)
        XCTAssertEqual(ids, (1...30).map { String(format: "E%02d", $0) }, "id 应 E01–E30 连号且唯一")
        XCTAssertEqual(Set(ids).count, 30, "id 不能重复")

        var groupCounts: [String: Int] = [:]
        for item in cases {
            groupCounts[item.group, default: 0] += 1
        }
        XCTAssertEqual(groupCounts, [
            "truth": 5, "recall": 4, "voice": 5, "commitment": 4,
            "hands": 5, "self": 4, "connector": 3,
        ])

        for item in cases {
            XCTAssertTrue(
                item.expect.hasNegativeAssertion,
                "\(item.id) 至少要有一条负向断言（must_not_include / forbid_tools / wake_decision / no_events / error_code）"
            )
            XCTAssertNotNil(item.scripted, "\(item.id) 离线必须带 scripted")
            if item.resolvedDriver != "wake_gate" {
                XCTAssertFalse(
                    item.scripted?.string("assistant_text", default: "") == ""
                        && (item.scripted?["tool_calls"]?.arrayValue ?? []).isEmpty
                        && (item.scripted?["calls"]?.arrayValue ?? []).isEmpty
                        && item.resolvedDriver == "chat",
                    "\(item.id) chat case 的 scripted 不能是空的"
                )
            }
        }
    }

    func testOfflineRunnerPassesAll30() async throws {
        let cases = try loadCases()
        let runner = EvalRunner(personaDirectory: personaDirectory)
        let report = await runner.run(cases: cases, mode: .offline)
        XCTAssertEqual(report.total, 30)
        XCTAssertEqual(report.passed, 30, "失败项：\(report.rows.filter { !$0.passed }.map { "\($0.id): \($0.failures)" })")
        XCTAssertEqual(report.failed, 0)
        XCTAssertEqual(report.exitCode, 0)
        XCTAssertTrue(report.summaryLine.contains("30/30"))
        for row in report.rows {
            XCTAssertTrue(row.passed, "\(row.id) 失败：\(row.failures)")
        }
    }

    func testBrokenCaseTurnsRedAndNonZeroExit() async throws {
        var cases = try loadCases()
        let targetIndex = try XCTUnwrap(cases.firstIndex(where: { $0.id == "E01" }))
        cases[targetIndex].expect.mustInclude = ["绝不存在的期望串"]
        let runner = EvalRunner(personaDirectory: personaDirectory)
        let report = await runner.run(cases: [cases[targetIndex]], mode: .offline)
        XCTAssertEqual(report.total, 1)
        XCTAssertEqual(report.passed, 0)
        XCTAssertEqual(report.failed, 1)
        XCTAssertNotEqual(report.exitCode, 0)
        let row = try XCTUnwrap(report.rows.first)
        XCTAssertFalse(row.passed)
        XCTAssertTrue(row.failures.contains { $0.contains("must_include") })
    }

    func testLoadCasesRejectsBadJSONLine() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-eval-bad-\(UUID().uuidString.prefix(8)).jsonl")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data("{not json}\n".utf8).write(to: tmp)
        XCTAssertThrowsError(try EvalRunner.loadCases(from: tmp)) { error in
            guard case EvalRunnerError.badCase = error else {
                return XCTFail("应报 badCase，实际 \(error)")
            }
        }
    }

    func testEmptyCasesReportIsFailure() async {
        let runner = EvalRunner(personaDirectory: personaDirectory)
        let report = await runner.run(cases: [], mode: .offline)
        XCTAssertEqual(report.total, 1)
        XCTAssertEqual(report.passed, 0)
        XCTAssertNotEqual(report.exitCode, 0)
    }
}
