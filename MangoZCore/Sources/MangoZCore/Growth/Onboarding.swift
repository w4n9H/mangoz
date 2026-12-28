import Foundation

/// 主动程度（onboarding 第 7 题）：安静 1 / 适度 3 / 积极 5 次/天（P6 Q13 已拍板）。
public enum OnboardingProactive: String, CaseIterable, Equatable, Sendable, Codable {
    case quiet
    case balanced
    case active

    /// 每日主动开口上限（适度 = P4 原常量 3）。
    public var dailyProactiveLimit: Int {
        switch self {
        case .quiet: 1
        case .balanced: WakeLimits.proactiveSpeakDailyLimit
        case .active: 5
        }
    }

    public var label: String {
        switch self {
        case .quiet: "安静"
        case .balanced: "适度"
        case .active: "积极"
        }
    }

    public var detail: String {
        switch self {
        case .quiet: "每天最多 1 次主动开口"
        case .balanced: "每天最多 3 次（默认）"
        case .active: "每天最多 5 次"
        }
    }
}

/// 沟通风格（onboarding 第 3 题 / 替换原「别碰的话题」）：先给结论 / 先问清楚 / 先听你说。
public enum OnboardingReplyStyle: String, CaseIterable, Equatable, Sendable, Codable {
    case conclusionFirst = "conclusion_first"
    case askFirst = "ask_first"
    case listenFirst = "listen_first"

    public var label: String {
        switch self {
        case .conclusionFirst: "先给结论，再展开"
        case .askFirst: "先问清楚，再动手"
        case .listenFirst: "先听你说，不急着给方案"
        }
    }

    public var detail: String {
        switch self {
        case .conclusionFirst: "先给答案，需要时再补理由"
        case .askFirst: "不确定的地方先问我，不猜"
        case .listenFirst: "你需要倾诉时，先陪着，不急着解决"
        }
    }
}

/// 回答长度（onboarding 第 4 题）：一句话 / 简短要点 / 想听你展开。
public enum OnboardingAnswerLength: String, CaseIterable, Equatable, Sendable, Codable {
    case brief
    case concise
    case detailed

    public var label: String {
        switch self {
        case .brief: "一句话"
        case .concise: "简短要点"
        case .detailed: "想听你展开"
        }
    }

    public var detail: String {
        switch self {
        case .brief: "能一句说清就一句"
        case .concise: "先要点，通常几句"
        case .detailed: "多讲一点来龙去脉"
        }
    }
}

/// 存在感 / 关系温度（onboarding 第 5 题 / 替换原「第一个仪式」）：利落的搭档 / 有温度的朋友 / 看场合切换。
public enum OnboardingPresence: String, CaseIterable, Equatable, Sendable, Codable {
    case partner
    case friend
    case adaptive

    public var label: String {
        switch self {
        case .partner: "利落的搭档"
        case .friend: "有点温度的朋友"
        case .adaptive: "看场合切换"
        }
    }

    public var detail: String {
        switch self {
        case .partner: "少寒暄，直接办事"
        case .friend: "会关心，也多问一句"
        case .adaptive: "该利落时利落，该多问一句时多问一句"
        }
    }
}

/// L2 关系初始答案（7 题）。canonical JSON：键排序、无多余空格、可选字段缺省不写键。
/// 构造即校验：去首尾空白 / 空串视为 nil / 超长截断 / 非法静默时段回落默认 / 未知 skipped token 丢弃。
/// `avoid` / `ritual` 是 P6 原第 3 / 5 题的旧字段：仅保留解码兼容，不再进画像与 UI。
public struct OnboardingAnswers: Equatable, Sendable, Codable {
    public typealias Proactive = OnboardingProactive

    public static let defaultQuietStart = "23:30"
    public static let defaultQuietEnd = "08:00"
    public static let maxNameLength = 40
    public static let maxFocusLength = 200
    public static let maxAvoidLength = 200
    public static let maxRitualLength = 120
    /// skipped 合法 token（7 题对应 8 个字段名；静默题跳过记 quiet_start + quiet_end）。
    public static let allSkipFields: [String] = [
        "answer_length", "focus", "name", "presence", "proactive", "quiet_end", "quiet_start",
        "reply_style",
    ]
    /// 旧账本里已移除题目的 skipped token：解码保留、不再产生。
    public static let legacySkipFields: [String] = ["avoid", "ritual"]

