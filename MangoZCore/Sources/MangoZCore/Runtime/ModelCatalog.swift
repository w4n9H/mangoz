import Foundation

/// 思考强度七档契约 token（同 MangoX `ThinkingLevel`）；每只模型实际支持哪几档见 `ModelSpec.supportedThinking`。
public enum ThinkingLevel: String, CaseIterable, Codable, Equatable, Hashable, Comparable, Sendable {
    case off, minimal, low, medium, high, xhigh, max

    public static func < (lhs: ThinkingLevel, rhs: ThinkingLevel) -> Bool {
        let order = allCases
        let l = order.firstIndex(of: lhs) ?? 0
        let r = order.firstIndex(of: rhs) ?? 0
        return l < r
    }

    public var displayName: String { ThinkingLevel.displayName(self) }

    public static func displayName(_ level: ThinkingLevel) -> String {
        switch level {
        case .off: return "关"
        case .minimal: return "极简"
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        case .xhigh: return "超高"
        case .max: return "最高"
        }
    }
}

/// 目录里的一只模型（P2b.1 真 key 实测，2026-12-18）。
public struct ModelSpec: Equatable, Sendable {
    /// 设置窗展示名
    public let displayName: String
    /// 实际请求体 `model` 字段（`GET /v1/models` 实测）
    public let requestID: String
    public let supportedThinking: [ThinkingLevel]
    public let defaultThinking: ThinkingLevel

    public init(
        displayName: String,
        requestID: String,
        supportedThinking: [ThinkingLevel],
        defaultThinking: ThinkingLevel
    ) {
        self.displayName = displayName
        self.requestID = requestID
        self.supportedThinking = supportedThinking
        self.defaultThinking = defaultThinking
    }

    public func supports(_ level: ThinkingLevel) -> Bool {
        supportedThinking.contains(level)
    }
}

public enum ModelCatalog {
    /// 对话 / 工具 loop 的默认请求 id（P1 起沿用；P2b 后运行时以 `ModelRoutes` 为准）
    public static let chat = "MiniMax-M4"
    /// 夜间整理 / 心跳的默认请求 id（同上，退为默认值）
    public static let flash = "MiniMax-M3.1-Flash"

    /// M4：MiniMax 旗舰；服务端 allowed = low, medium, high, xhigh, max；off 被拒（requires adaptive thinking）。
    public static let m4 = ModelSpec(
        displayName: "M4",
        requestID: "MiniMax-M4",
        supportedThinking: [.low, .medium, .high, .xhigh, .max],
        defaultThinking: .medium
    )

    /// DeepSeek-Flash-1214：API 里实际 id 是 `DeepSeek-Flash`（`DeepSeek-Flash-1214` 实测 unknown model）；
    /// 唯一允许关思考的一只（`reasoning_effort: "none"` 实测无 reasoning_content）。
    public static let deepSeekFlash = ModelSpec(
        displayName: "DeepSeek-Flash-1214",
        requestID: "DeepSeek-Flash",
        supportedThinking: [.off, .low, .medium, .high, .xhigh, .max],
        defaultThinking: .low
    )

    /// M3.1-Flash：API 请求 id `MiniMax-M3.1-Flash`；同 M4 只接受 low..max。
    public static let m31Flash = ModelSpec(
        displayName: "M3.1-Flash",
        requestID: "MiniMax-M3.1-Flash",
        supportedThinking: [.low, .medium, .high, .xhigh, .max],
        defaultThinking: .low
    )

    public static let all: [ModelSpec] = [m4, deepSeekFlash, m31Flash]

    public static func spec(requestID: String) -> ModelSpec? {
        all.first { $0.requestID == requestID }
    }

    public static func spec(displayName: String) -> ModelSpec? {
        all.first { $0.displayName == displayName }
    }

    /// 不支持 / 不在档位表里的档回落为该模型默认档（换模型时用）。
    public static func clamp(_ level: ThinkingLevel, for spec: ModelSpec) -> ThinkingLevel {
        spec.supports(level) ? level : spec.defaultThinking
    }
}
