import Foundation

/// 一个场景的路由：模型用请求 id（`ModelCatalog.spec(requestID:)`），思考档用七档 token。
public struct ModelRoute: Equatable, Sendable {
    public var model: String
    public var thinking: ThinkingLevel

    public init(model: String, thinking: ThinkingLevel) {
        self.model = model
        self.thinking = thinking
    }

    public init?(json: JSONValue) {
        guard let model = json["model"]?.stringValue,
              let raw = json["thinking"]?.stringValue,
              let level = ThinkingLevel(rawValue: raw) else { return nil }
        self.model = model
        self.thinking = level
    }

    public var json: JSONValue {
        .object(["model": .string(model), "thinking": .string(thinking.rawValue)])
    }

    /// 模型在目录里且该模型支持这个思考档。
    public func validate() -> Bool {
        guard let spec = ModelCatalog.spec(requestID: model) else { return false }
        return spec.supports(thinking)
    }

    public var isValid: Bool { validate() }
}

/// 三场景路由（P2b）：`chat` / `nightly` / `heartbeat` 各自 `{model, thinking}`，互不影响。
/// 持久化走账本 `system(op:"config", key:"models", value:…)`，投影折到 `meta.models`；读不到/坏值回落默认。
public struct ModelRoutes: Equatable, Sendable {
    public enum Scene: String, CaseIterable, Sendable {
        case chat, nightly, heartbeat

        public var displayName: String {
            switch self {
            case .chat: return "对话"
            case .nightly: return "夜间整理"
            case .heartbeat: return "心跳判定"
            }
        }
    }

    public var chat: ModelRoute
    public var nightly: ModelRoute
    public var heartbeat: ModelRoute

    public init(chat: ModelRoute, nightly: ModelRoute, heartbeat: ModelRoute) {
        self.chat = chat
        self.nightly = nightly
        self.heartbeat = heartbeat
    }

    /// 默认：对话 M4/medium、夜间整理 DeepSeek-Flash/low、心跳 M3.1-Flash/low（§4）。
    public static let defaults = ModelRoutes(
        chat: ModelRoute(model: "MiniMax-M4", thinking: .medium),
        nightly: ModelRoute(model: "DeepSeek-Flash", thinking: .low),
        heartbeat: ModelRoute(model: "MiniMax-M3.1-Flash", thinking: .low)
    )

    public subscript(scene: Scene) -> ModelRoute {
        get {
            switch scene {
            case .chat: return chat
            case .nightly: return nightly
            case .heartbeat: return heartbeat
            }
        }
        set {
            switch scene {
            case .chat: chat = newValue
            case .nightly: nightly = newValue
            case .heartbeat: heartbeat = newValue
            }
        }
    }

    public func validate() -> Bool {
        chat.validate() && nightly.validate() && heartbeat.validate()
    }

    public var isValid: Bool { validate() }

    public var json: JSONValue {
        .object([
            "chat": chat.json,
            "nightly": nightly.json,
            "heartbeat": heartbeat.json,
        ])
    }

    /// 确定性 JSON 文本（键序固定），写 `meta.models` 用。
    public var canonicalText: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(json),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    public init?(json: JSONValue) {
        guard let chat = json["chat"].flatMap(ModelRoute.init(json:)),
              let nightly = json["nightly"].flatMap(ModelRoute.init(json:)),
              let heartbeat = json["heartbeat"].flatMap(ModelRoute.init(json:)) else { return nil }
        self.init(chat: chat, nightly: nightly, heartbeat: heartbeat)
    }

    /// 从 `meta.models` 文本读；缺 / 坏 / 不合法 → 默认。
    public static func load(metaValue: String?) -> ModelRoutes {
        guard let metaValue, let data = metaValue.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let routes = ModelRoutes(json: json), routes.isValid else {
            return .defaults
        }
        return routes
    }

    public static func load(projector: Projector) -> ModelRoutes {
        load(metaValue: try? projector.metaValue("models"))
    }
}