    public var name: String?
    public var focus: String?
    public var replyStyle: OnboardingReplyStyle
    public var answerLength: OnboardingAnswerLength
    public var presence: OnboardingPresence
    /// `HH:mm`，默认 `23:30`
    public var quietStart: String
    /// `HH:mm`，默认 `08:00`
    public var quietEnd: String
    public var proactive: Proactive
    /// 跳过的答案字段名（去重、字典序）
    public var skipped: [String]
    /// 旧账本字段（兼容解码，不渲染）
    public var avoid: String?
    public var ritual: String?

    public init(
        name: String? = nil,
        focus: String? = nil,
        replyStyle: OnboardingReplyStyle = .conclusionFirst,
        answerLength: OnboardingAnswerLength = .concise,
        presence: OnboardingPresence = .adaptive,
        avoid: String? = nil,
        quietStart: String = OnboardingAnswers.defaultQuietStart,
        quietEnd: String = OnboardingAnswers.defaultQuietEnd,
        ritual: String? = nil,
        proactive: Proactive = .balanced,
        skipped: [String] = []
    ) {
        self.name = Self.cleanText(name, maxLength: Self.maxNameLength)
        self.focus = Self.cleanText(focus, maxLength: Self.maxFocusLength)
        self.replyStyle = replyStyle
        self.answerLength = answerLength
        self.presence = presence
        if let start = RelationPreferences.parseMinuteOfDay(quietStart),
           let end = RelationPreferences.parseMinuteOfDay(quietEnd),
           start != end {
            self.quietStart = RelationPreferences.formatMinute(start)
            self.quietEnd = RelationPreferences.formatMinute(end)
        } else {
            self.quietStart = Self.defaultQuietStart
            self.quietEnd = Self.defaultQuietEnd
        }
        self.proactive = proactive
        self.skipped = Self.normalizeSkipped(skipped)
        self.avoid = Self.cleanText(avoid, maxLength: Self.maxAvoidLength)
        self.ritual = Self.cleanText(ritual, maxLength: Self.maxRitualMaxLength)
    }

    private static let maxRitualMaxLength = maxRitualLength

    /// 全跳过：文本字段 nil / 选项与静默 / 主动为默认，skipped 含全部 7 题字段名。
    public static func allSkipped() -> OnboardingAnswers {
        OnboardingAnswers(skipped: allSkipFields)
    }

    // MARK: - Codable / canonical JSON

    private enum CodingKeys: String, CodingKey {
        case name, focus, avoid
        case quietStart = "quiet_start"
        case quietEnd = "quiet_end"
        case ritual, proactive, skipped
        case replyStyle = "reply_style"
        case answerLength = "answer_length"
        case presence
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decodeIfPresent(String.self, forKey: .name)
        let focus = try c.decodeIfPresent(String.self, forKey: .focus)
        let avoid = try c.decodeIfPresent(String.self, forKey: .avoid)
        let quietStart = try c.decodeIfPresent(String.self, forKey: .quietStart) ?? Self.defaultQuietStart
        let quietEnd = try c.decodeIfPresent(String.self, forKey: .quietEnd) ?? Self.defaultQuietEnd
        let ritual = try c.decodeIfPresent(String.self, forKey: .ritual)
        let proactiveRaw = try c.decodeIfPresent(String.self, forKey: .proactive) ?? OnboardingProactive.balanced.rawValue
        let proactive = OnboardingProactive(rawValue: proactiveRaw) ?? .balanced
        let replyStyleRaw = try c.decodeIfPresent(String.self, forKey: .replyStyle)
            ?? OnboardingReplyStyle.conclusionFirst.rawValue
        let replyStyle = OnboardingReplyStyle(rawValue: replyStyleRaw) ?? .conclusionFirst
        let answerLengthRaw = try c.decodeIfPresent(String.self, forKey: .answerLength)
            ?? OnboardingAnswerLength.concise.rawValue
        let answerLength = OnboardingAnswerLength(rawValue: answerLengthRaw) ?? .concise
        let presenceRaw = try c.decodeIfPresent(String.self, forKey: .presence)
            ?? OnboardingPresence.adaptive.rawValue
        let presence = OnboardingPresence(rawValue: presenceRaw) ?? .adaptive
        let skipped = try c.decodeIfPresent([String].self, forKey: .skipped) ?? []
        self.init(
            name: name, focus: focus,
            replyStyle: replyStyle, answerLength: answerLength, presence: presence,
            avoid: avoid, quietStart: quietStart, quietEnd: quietEnd, ritual: ritual,
            proactive: proactive, skipped: skipped
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(focus, forKey: .focus)
        try c.encodeIfPresent(avoid, forKey: .avoid)
        try c.encode(quietStart, forKey: .quietStart)
        try c.encode(quietEnd, forKey: .quietEnd)
        try c.encodeIfPresent(ritual, forKey: .ritual)
        try c.encode(replyStyle, forKey: .replyStyle)
        try c.encode(answerLength, forKey: .answerLength)
        try c.encode(presence, forKey: .presence)
        try c.encode(proactive, forKey: .proactive)
        try c.encode(skipped, forKey: .skipped)
    }

