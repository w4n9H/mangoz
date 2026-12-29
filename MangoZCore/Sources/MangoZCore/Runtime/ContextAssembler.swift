import Foundation
import CryptoKit

/// 稳定层「工具约定」块 + digest（P3.4）：由 `ToolRegistry.conventions(webEnabled:)` / `digest(webEnabled:)` 生成。
/// digest 变了（配 / 未配 DeepSeek key、工具表变化）才换 `system_version`；稳定前缀其余字节不动。
public struct ToolsContext: Equatable, Sendable {
    public let conventions: String
    public let digest: String

    public init(conventions: String, digest: String) {
        self.conventions = conventions
        self.digest = digest
    }
}

/// 本回合之外最近 10 轮里的 `tool_result` 摘要（每条 ≤ 1 行、带 seq；全文在账本，P5 回看再展开）。
public struct RecentToolResult: Equatable, Sendable {
    public let seq: Int64
    public let tool: String
    public let status: ToolResultStatus
    public let summary: String

    public init(seq: Int64, tool: String, status: ToolResultStatus, summary: String) {
        self.seq = seq
        self.tool = tool
        self.status = status
        self.summary = summary
    }
}

/// 挂着的卡摘要（未决 / 刚过期 / 24 h 内被拒 各 1 行；不带 preview 全文）。
public struct OpenCardSummary: Equatable, Sendable {
    public let id: String
    public let tool: String
    public let status: ApprovalStatus
    public let title: String
    public let expiresAt: String

    public init(
        id: String, tool: String, status: ApprovalStatus,
        title: String, expiresAt: String = ""
    ) {
        self.id = id
        self.tool = tool
        self.status = status
        self.title = title
        self.expiresAt = expiresAt
    }
}

/// 本轮用户回答了一道问询卡（`user_message.ask_id` → 上一张 `ask` 卡的问题）：
/// 每轮层加【你回答的问题】<question> → <answer>（P3.5）。
public struct AnsweredAsk: Equatable, Sendable {
    public let question: String
    public let answer: String

    public init(question: String, answer: String) {
        self.question = question
        self.answer = answer
    }
}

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
    /// 稳定层「工具约定」块（P3.4；nil 传入时为空串）
    public let toolsBlock: String
    /// 当轮工具表 digest（快照 `tools_digest`；nil 传入时为 nil）
    public let toolsDigest: String?
    /// 每轮层「最近的工具结果」块（空 = 不出现）
    public let recentBlock: String
    /// 每轮层「挂着的卡」块（空 = 不出现）
    public let cardsBlock: String
}

/// 每轮装配（P2 §8.2 + P3.4）：
/// 稳定层（`PersonaSpec.render()` + 「工具约定」）+ 缓变层（`Narrative.profile()`）+
/// 每轮层（最近 10 轮 + 【此刻】/【最近的工具结果】/【挂着的卡】/【想起的事】/【用户说】）。
/// 纯函数、只读；同一版本 stable 前 `stable.count` 字节逐字节相同（prefix cache）。
public struct ContextAssembler: Sendable {
    public static let blockNames = ["persona", "tools", "profile", "recall", "history", "recent", "current"]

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

