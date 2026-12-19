import Foundation
import MangoZKit

/// Web 工具的重试策略（照搬 MangoY `ToolsClient.RetryPolicy`）：
/// 默认单次 20 s、最多 5 次、退避 1s / 2s / 4s；只对 408 / 429 / 5xx 重试（402 重试多少次都同一个结果）。
public struct RetryPolicy: Sendable {
    public var maxAttempts: Int
    public var backoff: [TimeInterval]
    public var attemptTimeout: TimeInterval
    /// 测试注入用；生产走默认 `Task.sleep`。
    public var sleep: @Sendable (TimeInterval) async throws -> Void

    public init(
        maxAttempts: Int = 5,
        backoff: [TimeInterval] = [1, 2, 4],
        attemptTimeout: TimeInterval = 20,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        }
    ) {
        self.maxAttempts = maxAttempts
        self.backoff = backoff
        self.attemptTimeout = attemptTimeout
        self.sleep = sleep
    }

    public static let standard = RetryPolicy()

    /// 测试用：退避不真等，调用次数照样记录。
    public static func immediate() -> RetryPolicy { RetryPolicy(sleep: { _ in }) }

    func delay(forAttempt attempt: Int) -> TimeInterval {
        guard !backoff.isEmpty else { return 0 }
        return backoff[min(max(attempt - 1, 0), backoff.count - 1)]
    }

    /// 408 / 429 / 5xx 才是「等一会再来」；401 / 402 / 403 / 404 重试只会多等。
    public static func isRetryable(_ status: Int) -> Bool {
        [408, 429, 500, 502, 503, 504].contains(status)
    }
}

/// 一次工具输出的硬上限（P3 §5.5）：截断按行边界算、字节上限按 UTF-8 计（多字节字符不劈一半）。
public enum ToolLimits {
    public static let maxLines = 2000
    public static let maxBytes = 80_000
    public static let maxBodyChars = 8_000
}

public enum TextBudget {
    /// 返回 `(截断后的正文, 丢掉的行数)`。**单行超长（压缩过的 HTML）按整行算 1**，
    /// 否则「80KB 一行」会被算成 0 行保留、返回空串。
    public static func truncate(_ text: String) -> (text: String, omittedLines: Int) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var bytes = 0
        var kept = 0
        for line in lines {
            bytes += line.utf8.count + 1
            if kept >= ToolLimits.maxLines || bytes > ToolLimits.maxBytes { break }
            kept += 1
        }
        if kept == 0, lines.count == 1 {
            return (bytePrefix(lines[0], limit: ToolLimits.maxBytes), 1)
        }
        guard kept < lines.count else { return (text, 0) }
        return (lines[0..<kept].joined(separator: "\n"), lines.count - kept)
    }

    /// 按 UTF-8 字节取前缀，且不劈开多字节字符。
    static func bytePrefix(_ text: Substring, limit: Int) -> String {
        var used = 0
        var out = ""
        for character in text {
            let width = character.utf8.count
            if used + width > limit { break }
            used += width
            out.append(character)
        }
        return out
    }

    public static func preview(_ text: String, limit: Int = ToolLimits.maxBodyChars) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }
}

// MARK: - 结果模型

public struct SearchHit: Hashable, Sendable {
    public var title: String
    public var url: String
    public var summary: String
    /// `rerank_score`：相关 / 权威 / 新鲜度合成
    public var score: Double?
    /// 0–4，≥3 是高权威站点
    public var authority: Int?
    public var siteName: String?
    public var date: String?
    /// 只有 `needContent: true` 时才有，已截过。
    public var body: String?

    public init(
        title: String, url: String, summary: String,
        score: Double? = nil, authority: Int? = nil,
        siteName: String? = nil, date: String? = nil, body: String? = nil
    ) {
        self.title = title
        self.url = url
        self.summary = summary
        self.score = score
        self.authority = authority
        self.siteName = siteName
        self.date = date
        self.body = body
    }
}

public struct FetchedPage: Hashable, Sendable {
    public var url: URL
    public var title: String
    public var markdown: String
    /// 被截掉的行数（0 = 完整）
    public var omittedLines: Int

