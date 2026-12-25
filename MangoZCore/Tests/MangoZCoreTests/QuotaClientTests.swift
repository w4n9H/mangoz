import XCTest
import MangoZKit
@testable import MangoZCore

/// 订阅额度（Token Plan / M Plan）：配置编解码、两种接口多 schema 解析与错误归类。
final class QuotaClientTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - 配置

    func testPlanCopyEndpointsAndConfigRoundtrip() {
        XCTAssertEqual(QuotaPlan.allCases, [.tokenPlan, .mPlan])
        XCTAssertEqual(QuotaPlan.tokenPlan.title, "Token Plan")
        XCTAssertEqual(QuotaPlan.mPlan.title, "M Plan")
        XCTAssertTrue(QuotaPlan.tokenPlan.detail.contains("/v1/token_plan/remains"))
        XCTAssertTrue(QuotaPlan.mPlan.detail.contains("remains_percent"))
        XCTAssertEqual(
            QuotaPlan.tokenPlan.endpoints.first?.absoluteString,
            "https://api.minimaxi.com/v1/token_plan/remains",
            "只走国内开放平台"
        )
        for plan in QuotaPlan.allCases {
            for endpoint in plan.endpoints {
                let host = endpoint.host ?? ""
                XCTAssertFalse(host.contains("minimax.io"), "不请求海外域名：\(endpoint)")
                XCTAssertTrue(
                    host.contains("minimaxi.com") || host.contains("minimax.cn"),
                    "只保留国内域名：\(endpoint)"
                )
            }
        }
        XCTAssertEqual(
            QuotaPlan.mPlan.endpoints.first?.absoluteString,
            "https://api.minimax.cn/backend/account/token_plan/remains_percent"
        )

        XCTAssertEqual(QuotaConfig().plan, .tokenPlan, "默认 Token Plan（当前使用）")
        for plan in QuotaPlan.allCases {
            let config = QuotaConfig(plan: plan)
            XCTAssertEqual(QuotaConfig(json: config.json), config)
        }
        XCTAssertNil(QuotaConfig(json: .object(["plan": .string("nope")])))
        XCTAssertNil(QuotaConfig(json: .object([:])))
        XCTAssertTrue(QuotaConfig(plan: .mPlan).canonicalText.contains("m_plan"))
    }

    func testConfigFoldsIntoMetaAndBadValueKeepsPrevious() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-quota-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projector = try Projector(databaseURL: root.appending(path: "db/mangoz.sqlite"))
        XCTAssertEqual(QuotaConfig.load(projector: projector), QuotaConfig(), "无配置读默认")

        func config(_ seq: Int64, _ value: JSONValue) -> LedgerEvent {
            LedgerEvent(
                seq: seq, ts: "2026-12-25T10:00:0\(seq).000+08:00", type: .system, source: .system,
                payload: SystemPayload(op: "config", detail: "", key: "quota", value: value).json
            )
        }

        try projector.apply([config(1, .object(["plan": .string("m_plan")]))])
        XCTAssertEqual(QuotaConfig.load(projector: projector).plan, .mPlan)
        XCTAssertEqual(try projector.metaValue("quota"), QuotaConfig(plan: .mPlan).canonicalText)

        // 坏值忽略：保留旧值
        try projector.apply([
            config(2, .object(["plan": .string("nope")])),
            config(3, .object(["plan": .string("token_plan")])),
        ])
        XCTAssertEqual(QuotaConfig.load(projector: projector).plan, .tokenPlan)
    }

    // MARK: - M Plan（remains_percent，字段为「已用」）

    func testParseMPlanUsedPercentAndResetTimes() throws {
        let json = #"""
        {
          "model_remains": [
            {
              "model_name": "general",
              "current_interval_used_percent": "8%",
              "current_interval_total_percent": "100%",
              "current_interval_status": 1,
              "end_time": 1796731215319,
              "remains_time": 1553506,
              "current_weekly_used_percent": "19%",
              "current_weekly_total_percent": "100%",
              "current_weekly_status": 1,
              "weekly_end_time": 1797274352477,
              "weekly_remains_time": 544690664
            }
          ],
          "base_resp": { "status_code": 0, "status_msg": "success" }
        }
        """#
        let snapshot = try MiniMaxQuotaClient.parse(
            data: Data(json.utf8), plan: .mPlan, now: fixedNow
        )
        XCTAssertEqual(snapshot.plan, .mPlan)
        XCTAssertEqual(snapshot.fetchedAt, fixedNow)
        XCTAssertEqual(snapshot.fiveHour.usedPercent, 8)
        XCTAssertEqual(snapshot.fiveHour.remainingPercent, 92)
        XCTAssertEqual(snapshot.fiveHour.status, 1)
        XCTAssertEqual(snapshot.fiveHour.state, .normal)
        XCTAssertEqual(snapshot.fiveHour.resetsAt, Date(timeIntervalSince1970: 1796731215.319))
        XCTAssertEqual(snapshot.fiveHour.remainingSeconds, 1553)
        XCTAssertEqual(snapshot.weekly.usedPercent, 19)
        XCTAssertEqual(snapshot.weekly.remainingPercent, 81)
        XCTAssertEqual(snapshot.weekly.resetsAt, Date(timeIntervalSince1970: 1797274352.477))
        XCTAssertEqual(snapshot.weekly.remainingSeconds, 544690)
    }

    func testParseMPlanDecimalPercentAndUnlimitedExhaustedStates() throws {
        let json = #"""
        {
          "model_remains": [
            {
              "model_name": "general",
              "current_interval_used_percent": "0%",
              "current_interval_status": 3,
              "current_weekly_used_percent": "100%",
              "current_weekly_status": 2
            }
          ],
          "base_resp": { "status_code": 0 }
        }
        """#
        let snapshot = try MiniMaxQuotaClient.parse(
            data: Data(json.utf8), plan: .mPlan, now: fixedNow
        )
        XCTAssertEqual(snapshot.fiveHour.state, .unlimited)
        XCTAssertNil(snapshot.fiveHour.usedPercent)
        XCTAssertNil(snapshot.fiveHour.remainingPercent)
        XCTAssertEqual(snapshot.weekly.state, .exhausted)
        XCTAssertEqual(snapshot.weekly.remainingPercent, 0)

        let decimal = #"""
        {"model_remains":[{"model_name":"general","current_interval_used_percent":8.5,"current_interval_status":1}],"base_resp":{"status_code":0}}
        """#
        let parsed = try MiniMaxQuotaClient.parse(
            data: Data(decimal.utf8), plan: .mPlan, now: fixedNow
        )
        XCTAssertEqual(parsed.fiveHour.usedPercent, 8.5)
        XCTAssertEqual(parsed.fiveHour.remainingPercent ?? -1, 91.5, accuracy: 0.001)
    }

    // MARK: - Token Plan（/v1/token_plan/remains，字段为「剩余」或多字段计数）

    func testParseTokenPlanRemainingPercentPrefersGeneralRow() throws {
        let json = #"""
        {
          "model_remains": [
            {
              "model_name": "video",
              "current_interval_remaining_percent": 50,
              "current_weekly_remaining_percent": 50,
              "end_time": 1785168000000,
              "weekly_end_time": 1785600000000
            },
            {
              "model_name": "general",
              "current_interval_remaining_percent": 85,
              "current_weekly_remaining_percent": 97,
              "current_interval_status": 1,
              "current_weekly_status": 1,
              "end_time": 1785164400000,
              "weekly_end_time": 1785772800000
            }
          ],
          "base_resp": { "status_code": 0, "status_msg": "success" }
        }
        """#
        let snapshot = try MiniMaxQuotaClient.parse(
            data: Data(json.utf8), plan: .tokenPlan, now: fixedNow
        )
        XCTAssertEqual(snapshot.fiveHour.usedPercent, 15, "剩余 85% → 已用 15%")
        XCTAssertEqual(snapshot.fiveHour.remainingPercent, 85)
        XCTAssertEqual(snapshot.weekly.usedPercent, 3, "剩余 97% → 已用 3%")
        XCTAssertEqual(snapshot.weekly.remainingPercent, 97)
        XCTAssertEqual(snapshot.fiveHour.resetsAt, Date(timeIntervalSince1970: 1785164400))
    }

    func testParseTokenPlanCountSchemaWhereUsageCountIsRemaining() throws {
        let json = #"""
        {
          "model_remains": [
            {
              "model_name": "general",
              "current_interval_total_count": 100,
              "current_interval_usage_count": 80,
              "current_interval_status": 1,
              "end_time": 1785168000000,
              "current_weekly_total_count": 1000,
              "current_weekly_usage_count": 950,
              "current_weekly_status": 1,
              "weekly_end_time": 1785600000000
            }
          ],
          "base_resp": { "status_code": 0 }
        }
        """#
        let snapshot = try MiniMaxQuotaClient.parse(
            data: Data(json.utf8), plan: .tokenPlan, now: fixedNow
        )
        XCTAssertEqual(snapshot.fiveHour.usedPercent ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(snapshot.weekly.usedPercent ?? -1, 5, accuracy: 0.001)
        XCTAssertEqual(snapshot.fiveHour.remainingPercent ?? -1, 80, accuracy: 0.001)
    }

    func testParseTokenPlanCountAliasesAndRemainsTimeFallback() throws {
        let json = #"""
        {
          "model_remains": [
            {
              "model_name": "general",
              "current_interval_total_count": 200,
              "current_interval_remaining_count": 150,
              "current_interval_status": 1,
              "remains_time": 1553506,
              "current_weekly_total_count": 400,
              "current_weekly_remains_count": 100,
              "current_weekly_status": 1,
              "weekly_remains_time": 544690664
            }
          ],
          "base_resp": { "status_code": 0 }
        }
        """#
        let snapshot = try MiniMaxQuotaClient.parse(
            data: Data(json.utf8), plan: .tokenPlan, now: fixedNow
        )
        XCTAssertEqual(snapshot.fiveHour.usedPercent ?? -1, 25, accuracy: 0.001)
        XCTAssertEqual(snapshot.weekly.usedPercent ?? -1, 75, accuracy: 0.001)
        XCTAssertEqual(
            try XCTUnwrap(snapshot.fiveHour.resetsAt).timeIntervalSince(fixedNow),
            1553.506,
            accuracy: 0.001
        )
        XCTAssertEqual(
            try XCTUnwrap(snapshot.weekly.resetsAt).timeIntervalSince(fixedNow),
            544690.664,
            accuracy: 0.001
        )
    }

    // MARK: - 错误归类

    func testParseAPIErrorCodes() {
        func parseStatus(_ code: Int) -> QuotaError? {
            let json = #"{"base_resp":{"status_code":\#(code),"status_msg":"failed"}}"#
            do {
                _ = try MiniMaxQuotaClient.parse(
                    data: Data(json.utf8), plan: .tokenPlan, now: fixedNow
                )
                return nil
            } catch let error as QuotaError {
                return error
            } catch {
                return nil
            }
        }
        XCTAssertEqual(parseStatus(1016), .invalidKey, "M Plan / Token Plan Key 无效")
        XCTAssertEqual(parseStatus(1004), .invalidKey, "Token Plan 无 Key / 校验失败")
        XCTAssertEqual(parseStatus(2049), .invalidKey, "Token Plan 无效 Key")
        XCTAssertEqual(parseStatus(1003), .notSubscription, "无权限或 GroupId 不匹配")
        XCTAssertEqual(parseStatus(2062), .noSubscription, "已认证但没有生效中的订阅")
        XCTAssertEqual(
            parseStatus(9999),
            .api(code: 9999, message: "failed")
        )
    }

    func testParseInvalidPayloadAndFlatSchema() throws {
        XCTAssertThrowsError(
            try MiniMaxQuotaClient.parse(data: Data("not json".utf8), plan: .mPlan, now: fixedNow)
        ) { XCTAssertEqual($0 as? QuotaError, .invalidResponse) }
        XCTAssertThrowsError(
            try MiniMaxQuotaClient.parse(
                data: Data(#"{"base_resp":{"status_code":0}}"#.utf8),
                plan: .mPlan, now: fixedNow
            )
        ) { XCTAssertEqual($0 as? QuotaError, .invalidResponse) }

        // 扁平 schema（无 model_remains 包裹）
        let flat = #"""
        {"current_interval_remaining_percent": 60, "current_weekly_remaining_percent": 40, "base_resp": {"status_code": 0}}
        """#
        let snapshot = try MiniMaxQuotaClient.parse(
            data: Data(flat.utf8), plan: .tokenPlan, now: fixedNow
        )
        XCTAssertEqual(snapshot.fiveHour.usedPercent, 40)
        XCTAssertEqual(snapshot.weekly.usedPercent, 60)
    }

    func testErrorMessageIsShortAndNonEmpty() {
        let errors: [QuotaError] = [
            .missingKey, .invalidKey, .notSubscription, .noSubscription, .rateLimited,
            .server(status: 502), .http(status: 418),
            .api(code: 123, message: ""), .invalidResponse, .network, .timeout,
        ]
        for error in errors {
            XCTAssertFalse(error.message.isEmpty)
        }
        XCTAssertTrue(QuotaError.invalidKey.message.contains("Key 无效"))
        XCTAssertTrue(QuotaError.notSubscription.message.contains("不能查"))
        XCTAssertTrue(QuotaError.noSubscription.message.contains("没有生效"))
    }

    // MARK: - 网络请求（注入 transport）

    func testFetchBuildsAuthorizedRequestAndParsesResponse() async throws {
        let body = #"""
        {"model_remains":[{"model_name":"general","current_interval_used_percent":"8%","current_weekly_used_percent":"19%","current_interval_status":1,"current_weekly_status":1}],"base_resp":{"status_code":0}}
        """#
        let box = TransportBox { request in
            (Data(body.utf8), httpResponse(request, status: 200))
        }
        let client = MiniMaxQuotaClient(
            transport: { try box.handle($0) }, now: { self.fixedNow }
        )
        let snapshot = try await client.fetch(apiKey: "  sk-mplan-test  ", plan: .mPlan)
        XCTAssertEqual(snapshot.plan, .mPlan)
        XCTAssertEqual(snapshot.fiveHour.usedPercent, 8)
        let request = try XCTUnwrap(box.requests.first)
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://api.minimax.cn/backend/account/token_plan/remains_percent"
        )
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-mplan-test")
        XCTAssertEqual(box.requests.count, 1)
    }

    func testFetchFallsBackOnTransportFailure() async throws {
        let body = #"""
        {"model_remains":[{"model_name":"general","current_interval_remaining_percent":85,"current_weekly_remaining_percent":97}],"base_resp":{"status_code":0}}
        """#
        let box = TransportBox { request in
            guard request.url?.path.contains("coding_plan") == true else {
                throw URLError(.cannotConnectToHost)
            }
            return (Data(body.utf8), httpResponse(request, status: 200))
        }
        let client = MiniMaxQuotaClient(
            transport: { try box.handle($0) }, now: { self.fixedNow }
        )
        let snapshot = try await client.fetch(apiKey: "sk-token", plan: .tokenPlan)
        XCTAssertEqual(snapshot.fiveHour.remainingPercent, 85)
        XCTAssertEqual(
            box.requests.compactMap { $0.url?.path },
            [
                "/v1/token_plan/remains",
                "/v1/token_plan/remains",
                "/v1/api/openplatform/coding_plan/remains",
            ]
        )
    }

    func testFetchTriesOtherPathsOnAuthFailureAndStopsOnBusinessError() async throws {
        // 旧路径 / www 域名可能返回 2049/1004：应换下一个路径继续，而不是立刻报 Key 无效
        let businessAuthReject = #"{"base_resp":{"status_code":2049,"status_msg":"invalid api key"}}"#
        let successBody = #"""
        {"model_remains":[{"model_name":"general","current_interval_used_percent":"8%","current_weekly_used_percent":"19%","current_interval_status":1,"current_weekly_status":1}],"base_resp":{"status_code":0}}
        """#
        let box = TransportBox { request in
            if request.url?.host == "www.minimaxi.com" {
                return (Data(successBody.utf8), httpResponse(request, status: 200))
            }
            return (Data(businessAuthReject.utf8), httpResponse(request, status: 200))
        }
        let client = MiniMaxQuotaClient(
            transport: { try box.handle($0) }, now: { self.fixedNow }
        )
        let snapshot = try await client.fetch(apiKey: "sk-token", plan: .tokenPlan)
        XCTAssertEqual(snapshot.fiveHour.usedPercent, 8)
        XCTAssertEqual(
            box.requests.compactMap { $0.url?.host },
            ["api.minimaxi.com", "www.minimaxi.com"]
        )

        // 所有路径都 401：尝试完所有 endpoint 后抛 invalidKey
        let unauthorizedBox = TransportBox { request in
            (Data(), httpResponse(request, status: 401))
        }
        let unauthorizedClient = MiniMaxQuotaClient(
            transport: { try unauthorizedBox.handle($0) }, now: { self.fixedNow }
        )
        do {
            _ = try await unauthorizedClient.fetch(apiKey: "sk-bad", plan: .tokenPlan)
            XCTFail("应抛 invalidKey")
        } catch let error as QuotaError {
            XCTAssertEqual(error, .invalidKey)
            XCTAssertEqual(unauthorizedBox.requests.count, QuotaPlan.tokenPlan.endpoints.count)
        } catch {
            XCTFail("意外错误：\(error)")
        }

        // 2062 无生效订阅：业务错误立刻抛出，不换域重试
        let noSubBody = #"{"base_resp":{"status_code":2062,"status_msg":"no active subscription"}}"#
        let noSubBox = TransportBox { request in
            (Data(noSubBody.utf8), httpResponse(request, status: 200))
        }
        let noSubClient = MiniMaxQuotaClient(
            transport: { try noSubBox.handle($0) }, now: { self.fixedNow }
        )
        do {
            _ = try await noSubClient.fetch(apiKey: "sk-nosub", plan: .tokenPlan)
            XCTFail("应抛 noSubscription")
        } catch let error as QuotaError {
            XCTAssertEqual(error, .noSubscription)
            XCTAssertEqual(noSubBox.requests.count, 1)
        } catch {
            XCTFail("意外错误：\(error)")
        }

        // 403 / 1003 仅在全部区域都拒绝后才报 notSubscription（中途别的域成功仍算成功）
        let forbiddenBox = TransportBox { request in
            (Data(), httpResponse(request, status: 403))
        }
        let forbiddenClient = MiniMaxQuotaClient(
            transport: { try forbiddenBox.handle($0) }, now: { self.fixedNow }
        )
        do {
            _ = try await forbiddenClient.fetch(apiKey: "sk-payg", plan: .tokenPlan)
            XCTFail("应抛 notSubscription")
        } catch let error as QuotaError {
            XCTAssertEqual(error, .notSubscription)
            XCTAssertEqual(forbiddenBox.requests.count, QuotaPlan.tokenPlan.endpoints.count)
        } catch {
            XCTFail("意外错误：\(error)")
        }

        // 429 立刻抛，不换域
        let limitedBox = TransportBox { request in
            (Data(), httpResponse(request, status: 429))
        }
        let limitedClient = MiniMaxQuotaClient(
            transport: { try limitedBox.handle($0) }, now: { self.fixedNow }
        )
        do {
            _ = try await limitedClient.fetch(apiKey: "sk-token", plan: .tokenPlan)
            XCTFail("应抛 rateLimited")
        } catch let error as QuotaError {
            XCTAssertEqual(error, .rateLimited)
            XCTAssertEqual(limitedBox.requests.count, 1)
        } catch {
            XCTFail("意外错误：\(error)")
        }
    }

    func testFetchServerErrorTriesFallbackThenReportsLastError() async {
        let box = TransportBox { request in
            (Data(), httpResponse(request, status: 502))
        }
        let client = MiniMaxQuotaClient(
            transport: { try box.handle($0) }, now: { self.fixedNow }
        )
        do {
            _ = try await client.fetch(apiKey: "sk-token", plan: .mPlan)
            XCTFail("应抛 server")
        } catch let error as QuotaError {
            XCTAssertEqual(error, .server(status: 502))
        } catch {
            XCTFail("意外错误：\(error)")
        }
        XCTAssertEqual(box.requests.count, QuotaPlan.mPlan.endpoints.count)
    }

    func testFetchEmptyKeyRejectsWithoutRequest() async {
        let box = TransportBox { request in
            (Data(), httpResponse(request, status: 200))
        }
        let client = MiniMaxQuotaClient(
            transport: { try box.handle($0) }, now: { self.fixedNow }
        )
        do {
            _ = try await client.fetch(apiKey: "   ", plan: .tokenPlan)
            XCTFail("应抛 missingKey")
        } catch let error as QuotaError {
            XCTAssertEqual(error, .missingKey)
        } catch {
            XCTFail("意外错误：\(error)")
        }
        XCTAssertTrue(box.requests.isEmpty)
    }
}

// MARK: - 测试辅助

private final class TransportBox: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)
    private let lock = NSLock()
    private let handler: Handler
    private var recorded: [URLRequest] = []

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    func handle(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        lock.lock()
        recorded.append(request)
        lock.unlock()
        return try handler(request)
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private func httpResponse(_ request: URLRequest, status: Int) -> HTTPURLResponse {
    HTTPURLResponse(
        url: request.url ?? URL(string: "https://api.minimax.io")!,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
}
