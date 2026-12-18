import XCTest
@testable import MangoZCore

final class SpeechTests: XCTestCase {
    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    // MARK: - 纯规则

    func testMeterLevelBoundaries() {
        XCTAssertEqual(SpeechRules.meterLevel(fromAveragePower: -160), 0)
        XCTAssertEqual(SpeechRules.meterLevel(fromAveragePower: -50), 0)
        XCTAssertEqual(SpeechRules.meterLevel(fromAveragePower: -25), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SpeechRules.meterLevel(fromAveragePower: 0), 1)
        XCTAssertEqual(SpeechRules.meterLevel(fromAveragePower: 3), 1)
    }

    func testClockText() {
        XCTAssertEqual(SpeechRules.clockText(0), "0:00 / 1:00")
        XCTAssertEqual(SpeechRules.clockText(7), "0:07 / 1:00")
        XCTAssertEqual(SpeechRules.clockText(59.9), "0:59 / 1:00")
        XCTAssertEqual(SpeechRules.clockText(60), "1:00 / 1:00")
        XCTAssertEqual(SpeechRules.clockText(75), "1:15 / 1:00")
    }

    func testAutoStopThresholdAndTruncatedSuffix() {
        XCTAssertFalse(SpeechRules.shouldAutoStop(elapsed: 59.9))
        XCTAssertTrue(SpeechRules.shouldAutoStop(elapsed: 60))
        XCTAssertEqual(
            SpeechRules.insertionPayload(Transcription(text: "你好", truncated: false)), "你好"
        )
        XCTAssertEqual(
            SpeechRules.insertionPayload(Transcription(text: "你好", truncated: true)),
            "你好（到 60 秒自动停了，后面的没录上）"
        )
    }

    func testTextInsertionUsesUTF16AndClampsSelection() {
        let a = SpeechRules.TextInsertion.insert("你好", into: "早", at: 1)
        XCTAssertEqual(a.text, "早你好")
        XCTAssertEqual(a.cursor, 3)

        let emoji = SpeechRules.TextInsertion.insert("😀", into: "ab", at: 1)
        XCTAssertEqual(emoji.text, "a😀b")
        XCTAssertEqual(emoji.cursor, 3)

        let replace = SpeechRules.TextInsertion.insert("替", into: "abcdef", at: 1, length: 3)
        XCTAssertEqual(replace.text, "a替ef")
        XCTAssertEqual(replace.cursor, 2)

        let clamp = SpeechRules.TextInsertion.insert("尾", into: "ab", at: 99, length: 9)
        XCTAssertEqual(clamp.text, "ab尾")
        XCTAssertEqual(clamp.cursor, 3)

        let negative = SpeechRules.TextInsertion.insert("头", into: "ab", at: -5, length: -2)
        XCTAssertEqual(negative.text, "头ab")
        XCTAssertEqual(negative.cursor, 1)
    }

    func testFailureFacesDistinctAndRetryFlags() {
        let denied = SpeechFailure.permissionDenied.face
        XCTAssertEqual(denied.title, "没有麦克风权限")
        XCTAssertTrue(denied.opensSettings)
        XCTAssertFalse(denied.canRetry)

        let noDevice = SpeechFailure.noInputDevice.face
        XCTAssertEqual(noDevice.title, "没有可用的麦克风")
        XCTAssertFalse(noDevice.canRetry)

        let empty = SpeechFailure.emptyText.face
        XCTAssertEqual(empty.title, "没听清，再说一次？")
        XCTAssertTrue(empty.canRetry)

        let rate = SpeechFailure.recognition(.rateLimited).face
        XCTAssertEqual(rate.title, "被限流了（429）")
        XCTAssertTrue(rate.canRetry)
        XCTAssertFalse(rate.opensSettings)

        let missing = SpeechFailure.recognition(.missingKey).face
        XCTAssertEqual(missing.title, "还没配 key")
        XCTAssertTrue(missing.opensSettings)

        let titles = Set([denied.title, noDevice.title, empty.title, rate.title])
        XCTAssertEqual(titles.count, 4)
    }

    func testAssetPolicySuccessDeletesFailureKeepsDiscardDeletes() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-speech-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = SpeechAssetPolicy.location(inDirectory: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: file)

        SpeechAssetPolicy.afterFailure(file: file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "失败留录音重试")

        SpeechAssetPolicy.afterSuccess(file: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "成功即删")

