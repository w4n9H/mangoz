import XCTest
@testable import MangoZCore

/// P4.6：`ModelWakeJudge` —— 心跳 / 连接器判定的严格 JSON 解析与 `routes.heartbeat` 路由。
final class WakeJudgeTests: XCTestCase {
    private final class CaptureModel: ModelClient, @unchecked Sendable {
        private let lock = NSLock()
        private var recordedRequests: [ModelRequest] = []
        private var response: Result<ModelResponse, Error>

        init(response: Result<ModelResponse, Error>) {
            self.response = response
        }

        func setResponse(_ result: Result<ModelResponse, Error>) {
            lock.lock()
            response = result
            lock.unlock()
        }

        func complete(_ request: ModelRequest) async throws -> ModelResponse {
            lock.lock()
            recordedRequests.append(request)
            let current = response
            lock.unlock()
            return try current.get()
        }

        var requests: [ModelRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recordedRequests
        }
    }

    private func makeProjector() throws -> Projector {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-judge-\(UUID().uuidString)", directoryHint: .isDirectory)
        try AppPaths.prepare(root: root)
        return try Projector(databaseURL: AppPaths.databaseURL(root: root))
    }

    func testParseJSONObjectAcceptsFencedAndRejectsGarbage() {
        let fenced = "```json\n{\"matter\": true, \"items\": []}\n```"
        let parsed = ModelWakeJudge.parseJSONObject(fenced)
        XCTAssertEqual(parsed?["matter"]?.boolValue, true)
        XCTAssertEqual(ModelWakeJudge.parseJSONObject("{\"relevant\": false}")?["relevant"]?.boolValue, false)
        XCTAssertNil(ModelWakeJudge.parseJSONObject("不是 JSON"))
        XCTAssertNil(ModelWakeJudge.parseJSONObject(""))
        XCTAssertNil(ModelWakeJudge.parseJSONObject("[1, 2, 3]"))
    }

    func testJudgeHeartbeatParsesVerdictAndUsesHeartbeatRoute() async throws {
        let projector = try makeProjector()
        defer { projector.close() }
        let model = CaptureModel(response: .success(ModelResponse(
            text: "```json\n{\"matter\": true, \"items\": [{\"ref_seq\": 42, \"why\": \"到点了\"}]}\n```"
        )))
        let judge = ModelWakeJudge(
            model: model, projector: projector, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!
        )
        let verdict = await judge.judgeHeartbeat([
            HeartbeatCandidate(refSeq: 42, kind: "prospect", summary: "交房租")
        ])
        XCTAssertEqual(verdict?.matter, true)
        XCTAssertEqual(verdict?.items, [HeartbeatItem(refSeq: 42, why: "到点了")])

        let request = try XCTUnwrap(model.requests.first)
        XCTAssertEqual(request.model, ModelRoutes.defaults.heartbeat.model)
        XCTAssertEqual(request.thinking, Optional(ModelRoutes.defaults.heartbeat.thinking))
        XCTAssertFalse(request.stream)
        XCTAssertEqual(request.messages.first?.role, "system")
        XCTAssertTrue(request.messages.last?.content.contains("交房租") ?? false)
    }

    func testJudgeConnectorParsesVerdictAndFailuresReturnNil() async throws {
        let projector = try makeProjector()
        defer { projector.close() }
        let zone = TimeZone(secondsFromGMT: 8 * 3600)!
        let model = CaptureModel(response: .success(ModelResponse(
            text: "{\"relevant\": false, \"why\": \"无关\"}"
        )))
        let judge = ModelWakeJudge(model: model, projector: projector, timeZone: zone)
        let event = ConnectorEvent(
            id: "ev_1", kind: "calendar", title: "推送", summary: "摘要",
            at: Date(timeIntervalSince1970: 1_800_000_000), evidenceSeqs: []
        )
        let verdict = await judge.judgeConnector(event)
        XCTAssertEqual(verdict, ConnectorVerdict(relevant: false, why: "无关"))
        XCTAssertTrue(model.requests.first?.messages.first?.content.contains("连接器") ?? false)

        // 不是 JSON → nil（调度器记 gate.judge_failed）
        model.setResponse(.success(ModelResponse(text: "我觉得还行")))
        let garbage = await judge.judgeConnector(event)
        XCTAssertNil(garbage)
        let heartbeatNil = await judge.judgeHeartbeat([
            HeartbeatCandidate(refSeq: 1, kind: "approval", summary: "卡")
        ])
        XCTAssertNil(heartbeatNil)

        // 网络错 → nil
        model.setResponse(.failure(ModelClientError.invalidResponse("boom")))
        let failed = await judge.judgeHeartbeat([
            HeartbeatCandidate(refSeq: 1, kind: "approval", summary: "卡")
        ])
        XCTAssertNil(failed)
    }
}
