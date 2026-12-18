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
    /// 缓变层（`# 当前画像` 全文，`ContextAssembler` 只拼不读）
    public let profile: String
    /// 召回块（`【想起的事】\n…`；0 命中为空串）
    public let recallBlock: String
}

/// 每轮装配（P2 §8.2）：
/// 稳定层（`PersonaSpec.render()`）+ 缓变层（`Narrative.profile()`）+ 每轮层（最近 10 轮 + 【此刻】/【想起的事】/【用户说】）。
/// 纯函数、只读；同一版本 stable 前 `stable.count` 字节逐字节相同（prefix cache）。
public struct ContextAssembler: Sendable {
    public static let blockNames = ["persona", "profile", "recall", "history", "current"]

    public let persona: PersonaSpec
    public let maxTurns: Int

    public init(persona: PersonaSpec, maxTurns: Int = 10) {
        self.persona = persona
        self.maxTurns = maxTurns
    }

    /// 字符数估算 token（ceil(chars / 4)，仅作预算；真实 usage 以模型返回为准）。
    public static func estimateTokens(_ text: String) -> Int {
        (text.count + 3) / 4
    }

    /// `history` 只放**当前输入之前**的消息（调用方先剔除本轮刚落的 `user_message`）。
    public func build(
        input: String,
        channel: String,
        history: [ProjectedMessage],
        profile: String,
        recalled: [RecallHit] = [],
        image: BlobRef? = nil,
        now: Date,
        timeZone: TimeZone = .current
    ) -> TurnContext {
        let recent = Self.recentHistory(history, maxTurns: maxTurns)
        let historyMessages = recent.map { message in
            ChatMessage(
                role: message.role,
                content: message.text,
                image: message.blob.map { ChatImage(ref: ChatImageRef(blob: $0)) }
            )
        }
        let moment = Timestamp.minuteString(from: now, timeZone: timeZone)
        let recallBlock = Self.recallBlock(recalled)
        var dynamic = "【此刻】\(moment) · 渠道 \(channel.uppercased())"
        if !recallBlock.isEmpty {
            dynamic += "\n\n" + recallBlock
        }
        let spoken = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && image != nil
            ? "（只发了一张图）"
            : input
        dynamic += "\n\n【用户说】\(spoken)"

        let system = persona.stableText + "\n\n" + profile
        let userMessage = ChatMessage(
            role: "user",
            content: dynamic,
            image: image.map { ChatImage(ref: ChatImageRef(blob: $0)) }
        )
        let messages = [ChatMessage(role: "system", content: system)]
            + historyMessages
            + [userMessage]

        let historyText = historyMessages.map(\.content).joined(separator: "\n")
        let blocks = [
            ContextSnapshotPayload.Block(name: "persona", tokens: Self.estimateTokens(persona.stableText)),
            ContextSnapshotPayload.Block(name: "profile", tokens: Self.estimateTokens(profile)),
            ContextSnapshotPayload.Block(name: "recall", tokens: Self.estimateTokens(recallBlock)),
            ContextSnapshotPayload.Block(name: "history", tokens: Self.estimateTokens(historyText)),
            ContextSnapshotPayload.Block(name: "current", tokens: Self.estimateTokens(dynamic)),
        ]
        return TurnContext(
            system: system,
            history: historyMessages,
            dynamic: dynamic,
            input: input,
            messages: messages,
            hash: Self.hash(messages: messages),
            systemVersion: persona.version,
            blocks: blocks,
            profile: profile,
            recallBlock: recallBlock
        )
    }

    // MARK: - 召回块渲染（P2 §8.2）

    public static let recallHeader = "【想起的事】"

    /// 0 命中返回空串（整段【想起的事】不出现，不是留空标题）。
    public static func recallBlock(_ hits: [RecallHit]) -> String {
        guard !hits.isEmpty else { return "" }
        return ([recallHeader] + hits.map(recallLine)).joined(separator: "\n")
    }

    public static func recallLine(_ hit: RecallHit) -> String {
        let label: String
        switch hit.origin {
        case .userSaid: label = "你说过"
        case .toolOutput: label = "查到"
        case .inference: label = "推断"
        case .assistantSaid: label = "她之前说过 ⚠︎非证据"
        case .episode: label = "摘要"
        case .procedure: label = "做法"
        }
        var line = "- [seq \(hit.seq) · \(shortTime(hit.ts)) · \(label)] \(hit.quote)"
        if hit.origin == .inference {
            line += "（推测，待核）"
        }
        return line
    }

    static func shortTime(_ ts: String) -> String {
        let chars = Array(ts)
        guard chars.count >= 16 else { return ts }
        return String(chars[5..<10]) + " " + String(chars[11..<16])
    }

    // MARK: - 历史窗口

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

    /// `hash = sha256(序列化 messages)`：对完整请求 messages（含 system）做确定性 JSON 后取 SHA-256。
    static func hash(messages: [ChatMessage]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(messages)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
