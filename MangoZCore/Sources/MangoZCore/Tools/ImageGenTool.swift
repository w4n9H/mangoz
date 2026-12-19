import Foundation

/// 生图成功产物（已按魔数与像素尺寸验过；原始字节不进上下文 / 账本）。
public struct GeneratedImage: Equatable, Sendable {
    public let data: Data
    public let mime: String
    public let width: Int
    public let height: Int

    public init(data: Data, mime: String, width: Int, height: Int) {
        self.data = data
        self.mime = mime
        self.width = width
        self.height = height
    }
}

/// MiniMax 生图失败归类（P3 §8.4）→ `tool_result(error_kind + message)`。
public enum ImageGenError: Error, Equatable, Sendable {
    case unauthorized(status: Int)
    case insufficientBalance(status: Int)
    case invalidArgs(status: Int, message: String)
    case modelMismatch(code: Int)
    case serverFailure(code: Int, message: String)
    case http(status: Int, message: String)
    case missingBase64
    case invalidBase64
    case notImage
    case timeout
    case network(String)
    case cancelled

    public var errorKind: ToolErrorKind {
        switch self {
        case .unauthorized, .insufficientBalance, .modelMismatch, .serverFailure, .http,
             .missingBase64, .invalidBase64, .notImage:
            return .toolFailed
        case .invalidArgs:
            return .toolInvalidArgs
        case .timeout:
            return .timeout
        case .network:
            return .net
        case .cancelled:
            return .cancelled
        }
    }

    public var message: String {
        switch self {
        case .unauthorized(let status):
            return "MiniMax key 没通过校验（\(status)）"
        case .insufficientBalance:
            return "MiniMax 余额不够，这张没画"
        case .invalidArgs(let status, let message):
            return message.isEmpty ? "参数不合规（\(status)）" : message
        case .modelMismatch:
            return "接口和模型名配错了（代码 bug）"
        case .serverFailure(let code, let message):
            return "MiniMax 生图失败（\(code)）" + (message.isEmpty ? "" : "：\(message)")
        case .http(let status, let message):
            return "MiniMax 请求失败（\(status)）" + (message.isEmpty ? "" : "：\(message)")
        case .missingBase64:
            return "MiniMax 返回里没有图片数据"
        case .invalidBase64:
            return "MiniMax 返回的图片 base64 解不开"
        case .notImage:
            return "MiniMax 返回的不是图片"
        case .timeout:
            return "可能已经画完并计费，我没拿到图，别自动重试"
        case .network(let reason):
            return "连不上 MiniMax（\(reason)）· 可能已经画完并计费，我没拿到图，别自动重试"
        case .cancelled:
            return "已取消"
        }
    }
}

extension ImageQuality {
    /// 确认卡标题（§7.1 / §8.1）。
    var imagePreviewTitle: String {
        switch self {
        case .fast: return "生图 · 最快 image-01"
        case .best: return "生图 · 最好 H3"
        }
    }

    /// 确认卡里的档位 + 单价行（§8.1）。
    var imageTierLine: String {
        switch self {
        case .fast: return "最快 image-01 · ¥0.025/张（本次 ¥0.025）"
        case .best: return "最好 H3 · ¥0.143/张（本次 ¥0.143）"
        }
    }
}

/// MiniMax 生图客户端（P3 §8）：两档两接口、不自动重试、超时按档位等待 + 20 s。
///
/// - `fast`：`POST /v1/image_generation` · `image-01` · `response_format:"base64"`（**没有 `area`**）
///   → 成功取 `data.image_base64[]`（数组取第一段，兼容老逗号串）；HTTP 200 + `base_resp.status_code != 0` 为错。
/// - `best`：`POST /v1/images/generations` · `MiniMax-H3-Image` · `response_format:"b64_json"` ·
///   `aspect_ratio:"1:1"` · `area:"1K"` · `disable_prompt_enhanced:true` → 成功取 `data[0].b64_json`；
///   **HTTP 200 也可能 `data[].error{code,message}`**（如内容审核）。
public struct ImageGenTool: Sendable {
    public static let defaultBaseURL = URL(string: "https://api.minimaxi.com/v1")!

    public let baseURL: URL
    private let key: String
    private let session: URLSession

    public init(
        key: String,
        baseURL: URL = ImageGenTool.defaultBaseURL,
        session: URLSession = .shared
    ) {
        self.key = key
        self.baseURL = baseURL
        self.session = session
    }