    public init(url: URL, title: String, markdown: String, omittedLines: Int) {
        self.url = url
        self.title = title
        self.markdown = markdown
        self.omittedLines = omittedLines
    }
}

/// DeepSeek 独立 Search & Fetch API 的失败归类 → `tool_result(error_kind + message)`。
public enum WebToolError: Error, Equatable, Sendable {
    case missingKey
    case unauthorized(status: Int)
    case insufficientBalance(status: Int)
    /// fetch 403 / 404：读不出正文
    case notFound(status: Int)
    case rateLimited
    case server(status: Int, message: String)
    case http(status: Int, message: String)
    case decoding(String)
    case network(String)
    case timeout
    case cancelled

    public var errorKind: ToolErrorKind {
        switch self {
        case .missingKey, .unauthorized, .insufficientBalance, .notFound, .http, .decoding:
            return .toolFailed
        case .rateLimited:
            return .rateLimit
        case .server, .network:
            return .net
        case .timeout:
            return .timeout
        case .cancelled:
            return .cancelled
        }
    }

    public var message: String {
        switch self {
        case .missingKey:
            return "没配 DeepSeek key（联网工具不可用）"
        case .unauthorized(let status):
            return "DeepSeek key 没通过校验（\(status)）"
        case .insufficientBalance(let status):
            return "DeepSeek 余额不够（\(status)）"
        case .notFound:
            return "这个链接读不出正文，换一个链接或只用搜索摘要"
        case .rateLimited:
            return "DeepSeek 限流了（429），等一会再试"
        case .server(let status, let message):
            return "DeepSeek 服务器错误（\(status)）" + (message.isEmpty ? "" : "：\(message)")
        case .http(let status, let message):
            return "DeepSeek 请求失败（\(status)）" + (message.isEmpty ? "" : "：\(message)")
        case .decoding:
            return "DeepSeek 返回的格式不对"
        case .network(let message):
            return "连不上 DeepSeek：\(message)"
        case .timeout:
            return "DeepSeek 请求超时"
        case .cancelled:
            return "已取消"
        }
    }
}

// MARK: - 共享传输

private struct WebTransport: Sendable {
    let key: String
    let session: URLSession
    let baseURL: URL
    let policy: RetryPolicy

    func url(for path: String) -> URL {
        var url = baseURL
        for component in path.split(separator: "/") {
            url.appendPathComponent(String(component))
        }
        return url
    }

    func post(path: String, body: Data, fetch: Bool) async throws -> Data {
        var request = URLRequest(url: url(for: path))
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let attempts = max(policy.maxAttempts, 1)
        var lastFailure = WebToolError.network("一次请求都没发出去")

        for attempt in 1...attempts {
            if Task.isCancelled { throw WebToolError.cancelled }
            request.timeoutInterval = policy.attemptTimeout

            let result: Result<(Data, HTTPURLResponse), WebToolError>
            do {
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse {
                    result = .success((data, http))
                } else {
                    result = .failure(.decoding("响应不是 HTTP"))
                }
            } catch let error as WebToolError {
                result = .failure(error)
            } catch is CancellationError {
                result = .failure(.cancelled)
            } catch let error as URLError where error.code == .timedOut {
                result = .failure(.timeout)
            } catch let error as URLError where error.code == .cancelled {
                result = .failure(Task.isCancelled ? .cancelled : .network(error.localizedDescription))
            } catch {
                result = .failure(.network(error.localizedDescription))
            }

            switch result {
            case .failure(let error):
                if case .cancelled = error { throw error }
                lastFailure = error
                if attempt == attempts { throw error }
                try await sleep(attempt)
            case .success(let (data, response)):
                if response.statusCode == 200 { return data }
                let mapped = Self.mapStatus(response.statusCode, data: data, fetch: fetch)
                guard RetryPolicy.isRetryable(response.statusCode), attempt < attempts else {
                    throw mapped
                }
                lastFailure = mapped
                try await sleep(attempt)
            }
        }
        throw lastFailure
    }