    /// canonical JSON 文本（键排序、无多余空格、可选键省略）。
    public var canonicalJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// 事件 payload 用的 `JSONValue` 形状（与 canonical JSON 同义）。
    public var json: JSONValue {
        guard let data = canonicalJSON.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .object([:]) }
        return value
    }

    /// 宽松解码（history / meta 用）：未知字段忽略、缺字段给默认、非法值回落。
    public init?(json: JSONValue) {
        guard case .object(let object) = json else { return nil }
        let proactiveRaw = object["proactive"]?.stringValue ?? OnboardingProactive.balanced.rawValue
        let proactive = OnboardingProactive(rawValue: proactiveRaw) ?? .balanced
        let replyStyleRaw = object["reply_style"]?.stringValue ?? OnboardingReplyStyle.conclusionFirst.rawValue
        let replyStyle = OnboardingReplyStyle(rawValue: replyStyleRaw) ?? .conclusionFirst
        let answerLengthRaw = object["answer_length"]?.stringValue ?? OnboardingAnswerLength.concise.rawValue
        let answerLength = OnboardingAnswerLength(rawValue: answerLengthRaw) ?? .concise
        let presenceRaw = object["presence"]?.stringValue ?? OnboardingPresence.adaptive.rawValue
        let presence = OnboardingPresence(rawValue: presenceRaw) ?? .adaptive
        let skipped = object["skipped"]?.arrayValue?.compactMap(\.stringValue) ?? []
        self.init(
            name: object["name"]?.stringValue,
            focus: object["focus"]?.stringValue,
            replyStyle: replyStyle,
            answerLength: answerLength,
            presence: presence,
            avoid: object["avoid"]?.stringValue,
            quietStart: object["quiet_start"]?.stringValue ?? Self.defaultQuietStart,
            quietEnd: object["quiet_end"]?.stringValue ?? Self.defaultQuietEnd,
            ritual: object["ritual"]?.stringValue,
            proactive: proactive,
            skipped: skipped
        )
    }

    public static func decode(canonicalJSON: String) -> OnboardingAnswers? {
        guard let data = canonicalJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(OnboardingAnswers.self, from: data)
    }

    // MARK: - 规范化

    private static func cleanText(_ raw: String?, maxLength: Int) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= maxLength { return trimmed }
        return String(trimmed.prefix(maxLength))
    }

    private static func normalizeSkipped(_ raw: [String]) -> [String] {
        var expanded: [String] = []
        for token in raw {
            if token == "quiet" {
                expanded.append("quiet_start")
                expanded.append("quiet_end")
            } else if allSkipFields.contains(token) || legacySkipFields.contains(token) {
                expanded.append(token)
            }
        }
        return Array(Set(expanded)).sorted()
    }
}

