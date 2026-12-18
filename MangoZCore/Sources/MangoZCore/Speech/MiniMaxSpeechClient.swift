import Foundation

/// MiniMax 语音转写（`POST /v1/speech_to_text`，multipart，模型 `asr-1.0`，超时 30 s；P2a §6）。
public struct MiniMaxSpeechClient: Sendable {
    public static let model = "asr-1.0"
    public static let fileName = "speech.m4a"
    public static let audioMIME = "audio/m4a"
    public static let defaultTimeout: TimeInterval = 30

    public let baseURL: URL
    public let timeout: TimeInterval
    private let apiKeyProvider: @Sendable () -> String?
    private let session: URLSession
    private let boundaryProvider: @Sendable () -> String

    public init(
        baseURL: URL = MiniMaxClient.defaultBaseURL,
        timeout: TimeInterval = MiniMaxSpeechClient.defaultTimeout,
        session: URLSession = .shared,
        apiKeyProvider: @escaping @Sendable () -> String?,
        boundaryProvider: @escaping @Sendable () -> String = { "mangoz-\(UUID().uuidString)" }
    ) {
        self.baseURL = baseURL
        self.timeout = timeout
        self.session = session
        self.apiKeyProvider = apiKeyProvider
        self.boundaryProvider = boundaryProvider
    }

    public var speechToTextURL: URL {
        baseURL.appendingPathComponent("speech_to_text")
    }

    /// 识别音频；失败抛 `SpeechFailure`（链路错误包成 `.recognition`，空文本 `.emptyText`）。
    public func transcribe(
        audio: Data,
        fileName: String = MiniMaxSpeechClient.fileName,
        mimeType: String = MiniMaxSpeechClient.audioMIME
    ) async throws -> String {
        guard let key = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw SpeechFailure.recognition(.missingKey)
        }
        var request = URLRequest(url: speechToTextURL)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let boundary = boundaryProvider()
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = MultipartForm.audioUploadBody(
            boundary: boundary,
            model: Self.model,
            audio: audio,
            fileName: fileName,
            mimeType: mimeType
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw SpeechFailure.recognition(.timeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        } catch {
            throw SpeechFailure.recognition(.transport(error.localizedDescription))
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300:
            break
        case 401:
            throw SpeechFailure.recognition(.unauthorized(status: status))
        case 429:
            throw SpeechFailure.recognition(.rateLimited)
        case 500..<600:
            throw SpeechFailure.recognition(.server(status: status, message: Self.errorMessage(from: data, status: status)))
        default:
            throw SpeechFailure.recognition(.http(status: status, message: Self.errorMessage(from: data, status: status)))
        }

        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let base = object?["base_resp"] as? [String: Any],
           let code = base["status_code"] as? Int, code != 0 {
            let message = (base["status_msg"] as? String) ?? "status_code \(code)"
            throw SpeechFailure.recognition(.api(code: code, message: message))
        }
        let text = ((object?["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SpeechFailure.emptyText }
        return text
    }

    private static func errorMessage(from data: Data, status: Int) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any],
               let message = error["message"] as? String, !message.isEmpty {
                return String(message.prefix(200))
            }
            if let base = object["base_resp"] as? [String: Any],
               let message = base["status_msg"] as? String, !message.isEmpty {
                return String(message.prefix(200))
            }
            if let message = object["message"] as? String, !message.isEmpty {
                return String(message.prefix(200))
            }
        }
        let raw = String(data: data.prefix(200), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "HTTP \(status)" : raw
    }
}