    private func sleep(_ attempt: Int) async throws {
        do {
            try await policy.sleep(policy.delay(forAttempt: attempt))
        } catch {
            throw WebToolError.cancelled
        }
    }

    static func mapStatus(_ status: Int, data: Data, fetch: Bool) -> WebToolError {
        let message = errorMessage(from: data)
        switch status {
        case 401: return .unauthorized(status: status)
        case 402: return .insufficientBalance(status: status)
        case 403, 404:
            return fetch ? .notFound(status: status) : .http(status: status, message: message)
        case 429: return .rateLimited
        case 500...599: return .server(status: status, message: message)
        default: return .http(status: status, message: message)
        }
    }

    static func errorMessage(from data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = object["error"] as? [String: Any],
           let message = error["message"] as? String, !message.isEmpty {
            return String(message.prefix(200))
        }
        return String(String(decoding: data.prefix(200), as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 搜索

/// `POST https://api.deepseek.com/v1/tools/search`（DeepSeek 官方独立 Search API）。
public struct SearchClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://api.deepseek.com")!

    private let transport: WebTransport

    public init(
        key: String,
        baseURL: URL = SearchClient.defaultBaseURL,
        session: URLSession = .shared,
        policy: RetryPolicy = .standard
    ) {
        transport = WebTransport(key: key, session: session, baseURL: baseURL, policy: policy)
    }

    /// 默认取 6 条（上限 50）。
    public func search(_ query: String, count: Int = 6, needContent: Bool = false) async throws -> [SearchHit] {
        struct Body: Encodable {
            let query: String
            let count: Int
            let need_content: Bool
        }
        let body = try JSONEncoder().encode(Body(
            query: query, count: min(max(count, 1), 50), need_content: needContent
        ))
        let data = try await transport.post(path: "v1/tools/search", body: body, fetch: false)
        let reply: Envelope
        do {
            reply = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw WebToolError.decoding("search 响应解析失败")
        }
        return (reply.results ?? []).compactMap { item in
            guard let url = item.url, !url.isEmpty else { return nil }
            return SearchHit(
                title: item.title ?? "",
                url: url,
                summary: item.summary ?? item.snippet ?? "",
                score: item.rerank_score,
                authority: item.authority,
                siteName: item.site_name,
                date: item.date,
                body: item.content.map { TextBudget.preview($0) }
            )
        }
    }

    private struct Envelope: Decodable {
        struct Item: Decodable {
            let title: String?
            let url: String?
            let summary: String?
            let snippet: String?
            let content: String?
            let rerank_score: Double?
            let authority: Int?
            let site_name: String?
            let date: String?
        }
        let results: [Item]?
    }
}

// MARK: - 读取

/// `POST https://api.deepseek.com/v1/tools/fetch`（DeepSeek 官方独立 Fetch API）。
public struct FetchClient: Sendable {
    private let transport: WebTransport

    public init(
        key: String,
        baseURL: URL = SearchClient.defaultBaseURL,
        session: URLSession = .shared,
        policy: RetryPolicy = .standard
    ) {
        transport = WebTransport(key: key, session: session, baseURL: baseURL, policy: policy)
    }

    /// `rawURL` 先过 `UrlGuard`（内网 / 超长 / 带账密一律本地拒，不发请求）。
    public func fetch(_ rawURL: String) async throws -> FetchedPage {
        let url = try UrlGuard.validate(rawURL)
        struct Body: Encodable { let url: String }
        let body = try JSONEncoder().encode(Body(url: url.absoluteString))
        let data = try await transport.post(path: "v1/tools/fetch", body: body, fetch: true)
        let reply: Reply
        do {
            reply = try JSONDecoder().decode(Reply.self, from: data)
        } catch {
            throw WebToolError.decoding("fetch 响应解析失败")
        }
        let trimmed = TextBudget.truncate(reply.content ?? "")
        return FetchedPage(
            url: url,
            title: reply.title ?? "",
            markdown: trimmed.text,
            omittedLines: trimmed.omittedLines
        )
    }

    private struct Reply: Decodable {
        let title: String?
        let content: String?
    }
}
