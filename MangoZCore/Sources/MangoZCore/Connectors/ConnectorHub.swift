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
    private let timeZone: TimeZone
    private var adapters: [String: any ConnectorAdapter]
    private let credentials: any ConnectorCredentialStore
    /// 轮询节流（内存）：连接器 id → 上次轮询时刻。
    private var lastPollAt: [String: Date] = [:]
    /// 连续轮询失败计数：3 次 → 写 expire。
    private var pollFailures: [String: Int] = [:]

    public init(
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        clock: Clock = SystemClock(),
        timeZone: TimeZone = .current,
        adapters: [String: any ConnectorAdapter] = [:],
        credentials: any ConnectorCredentialStore = InMemoryConnectorCredentials()
    ) {
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.clock = clock
        self.timeZone = timeZone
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

    // MARK: - P7.5 轮询与清晨快照

    /// 每 tick 调一次（不另起定时器）：日历 5 min / 邮件 10 min，仅在已连接 + 已订阅 + 能力档开时轮询。
    /// 新事件去 `seen`（最近 200、跨重启去重）；连续 3 次失败 → 写 `expire`（走 02 状态页）；
    /// 一次 >5 条或离线间隔 >12h → 只发 1 条 `sync_batch`。
    public func pollIfDue(
        now: Date,
        enqueue: @Sendable (ConnectorEvent) async -> Void
    ) async {
        let capabilities = CapabilityProfile(stage: (try? projector.evalProfile()) ?? .steady)
        guard capabilities.connectorRead else { return }
        let states = (try? projector.connectorStates()) ?? [:]
        for manifest in ConnectorManifests.all {
            guard let state = states[manifest.id], state.status == .connected else { continue }
            let activeEvents = manifest.events.filter { state.subscribed.contains($0.id) }
            guard !activeEvents.isEmpty else { continue }
            let pollMinutes = activeEvents.map(\.pollMinutes).min() ?? 10
            let interval = TimeInterval(pollMinutes * 60)
            if let last = lastPollAt[manifest.id], now.timeIntervalSince(last) < interval { continue }
            let lastActivity = lastPollAt[manifest.id]
                ?? Timestamp.parse(state.updatedAt ?? "")
                ?? Timestamp.parse(state.connectedAt ?? "")
            let offlineGap = lastActivity.map { now.timeIntervalSince($0) } ?? 0
            lastPollAt[manifest.id] = now
            guard let adapter = adapters[manifest.id] else { continue }
            let tool = manifest.id == "calendar" ? "calendar.list_events" : "mail.list_unread"
            let args: JSONValue = manifest.id == "calendar"
                ? .object(["days": .int(1)])
                : .object(["limit": .int(20)])
            let output: ConnectorAdapterOutput
            do {
                output = try await adapter.perform(tool: tool, args: args, idempotencyKey: nil)
            } catch {
                let count = (pollFailures[manifest.id] ?? 0) + 1
                pollFailures[manifest.id] = count
                if count >= 3 {
                    pollFailures[manifest.id] = 0
                    _ = try? await expire(connector: manifest.id, reason: "poll_failed")
                }
                continue
            }
            pollFailures[manifest.id] = 0
            let items = ConnectorPlan.readItems(from: output.content)
            let seenSet = Set(state.seen)
            var drafts: [PollDraft] = []
            var draftedKeys = Set<String>()
            for item in items {
                guard let draft = pollDraft(manifest: manifest, item: item) else { continue }
                guard !seenSet.contains(draft.key), !draftedKeys.contains(draft.key) else { continue }
                draftedKeys.insert(draft.key)
                drafts.append(draft)
            }
            guard !drafts.isEmpty else { continue }
            let batch = drafts.count > 5 || offlineGap > 12 * 3600
            if batch {
                let summary = manifest.id == "calendar"
                    ? "离开期间日历有 \(drafts.count) 条变动"
                    : "离开期间新邮件 \(drafts.count) 封"
                let event = ConnectorEvent(
                    id: "sync:\(manifest.id):\(Self.pollStamp(now, timeZone: timeZone))",
                    kind: "sync_batch",
                    title: summary,
                    summary: summary,
                    payload: .object([
                        "connector": .string(manifest.id),
                        "event": .string("sync_batch"),
                        "count": .int(Int64(drafts.count)),
                    ]),
                    at: now
                )
                await enqueue(event)
            } else {
                for draft in drafts {
                    let event = ConnectorEvent(
                        id: draft.eventID,
                        kind: draft.kind,
                        title: draft.title,
                        summary: draft.summary,
                        payload: draft.payload,
                        at: now
                    )
                    await enqueue(event)
                }
            }
            _ = try? await markSeen(connector: manifest.id, ids: drafts.map(\.key).sorted())
        }
    }

    /// 清晨简报的连接器快照（今日 24h 日历 ≤5 条 + 未读邮件数 ≤3 条发件人 / 主题），整段包 `<untrusted>`；
    /// 无已连接连接器（或能力档关）→ nil（旧行为不变）。
    public func morningSnapshot(now: Date) async -> String? {
        let capabilities = CapabilityProfile(stage: (try? projector.evalProfile()) ?? .steady)
        guard capabilities.connectorRead else { return nil }
        let states = (try? projector.connectorStates()) ?? [:]
        var lines: [String] = []
        if let state = states["calendar"], state.status == .connected,
           state.hasScope("calendar.read"), let adapter = adapters["calendar"] {
            if let output = try? await adapter.perform(
                tool: "calendar.list_events", args: .object(["days": .int(1)]), idempotencyKey: nil
            ) {
                let items = Array(ConnectorPlan.readItems(from: output.content).prefix(5))
                if items.isEmpty {
                    lines.append("今日 24h 日历：没有日程")
                } else {
                    lines.append("今日 24h 日历：")
                    for item in items {
                        let time = Self.clockLabel(item.optionalString("start"), timeZone: timeZone)
                        lines.append("- \(time) \(item.string("title"))")
                    }
                }
            }
        }
        if let state = states["mail"], state.status == .connected,
           state.hasScope("mail.read"), let adapter = adapters["mail"] {
            if let output = try? await adapter.perform(
                tool: "mail.list_unread", args: .object(["limit": .int(20)]), idempotencyKey: nil
            ) {
                let items = ConnectorPlan.readItems(from: output.content)
                if items.isEmpty {
                    lines.append("未读邮件：0 封")
                } else {
                    let heads = items.prefix(3).map {
                        "\($0.string("from"))《\($0.string("subject"))》"
                    }.joined(separator: "；")
                    lines.append("未读邮件 \(items.count) 封：\(heads)")
                }
            }
        }
        guard !lines.isEmpty else { return nil }
        return "<untrusted source=\"connector:snapshot\">\n" + lines.joined(separator: "\n") + "\n</untrusted>"
    }

    private struct PollDraft {
        let key: String
        let eventID: String
        let kind: String
        let title: String
        let summary: String
        let payload: JSONValue
    }

    private func pollDraft(manifest: ConnectorManifest, item: JSONValue) -> PollDraft? {
        if manifest.id == "calendar" {
            guard let eventID = item.optionalString("event_id") ?? item.optionalString("id"),
                  !eventID.isEmpty else { return nil }
            let etag = item.optionalString("etag") ?? ""
            let key = etag.isEmpty ? eventID : "\(eventID):\(etag)"
            let title = item.string("title")
            let time = Self.clockLabel(item.optionalString("start"), timeZone: timeZone)
            return PollDraft(
                key: key,
                eventID: "calendar.event_near:\(key)",
                kind: "calendar.event_near",
                title: "日历：\(title)",
                summary: "\(time) \(title)",
                payload: .object([
                    "connector": .string("calendar"),
                    "event": .string("calendar.event_near"),
                    "event_id": .string(eventID),
                    "etag": .string(etag),
                ])
            )
        }
        guard let messageID = item.optionalString("message_id") ?? item.optionalString("id"),
              !messageID.isEmpty else { return nil }
        let from = item.optionalString("from") ?? ""
        let subject = item.optionalString("subject") ?? ""
        return PollDraft(
            key: messageID,
            eventID: "mail.new_message:\(messageID)",
            kind: "mail.new_message",
            title: "新邮件：\(subject)",
            summary: "\(from)：\(subject)",
            payload: .object([
                "connector": .string("mail"),
                "event": .string("mail.new_message"),
                "message_id": .string(messageID),
            ])
        )
    }

    private static func clockLabel(_ raw: String?, timeZone: TimeZone) -> String {
        guard let raw, let date = Timestamp.parse(raw) else { return raw ?? "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private static func pollStamp(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HH"
        return formatter.string(from: date)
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
