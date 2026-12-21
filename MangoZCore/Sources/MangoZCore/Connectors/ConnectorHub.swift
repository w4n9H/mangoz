import Foundation

/// 连接器一次调用的结果（成功输出 / 稳定错误码 + 中文短因）。
public enum ConnectorCallResult: Equatable, Sendable {
    case success(ConnectorAdapterOutput)
    case failure(ConnectorErrorCode, String)
}

/// 连接器状态中心（actor，P7.4）：适配器调用 + `system(op:"connector")` 状态落账。
/// 所有状态写入先落账本再折投影（与 `ConnectorStates.current(events:)` 同一条规则）。
public actor ConnectorHub {
    private let writer: LedgerWriter
    private let reader: LedgerReader
    private let projector: Projector
    private let clock: Clock
    private var adapters: [String: any ConnectorAdapter]
    private let credentials: any ConnectorCredentialStore

    public init(
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        clock: Clock = SystemClock(),
        adapters: [String: any ConnectorAdapter] = [:],
        credentials: any ConnectorCredentialStore = InMemoryConnectorCredentials()
    ) {
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.clock = clock
        self.adapters = adapters
        self.credentials = credentials
    }

    public func adapter(for connector: String) -> (any ConnectorAdapter)? {
        adapters[connector]
    }

    public func setAdapter(_ adapter: any ConnectorAdapter) {
        adapters[adapter.connectorID] = adapter
    }

    public func state(for connector: String) throws -> ConnectorState {
        try projector.connectorStates()[connector] ?? ConnectorState(id: connector)
    }

    public func mailCredentials() -> MailCredentials? {
        credentials.readMail()
    }

    public func saveMailCredentials(_ mail: MailCredentials) throws {
        try credentials.saveMail(mail)
        adapters["mail"] = MailAdapter(credentials: mail)
    }

    public func deleteMailCredentials() throws {
        try credentials.deleteMail()
        adapters.removeValue(forKey: "mail")
    }

    // MARK: - 状态事件

    @discardableResult
    public func append(
        op: String, connector: String, value: JSONValue, source: EventSource = .system
    ) async throws -> ConnectorState {
        var object = value.objectValue ?? [:]
        object["connector"] = .string(connector)
        let event = try await writer.appendConnector(
            op: op, connector: connector, value: .object(object), source: source
        )
        try projector.apply(event)
        return try state(for: connector)
    }

    /// 连接成功：先写 `connect`（scopes 缺省取 manifest 默认只读），再按 Q10 默认订阅 manifest 事件。
    @discardableResult
    public func connect(
        connector: String, scopes: [String]? = nil, source: EventSource = .system
    ) async throws -> ConnectorState {
        let manifest = ConnectorManifests.manifest(id: connector)
        let resolved = scopes ?? manifest?.defaultReadScopes ?? []
        var state = try await append(
            op: "connect",
            connector: connector,
            value: .object([
                "status": .string("connected"),
                "scopes": .array(resolved.map { .string($0) }),
                "epoch": .int(1),
            ]),
            source: source
        )
        if let manifest {
            for event in manifest.events where !state.subscribed.contains(event.id) {
                state = try await append(
                    op: "subscribe", connector: connector,
                    value: .object(["event": .string(event.id)]), source: source
                )
            }
        }
        return state
    }

    @discardableResult
    public func connectDenied(connector: String, reason: String) async throws -> ConnectorState {
        try await append(
            op: "connect_result", connector: connector,
            value: .object(["status": .string("denied"), "reason": .string(reason)])
        )
    }

    @discardableResult
    public func grant(connector: String, scope: String) async throws -> ConnectorState {
        try await append(
            op: "grant", connector: connector,
            value: .object(["scope": .string(scope)])
        )
    }

    @discardableResult
    public func subscribe(connector: String, event: String) async throws -> ConnectorState {
        try await append(
            op: "subscribe", connector: connector,
            value: .object(["event": .string(event)])
        )
    }

    @discardableResult
    public func revokeScope(connector: String, scope: String? = nil) async throws -> ConnectorState {
        var value: [String: JSONValue] = [:]
        if let scope { value["scope"] = .string(scope) }
        return try await append(op: "revoke_scope", connector: connector, value: .object(value), source: .user)
    }

    @discardableResult
    public func revoke(connector: String) async throws -> ConnectorState {
        try await append(op: "revoke", connector: connector, value: .object([:]), source: .user)
    }

    @discardableResult
    public func expire(connector: String, reason: String = "expired") async throws -> ConnectorState {
        try await append(
            op: "expire", connector: connector,
            value: .object(["reason": .string(reason)])
        )
    }

    @discardableResult
    public func markSeen(connector: String, ids: [String]) async throws -> ConnectorState {
        guard !ids.isEmpty else { return try state(for: connector) }
        return try await append(
            op: "seen", connector: connector,
            value: .object(["ids": .array(ids.map { .string($0) })])
        )
    }

    @discardableResult
    public func recordError(connector: String, code: String) async throws -> ConnectorState {
        try await append(op: "error", connector: connector, value: .object(["code": .string(code)]))
    }

    // MARK: - 适配器调用

    /// 调适配器（已过审批 / 能力档 / scope 检查）。错误映射成稳定错误码。
    public func perform(
        connector: String,
        tool: String,
        args: JSONValue,
        idempotencyKey: String?
    ) async -> ConnectorCallResult {
        guard let adapter = adapters[connector] else {
            return .failure(.connectorNotConnected, "连接器还没接入：\(connector)")
        }
        do {
            let output = try await adapter.perform(
                tool: tool, args: args, idempotencyKey: idempotencyKey
            )
            return .success(output)
        } catch let error as ConnectorAdapterError {
            return .failure(error.code, error.message)
        } catch is CancellationError {
            return .failure(.connectorTimeout, ConnectorErrorCode.connectorTimeout.message)
        } catch {
            return .failure(.connectorWriteFailed, "连接器出错：\(error.localizedDescription)")
        }
    }

    /// 写后读回校验。
    public func verifyAfterWrite(
        connector: String,
        tool: String,
        args: JSONValue,
        output: ConnectorAdapterOutput
    ) async -> Bool {
        guard let adapter = adapters[connector] else { return false }
        do {
            return try await adapter.verifyAfterWrite(tool: tool, args: args, output: output)
        } catch {
            return false
        }
    }

    /// 只有已连接时取适配器；否则返回错误码。
    public func connectedAdapter(for connector: String) throws -> (any ConnectorAdapter)? {
        let current = try state(for: connector)
        switch current.status {
        case .expired: throw ConnectorErrorCode.connectorExpired
        case .connected: return adapters[connector]
        default: return nil
        }
    }
}
