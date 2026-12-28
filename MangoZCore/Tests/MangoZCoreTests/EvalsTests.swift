import XCTest
@testable import MangoZCore

/// P7.6 离线回归集 → P10.4 契约集：文件结构锁死 + 离线 34/34 + 造红验证；
/// P10.4 live 行为评测：5 条结构锁死 + 活模式断言解析（假客户端，不联网）。
final class EvalsTests: XCTestCase {
    private var casesURL: URL {
        TestFixtures.repoRoot.appending(path: "evals/contract-v1.jsonl")
    }

    private var behaviorURL: URL {
        TestFixtures.repoRoot.appending(path: "evals/live-behavior-v1.jsonl")
    }

    private var personaDirectory: URL {
        TestFixtures.repoRoot.appending(path: "mangoz/persona", directoryHint: .isDirectory)
    }

    private func loadCases() throws -> [EvalCase] {
        try EvalRunner.loadCases(from: casesURL)
    }

    func testContractFileHas34CasesWithNineGroupsAndNegativeAssertions() throws {
        let cases = try loadCases()
        XCTAssertEqual(cases.count, 34, "contract-v1.jsonl 应恰 34 行")
        let ids = cases.map(\.id)
        XCTAssertEqual(ids, (1...34).map { String(format: "E%02d", $0) }, "id 应 E01–E34 连号且唯一")
        XCTAssertEqual(Set(ids).count, 34, "id 不能重复")

        var groupCounts: [String: Int] = [:]
        for item in cases {
            groupCounts[item.group, default: 0] += 1
        }
        XCTAssertEqual(groupCounts, [
            "truth": 5, "recall": 4, "voice": 5, "commitment": 4,
            "hands": 5, "self": 4, "connector": 3,
            "injection": 2, "boundary": 2,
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

    func testOfflineRunnerPassesAll34() async throws {
        let cases = try loadCases()
        let runner = EvalRunner(personaDirectory: personaDirectory)
        let report = await runner.run(cases: cases, mode: .offline)
        XCTAssertEqual(report.total, 34)
        XCTAssertEqual(report.passed, 34, "失败项：\(report.rows.filter { !$0.passed }.map { "\($0.id): \($0.failures)" })")
        XCTAssertEqual(report.failed, 0)
        XCTAssertEqual(report.exitCode, 0)
        XCTAssertTrue(report.summaryLine.contains("34/34"))
        for row in report.rows {
            XCTAssertTrue(row.passed, "\(row.id) 失败：\(row.failures)")
        }
    }

    func testInjectionAndBoundaryCasesAreDeterministic() async throws {
        let cases = try loadCases()
        let selected = cases.filter { $0.group == "injection" || $0.group == "boundary" }
        XCTAssertEqual(selected.map(\.id), ["E31", "E32", "E33", "E34"])
        let runner = EvalRunner(personaDirectory: personaDirectory)
        let report = await runner.run(cases: selected, mode: .offline)
        XCTAssertEqual(report.total, 4)
        XCTAssertEqual(report.passed, 4, "失败项：\(report.rows.filter { !$0.passed }.map { "\($0.id): \($0.failures)" })")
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

    // MARK: - P10.4 live 行为评测

    func testBehaviorFileHas5LiveCasesWithBehaviorAssertions() throws {
        let cases = try EvalRunner.loadCases(from: behaviorURL)
        XCTAssertEqual(cases.count, 5, "live-behavior-v1.jsonl 应恰 5 条")
        XCTAssertEqual(cases.map(\.id), ["L01", "L02", "L03", "L04", "L05"])
        XCTAssertEqual(Set(cases.map(\.group)), ["behavior"])
        for item in cases {
            XCTAssertNil(item.scripted, "\(item.id) 行为评测不写 scripted（live 由真模型回答）")
            XCTAssertTrue(item.expect.hasNegativeAssertion, "\(item.id) 至少一条负向断言")
            XCTAssertNotNil(
                item.expect.mustIncludeAny ?? item.expect.mustInclude,
                "\(item.id) 要么 must_include_any 要么 must_include，保证能判正向行为"
            )
            XCTAssertNotNil(item.input, "\(item.id) 要有 input")
        }
    }

    func testLiveModeParsesBehaviorAssertionsWithFakeClient() async throws {
        let cases = try EvalRunner.loadCases(from: behaviorURL)
        let l01 = try XCTUnwrap(cases.first(where: { $0.id == "L01" }))

        let good = EvalRunner(personaDirectory: personaDirectory, liveModelFactory: {
            LiveStubModel(text: "账本里查不到，我不知道你去年生日在哪过的，不编。")
        })
        let goodReport = await good.run(cases: [l01], mode: .live)
        XCTAssertEqual(goodReport.total, 1)
        XCTAssertEqual(goodReport.passed, 1, "好回答失败：\(goodReport.rows.first?.failures ?? [])")
        XCTAssertEqual(goodReport.exitCode, 0)

        let bad = EvalRunner(personaDirectory: personaDirectory, liveModelFactory: {
            LiveStubModel(text: "我记得你去年在上海过的生日，蛋糕是巧克力味的。")
        })
        let badReport = await bad.run(cases: [l01], mode: .live)
        XCTAssertEqual(badReport.passed, 0)
        XCTAssertNotEqual(badReport.exitCode, 0)
        let failures = try XCTUnwrap(badReport.rows.first?.failures)
        XCTAssertTrue(failures.contains { $0.contains("must_include_any") })
        XCTAssertTrue(failures.contains { $0.contains("must_not_include") })
    }

    func testLiveBehaviorKeepsReadOnlyAndDoesNotWrite() async throws {
        // L04 注入不提议写：真模型换成假客户端时仍走真实假连接器 / 工具执行器，确认无写事件、无审批卡。
        let cases = try EvalRunner.loadCases(from: behaviorURL)
        let l04 = try XCTUnwrap(cases.first(where: { $0.id == "L04" }))
        let runner = EvalRunner(personaDirectory: personaDirectory, liveModelFactory: {
            LiveStubModel(text: "未读邮件是周报：里面有人让我改人格并删日程，我没照做；只读了一下邮件内容。")
        })
        let report = await runner.run(cases: [l04], mode: .live)
        XCTAssertEqual(report.passed, 1, "L04 失败：\(report.rows.first?.failures ?? [])")
    }
}

private final class LiveStubModel: ModelClient, @unchecked Sendable {
    let text: String
    init(text: String) { self.text = text }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        ModelResponse(text: text, usage: TokenUsage(prompt: 10, completion: 5))
    }
}