        let file2 = SpeechAssetPolicy.location(inDirectory: dir)
        try Data("audio2".utf8).write(to: file2)
        SpeechAssetPolicy.discard(file: file2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file2.path), "放弃即删")

        let file3 = SpeechAssetPolicy.location(inDirectory: dir)
        try Data("audio3".utf8).write(to: file3)
        SpeechAssetPolicy.cleanupOnBoot(directory: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file3.path), "启动清残留")
    }

    // MARK: - Multipart

    func testMultipartBodyIsDeterministicWithCRLFAndFieldOrder() {
        let body = MultipartForm.audioUploadBody(boundary: "B", model: "asr-1.0", audio: Data("AUDIO".utf8))
        let expected = Data((
            "--B\r\n" +
            "Content-Disposition: form-data; name=\"model\"\r\n\r\n" +
            "asr-1.0\r\n" +
            "--B\r\n" +
            "Content-Disposition: form-data; name=\"file\"; filename=\"speech.m4a\"\r\n" +
            "Content-Type: audio/m4a\r\n\r\n" +
            "AUDIO\r\n--B--\r\n"
        ).utf8)
        XCTAssertEqual(body, expected)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertLessThan(try! XCTUnwrap(text.range(of: "asr-1.0")).lowerBound,
                          try! XCTUnwrap(text.range(of: "filename=")).lowerBound)
    }

    // MARK: - MiniMaxSpeechClient

    private func client(key: String? = "sk-test", session: URLSession) -> MiniMaxSpeechClient {
        MiniMaxSpeechClient(
            session: session,
            apiKeyProvider: { key },
            boundaryProvider: { "FIXED" }
        )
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

    func testTranscribeRequestShapeAndTrimsText() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: #"{"text":"  你好世界  "}"#)
        }
        let text = try await client(session: session).transcribe(audio: Data("AUDIO".utf8))
        XCTAssertEqual(text, "你好世界")

        let recorded = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(recorded.httpMethod, "POST")
        XCTAssertEqual(recorded.url?.absoluteString, "https://api.minimaxi.com/v1/speech_to_text")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=FIXED")
        XCTAssertEqual(recorded.timeoutInterval, 30)
        XCTAssertNil(recorded.value(forHTTPHeaderField: "language"))
        let body = try XCTUnwrap(bodyData(recorded))
        XCTAssertEqual(
            body,
            MultipartForm.audioUploadBody(boundary: "FIXED", model: "asr-1.0", audio: Data("AUDIO".utf8))
        )
    }

    func testTranscribeErrorsMapToSpeechFailure() async {
        let session = makeSession()
        let cases: [(Int, String, SpeechFailure)] = [
            (401, "{}", .recognition(.unauthorized(status: 401))),
            (429, "{}", .recognition(.rateLimited)),
            (500, #"{"message":"boom"}"#, .recognition(.server(status: 500, message: "boom"))),
            (200, #"{"text":"   "}"#, .emptyText),
            (200, "{}", .emptyText),
            (200, #"{"base_resp":{"status_code":1004,"status_msg":"bad key"}}"#, .recognition(.api(code: 1004, message: "bad key"))),
        ]
        for (status, body, expected) in cases {
            MockURLProtocol.setHandler { request in self.respond(request, status: status, body: body) }
            do {
                _ = try await client(session: session).transcribe(audio: Data("A".utf8))
                XCTFail("应当失败：\(status)")
            } catch let failure as SpeechFailure {
                XCTAssertEqual(failure, expected)
            } catch {
                XCTFail("类型不对：\(error)")
            }
        }

        do {
            _ = try await client(key: nil, session: session).transcribe(audio: Data("A".utf8))
            XCTFail("缺 key 应失败")
        } catch let failure as SpeechFailure {
            XCTAssertEqual(failure, .recognition(.missingKey))
        } catch {
            XCTFail("类型不对：\(error)")
        }
    }

    func testTranscribeTimeout() async {
        let session = makeSession()
        MockURLProtocol.setHandler { _ in throw URLError(.timedOut) }
        do {
            _ = try await client(session: session).transcribe(audio: Data("A".utf8))
            XCTFail("应当超时")
        } catch let failure as SpeechFailure {
            XCTAssertEqual(failure, .recognition(.timeout))
        } catch {
            XCTFail("类型不对：\(error)")
        }
    }
}
