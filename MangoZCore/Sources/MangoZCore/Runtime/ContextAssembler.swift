import Foundation
import CryptoKit

/// 每轮真正发出去的上下文（`context_snapshot` 的全文版）与将要发请求的 message 数组。
public struct TurnContext: Equatable, Sendable {
    public let system: String
    public let history: [ChatMessage]
    public let dynamic: String
    public let input: String
    public let messages: [ChatMessage]
    public let hash: String
    public let systemVersion: String
    public let blocks: [ContextSnapshotPayload.Block]
}

/// 每轮装配（P1 §8）：稳定层（占位）+ 最近 10 轮（从 `messages` 投影读）+ 每轮层（【此刻】+【用户说】）。
/// 纯函数式、只读；P2 换正式人格 / 召回，P1 不接。
public struct ContextAssembler: Sendable {
    public static let placeholderSystemVersion = "p1-draft"
    public static let placeholderSystem = """
    你是 Z，boss 电脑里的个人助理。
    你是 AI，不假装记得没记住的事。
    输出约定：短句、直接；不确定就直说。
    """

    public let systemVersion: String
    public let systemText: String
    public let maxTurns: Int

    public init(
        systemVersion: String = ContextAssembler.placeholderSystemVersion,
        systemText: String = ContextAssembler.placeholderSystem,
        maxTurns: Int = 10
    ) {
        self.systemVersion = systemVersion
        self.systemText = systemText
        self.maxTurns = maxTurns
    }

    /// 字符数估算 token（P1 用 ceil(chars/4)，仅作预算；真实 usage 以模型返回为准）。
    public static func estimateTokens(_ text: String) -> Int {
        (text.count + 3) / 4
    }

    /// `history` 只放**当前输入之前**的消息（调用方先剔除本轮刚落的 `user_message`）。
    public func build(
        input: String,
        channel: String,
        history: [ProjectedMessage],
        now: Date,
        timeZone: TimeZone = .current
    ) -> TurnContext {
        let recent = Self.recentHistory(history, maxTurns: maxTurns)
        let historyMessages = recent.map { ChatMessage(role: $0.role, content: $0.text) }
        let moment = Timestamp.minuteString(from: now, timeZone: timeZone)
        let dynamic = "【此刻】\(moment) · 渠道 \(channel.uppercased())\n\n【用户说】\(input)"
        let messages = [ChatMessage(role: "system", content: systemText)]
            + historyMessages
            + [ChatMessage(role: "user", content: dynamic)]

        let historyText = historyMessages.map(\.content).joined(separator: "\n")
        let blocks = [
            ContextSnapshotPayload.Block(name: "system", tokens: Self.estimateTokens(systemText)),
            ContextSnapshotPayload.Block(name: "history", tokens: Self.estimateTokens(historyText)),
            ContextSnapshotPayload.Block(name: "current", tokens: Self.estimateTokens(dynamic)),
        ]
        return TurnContext(
            system: systemText,
            history: historyMessages,
            dynamic: dynamic,
            input: input,
            messages: messages,
            hash: Self.hash(messages: messages),
            systemVersion: systemVersion,
            blocks: blocks
        )
    }

    /// 最近 `maxTurns` 轮（一轮 = 从一条 user 消息起，到下一个 user 之前）。
    static func recentHistory(_ messages: [ProjectedMessage], maxTurns: Int) -> [ProjectedMessage] {
        guard maxTurns > 0 else { return [] }
        let ordered = messages.sorted { $0.seq < $1.seq }
        var seenUsers = 0
        var startIndex = 0
        for (index, message) in ordered.enumerated().reversed() where message.role == "user" {
            seenUsers += 1
            if seenUsers == maxTurns {
                startIndex = index
                break
            }
        }
        return Array(ordered[startIndex...])
    }

    /// `hash = sha256(system + 序列化 messages)`：对完整请求 messages（含 system）做确定性 JSON 后取 SHA-256。
    static func hash(messages: [ChatMessage]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(messages)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