/// 单道 onboarding 题（文案 + 输入形态，UI 与单测共用）。
public struct OnboardingQuestion: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case singleLine(maxLength: Int)
        case timeRange
        case proactiveChoice
        case replyStyleChoice
        case answerLengthChoice
        case presenceChoice
    }

    /// 题 ID（name / focus / style / length / presence / quiet / proactive）
    public var id: String
    public var title: String
    public var hint: String
    public var kind: Kind
    /// 该题跳过时写入 `skipped` 的答案字段名
    public var skipFields: [String]

    public init(id: String, title: String, hint: String, kind: Kind, skipFields: [String]) {
        self.id = id
        self.title = title
        self.hint = hint
        self.kind = kind
        self.skipFields = skipFields
    }
}

/// onboarding 固定文案与第一封信（逐字，无模型；`[P §03]`）。
public enum OnboardingFlow {
    public static let opening = "你好，我是 MangoZ。我是 AI，不是真人——我不会假装记得没记住的事。接下来我会问你几个问题，不想答就说跳过，以后都能改。"
    public static let connectorPlaceholder = "连接器（邮箱 / 日历）还没接入，先跳过；以后在设置里接"

    /// P9.4：首启隐私与费用说明（紧凑卡，不占 onboarding 步骤；措辞只写事实，不写营销）。
    public static let privacyTitle = "数据与费用，先说清楚"
    public static let privacyPoints: [String] = [
        "数据会发往 MiniMax（以及你配了 key 时可选 DeepSeek）模型服务，用来生成回复。",
        "API key 只存在本机钥匙串。",
        "对话与账本只存本机 ~/.mangoz，可随时导出带走。",
        "后台主动会消耗你自己的额度，费用可在「今天 → 今日一页」按估算查看。",
    ]

    public static let questions: [OnboardingQuestion] = [
        OnboardingQuestion(
            id: "name", title: "怎么称呼你？", hint: "叫你名字，还是随便一点",
            kind: .singleLine(maxLength: OnboardingAnswers.maxNameLength), skipFields: ["name"]
        ),
        OnboardingQuestion(
            id: "focus", title: "你现在主要在忙什么？", hint: "帮我把 code / data / life 的召回域分开",
            kind: .singleLine(maxLength: OnboardingAnswers.maxFocusLength), skipFields: ["focus"]
        ),
        OnboardingQuestion(
            id: "style", title: "你希望我平时怎么跟你说话？", hint: "直接影响我先给答案、先问清楚，还是先听你说",
            kind: .replyStyleChoice, skipFields: ["reply_style"]
        ),
        OnboardingQuestion(
            id: "length", title: "默认回答多长？", hint: "能一句说清就一句，还是想听我展开",
            kind: .answerLengthChoice, skipFields: ["answer_length"]
        ),
        OnboardingQuestion(
            id: "presence", title: "你希望我更像哪种存在？", hint: "利落的搭档、有点温度的朋友，还是看场合切换",
            kind: .presenceChoice, skipFields: ["presence"]
        ),
        OnboardingQuestion(
            id: "quiet", title: "什么时段别找你？", hint: "默认 23:30–08:00，和唤醒表是同一份设置",
            kind: .timeRange, skipFields: ["quiet_start", "quiet_end"]
        ),
        OnboardingQuestion(
            id: "proactive", title: "你希望我多主动？", hint: "安静 / 适度 / 积极——直接决定每天主动预算",
            kind: .proactiveChoice, skipFields: ["proactive"]
        ),
    ]

    /// P10.2 首启 3 题：称呼 / 沟通风格 / 主动程度（其余 4 题收进「完善关系初始」）。
    public static let essentialQuestionIDs: [String] = ["name", "style", "proactive"]

    /// 首启 3 题（顺序即展示顺序）。
    public static let essentialQuestions: [OnboardingQuestion] = {
        let byID = Dictionary(uniqueKeysWithValues: questions.map { ($0.id, $0) })
        return essentialQuestionIDs.compactMap { byID[$0] }
    }()

    /// 其余 4 题：在「完善关系初始」里补填。
    public static let followUpQuestions: [OnboardingQuestion] = questions.filter {
        !essentialQuestionIDs.contains($0.id)
    }

    /// 首启未问的 4 题字段名：完成 3 题时未补填则记入 skipped（默认值仍生效）。
    public static let followUpSkipFields: [String] = followUpQuestions.flatMap(\.skipFields)