    /// 稳定层版本：`persona.version`；有工具约定 digest 时拼 `+tools@<digest 前 8 位>`（digest 变才换）。
    public static func systemVersion(persona: PersonaSpec, toolsDigest: String?) -> String {
        guard let toolsDigest, !toolsDigest.isEmpty else { return persona.version }
        return "\(persona.version)+tools@\(toolsDigest.prefix(8))"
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
        timeZone: TimeZone = .current,
        tools: ToolsContext? = nil,
        recent: [RecentToolResult] = [],
        cards: [OpenCardSummary] = [],
        answeredAsk: AnsweredAsk? = nil,
        wake: WakeInjection? = nil,
        selfNotes: [ProjectedSelfNote] = [],
        pronoun: String = "她"
    ) -> TurnContext {
        let recentTurns = Self.recentHistory(history, maxTurns: maxTurns)
        let historyMessages = recentTurns.map { message in
            ChatMessage(
                role: message.role,
                content: message.text,
                image: message.blob.map { ChatImage(ref: ChatImageRef(blob: $0)) }
            )
        }
        let moment = Timestamp.minuteString(from: now, timeZone: timeZone)
        let recallBlock = Self.recallBlock(recalled, pronoun: pronoun)
        let toolsBlock = tools?.conventions ?? ""
        let recentBlock = Self.recentBlock(recent)
        let cardsBlock = Self.cardsBlock(cards)
        let selfNotesBlock = Self.selfNotesBlock(selfNotes)
        var dynamic = "【此刻】\(moment) · 渠道 \(channel.uppercased())"
        if !recentBlock.isEmpty {
            dynamic += "\n\n" + recentBlock
        }
        if !cardsBlock.isEmpty {
            dynamic += "\n\n" + cardsBlock
        }
        if !recallBlock.isEmpty {
            dynamic += "\n\n" + recallBlock
        }
        if let wake {
            // 醒来回合（P4 §9.1）：注入并入每轮层 current；不写【用户说】；稳定层与七块名不变
            dynamic += "\n\n" + wake.rendered
        } else {
            if let answeredAsk {
                dynamic += "\n\n" + Self.answeredBlock(answeredAsk)
            }
            let spoken = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && image != nil
                ? "（只发了一张图）"
                : input
            dynamic += "\n\n【用户说】\(spoken)"
        }
        if !selfNotesBlock.isEmpty {
            // P11 §4.5：每轮层 current 末尾追加 open 自记摘要（0 条不出现，旧上下文逐字节不变）
            dynamic += "\n\n" + selfNotesBlock
        }

        var system = persona.stableText
        if !toolsBlock.isEmpty {
            system += "\n\n" + toolsBlock
        }
        system += "\n\n" + profile
        let userMessage = ChatMessage(
            role: "user",
            content: dynamic,
            image: image.map { ChatImage(ref: ChatImageRef(blob: $0)) }
        )
        let messages = [ChatMessage(role: "system", content: system)]
            + historyMessages
            + [userMessage]

        let historyText = historyMessages.map(\.content).joined(separator: "\n")
        let recentText = [recentBlock, cardsBlock].filter { !$0.isEmpty }.joined(separator: "\n\n")
        let blocks = [
            ContextSnapshotPayload.Block(name: "persona", tokens: Self.estimateTokens(persona.stableText)),
            ContextSnapshotPayload.Block(name: "tools", tokens: Self.estimateTokens(toolsBlock)),
            ContextSnapshotPayload.Block(name: "profile", tokens: Self.estimateTokens(profile)),
            ContextSnapshotPayload.Block(name: "recall", tokens: Self.estimateTokens(recallBlock)),
            ContextSnapshotPayload.Block(name: "history", tokens: Self.estimateTokens(historyText)),
            ContextSnapshotPayload.Block(name: "recent", tokens: Self.estimateTokens(recentText)),
            ContextSnapshotPayload.Block(name: "current", tokens: Self.estimateTokens(dynamic)),
        ]
        return TurnContext(
            system: system,
            history: historyMessages,
            dynamic: dynamic,
            input: input,
            messages: messages,
            hash: Self.hash(messages: messages),
            systemVersion: Self.systemVersion(persona: persona, toolsDigest: tools?.digest),
            blocks: blocks,
            profile: profile,
            recallBlock: recallBlock,
            toolsBlock: toolsBlock,
            toolsDigest: tools?.digest,
            recentBlock: recentBlock,
            cardsBlock: cardsBlock
        )
    }

    // MARK: - 召回块渲染（P2 §8.2）

    public static let recallHeader = "【想起的事】"

