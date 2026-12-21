import Foundation

/// 主动程度（onboarding 第 6 题）：安静 1 / 适度 3 / 积极 5 次/天（P6 Q13 已拍板）。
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
}

/// L2 关系初始答案（6 题）。canonical JSON：键排序、无多余空格、可选字段缺省不写键。
/// 构造即校验：去首尾空白 / 空串视为 nil / 超长截断 / 非法静默时段回落默认 / 未知 skipped token 丢弃。
public struct OnboardingAnswers: Equatable, Sendable, Codable {
    public typealias Proactive = OnboardingProactive

    public static let defaultQuietStart = "23:30"
    public static let defaultQuietEnd = "08:00"
    public static let maxNameLength = 40
    public static let maxFocusLength = 200
    public static let maxAvoidLength = 200
    public static let maxRitualLength = 120
    /// skipped 合法 token（7 个字段名；静默题跳过记 quiet_start + quiet_end）。
    public static let allSkipFields: [String] = [
        "avoid", "focus", "name", "proactive", "quiet_end", "quiet_start", "ritual",
    ]

    public var name: String?
    public var focus: String?
    public var avoid: String?
    /// `HH:mm`，默认 `23:30`
    public var quietStart: String
    /// `HH:mm`，默认 `08:00`
    public var quietEnd: String
    public var ritual: String?
    public var proactive: Proactive
    /// 跳过的答案字段名（去重、字典序）
    public var skipped: [String]

    public init(
        name: String? = nil,
        focus: String? = nil,
        avoid: String? = nil,
        quietStart: String = OnboardingAnswers.defaultQuietStart,
        quietEnd: String = OnboardingAnswers.defaultQuietEnd,
        ritual: String? = nil,
        proactive: Proactive = .balanced,
        skipped: [String] = []
    ) {
        self.name = Self.cleanText(name, maxLength: Self.maxNameLength)
        self.focus = Self.cleanText(focus, maxLength: Self.maxFocusLength)
        self.avoid = Self.cleanText(avoid, maxLength: Self.maxAvoidLength)
        if let start = RelationPreferences.parseMinuteOfDay(quietStart),
           let end = RelationPreferences.parseMinuteOfDay(quietEnd),
           start != end {
            self.quietStart = RelationPreferences.formatMinute(start)
            self.quietEnd = RelationPreferences.formatMinute(end)
        } else {
            self.quietStart = Self.defaultQuietStart
            self.quietEnd = Self.defaultQuietEnd
        }
        self.ritual = Self.cleanText(ritual, maxLength: Self.maxRitualMaxLength)
        self.proactive = proactive
        self.skipped = Self.normalizeSkipped(skipped)
    }

    private static let maxRitualMaxLength = maxRitualLength

    /// 全跳过：所有可选字段 nil / 静默与主动为默认，skipped 含全部 7 个字段名。
    public static func allSkipped() -> OnboardingAnswers {
        OnboardingAnswers(skipped: allSkipFields)
    }

    // MARK: - Codable / canonical JSON

    private enum CodingKeys: String, CodingKey {
        case name, focus, avoid
        case quietStart = "quiet_start"
        case quietEnd = "quiet_end"
        case ritual, proactive, skipped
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
        let skipped = try c.decodeIfPresent([String].self, forKey: .skipped) ?? []
        self.init(
            name: name, focus: focus, avoid: avoid,
            quietStart: quietStart, quietEnd: quietEnd, ritual: ritual,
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
        let skipped = object["skipped"]?.arrayValue?.compactMap(\.stringValue) ?? []
        self.init(
            name: object["name"]?.stringValue,
            focus: object["focus"]?.stringValue,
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
            } else if allSkipFields.contains(token) {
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
    }

    /// 题 ID（name / focus / avoid / quiet / ritual / proactive）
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

    public static let questions: [OnboardingQuestion] = [
        OnboardingQuestion(
            id: "name", title: "怎么称呼你？", hint: "叫你名字，还是随便一点",
            kind: .singleLine(maxLength: OnboardingAnswers.maxNameLength), skipFields: ["name"]
        ),
        OnboardingQuestion(
            id: "focus", title: "你现在主要在忙什么？", hint: "帮她把 code / data / life 的召回域分开",
            kind: .singleLine(maxLength: OnboardingAnswers.maxFocusLength), skipFields: ["focus"]
        ),
        OnboardingQuestion(
            id: "avoid", title: "哪些话题别碰？", hint: "记为边界；她不会在别处提",
            kind: .singleLine(maxLength: OnboardingAnswers.maxAvoidLength), skipFields: ["avoid"]
        ),
        OnboardingQuestion(
            id: "quiet", title: "什么时段别找你？", hint: "默认 23:30–08:00，和唤醒表是同一份设置",
            kind: .timeRange, skipFields: ["quiet_start", "quiet_end"]
        ),
        OnboardingQuestion(
            id: "ritual", title: "我们的第一个仪式？", hint: "比如每周一早上的一句问候、睡前一句话——跳过也行",
            kind: .singleLine(maxLength: OnboardingAnswers.maxRitualLength), skipFields: ["ritual"]
        ),
        OnboardingQuestion(
            id: "proactive", title: "你希望我多主动？", hint: "安静 / 适度 / 积极——直接决定每天主动预算",
            kind: .proactiveChoice, skipFields: ["proactive"]
        ),
    ]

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
        for event in onboardingEvents(in: events).reversed() {
            let payload = SystemPayload(json: event.payload)
            if let value = payload.value, let answers = OnboardingAnswers(json: value) {
                return answers
            }
        }
        return nil
    }

    /// 第一条 onboarding 事件的本地日期 `yyyy-MM-dd`（Day 1）。
    public static func dayOne(events: [LedgerEvent], timeZone: TimeZone = .current) -> String? {
        guard let first = onboardingEvents(in: events).first,
              let date = Timestamp.parse(first.ts)
        else { return nil }
        return Timestamp.dayString(from: date, timeZone: timeZone)
    }
}
