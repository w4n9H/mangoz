import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import MangoZKit
@testable import MangoZCore

private final class ImageMockModelClient: ModelClient, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ModelRequest] = []
    private let reply: String

    init(reply: String = "看到了。") {
        self.reply = reply
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private func record(_ request: ModelRequest) {
        lock.lock()
        recorded.append(request)
        lock.unlock()
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        record(request)
        return ModelResponse(text: reply, usage: TokenUsage(prompt: 20, completion: 3))
    }
}

final class MultimodalTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-mm-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makePNG(width: Int = 64, height: Int = 32) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!
        let buffer = NSMutableData()
        let dest = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return buffer as Data
    }

    private func ref(_ data: Data, mime: String = "image/png") -> BlobRef {
        BlobRef(sha256: BlobStore.sha256Hex(data), bytes: data.count, mime: mime)
    }

    // MARK: - Payload / Codable

    func testUserMessagePayloadBlobRoundTripAndLegacyBytes() throws {
        let legacy = UserMessagePayload(text: "早", channel: "s")
        XCTAssertEqual(legacy.json, .object(["text": .string("早"), "channel": .string("s")]))
        XCTAssertEqual(UserMessagePayload(json: legacy.json), legacy)

        let blob = BlobRef(sha256: String(repeating: "a", count: 64), bytes: 123, mime: "image/png")
        let withBlob = UserMessagePayload(text: "", channel: "m", blob: blob)
        let json = withBlob.json
        XCTAssertEqual(json["blob"], .object([
            "sha256": .string(String(repeating: "a", count: 64)), "bytes": .int(123), "mime": .string("image/png"),
        ]))
        XCTAssertEqual(UserMessagePayload(json: json), withBlob)
        XCTAssertNil(UserMessagePayload(json: .object(["text": .string("早"), "channel": .string("s")])).blob)
    }

    func testChatMessageCodableOmitsImageWhenAbsentAndStoresOnlyRef() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let plain = ChatMessage(role: "user", content: "早")
        XCTAssertEqual(String(decoding: try encoder.encode(plain), as: UTF8.self),
                       #"{"content":"早","role":"user"}"#)
        XCTAssertEqual(try JSONDecoder().decode(ChatMessage.self, from: encoder.encode(plain)), plain)

        let blob = BlobRef(sha256: String(repeating: "b", count: 64), bytes: 9, mime: "image/png")
        let withData = ChatMessage(
            role: "user", content: "【用户说】看",
            image: ChatImage(ref: ChatImageRef(blob: blob), data: Data("PNGDATA!!".utf8), mime: "image/jpeg")
        )
        let encoded = try encoder.encode(withData)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(text.contains(#""image":{"bytes":9,"mime":"image/png","sha256":""#), text)
        XCTAssertFalse(text.contains("base64"), "快照只存引用，不存 base64")
        XCTAssertFalse(text.contains("PNGDATA"), "派生字节不进快照")
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: encoded)
        XCTAssertEqual(decoded.image?.ref, ChatImageRef(blob: blob))
        XCTAssertNil(decoded.image?.data)
        XCTAssertEqual(decoded.content, withData.content)
    }

    func testMissingImageErrorText() {
        let error = ModelClientError.missingImage(sha256: "0123456789abcdef")
        XCTAssertEqual(error.description, "图片字节缺失（01234567…）")
        XCTAssertEqual(error.shortReason, "图片字节缺失")
    }

    // MARK: - MiniMaxClient 多模态请求体

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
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

    func testMiniMaxClientEncodesImagePartsAndRejectsMissingBytes() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: #"{"choices":[{"message":{"content":"红色"}}]}"#)
        }
        let client = MiniMaxClient(session: session, apiKeyProvider: { "sk-test" })
        let blob = BlobRef(sha256: String(repeating: "c", count: 64), bytes: 4, mime: "image/png")
        let mm = ChatMessage(
            role: "user", content: "【用户说】看图",
            image: ChatImage(ref: ChatImageRef(blob: blob), data: Data([0xDE, 0xAD, 0xBE, 0xEF]), mime: "image/jpeg")
        )
        let request = ModelRequest(messages: [
            ChatMessage(role: "system", content: "sys"),
            ChatMessage(role: "user", content: "早"),
            mm,
        ])
        let response = try await client.complete(request)
        XCTAssertEqual(response.text, "红色")

        let body = try XCTUnwrap(bodyData(MockURLProtocol.lastRequest))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages[0]["content"] as? String, "sys")
        XCTAssertEqual(messages[1]["content"] as? String, "早")
        let parts = try XCTUnwrap(messages[2]["content"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0]["type"] as? String, "text")
        XCTAssertEqual(parts[0]["text"] as? String, "【用户说】看图")
        XCTAssertEqual(parts[1]["type"] as? String, "image_url")
        let url = try XCTUnwrap((parts[1]["image_url"] as? [String: Any])?["url"] as? String)
        XCTAssertEqual(url, "data:image/jpeg;base64,3q2+7w==", "用发送派生的 mime，不用原图 ref.mime")
    }

    func testMiniMaxClientMissingImageDataThrowsWithoutRequest() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in self.respond(request, status: 200, body: "{}") }
        let client = MiniMaxClient(session: session, apiKeyProvider: { "sk-test" })
        let blob = BlobRef(sha256: String(repeating: "d", count: 64), bytes: 4, mime: "image/png")
        let request = ModelRequest(messages: [
            ChatMessage(role: "user", content: "看图", image: ChatImage(ref: ChatImageRef(blob: blob))),
        ])
        do {
            _ = try await client.complete(request)
            XCTFail("缺图片字节必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .missingImage(sha256: String(repeating: "d", count: 64)))
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 0)
    }

    // MARK: - ContextAssembler

    func testContextAssemblerCarriesImageRefAndOnlyImagePlaceholder() throws {
        let persona = try TestFixtures.loadPersona()
        let assembler = ContextAssembler(persona: persona)
        let png = makePNG()
        let blob = ref(png)
        let history = [
            ProjectedMessage(seq: 1, turn: "t_1", role: "user", kind: "chat", text: "早",
                             ts: "2026-12-18T09:00:00.000+08:00", ctxHash: nil),
            ProjectedMessage(seq: 2, turn: "t_1", role: "assistant", kind: "chat", text: "早。",
                             ts: "2026-12-18T09:00:01.000+08:00", ctxHash: "h"),
            ProjectedMessage(seq: 3, turn: "t_2", role: "user", kind: "chat", text: "看这张",
                             ts: "2026-12-18T09:00:02.000+08:00", ctxHash: nil, blob: blob),
            ProjectedMessage(seq: 4, turn: "t_2", role: "assistant", kind: "chat", text: "看到了。",
                             ts: "2026-12-18T09:00:03.000+08:00", ctxHash: "h2"),
        ]

        let onlyImage = assembler.build(
            input: "   ", channel: "s", history: history, profile: "p", image: blob, now: fixedDate
        )
        XCTAssertEqual(onlyImage.messages.map(\.role), ["system", "user", "assistant", "user", "assistant", "user"])
        XCTAssertNil(onlyImage.messages[1].image)
        XCTAssertEqual(onlyImage.messages[3].imageRef, ChatImageRef(blob: blob))
        XCTAssertNil(onlyImage.messages[3].image?.data)
        let current = onlyImage.messages.last!
        XCTAssertEqual(current.imageRef, ChatImageRef(blob: blob))
        XCTAssertTrue(current.content.hasSuffix("【用户说】（只发了一张图）"), current.content)

        let withText = assembler.build(
            input: " 看这张 ", channel: "s", history: history, profile: "p", image: blob, now: fixedDate
        )
        XCTAssertTrue(withText.messages.last!.content.hasSuffix("【用户说】 看这张 "))
        XCTAssertNotEqual(withText.hash, onlyImage.hash)
        XCTAssertTrue(withText.system.hasPrefix(persona.stableText), "带图不改稳定前缀")

        let plain = assembler.build(
            input: "早", channel: "s", history: history, profile: "p", now: fixedDate
        )
        XCTAssertNil(plain.messages.last!.image)
        XCTAssertTrue(plain.messages.last!.content.hasSuffix("【用户说】早"))
    }

    // MARK: - materializeRequestMessages

    func testMaterializeUsesOutgoingForCurrentAndDerivesHistoryAndDegradesMissing() throws {
        let blobs = BlobStore(root: root)
        let png = makePNG()
        let blob = try blobs.put(data: png, mime: "image/png")
        let outgoingData = Data("DERIVED".utf8)
        let messages = [
            ChatMessage(role: "system", content: "sys"),
            ChatMessage(role: "user", content: "旧图",
                        image: ChatImage(ref: ChatImageRef(blob: blob))),
            ChatMessage(role: "assistant", content: "看到了。"),
            ChatMessage(role: "user", content: "新图",
                        image: ChatImage(ref: ChatImageRef(blob: blob))),
        ]
        let out = AgentRuntime.materializeRequestMessages(
            messages, outgoing: (outgoingData, "image/jpeg"), blobs: blobs
        )
        XCTAssertNil(out[0].image)
        XCTAssertEqual(out[1].image?.data, png, "历史图从 blob 现读并派生")
        XCTAssertEqual(out[1].image?.mime, "image/png")
        XCTAssertEqual(out[2], messages[2])
        XCTAssertEqual(out[3].image?.data, outgoingData, "当前轮直接用预算好的发送字节")
        XCTAssertEqual(out[3].image?.mime, "image/jpeg")

        try FileManager.default.removeItem(at: blobs.url(for: blob))
        let missing = AgentRuntime.materializeRequestMessages(
            messages, outgoing: (outgoingData, "image/jpeg"), blobs: blobs
        )
        XCTAssertNil(missing[1].image, "缺 blob 的历史消息降级为纯文本")
        XCTAssertEqual(missing[1].content, "旧图\n（图已不在：\(blob.sha256.prefix(8))）")
        XCTAssertEqual(missing[3].image?.data, outgoingData, "当前轮不读盘")
    }

    // MARK: - AgentRuntime 带图回合 / 账本 / 快照

    private func makeRuntime(model: any ModelClient,
                             writer: LedgerWriter,
                             projector: Projector) throws -> AgentRuntime {
        AgentRuntime(
            root: root, writer: writer, projector: projector, model: model,
            clock: FixedClock(fixedDate), persona: try TestFixtures.loadPersona(),
            deepSeekKeyProvider: { nil }
        )
    }

    func testSendWithImageStoresBlobLedgerSnapshotAndRequestBytes() async throws {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let writer = LedgerWriter(log: log, clock: FixedClock(fixedDate),
                                  idGen: IDGen(turn: { "t_0001" }))
        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        let mock = ImageMockModelClient()
        let runtime = try makeRuntime(model: mock, writer: writer, projector: projector)

        let png = makePNG()
        let pending = try ImageNormalizer.validate(png)
        let result = try await runtime.send("看这张", channel: "m", image: pending)
        XCTAssertEqual(result.reply, "看到了。")

        let blobs = BlobStore(root: root)
        let expected = ref(png)
        XCTAssertEqual(try Data(contentsOf: blobs.url(for: expected)), png, "原图落 blobs/<sha256>")
        XCTAssertEqual(expected.sha256.count, 64)

        let events = try LedgerReader(log: log).readAll()
        XCTAssertEqual(events.map(\.type), [.userMessage, .contextSnapshot, .assistantMessage])
        let payload = UserMessagePayload(json: events[0].payload)
        XCTAssertEqual(payload, UserMessagePayload(text: "看这张", channel: "m", blob: expected))
        XCTAssertEqual(try projector.messages().map(\.blob), [expected, nil])

        // 快照只存引用，不存发送字节
        let document = try XCTUnwrap(
            try SnapshotStore(directory: AppPaths.snapshotsDirectory(root: root)).read(hash: result.ctxHash)
        )
        let current = try XCTUnwrap(document.messages.last)
        XCTAssertEqual(current.imageRef, ChatImageRef(blob: expected))
        XCTAssertNil(current.image?.data)
        let snapshotJSON = String(decoding: try JSONEncoder().encode(document.messages), as: UTF8.self)
        XCTAssertFalse(snapshotJSON.contains(png.base64EncodedString().prefix(16)),
                       "快照不能夹带 base64")

        // 请求里是真实字节（小 PNG 透传）
        let sent = try XCTUnwrap(mock.requests.first).messages.last!
        XCTAssertEqual(sent.image?.data, png)
        XCTAssertEqual(sent.image?.mime, "image/png")
        XCTAssertTrue(sent.content.contains("【用户说】看这张"))

        // 第二轮纯文本：历史里那张图从 blob 重新派生，仍然带上
        _ = try await runtime.send("还有呢", channel: "m")
        let second = try XCTUnwrap(mock.requests.last)
        XCTAssertEqual(second.messages.map(\.role), ["system", "user", "assistant", "user"])
        XCTAssertEqual(second.messages[1].image?.data, png, "历史图按 blob 引用重新装配")
        XCTAssertNil(second.messages[3].image)
    }

    func testSendOnlyImageUsesPlaceholderAndSharesGoldenProjection() async throws {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let writer = LedgerWriter(log: log, clock: FixedClock(fixedDate),
                                  idGen: IDGen(turn: { "t_0001" }))
        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        let mock = ImageMockModelClient(reply: "好看。")
        let runtime = try makeRuntime(model: mock, writer: writer, projector: projector)

        let pending = try ImageNormalizer.validate(makePNG())
        _ = try await runtime.send("", channel: "s", image: pending)
        let request = try XCTUnwrap(mock.requests.first)
        XCTAssertTrue(request.messages.last!.content.hasSuffix("【用户说】（只发了一张图）"))
        XCTAssertNotNil(request.messages.last!.image?.data)

        // 逐步 apply 与整库重放（含 blob 列）逐表相等
        let events = try LedgerReader(log: log).readAll()
        let incremental = try projector.tableDump()
        let replay = try Projector(databaseURL: root.appending(path: "db/replay.sqlite"))
        try replay.rebuild(from: events, clock: FixedClock(fixedDate))
        let isRebuiltAt: ([SQLValue]) -> Bool = { row in
            row.first?.stringValue == "rebuilt_at"
        }
        var a = incremental
        var b = try replay.tableDump()
        a["meta"] = a["meta"]?.filter { !isRebuiltAt($0) }
        b["meta"] = b["meta"]?.filter { !isRebuiltAt($0) }
        XCTAssertEqual(a, b)
        XCTAssertEqual(try replay.messages().first?.blob, ref(pending.data))
    }

    func testSendWithImageDoesNotWriteLedgerWhenBlobWriteFails() async throws {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let writer = LedgerWriter(log: log, clock: FixedClock(fixedDate),
                                  idGen: IDGen(turn: { "t_0001" }))
        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        let mock = ImageMockModelClient()
        let runtime = try makeRuntime(model: mock, writer: writer, projector: projector)

        // 把 blobs 占成一个普通文件，写 blob 必失败
        try Data("blocked".utf8).write(to: AppPaths.blobsDirectory(root: root))
        let pending = try ImageNormalizer.validate(makePNG())
        do {
            _ = try await runtime.send("看这张", channel: "s", image: pending)
            XCTFail("写 blob 失败必须抛出")
        } catch {
            guard case BlobStoreError.writeFailed = error else {
                return XCTFail("应为 BlobStoreError.writeFailed，实际 \(error)")
            }
        }
        XCTAssertTrue((try? LedgerReader(log: log).readAll())?.isEmpty ?? true, "写 blob 失败不落账")
        XCTAssertEqual(mock.requests.count, 0)
    }
}