    /// 0 命中返回空串（整段【想起的事】不出现，不是留空标题）。
    public static func recallBlock(_ hits: [RecallHit], pronoun: String = "她") -> String {
        guard !hits.isEmpty else { return "" }
        return ([recallHeader] + hits.map { recallLine($0, pronoun: pronoun) }).joined(separator: "\n")
    }

    public static func recallLine(_ hit: RecallHit, pronoun: String = "她") -> String {
        let label: String
        switch hit.origin {
        case .userSaid: label = "你说过"
        case .toolOutput: label = "查到"
        case .inference: label = "推断"
        case .assistantSaid: label = "\(pronoun)之前说过 ⚠︎非证据"
        case .episode: label = "摘要"
        case .procedure: label = "做法"
        }
        var line = "- [seq \(hit.seq) · \(shortTime(hit.ts)) · \(label)] \(hit.quote)"
        if hit.origin == .inference {
            line += "（推测，待核）"
        }
        return line
    }

    // MARK: - 最近工具结果 / 挂着的卡（P3.4）

    public static let recentHeader = "【最近的工具结果】"
    public static let cardsHeader = "【挂着的卡】"
    public static let answeredHeader = "【你回答的问题】"

    /// 回答块（P3.5）：`【你回答的问题】<question> → <answer>`。
    public static func answeredBlock(_ answered: AnsweredAsk) -> String {
        "\(answeredHeader)\(singleLine(answered.question)) → \(singleLine(answered.answer))"
    }

    /// 0 条返回空串（不出现标题）。
    public static func recentBlock(_ results: [RecentToolResult]) -> String {
        guard !results.isEmpty else { return "" }
        let lines = results.map { result -> String in
            let summary = singleLine(result.summary)
            let detail = summary.isEmpty ? "（无摘要）" : String(summary.prefix(120))
            return "- [seq \(result.seq) · \(result.tool) · \(result.status.rawValue)] \(detail)"
        }
        return ([recentHeader] + lines).joined(separator: "\n")
    }

    /// 0 张返回空串；未决 / 刚过期 / 24h 被拒各 1 行，不带 preview 全文。
    public static func cardsBlock(_ cards: [OpenCardSummary]) -> String {
        guard !cards.isEmpty else { return "" }
        let lines = cards.map { card -> String in
            let title = singleLine(card.title)
            switch card.status {
            case .requested:
                return "- [挂起 · \(card.tool) · \(card.id)] \(title)（等你确认，过期 \(shortExpiry(card.expiresAt))）"
            case .expired:
                return "- [刚过期 · \(card.tool) · \(card.id)] \(title)（没做成，别重复提）"
            case .rejected:
                return "- [被拒 · \(card.tool) · \(card.id)] \(title)（24 小时内被拒，别换个说法再问）"
            case .approved, .answered:
                return "- [\(card.status.rawValue) · \(card.tool) · \(card.id)] \(title)"
            }
        }
        return ([cardsHeader] + lines).joined(separator: "\n")
    }

    public static let selfNotesHeader = "【你留着的自记】（只读；要关就 self_note close；你自己的记录，不用向用户提起）"

    /// open 自记摘要（P11 §4.5）：最多 5 条（按过期时间近的优先，传进来应已排好序）；0 条返回空串。
    public static func selfNotesBlock(_ notes: [ProjectedSelfNote]) -> String {
        let active = notes.filter { $0.status == "open" }.prefix(5)
        guard !active.isEmpty else { return "" }
        let lines = active.map { note -> String in
            let sources = note.sourceSeqs.map(String.init).joined(separator: ",")
            return "- \(note.id) [\(note.kind)] \(singleLine(note.text))（出处 \(sources)）"
        }
        return ([selfNotesHeader] + lines).joined(separator: "\n")
    }

    static func singleLine(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `2026-12-18T10:03:10.000+08:00` → `2026-12-18 10:03`（解析不了原样返回）。
    static func shortExpiry(_ raw: String) -> String {
        let chars = Array(raw)
        guard chars.count >= 16 else { return raw }
        return String(chars[0..<10]) + " " + String(chars[11..<16])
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