    /// 第一封信固定模板：有称呼带名字，无称呼（跳过 / 空）用无称呼版。
    public static func firstLetter(_ answers: OnboardingAnswers) -> String {
        if let name = answers.name, !name.isEmpty {
            return "今天第一次见到你，\(name)。我是 MangoZ，不是真人——以后我会慢慢记住我们之间的事；今天聊的这些，你随时都能改。"
        }
        return "今天第一次见到你。我是 MangoZ，不是真人——以后我会慢慢记住我们之间的事；今天聊的这些，你随时都能改。"
    }
}

/// 纯函数部分：首启判定 / 读取最新答案 / Day 1。写事件在 P6.2 `LedgerWriter.appendOnboarding`。
public enum OnboardingStore {
    public static let op = "onboarding"
    public static let answersKey = "answers"

    /// 该事件是不是 `system(op:"onboarding", key:"answers")`。
    public static func isOnboardingEvent(_ event: LedgerEvent) -> Bool {
        guard event.type == .system else { return false }
        let payload = SystemPayload(json: event.payload)
        return payload.op == op && payload.key == answersKey
    }

    /// 按 seq 升序的 onboardon 事件。
    public static func onboardingEvents(in events: [LedgerEvent]) -> [LedgerEvent] {
        events.filter(isOnboardingEvent).sorted { $0.seq < $1.seq }
    }

    public static func hasOnboarding(events: [LedgerEvent]) -> Bool {
        events.contains(where: isOnboardingEvent)
    }

    /// 首启判定：没有任何 `system(op:"onboarding", key:"answers")`，且账本里全是 `system` 事件
    /// （新目录启动后只有 `system(start)`）→ true；已有业务事件的旧目录 → false。
    public static func isNeeded(events: [LedgerEvent]) -> Bool {
        guard !hasOnboarding(events: events) else { return false }
        return events.allSatisfy { $0.type == .system }
    }

    /// 最新一份可解码的答案；非法 value 忽略、往前找上一份。
    public static func answers(events: [LedgerEvent]) -> OnboardingAnswers? {
        latestAnswers(in: onboardingEvents(in: events))
    }

    /// 第一条 onboarding 事件的本地日期 `yyyy-MM-dd`（Day 1）。
    public static func dayOne(events: [LedgerEvent], timeZone: TimeZone = .current) -> String? {
        guard let first = onboardingEvents(in: events).first,
              let date = Timestamp.parse(first.ts)
        else { return nil }
        return Timestamp.dayString(from: date, timeZone: timeZone)
    }

    // MARK: 投影查询（P10.5 补 M4a：只取 `system` 类型事件，不扫整本账）

    /// 投影版 onboarding 事件（按 seq 升序；走 `type` 索引，只解码 `system` 事件）。
    public static func onboardingEvents(projector: Projector) throws -> [LedgerEvent] {
        try projector.events(type: .system)
            .compactMap { $0.ledgerEvent() }
            .filter(isOnboardingEvent)
            .sorted { $0.seq < $1.seq }
    }

    /// 投影版首启判定：`events` 传当前账本事件（判「是否只有 `system` 事件」仍用调用方已有数组）。
    public static func isNeeded(events: [LedgerEvent], projector: Projector) throws -> Bool {
        guard try onboardingEvents(projector: projector).isEmpty else { return false }
        return events.allSatisfy { $0.type == .system }
    }

    /// 投影版最新一份可解码答案。
    public static func answers(projector: Projector) throws -> OnboardingAnswers? {
        latestAnswers(in: try onboardingEvents(projector: projector))
    }

    /// 投影版 Day 1。
    public static func dayOne(projector: Projector, timeZone: TimeZone = .current) throws -> String? {
        guard let first = try onboardingEvents(projector: projector).first,
              let date = Timestamp.parse(first.ts)
        else { return nil }
        return Timestamp.dayString(from: date, timeZone: timeZone)
    }

    private static func latestAnswers(in onboardingEvents: [LedgerEvent]) -> OnboardingAnswers? {
        for event in onboardingEvents.reversed() {
            let payload = SystemPayload(json: event.payload)
            if let value = payload.value, let answers = OnboardingAnswers(json: value) {
                return answers
            }
        }
        return nil
    }
}