    /// 画一张图（不重试；超时 / 断流 / 网络错直接归类返回，可能已计费）。
    public func generate(prompt: String, quality: ImageQuality) async throws -> GeneratedImage {
        let request = try Self.makeRequest(prompt: prompt, quality: quality, key: key, baseURL: baseURL)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw ImageGenError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            if Task.isCancelled { throw ImageGenError.cancelled }
            throw ImageGenError.network(error.localizedDescription)
        } catch let error as URLError where error.code == .timedOut {
            throw ImageGenError.timeout
        } catch {
            if Task.isCancelled { throw ImageGenError.cancelled }
            throw ImageGenError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw ImageGenError.http(status: 0, message: "响应不是 HTTP")
        }
        guard http.statusCode == 200 else {
            throw Self.mapHTTPError(status: http.statusCode, data: data)
        }
        let base64 = try Self.extractBase64(data: data, quality: quality)
        let cleaned = base64.filter { !$0.isWhitespace }
        guard !cleaned.isEmpty else { throw ImageGenError.missingBase64 }
        guard let bytes = Data(base64Encoded: cleaned), !bytes.isEmpty else {
            throw ImageGenError.invalidBase64
        }
        guard let info = ImageNormalizer.inspect(bytes) else {
            throw ImageGenError.notImage
        }
        return GeneratedImage(data: bytes, mime: info.mime, width: info.width, height: info.height)
    }

    // MARK: - 请求

    static func makeRequest(
        prompt: String, quality: ImageQuality, key: String, baseURL: URL
    ) throws -> URLRequest {
        let path: String
        var body: [String: JSONValue]
        switch quality {
        case .fast:
            path = "image_generation"
            body = [
                "model": .string(quality.modelName),
                "prompt": .string(prompt),
                "response_format": .string("base64"),
            ]
        case .best:
            path = "images/generations"
            body = [
                "model": .string(quality.modelName),
                "prompt": .string(prompt),
                "response_format": .string("b64_json"),
                "aspect_ratio": .string("1:1"),
                "area": .string("1K"),
                "disable_prompt_enhanced": .bool(true),
            ]
        }
        var url = baseURL
        for component in path.split(separator: "/") {
            url.appendPathComponent(String(component))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
        // 超时 = 档位等待（fast 120 s / best 600 s）+ 20 s；不重试
        request.timeoutInterval = quality.serverTimeout + 20
        return request
    }

    // MARK: - 响应解析

    static func extractBase64(data: Data, quality: ImageQuality) throws -> String {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw ImageGenError.http(status: 200, message: "响应不是 JSON")
        }
        switch quality {
        case .fast:
            if let base = root["base_resp"], base != .null {
                let code = base["status_code"]?.intValue ?? 0
                if code != 0 {
                    throw errorFor(code: Int(code), message: base.optionalString("status_msg") ?? "")
                }
            }
            let raw: String? = {
                if let value = root["data"]?["image_base64"] {
                    return firstSegment(value)
                }
                if let items = root["data"]?.arrayValue, let first = items.first {
                    return firstSegment(first["image_base64"] ?? .null)
                }
                return nil
            }()
            guard let raw, !raw.isEmpty else { throw ImageGenError.missingBase64 }
            return raw
        case .best:
            let items = root["data"]?.arrayValue ?? []
            for item in items {
                if let err = item["error"], err != .null {
                    let code = err["code"]?.intValue ?? 0
                    let message = err.optionalString("message") ?? ""
                    throw errorFor(code: Int(code), message: message)
                }
            }
            guard let first = items.first, let b64 = first.optionalString("b64_json"), !b64.isEmpty else {
                throw ImageGenError.missingBase64
            }
            return b64
        }
    }

    /// `image_base64` 数组取第一段；兼容老逗号串（取第一段）。
    static func firstSegment(_ value: JSONValue) -> String? {
        switch value {
        case .array(let items):
            for item in items {
                if let text = item.stringValue, let segment = firstCommaSegment(text) {
                    return segment
                }
            }
            return nil
        case .string(let text):
            return firstCommaSegment(text)
        default:
            return nil
        }
    }

    private static func firstCommaSegment(_ text: String) -> String? {
        let first = text.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func errorFor(code: Int, message: String) -> ImageGenError {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if code == 2013 || trimmed.contains("2013") || trimmed.lowercased().contains("unsupported model") {
            return .modelMismatch(code: 2013)
        }
        return .serverFailure(code: code, message: trimmed)
    }

    static func mapHTTPError(status: Int, data: Data) -> ImageGenError {
        let message = errorMessage(from: data)
        switch status {
        case 401: return .unauthorized(status: status)
        case 402: return .insufficientBalance(status: status)
        case 400, 422:
            if message.contains("2013") || message.lowercased().contains("unsupported model") {
                return .modelMismatch(code: 2013)
            }
            return .invalidArgs(status: status, message: message)
        default:
            if message.contains("2013") || message.lowercased().contains("unsupported model") {
                return .modelMismatch(code: 2013)
            }
            return .http(status: status, message: message)
        }
    }

    static func errorMessage(from data: Data) -> String {
        if let root = try? JSONDecoder().decode(JSONValue.self, from: data) {
            if let message = root["error"]?["message"]?.stringValue, !message.isEmpty {
                return String(message.prefix(200))
            }
            if let message = root["base_resp"]?["status_msg"]?.stringValue, !message.isEmpty {
                return String(message.prefix(200))
            }
            if let message = root["message"]?.stringValue, !message.isEmpty {
                return String(message.prefix(200))
            }
        }
        return String(String(decoding: data.prefix(200), as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
