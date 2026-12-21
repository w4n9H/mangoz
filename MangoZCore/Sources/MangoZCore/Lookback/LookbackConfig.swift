import Foundation

/// `meta.lookback` 读模型（P5 §7.2 / §7.3）：周记开关 / 朋友抽屉隐藏 / 隐藏的人。
///
/// 事件形态：`system(op:"config", key:"lookback", value:{weekly, people_hidden, hidden_people})`
/// → `Projector` 折到 `meta.lookback`（canonical JSON）；缺省 / 非法值回落 `default`。
/// `hiddenPeople` 只影响叙事层显示，不删数据（人还在 `people` / `facts` 表里）。
public struct LookbackConfig: Equatable, Sendable {
    /// 周一清晨周记开关（默认开）
    public var weekly: Bool
    /// 整个朋友抽屉隐藏（默认关）
    public var peopleHidden: Bool
    /// 单个隐藏的人（`people.id`，保序去重）
    public var hiddenPeople: [String]

    public static let `default` = LookbackConfig()

    public init(weekly: Bool = true, peopleHidden: Bool = false, hiddenPeople: [String] = []) {
        self.weekly = weekly
        self.peopleHidden = peopleHidden
        self.hiddenPeople = Self.normalized(hiddenPeople)
    }

    /// 宽松解码：缺字段用默认；字段类型不对返回 nil（非法 value 忽略）。
    public init?(json: JSONValue) {
        guard case .object = json else { return nil }
        var weekly = true
        if let raw = json["weekly"] {
            guard let value = raw.boolValue else { return nil }
            weekly = value
        }
        var peopleHidden = false
        if let raw = json["people_hidden"] {
            guard let value = raw.boolValue else { return nil }
            peopleHidden = value
        }
        var hiddenPeople: [String] = []
        if let raw = json["hidden_people"] {
            guard let items = raw.arrayValue else { return nil }
            for item in items {
                guard let id = item.stringValue else { return nil }
                hiddenPeople.append(id)
            }
        }
        self.weekly = weekly
        self.peopleHidden = peopleHidden
        self.hiddenPeople = Self.normalized(hiddenPeople)
    }

    public var json: JSONValue {
        .object([
            "weekly": .bool(weekly),
            "people_hidden": .bool(peopleHidden),
            "hidden_people": .array(hiddenPeople.map { .string($0) }),
        ])
    }

    /// 键排序的确定性 JSON 文本（写 `meta.lookback` / 比对同值用）。
    public var canonicalText: String {
        (try? LedgerCodec.encodePayloadText(json))
            ?? #"{"hidden_people":[],"people_hidden":false,"weekly":true}"#
    }

    /// `meta.lookback` 文本 → 配置；缺省 / 坏 JSON / 非法字段回落默认。
    public static func decode(metaText: String?) -> LookbackConfig {
        guard let metaText,
              let data = metaText.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let config = LookbackConfig(json: json)
        else { return .default }
        return config
    }

    /// 读投影 `meta.lookback`（不写任何东西）。
    public static func load(projector: Projector) -> LookbackConfig {
        decode(metaText: try? projector.metaValue("lookback"))
    }

    /// 写 `system(config, key:"lookback")`（P5 §7.3）：同值不写事件；异值一条并折 `meta.lookback`。
    @discardableResult
    public static func save(
        _ config: LookbackConfig,
        via writer: LedgerWriter,
        projector: Projector
    ) async throws -> LookbackActionOutcome {
        let current = load(projector: projector)
        guard config != current else {
            return LookbackActionOutcome(events: [], refresh: false)
        }
        let event = try await writer.appendSystemConfig(key: "lookback", value: config.json)
        try projector.apply(event)
        return LookbackActionOutcome(events: [event], refresh: true)
    }

    /// 去空串、去重保序。
    private static func normalized(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for id in ids where !id.isEmpty && seen.insert(id).inserted {
            out.append(id)
        }
        return out
    }
}
