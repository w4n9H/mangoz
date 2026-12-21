import Foundation

public enum ConnectorStatus: String, Codable, Equatable, Sendable {
    case notConnected = "not_connected"
    case connected
    case expired
    case revoked
}

/// 连接器状态（`meta.connectors.<id>`；从 `system(op:"connector")` 现读重建）。
public struct ConnectorState: Equatable, Sendable, Codable {
    public var id: String
    public var status: ConnectorStatus
    public var scopes: [String]
    public var epoch: Int
    public var subscribed: [String]
    public var seen: [String]
    public var connectedAt: String?
    public var updatedAt: String?
    public var lastError: String?

    public init(
        id: String, status: ConnectorStatus = .notConnected, scopes: [String] = [],
        epoch: Int = 0, subscribed: [String] = [], seen: [String] = [],
        connectedAt: String? = nil, updatedAt: String? = nil, lastError: String? = nil
    ) {
        self.id = id
        self.status = status
        self.scopes = scopes
        self.epoch = epoch
        self.subscribed = subscribed
        self.seen = seen
        self.connectedAt = connectedAt
        self.updatedAt = updatedAt
        self.lastError = lastError
    }

    public var isConnected: Bool { status == .connected }
    public func hasScope(_ scope: String) -> Bool { scopes.contains(scope) }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "status": .string(status.rawValue),
            "scopes": .array(scopes.map { .string($0) }),
            "epoch": .int(Int64(epoch)),
            "subscribed": .array(subscribed.map { .string($0) }),
            "seen": .array(seen.map { .string($0) }),
        ]
        if let connectedAt { object["connected_at"] = .string(connectedAt) }
        if let updatedAt { object["updated_at"] = .string(updatedAt) }
        if let lastError { object["last_error"] = .string(lastError) }
        return .object(object)
    }

    public init?(json: JSONValue) {
        guard let id = json.optionalString("id"), !id.isEmpty,
              let raw = json.optionalString("status"),
              let status = ConnectorStatus(rawValue: raw)
        else { return nil }
        self.id = id
        self.status = status
        self.scopes = (json["scopes"]?.arrayValue ?? []).compactMap(\.stringValue)
        self.epoch = json.int("epoch")
        self.subscribed = (json["subscribed"]?.arrayValue ?? []).compactMap(\.stringValue)
        self.seen = (json["seen"]?.arrayValue ?? []).compactMap(\.stringValue)
        self.connectedAt = json.optionalString("connected_at")
        self.updatedAt = json.optionalString("updated_at")
        self.lastError = json.optionalString("last_error")
    }

    public var canonicalJSON: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? "{}"
    }

    public static func decode(canonicalJSON: String) -> ConnectorState? {
        guard let data = canonicalJSON.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return ConnectorState(json: value)
    }
}

/// 从账本事件重建连接器状态（`current(events:)`）+ 按工具算有效 scope。
public enum ConnectorStates {
    public static let seenLimit = 200

    /// 空状态：manifest 里所有连接器都是 `not_connected`（默认不含 id 也行，调用方按 manifest 兜底）。
    public static func current(events: [LedgerEvent]) -> [String: ConnectorState] {
        var states: [String: ConnectorState] = [:]
        for event in events.sorted(by: { $0.seq < $1.seq }) where event.type == .system {
            let payload = SystemPayload(json: event.payload)
            guard payload.op == "connector", let action = payload.key,
                  let value = payload.value else { continue }
            let connector = value.string("connector")
            guard !connector.isEmpty else { continue }
            apply(action: action, connector: connector, value: value, ts: event.ts, to: &states)
        }
        return states
    }

    /// 单条 `system(op:"connector")` 事件折叠到状态字典（Projector 增量投影与 `current(events:)` 共用同一条规则）。
    public static func apply(
        action: String, connector: String, value: JSONValue, ts: String,
        to states: inout [String: ConnectorState]
    ) {
        guard !connector.isEmpty else { return }
        var state = states[connector] ?? ConnectorState(id: connector)
        switch action {
        case "connect":
            state.status = .connected
            let scopes = (value["scopes"]?.arrayValue ?? []).compactMap(\.stringValue)
            state.scopes = scopes.isEmpty
                ? (ConnectorManifests.manifest(id: connector)?.defaultReadScopes ?? [])
                : scopes
            state.epoch += 1
            state.seen = []
            state.connectedAt = value.optionalString("connected_at") ?? ts
            state.lastError = nil
        case "connect_result":
            if value.string("status") == "denied" {
                state.status = .revoked
                state.lastError = value.optionalString("reason") ?? "denied"
            }
        case "grant":
            if let scope = value.optionalString("scope"), !state.scopes.contains(scope) {
                state.scopes.append(scope)
            }
            if state.status == .expired { state.status = .connected }
            state.lastError = nil
        case "subscribe":
            if let event = value.optionalString("event"), !state.subscribed.contains(event) {
                state.subscribed.append(event)
            }
        case "revoke_scope":
            if let scope = value.optionalString("scope") {
                state.scopes.removeAll { $0 == scope }
            }
            state.epoch += 1
        case "revoke":
            state.status = .revoked
            state.scopes = []
            state.epoch += 1
            state.subscribed = []
        case "expire":
            state.status = .expired
            state.lastError = value.optionalString("reason") ?? "expired"
        case "seen":
            let incoming = (value["ids"]?.arrayValue ?? []).compactMap(\.stringValue)
            var merged = state.seen
            for id in incoming where !merged.contains(id) { merged.append(id) }
            if merged.count > seenLimit {
                merged = Array(merged.suffix(seenLimit))
            }
            state.seen = merged
        case "error":
            state.lastError = value.optionalString("code") ?? value.optionalString("message")
        default:
            break
        }
        state.updatedAt = ts
        states[connector] = state
    }

    /// `meta.connectors` canonical JSON → 状态字典（坏值忽略）。
    public static func decodeStates(canonicalJSON: String) -> [String: ConnectorState] {
        guard let data = canonicalJSON.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              let object = value.objectValue
        else { return [:] }
        var out: [String: ConnectorState] = [:]
        for (id, raw) in object {
            if let state = ConnectorState(json: raw) { out[id] = state }
        }
        return out
    }

    /// 状态字典 → `meta.connectors` canonical JSON（键排序、确定性）。
    public static func encodeStates(_ states: [String: ConnectorState]) -> String? {
        var object: [String: JSONValue] = [:]
        for (id, state) in states { object[id] = state.json }
        return try? LedgerCodec.encodePayloadText(.object(object))
    }

    /// 某工具实际所需 scope（按 manifest 查）。
    public static func effectiveScopes(connector: String, tool: String) -> [String] {
        guard let manifest = ConnectorManifests.manifest(id: connector),
              let spec = manifest.tool(tool) else { return [] }
        return [spec.scope]
    }
}
