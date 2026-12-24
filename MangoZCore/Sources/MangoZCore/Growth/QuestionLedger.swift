import Foundation

/// 提问台账一行（`question_ask` / `ask` 共用；从账本现读现拼，不缓存不写库）。
public struct QuestionLedgerRow: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        case pending
        case answered
        case expired

        public var label: String {
            switch self {
            case .pending: "待答"
            case .answered: "已回答"
            case .expired: "已过期"
            }
        }
    }

    public var id: String
    /// `ask`（P3 普通问询）或 `question_ask`（P6 修订工具）
    public var tool: String
    public var question: String
    public var normalizedQuestion: String
    public var options: [String]
    public var state: State
    /// 确认卡 `approval(requested)` 的事件 seq / ts
    public var askedSeq: Int64
    public var askedAt: String?
    public var callSeq: Int64
    public var answer: String?
    /// 答案展示截断（≤40 字，超出加 `…`）
    public var answerSummary: String?
    public var answeredSeq: Int64?

    public init(
        id: String, tool: String, question: String, normalizedQuestion: String,
        options: [String], state: State, askedSeq: Int64, askedAt: String?,
        callSeq: Int64, answer: String?, answerSummary: String?, answeredSeq: Int64?
    ) {
        self.id = id
        self.tool = tool
        self.question = question
        self.normalizedQuestion = normalizedQuestion
        self.options = options
        self.state = state
        self.askedSeq = askedSeq
        self.askedAt = askedAt
        self.callSeq = callSeq
        self.answer = answer
        self.answerSummary = answerSummary
        self.answeredSeq = answeredSeq
    }

    public var stateLabel: String { state.label }
}

/// 提问台账读模型 + 去重 / 当日预算计数（纯函数）。
public enum QuestionLedger {
    public static let dailyLimit = 2
    public static let askTool = "ask"
    public static let questionAskTool = "question_ask"
    public static let answerSummaryLength = 40

    /// 归一化：去首尾空白、连续空白合并为一个空格、小写（去重口径）。
    public static func normalize(_ question: String) -> String {
        question
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
    }

    /// 历史问过的问题（含已回答 / 已过期——同题不再问）。
    public static func askedQuestions(events: [LedgerEvent]) -> Set<String> {
        Set(rows(events: events).map(\.normalizedQuestion).filter { !$0.isEmpty })
    }

    public static func hasAsked(_ question: String, events: [LedgerEvent]) -> Bool {
        let normalized = normalize(question)
        guard !normalized.isEmpty else { return false }
        return askedQuestions(events: events).contains(normalized)
    }

    /// 当天 `approval(tool:"ask", status=requested)` 事件数（含 `ask` 与 `question_ask`）。
    public static func askedTodayCount(
        events: [LedgerEvent], now: Date, timeZone: TimeZone = .current
    ) -> Int {
        let today = Timestamp.dayString(from: now, timeZone: timeZone)
        var count = 0
        for event in events where event.type == .approval {
            let payload = ApprovalPayload(json: event.payload)
            guard payload.tool == askTool, payload.status == .requested else { continue }
            guard let ts = Timestamp.parse(event.ts),
                  Timestamp.dayString(from: ts, timeZone: timeZone) == today else { continue }
            count += 1
        }
        return count
    }

    /// 重建台账（按 askedSeq 升序；同 seq 按 id）。
    public static func rows(events: [LedgerEvent]) -> [QuestionLedgerRow] {
        let ordered = events.sorted { $0.seq < $1.seq }
        var toolCalls: [Int64: ToolCallPayload] = [:]
        var answersByAskID: [String: (text: String, seq: Int64)] = [:]
        for event in ordered {
            switch event.type {
            case .toolCall:
                toolCalls[event.seq] = ToolCallPayload(json: event.payload)
            case .userMessage:
                let payload = UserMessagePayload(json: event.payload)
                if let askID = payload.askId, answersByAskID[askID] == nil {
                    answersByAskID[askID] = (payload.text, event.seq)
                }
            default:
                break
            }
        }

        struct AskAccumulator {
            var requested: (seq: Int64, ts: String, payload: ApprovalPayload)?
            var latest: (seq: Int64, payload: ApprovalPayload)?
        }
        var accumulators: [String: AskAccumulator] = [:]
        for event in ordered where event.type == .approval {
            let payload = ApprovalPayload(json: event.payload)
            guard payload.tool == askTool, !payload.id.isEmpty else { continue }
            var acc = accumulators[payload.id] ?? AskAccumulator()
            if payload.status == .requested, acc.requested == nil {
                acc.requested = (event.seq, event.ts, payload)
            }
            acc.latest = (event.seq, payload)
            accumulators[payload.id] = acc
        }

        let rows: [QuestionLedgerRow] = accumulators.map { id, acc in
            let requestedSeqs = acc.requested?.seq ?? acc.latest?.seq ?? 0
            let requestedTs = acc.requested?.ts
            let preview = acc.requested?.payload.preview ?? acc.latest?.payload.preview
            let callSeq = acc.latest?.payload.callSeq ?? acc.requested?.payload.callSeq ?? 0
            let call = toolCalls[callSeq]
            let tool: String = {
                if let call, call.tool == questionAskTool { return questionAskTool }
                return askTool
            }()
            var question = preview?.title ?? ""
            if question.isEmpty, let call { question = call.args.string("question") }
            var options = preview?.lines ?? []
            if options.isEmpty, let call {
                options = call.args["options"]?.arrayValue?.compactMap(\.stringValue) ?? []
            }
            let state: QuestionLedgerRow.State
            switch acc.latest?.payload.status ?? .requested {
            case .requested: state = .pending
            case .answered: state = .answered
            case .expired, .rejected: state = .expired
            case .approved: state = .answered
            }
            let answer = answersByAskID[id]
            return QuestionLedgerRow(
                id: id,
                tool: tool,
                question: question,
                normalizedQuestion: normalize(question),
                options: options,
                state: state,
                askedSeq: requestedSeqs,
                askedAt: requestedTs,
                callSeq: callSeq,
                answer: answer?.text,
                answerSummary: answer.map { summary($0.text) },
                answeredSeq: answer?.seq
            )
        }
        return rows.sorted { lhs, rhs in
            if lhs.askedSeq != rhs.askedSeq { return lhs.askedSeq < rhs.askedSeq }
            return lhs.id < rhs.id
        }
    }

    private static func summary(_ text: String) -> String {
        if text.count <= answerSummaryLength { return text }
        return String(text.prefix(answerSummaryLength)) + "…"
    }
}
