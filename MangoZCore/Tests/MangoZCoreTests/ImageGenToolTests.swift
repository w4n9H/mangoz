import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import MangoZKit
@testable import MangoZCore

/// P3.6：`generate_image` 执行体（MiniMax 两档两接口、不重试、解码验图、`BlobStore.put`、回执 + blob）。
final class ImageGenToolTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var work: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var projector: Projector!
    private var reader: LedgerReader!
    private var clock: ImageGenTestClock!
    private var center: ApprovalCenter!
    private var meter: UsageMeter!
    private var executor: ToolExecutor!
    private var persona: PersonaSpec!
    private var session: URLSession!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-imagegen-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: "Documents", directoryHint: .isDirectory), withIntermediateDirectories: true)
        persona = try TestFixtures.loadPersona()
        clock = ImageGenTestClock(fixedDate)
        let ids = ImageGenIDBox()
        log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(
            log: log, clock: clock,
            idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) })
        )
        projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        reader = LedgerReader(log: log)
        meter = UsageMeter(clock: clock)
        center = ApprovalCenter(writer: writer, reader: reader, projector: projector, clock: clock)
        session = makeSession()
        executor = makeExecutor()
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeExecutor() -> ToolExecutor {
        let ids = ImageGenIDBox()
        return ToolExecutor(
            writer: writer, reader: reader, projector: projector,
            clock: clock, idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) }),
            home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil }, webRetry: .immediate(),
            approvalTTL: 1_800, approvals: center, usageMeter: meter,
            minimaxKeyProvider: { "sk-mini" },
            imageSession: session,
            blobs: BlobStore(root: base)
        )
    }

    private func makeRuntime(model: GenMockModel) -> AgentRuntime {
        AgentRuntime(
            root: base, writer: writer, projector: projector, model: model,
            clock: clock, persona: persona, tools: executor,
            deepSeekKeyProvider: { nil }, approvalCenter: center, usageMeter: meter, maxSteps: 10
        )
    }

    private static func toolCall(_ id: String, _ name: String, _ args: JSONValue) -> ModelToolCall {
        let data = (try? JSONEncoder().encode(args)) ?? Data("{}".utf8)
        return ModelToolCall(id: id, name: name, arguments: String(decoding: data, as: UTF8.self))
    }

    private func events() throws -> [LedgerEvent] {
        try reader.readAll()
    }

    private func setImageQuality(_ quality: String) async throws {
        let event = try await writer.appendSystemConfig(
            key: "image", value: .object(["quality": .string(quality)])
        )
        try projector.apply(event)
    }

    private func makeImageData(width: Int, height: Int, type: UTType = .jpeg) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.9, green: 0.5, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!
        let buffer = NSMutableData()
        let dest = CGImageDestinationCreateWithData(buffer, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return buffer as Data
    }

    private func respond(_ request: URLRequest, status: Int, body: String) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (response, Data(body.utf8))
    }

    private func bodyData(_ request: URLRequest?) -> Data? {
        guard let request else { return nil }
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: 4096)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    private func requestJSON(_ request: URLRequest?) throws -> [String: Any] {
        let data = try XCTUnwrap(bodyData(request))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func fastBody(base64: String) -> String {
        #"{"base_resp":{"status_code":0,"status_msg":"success"},"data":{"image_base64":["\#(base64)"]},"id":"img_1"}"#
    }

    private func bestBody(base64: String) -> String {
        #"{"created":1,"data":[{"b64_json":"\#(base64)","revised_prompt":"画一只橘猫","size":"1024x1024"}],"output_format":"jpeg"}"#
    }

    // MARK: - 请求体逐字段

    func testFastRequestShapeAndParsing() async throws {
        let image = makeImageData(width: 32, height: 24)
        let encoded = image.base64EncodedString()
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.fastBody(base64: encoded))
        }
        let client = ImageGenTool(key: "sk-mini", session: session)
        let result = try await client.generate(prompt: "画一只橘猫", quality: .fast)
        XCTAssertEqual(result.data, image)
        XCTAssertEqual(result.mime, "image/jpeg")
        XCTAssertEqual(result.width, 32)
        XCTAssertEqual(result.height, 24)

        let recorded = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(recorded.httpMethod, "POST")
        XCTAssertEqual(recorded.url?.absoluteString, "https://api.minimaxi.com/v1/image_generation")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Authorization"), "Bearer sk-mini")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(recorded.timeoutInterval, 140, "fast 档位等待 120 s + 20 s")

        let json = try requestJSON(recorded)
        XCTAssertEqual(Set(json.keys), ["model", "prompt", "response_format"], "fast 请求体不能带 area / aspect_ratio")
        XCTAssertEqual(json["model"] as? String, "image-01")
        XCTAssertEqual(json["prompt"] as? String, "画一只橘猫")
        XCTAssertEqual(json["response_format"] as? String, "base64")
        XCTAssertNil(json["area"])
        XCTAssertEqual(MockURLProtocol.requestCount, 1)
    }

    func testBestRequestShapeAndParsing() async throws {
        let image = makeImageData(width: 40, height: 40)
        let encoded = image.base64EncodedString()
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.bestBody(base64: encoded))
        }
        let client = ImageGenTool(key: "sk-mini", session: session)
        let result = try await client.generate(prompt: "画一只橘猫", quality: .best)
        XCTAssertEqual(result.data, image)
        XCTAssertEqual(result.mime, "image/jpeg")
        XCTAssertEqual(result.width, 40)
        XCTAssertEqual(result.height, 40)

        let recorded = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(recorded.httpMethod, "POST")
        XCTAssertEqual(recorded.url?.absoluteString, "https://api.minimaxi.com/v1/images/generations")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Authorization"), "Bearer sk-mini")
        XCTAssertEqual(recorded.timeoutInterval, 620, "best 档位等待 600 s + 20 s")

        let json = try requestJSON(recorded)
        XCTAssertEqual(
            Set(json.keys),
            ["model", "prompt", "response_format", "aspect_ratio", "area", "disable_prompt_enhanced"]
        )
        XCTAssertEqual(json["model"] as? String, "MiniMax-H3-Image")
        XCTAssertEqual(json["prompt"] as? String, "画一只橘猫")
        XCTAssertEqual(json["response_format"] as? String, "b64_json")
        XCTAssertEqual(json["aspect_ratio"] as? String, "1:1")
        XCTAssertEqual(json["area"] as? String, "1K")
        XCTAssertEqual(json["disable_prompt_enhanced"] as? Bool, true)
        XCTAssertEqual(MockURLProtocol.requestCount, 1)
    }

    func testFastCommaJoinedBase64TakesFirstImage() async throws {
        let first = makeImageData(width: 16, height: 16)
        let second = makeImageData(width: 8, height: 8)
        let joined = first.base64EncodedString() + "," + second.base64EncodedString()
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.fastBody(base64: joined))
        }
        let result = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "两只", quality: .fast)
        XCTAssertEqual(result.data, first, "老逗号串只取第一段")
        XCTAssertEqual(result.width, 16)
        XCTAssertEqual(result.height, 16)

        // 老形状：image_base64 本身是逗号串（不是数组）
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: #"{"base_resp":{"status_code":0,"status_msg":"success"},"data":{"image_base64":"\#(joined)"}}"#)
        }
        let legacy = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "两只", quality: .fast)
        XCTAssertEqual(legacy.data, first, "老逗号串字符串形态也只取第一段")
    }

    // MARK: - 两套错误体

    func testFastBaseRespErrorOn200() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: #"{"base_resp":{"status_code":1004,"status_msg":"prompt 不合规"},"data":{}}"#)
        }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .fast)
            XCTFail("base_resp 非 0 应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error, .serverFailure(code: 1004, message: "prompt 不合规"))
            XCTAssertEqual(error.errorKind, .toolFailed)
            XCTAssertTrue(error.message.contains("1004"), error.message)
            XCTAssertTrue(error.message.contains("prompt 不合规"), error.message)
        }
    }

    func testFastModelMismatch2013() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: #"{"base_resp":{"status_code":2013,"status_msg":"unsupported model: MiniMax-H3-Image"}}"#)
        }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .fast)
            XCTFail("2013 应报接口和模型名配错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error, .modelMismatch(code: 2013))
            XCTAssertEqual(error.errorKind, .toolFailed)
            XCTAssertEqual(error.message, "接口和模型名配错了（代码 bug）")
        }
    }

    func testBestDataLevelErrorOn200() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: #"{"created":1,"data":[{"error":{"code":2001,"message":"内容审核不通过"}}]}"#)
        }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .best)
            XCTFail("data[].error 应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error, .serverFailure(code: 2001, message: "内容审核不通过"))
            XCTAssertEqual(error.errorKind, .toolFailed)
            XCTAssertTrue(error.message.contains("内容审核不通过"), error.message)
        }
    }

    func testHTTPStatusErrorMapping() async throws {
        // 401
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 401, body: #"{"error":{"message":"invalid api key"}}"#)
        }
        do {
            _ = try await ImageGenTool(key: "bad", session: session).generate(prompt: "x", quality: .fast)
            XCTFail("401 应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error.errorKind, .toolFailed)
            XCTAssertTrue(error.message.contains("key 没通过校验"), error.message)
        }

        // 402
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 402, body: #"{"error":{"message":"insufficient balance"}}"#)
        }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .best)
            XCTFail("402 应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error.errorKind, .toolFailed)
            XCTAssertEqual(error.message, "MiniMax 余额不够，这张没画")
        }

        // 422：服务端 message 原文 + tool_invalid_args
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 422, body: #"{"error":{"message":"prompt exceeds maximum length"}}"#)
        }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .best)
            XCTFail("422 应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error.errorKind, .toolInvalidArgs)
            XCTAssertEqual(error.message, "prompt exceeds maximum length")
        }

        // 400 带 2013 文案
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 400, body: #"{"error":{"message":"2013 unsupported model"}}"#)
        }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .best)
            XCTFail("2013 应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error, .modelMismatch(code: 2013))
            XCTAssertEqual(error.errorKind, .toolFailed)
            XCTAssertEqual(error.message, "接口和模型名配错了（代码 bug）")
        }

        // 500
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 500, body: #"{"error":{"message":"internal error"}}"#)
        }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .fast)
            XCTFail("500 应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error.errorKind, .toolFailed)
            XCTAssertTrue(error.message.contains("500"), error.message)
            XCTAssertTrue(error.message.contains("internal error"), error.message)
        }
    }

    // MARK: - 超时 / 断流不重试

    func testTimeoutDoesNotRetry() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { _ in throw URLError(.timedOut) }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .best)
            XCTFail("超时应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error, .timeout)
            XCTAssertEqual(error.errorKind, .timeout)
            XCTAssertTrue(error.message.contains("可能已经画完并计费"), error.message)
            XCTAssertTrue(error.message.contains("别自动重试"), error.message)
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 1, "生图超时永不自动重试")
    }

    func testNetworkBreakDoesNotRetry() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { _ in throw URLError(.networkConnectionLost) }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .fast)
            XCTFail("断流应报错")
        } catch let error as ImageGenError {
            if case .network = error {
                XCTAssertEqual(error.errorKind, .net)
                XCTAssertTrue(error.message.contains("计费"), error.message)
                XCTAssertTrue(error.message.contains("别自动重试"), error.message)
            } else {
                XCTFail("应归类 network，实际 \(error)")
            }
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 1, "断流永不自动重试")
    }

    // MARK: - 解码 / 验图

    func testDecodeErrors() async throws {
        let session = makeSession()

        // base64 解不开
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.fastBody(base64: "!!!not-base64!!!"))
        }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .fast)
            XCTFail("坏 base64 应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error, .invalidBase64)
            XCTAssertEqual(error.errorKind, .toolFailed)
        }

        // 解出来不是图
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.bestBody(base64: Data("not an image".utf8).base64EncodedString()))
        }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .best)
            XCTFail("非图应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error, .notImage)
            XCTAssertEqual(error.errorKind, .toolFailed)
        }

        // 缺字段 / 空串
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: #"{"base_resp":{"status_code":0,"status_msg":"success"},"data":{}}"#)
        }
        do {
            _ = try await ImageGenTool(key: "sk-mini", session: session).generate(prompt: "x", quality: .fast)
            XCTFail("缺 base64 应报错")
        } catch let error as ImageGenError {
            XCTAssertEqual(error, .missingBase64)
            XCTAssertEqual(error.errorKind, .toolFailed)
        }
    }

    // MARK: - 确认卡 + 批准后执行（全链路）

    func testPendingCardShowsPreviewAndDoesNotCallNetwork() async throws {
        MockURLProtocol.setHandler { _ in
            XCTFail("批准前不能发请求")
            throw URLError(.badServerResponse)
        }
        let execution = try await executor.execute(
            callID: "c1", tool: "generate_image",
            arguments: .object(["prompt": .string("画一只橘猫")]), turn: "t_0001"
        )
        XCTAssertEqual(execution.status, .pendingApproval)
        let approvalID = try XCTUnwrap(execution.approvalID)
        XCTAssertEqual(MockURLProtocol.requestCount, 0, "未批准不发请求")

        let approval = try XCTUnwrap(try projector.approvals().first { $0.id == approvalID })
        let preview = approval.preview
        XCTAssertEqual(preview.title, "生图 · 最快 image-01")
        XCTAssertEqual(preview.lines, ["画一只橘猫", "1K · 1:1", "最快 image-01 · ¥0.025/张（本次 ¥0.025）"])
        XCTAssertEqual(preview.effect, "external")
        XCTAssertEqual(preview.note, "调用 MiniMax 生图，按张计费，不可撤回")

        let all = try events()
        let call = try XCTUnwrap(all.first { $0.type == .toolCall })
        let callPayload = ToolCallPayload(json: call.payload)
        XCTAssertEqual(callPayload.tool, "generate_image")
        XCTAssertEqual(callPayload.effect, .external)
        XCTAssertEqual(callPayload.gate, .confirm)
        let result = ToolResultPayload(json: try XCTUnwrap(all.first { $0.type == .toolResult }).payload)
        XCTAssertEqual(result.status, .pendingApproval)
        XCTAssertEqual(result.approval, approvalID)
        XCTAssertEqual(all.last?.type, .approval)
    }

    func testApprovedFastRunWritesBlobReceiptAndUsage() async throws {
        let image = makeImageData(width: 1024, height: 1024)
        let base64 = image.base64EncodedString()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.fastBody(base64: base64))
        }
        let model = GenMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [Self.toolCall("c1", "generate_image", .object(["prompt": .string("画一只橘猫")]))]
                )
            }
            return ModelResponse(text: "画好了，去看看吧。", usage: TokenUsage(prompt: 20, completion: 4))
        }
        let runtime = makeRuntime(model: model)
        let first = try await runtime.send("画一只橘猫")
        let approvalID = try XCTUnwrap(first.pendingApprovalID)
        XCTAssertNil(first.reply)
        XCTAssertEqual(MockURLProtocol.requestCount, 0, "出卡即停，还没发请求")

        let approved = try await center.approve(approvalID)
        XCTAssertEqual(approved.status, "approved")
        let ran = try await runtime.runApproved(approvalID: approvalID)
        let turnResult = try XCTUnwrap(ran)
        XCTAssertEqual(turnResult.reply, "画好了，去看看吧。")
        XCTAssertEqual(MockURLProtocol.requestCount, 1)

        // 请求形状（批准后按档位 fast）
        let recorded = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(recorded.url?.absoluteString, "https://api.minimaxi.com/v1/image_generation")
        let json = try requestJSON(recorded)
        XCTAssertEqual(Set(json.keys), ["model", "prompt", "response_format"])
        XCTAssertEqual(json["model"] as? String, "image-01")

        // tool_result：ok + receipt + blob + meta，无 base64
        let all = try events()
        let okEvents = all.filter {
            $0.type == .toolResult &&
            ToolResultPayload(json: $0.payload).approval == approvalID &&
            ToolResultPayload(json: $0.payload).status == .ok
        }
        XCTAssertEqual(okEvents.count, 1)
        let ok = ToolResultPayload(json: okEvents[0].payload)
        XCTAssertEqual(ok.tool, "generate_image")
        XCTAssertEqual(ok.receiptID, "rcpt_\(approvalID)")
        XCTAssertEqual(ok.summary, "画好一张图 · 1024×1024")
        let blob = try XCTUnwrap(ok.blob)
        XCTAssertEqual(blob.bytes, image.count)
        XCTAssertEqual(blob.mime, "image/jpeg")
        XCTAssertEqual(blob.sha256, BlobStore.sha256Hex(image))
        let exported = work.appending(path: "Images/mangoz-\(Timestamp.fileStamp(from: fixedDate)).jpg")
        XCTAssertEqual(ok.content, "图已存好 · 1024×1024 · 存到 \(exported.path)（blob \(blob.sha256.prefix(8))…；图不在上下文里）")
        XCTAssertEqual(try Data(contentsOf: exported), image, "另存一份到第一个工作区根 Images/ 下，用户找得到")
        let meta = try XCTUnwrap(ok.meta)
        XCTAssertEqual(meta["quality"]?.stringValue, "fast")
        XCTAssertEqual(meta["width"]?.intValue, 1024)
        XCTAssertEqual(meta["height"]?.intValue, 1024)
        guard case .double(let price)? = meta["price_cny"] else {
            return XCTFail("meta.price_cny 应为数字")
        }
        XCTAssertEqual(price, 0.025, accuracy: 1e-9)

        // 原图落 blobs/<sha256>
        let stored = base.appending(path: "blobs/\(blob.sha256)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.path))
        XCTAssertEqual(try Data(contentsOf: stored), image)

        // base64 不进账本 / 上下文
        let allPayloadText = all.map { (try? LedgerCodec.encodePayloadText($0.payload)) ?? "" }.joined(separator: "\n")
        XCTAssertFalse(allPayloadText.contains(base64.prefix(40)), "base64 不进账本")
        XCTAssertFalse(ok.content.contains(base64.prefix(16)))

        // 模型收到的是那一行回执，不是图
        let request = try XCTUnwrap(model.requests.last)
        let toolMessage = try XCTUnwrap(request.messages.last { $0.role == "tool" })
        XCTAssertTrue(toolMessage.content.contains("图已存好 · 1024×1024"), toolMessage.content)
        XCTAssertFalse(toolMessage.content.contains(base64.prefix(16)))

        // UsageMeter：1 张 + 人民币金额
        let used = await meter.used("generate_image")
        let spent = await meter.spent("generate_image")
        XCTAssertEqual(used, 1)
        XCTAssertEqual(spent, 0.025, accuracy: 1e-9)
        let remaining = await meter.remaining("generate_image")
        XCTAssertNil(remaining, "生图不设硬限额（每张都要点批准）")
    }

    func testBestTierChosenFromMetaImage() async throws {
        try await setImageQuality("best")
        let image = makeImageData(width: 1024, height: 1024)
        let base64 = image.base64EncodedString()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.bestBody(base64: base64))
        }
        let execution = try await executor.execute(
            callID: "c1", tool: "generate_image",
            arguments: .object(["prompt": .string("画一只橘猫")]), turn: "t_0001"
        )
        XCTAssertEqual(execution.status, .pendingApproval)
        let approvalID = try XCTUnwrap(execution.approvalID)
        let approval = try XCTUnwrap(try projector.approvals().first { $0.id == approvalID })
        let preview = approval.preview
        XCTAssertEqual(preview.title, "生图 · 最好 H3")
        XCTAssertEqual(preview.lines, ["画一只橘猫", "1K · 1:1", "最好 H3 · ¥0.143/张（本次 ¥0.143）"])

        let model = GenMockModel { _, _ in
            ModelResponse(text: "画好了。", usage: TokenUsage(prompt: 20, completion: 4))
        }
        let runtime = makeRuntime(model: model)
        _ = try await center.approve(approvalID)
        let ran = try await runtime.runApproved(approvalID: approvalID)
        XCTAssertNotNil(ran)

        let recorded = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(recorded.url?.absoluteString, "https://api.minimaxi.com/v1/images/generations")
        let json = try requestJSON(recorded)
        XCTAssertEqual(
            Set(json.keys),
            ["model", "prompt", "response_format", "aspect_ratio", "area", "disable_prompt_enhanced"]
        )
        XCTAssertEqual(json["model"] as? String, "MiniMax-H3-Image")
        XCTAssertEqual(json["area"] as? String, "1K")
        XCTAssertEqual(json["disable_prompt_enhanced"] as? Bool, true)

        let all = try events()
        let ok = try XCTUnwrap(all.last {
            $0.type == .toolResult && ToolResultPayload(json: $0.payload).status == .ok
        })
        let payload = ToolResultPayload(json: ok.payload)
        XCTAssertEqual(payload.meta?["quality"]?.stringValue, "best")
        guard case .double(let price)? = payload.meta?["price_cny"] else {
            return XCTFail("meta.price_cny 应为数字")
        }
        XCTAssertEqual(price, 0.143, accuracy: 1e-9)
        let spent = await meter.spent("generate_image")
        XCTAssertEqual(spent, 0.143, accuracy: 1e-9)
    }

    func testApprovedFailuresLeaveNoBlobAndNoUsage() async throws {
        // 402 余额不够
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 402, body: #"{"error":{"message":"insufficient balance"}}"#)
        }
        let execution = try await executor.execute(
            callID: "c1", tool: "generate_image",
            arguments: .object(["prompt": .string("画一只橘猫")]), turn: "t_0001"
        )
        let approvalID = try XCTUnwrap(execution.approvalID)
        _ = try await center.approve(approvalID)
        let model = GenMockModel { _, _ in
            ModelResponse(text: "没画成，余额不够。", usage: TokenUsage(prompt: 20, completion: 4))
        }
        let runtime = makeRuntime(model: model)
        _ = try await runtime.runApproved(approvalID: approvalID)

        let all = try events()
        let failed = try XCTUnwrap(all.last {
            $0.type == .toolResult && ToolResultPayload(json: $0.payload).approval == approvalID &&
            ToolResultPayload(json: $0.payload).status == .error
        })
        let payload = ToolResultPayload(json: failed.payload)
        XCTAssertEqual(payload.errorKind, .toolFailed)
        XCTAssertEqual(payload.message, "MiniMax 余额不够，这张没画")
        XCTAssertNil(payload.blob)
        let blobsDir = base.appending(path: "blobs")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: blobsDir.path)) ?? []
        XCTAssertTrue(files.isEmpty, "失败不落盘：\(files)")
        let used = await meter.used("generate_image")
        let spent = await meter.spent("generate_image")
        XCTAssertEqual(used, 0)
        XCTAssertEqual(spent, 0, accuracy: 1e-9)
    }

    func testApprovedTimeoutReturnsTimeoutKindOnce() async throws {
        MockURLProtocol.setHandler { _ in throw URLError(.timedOut) }
        let execution = try await executor.execute(
            callID: "c1", tool: "generate_image",
            arguments: .object(["prompt": .string("画一只橘猫")]), turn: "t_0001"
        )
        let approvalID = try XCTUnwrap(execution.approvalID)
        _ = try await center.approve(approvalID)
        let model = GenMockModel { _, _ in
            ModelResponse(text: "超时了，可能已经计费。", usage: TokenUsage(prompt: 20, completion: 4))
        }
        let runtime = makeRuntime(model: model)
        _ = try await runtime.runApproved(approvalID: approvalID)
        XCTAssertEqual(MockURLProtocol.requestCount, 1, "超时不重试")

        let all = try events()
        let failed = try XCTUnwrap(all.last {
            $0.type == .toolResult && ToolResultPayload(json: $0.payload).approval == approvalID
        })
        let payload = ToolResultPayload(json: failed.payload)
        XCTAssertEqual(payload.status, .error)
        XCTAssertEqual(payload.errorKind, .timeout)
        XCTAssertTrue(payload.message?.contains("别自动重试") ?? false, payload.message ?? "")
        XCTAssertNil(payload.blob)
    }
}

// MARK: - 夹具

private final class ImageGenTestClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) {
        self.current = date
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class ImageGenIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var turn = 0
    private var entity = 0

    func nextTurn() -> String {
        lock.lock()
        defer { lock.unlock() }
        turn += 1
        return String(format: "t_%04x", turn)
    }

    func nextEntity(_ prefix: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        entity += 1
        return prefix + String(format: "%04x", entity)
    }
}

private final class GenMockModel: ModelClient, @unchecked Sendable {
    typealias Handler = @Sendable (ModelRequest, Int) async throws -> ModelResponse
    private let lock = NSLock()
    private var recorded: [ModelRequest] = []
    private var count = 0
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        recorded.append(request)
        count += 1
        let index = count - 1
        lock.unlock()
        return try await handler(request, index)
    }
}
