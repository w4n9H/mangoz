import Foundation

/// 适配器产出（执行器统一包 `<untrusted>` / 出回执 / 读回判定）。
public struct ConnectorAdapterOutput: Equatable, Sendable {
    public var content: String
    public var summary: String
    public var meta: JSONValue?
    /// 写动作的外部 id（日历 eventIdentifier / 邮件 Message-ID）
    public var externalID: String?
    /// 外部内容的版本号（日历 lastModifiedDate；邮件可空）
    public var etag: String?
    /// 已由适配器自证的结果（`smtp_250` / 读回成功后的 `readback` / 删除后的 `gone`）；nil = 还没校验
    public var verified: String?
    /// 写后必须读回（日历 create / delete）→ 执行器调 `verifyAfterWrite`
    public var needsReadback: Bool

    public init(
        content: String,
        summary: String,
        meta: JSONValue? = nil,
        externalID: String? = nil,
        etag: String? = nil,
        verified: String? = nil,
        needsReadback: Bool = false
    ) {
        self.content = content
        self.summary = summary
        self.meta = meta
        self.externalID = externalID
        self.etag = etag
        self.verified = verified
        self.needsReadback = needsReadback
    }
}

/// 适配器错误（执行器映射成稳定错误码 + 中文短因）。
public enum ConnectorAdapterError: Error, Equatable, Sendable {
    case failed(String)
    case timeout
    case argsInvalid(String)
    case unsupported(String)
    case authFailed(String)
    case notFound(String)

    public var code: ConnectorErrorCode {
        switch self {
        case .failed: return .connectorWriteFailed
        case .timeout: return .connectorTimeout
        case .argsInvalid: return .argsInvalid
        case .unsupported: return .unknownTool
        case .authFailed: return .connectorExpired
        case .notFound: return .argsInvalid
        }
    }

    public var message: String {
        switch self {
        case .failed(let message), .argsInvalid(let message),
             .unsupported(let message), .authFailed(let message), .notFound(let message):
            return message
        case .timeout:
            return ConnectorErrorCode.connectorTimeout.message
        }
    }
}

/// 连接器适配器（日历 / 邮件）：真实实现只被 Core 调用，凭证由上层注入。
public protocol ConnectorAdapter: Sendable {
    var connectorID: String { get }
    /// 连接探测：日历 = 系统权限；邮件 = SMTP 认证探针（不投递）。
    func connectProbe() async throws
    /// 执行一个已过审批与能力档的工具动作；`idempotencyKey` 非 nil 时适配器须保证重复调用不重复产生副作用。
    func perform(tool: String, args: JSONValue, idempotencyKey: String?) async throws -> ConnectorAdapterOutput
    /// 写后读回校验（默认：不需要读回 / 已有自证 → true；否则 false 交由适配器实现）。
    func verifyAfterWrite(tool: String, args: JSONValue, output: ConnectorAdapterOutput) async throws -> Bool
}

public extension ConnectorAdapter {
    func verifyAfterWrite(tool: String, args: JSONValue, output: ConnectorAdapterOutput) async throws -> Bool {
        if let verified = output.verified, !verified.isEmpty { return true }
        return !output.needsReadback
    }
}

/// 测试用假适配器：记录实际调用（含幂等键）、可注入探针失败 / 执行失败 / 读回失败。
public final class FakeConnectorAdapter: ConnectorAdapter, @unchecked Sendable {
    public struct Call: Equatable, Sendable {
        public let tool: String
        public let args: JSONValue
        public let idempotencyKey: String?
        public init(tool: String, args: JSONValue, idempotencyKey: String?) {
            self.tool = tool
            self.args = args
            self.idempotencyKey = idempotencyKey
        }
    }

    public typealias Handler = @Sendable (String, JSONValue, String?) async throws -> ConnectorAdapterOutput

    private let lock = NSLock()
    public let connectorID: String
    private var handler: Handler
    private var probeError: ConnectorAdapterError?
    private var verifyHandler: (@Sendable (String, JSONValue, ConnectorAdapterOutput) async throws -> Bool)?
    private var recorded: [Call] = []
    private var idempotentResults: [String: ConnectorAdapterOutput] = [:]

    public init(connectorID: String, handler: Handler? = nil) {
        self.connectorID = connectorID
        self.handler = handler ?? { tool, _, _ in
            ConnectorAdapterOutput(content: "ok", summary: "ok:\(tool)")
        }
    }

    public var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    public func setHandler(_ handler: @escaping Handler) {
        lock.lock()
        defer { lock.unlock() }
        self.handler = handler
    }

    public func setProbeError(_ error: ConnectorAdapterError?) {
        lock.lock()
        defer { lock.unlock() }
        probeError = error
    }

    public func setVerifyHandler(_ handler: (@Sendable (String, JSONValue, ConnectorAdapterOutput) async throws -> Bool)?) {
        lock.lock()
        defer { lock.unlock() }
        verifyHandler = handler
    }

    public func connectProbe() async throws {
        lock.lock()
        let error = probeError
        lock.unlock()
        if let error { throw error }
    }

    public func perform(tool: String, args: JSONValue, idempotencyKey: String?) async throws -> ConnectorAdapterOutput {
        lock.lock()
        if let key = idempotencyKey, let cached = idempotentResults[key] {
            lock.unlock()
            return cached
        }
        let handler = self.handler
        lock.unlock()
        let output = try await handler(tool, args, idempotencyKey)
        lock.lock()
        recorded.append(Call(tool: tool, args: args, idempotencyKey: idempotencyKey))
        if let key = idempotencyKey { idempotentResults[key] = output }
        lock.unlock()
        return output
    }

    public func verifyAfterWrite(tool: String, args: JSONValue, output: ConnectorAdapterOutput) async throws -> Bool {
        lock.lock()
        let verify = verifyHandler
        lock.unlock()
        if let verify {
            return try await verify(tool, args, output)
        }
        return output.verified != nil || !output.needsReadback
    }
}
