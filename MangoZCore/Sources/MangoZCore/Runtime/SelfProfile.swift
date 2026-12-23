import Foundation

/// MangoZ 的自我设定（设置层「成长与人格 · 自我设定」；`system(config, key:"self")` → `meta.self`）。
/// - 性别：决定代词（女 →「她」、男 →「他」），默认女。
/// - 主要性格：从预设标签里选（可多选）；补充性格：自定义标签（去重、限长、限量）。
/// 只进缓变层 `## 关于我自己` 与界面文案，不改宪法 / 出厂人格（L0 / L1 的 sha256 不变）。
public enum SelfGender: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case female
    case male

    public var title: String {
        switch self {
        case .female: return "女"
        case .male: return "男"
        }
    }

    /// 第三人称代词（界面与文档标题统一用它）。
    public var pronoun: String {
        switch self {
        case .female: return "她"
        case .male: return "他"
        }
    }
}

/// `meta.self` 配置（缺省 / 坏值回落默认：女 + 默认性格标签）。
public struct SelfProfileConfig: Equatable, Sendable {
    /// 预设主要性格标签（顺序即界面展示顺序）。
    public static let presetTraits: [String] = ["安静", "温和", "利落", "直接", "幽默", "可靠"]
    /// 未配置时的默认主要性格（对齐出厂人格 v0.3：安静、温和、短句利落、会反驳）。
    public static let defaultTraits: [String] = ["安静", "温和", "利落", "直接"]
    public static let maxCustomTraits = 5
    public static let maxCustomTraitLength = 12

    public var gender: SelfGender
    /// 已选预设标签（按 `presetTraits` 顺序、去重）
    public var traits: [String]
    /// 自定义补充标签（去空、去重、不与预设重复、限量限长）
    public var customTraits: [String]

    /// 代词（界面、文档标题、叙事文案统一用它）。
    public var pronoun: String { gender.pronoun }

    public init(
        gender: SelfGender = .female,
        traits: [String] = SelfProfileConfig.defaultTraits,
        customTraits: [String] = []
    ) {
        self.gender = gender
        let picked = Set(traits.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        self.traits = SelfProfileConfig.presetTraits.filter { picked.contains($0) }
        var seen = Set<String>()
        var cleaned: [String] = []
        for raw in customTraits {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let capped = String(trimmed.prefix(SelfProfileConfig.maxCustomTraitLength))
            guard !SelfProfileConfig.presetTraits.contains(capped), !seen.contains(capped) else { continue }
            seen.insert(capped)
            cleaned.append(capped)
            if cleaned.count >= SelfProfileConfig.maxCustomTraits { break }
        }
        self.customTraits = cleaned
    }

    public init?(json: JSONValue) {
        guard case .object(let object) = json,
              let raw = object["gender"]?.stringValue,
              let gender = SelfGender(rawValue: raw)
        else { return nil }
        let traits = object["traits"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let custom = object["custom_traits"]?.arrayValue?.compactMap(\.stringValue) ?? []
        self.init(gender: gender, traits: traits, customTraits: custom)
    }

    public var json: JSONValue {
        .object([
            "gender": .string(gender.rawValue),
            "traits": .array(traits.map { .string($0) }),
            "custom_traits": .array(customTraits.map { .string($0) }),
        ])
    }

    public var canonicalText: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? #"{"custom_traits":[],"gender":"female","traits":["安静","温和","利落","直接"]}"#
    }

    /// 读 `meta.self`；无配置 / 坏值 → 默认（女 + 默认性格）。
    public static func load(projector: Projector) -> SelfProfileConfig {
        configured(projector: projector) ?? SelfProfileConfig()
    }

    /// 只读显式配置：未配置或坏值返回 nil（用于决定画像是否渲染 `## 关于我自己`）。
    public static func configured(projector: Projector) -> SelfProfileConfig? {
        guard let text = try? projector.metaValue("self"),
              let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let config = SelfProfileConfig(json: json)
        else { return nil }
        return config
    }
}
