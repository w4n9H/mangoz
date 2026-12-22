import Foundation

/// 朋友圈时间线的一行（P5 §5.2）：关于某人的一条 active fact + 来源标签 + 可点开的 seq。
public struct PersonFactRow: Equatable, Sendable {
    public var factID: String
    public var statement: String
    public var topic: String?
    /// `user_said | inference | tool_output | 其它`
    public var origin: String
    /// `你说过 | 推断 | 查到 | 其它原样`（`inference` 不标「你说过」）
    public var originLabel: String
    public var isInference: Bool
    public var seq: Int64
    public var observedAt: String
    /// `MM-dd`（本地时区；解析失败 nil）
    public var observedDay: String?
    public var weight: Double
    /// `· 不吃辣（你说过 · seq 921 · 11-02）`
    public var line: String

    public init(
        factID: String, statement: String, topic: String? = nil, origin: String,
        originLabel: String, isInference: Bool, seq: Int64, observedAt: String,
        observedDay: String? = nil, weight: Double, line: String
    ) {
        self.factID = factID
        self.statement = statement
        self.topic = topic
        self.origin = origin
        self.originLabel = originLabel
        self.isInference = isInference
        self.seq = seq
        self.observedAt = observedAt
        self.observedDay = observedDay
        self.weight = weight
        self.line = line
    }
}

/// 人物卡（P5 §5.2）：首字圆标 / 名字 / rel / 私密 chip / N 条 / 时间线。
public struct PersonCard: Equatable, Sendable {
    public var id: String
    public var name: String
    /// 首字圆标
    public var initial: String
    public var rel: String?
    /// `normal | private`
    public var privacy: String
    public var isPrivate: Bool
    /// `私密` chip（`normal` 为 nil）
    public var privacyLabel: String?
    public var factCount: Int
    /// `N 条`
    public var factCountLabel: String
    public var timeline: [PersonFactRow]

    public init(
        id: String, name: String, initial: String, rel: String? = nil,
        privacy: String = "normal", isPrivate: Bool = false, privacyLabel: String? = nil,
        factCount: Int = 0, factCountLabel: String = "0 条", timeline: [PersonFactRow] = []
    ) {
        self.id = id
        self.name = name
        self.initial = initial
        self.rel = rel
        self.privacy = privacy
        self.isPrivate = isPrivate
        self.privacyLabel = privacyLabel
        self.factCount = factCount
        self.factCountLabel = factCountLabel
        self.timeline = timeline
    }
}

/// 已隐藏的人 / 宠物（恢复用；数据仍在投影里，不删）。`name` 取投影里的真名，查不到回退 id。
public struct HiddenPerson: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// 人际关系读模型（P5 §5.2；覆盖亲朋好友 / 同事 / 宠物等）：只读现有 `people` + `facts`，不建档、不扫通讯录、不替你跟人说话。
public struct PeopleBoard: Equatable, Sendable {
    /// 整个抽屉隐藏时的空态文案（`config.peopleHidden`）
    public static let hiddenNotice = "关系已隐藏"
    /// 某人没有任何事实时的空态文案
    public static let emptyFactsNotice = "只知道名字，你还没细说"

    /// 人物卡（按 `created_seq` 升序；`hiddenPeople` 内的人已滤掉、数据仍在）
    public var people: [PersonCard]
    /// `config.peopleHidden == true` → 整个抽屉空态
    public var hidden: Bool
    /// 被单个隐藏的人 / 宠物（按配置顺序；供叙事层 / 设置里显示名字并恢复）
    public var hiddenPeople: [HiddenPerson]

    public var isEmpty: Bool { people.isEmpty }

    public init(
        people: [PersonCard] = [], hidden: Bool = false,
        hiddenPeople: [HiddenPerson] = []
    ) {
        self.people = people
        self.hidden = hidden
        self.hiddenPeople = hiddenPeople
    }

    /// 从投影 + 配置建人际关系（只读，确定性）。
    public static func build(
        projector: Projector,
        config: LookbackConfig,
        timeZone: TimeZone = .current
    ) throws -> PeopleBoard {
        let allPeople = try projector.people()
        var namesByID: [String: String] = [:]
        for person in allPeople where namesByID[person.id] == nil {
            namesByID[person.id] = person.name
        }
        let hiddenList = config.hiddenPeople.map { id in
            HiddenPerson(id: id, name: namesByID[id] ?? id)
        }
        if config.peopleHidden {
            return PeopleBoard(people: [], hidden: true, hiddenPeople: hiddenList)
        }
        let hiddenIDs = Set(config.hiddenPeople)
        let people = allPeople.filter { !hiddenIDs.contains($0.id) }
        var cards: [PersonCard] = []
        for person in people {
            let facts = try projector.facts(about: person.id)
            let rows = facts.map { makeRow($0, timeZone: timeZone) }
            cards.append(makeCard(person: person, rows: rows))
        }
        return PeopleBoard(people: cards, hidden: false, hiddenPeople: hiddenList)
    }

    // MARK: - 卡片与行

    private static func makeCard(person: ProjectedPerson, rows: [PersonFactRow]) -> PersonCard {
        let rel = person.rel.flatMap { $0.isEmpty ? nil : $0 }
        let isPrivate = person.privacy == "private"
        return PersonCard(
            id: person.id,
            name: person.name,
            initial: person.name.first.map(String.init) ?? "?",
            rel: rel,
            privacy: person.privacy,
            isPrivate: isPrivate,
            privacyLabel: isPrivate ? "私密" : nil,
            factCount: rows.count,
            factCountLabel: "\(rows.count) 条",
            timeline: rows
        )
    }

    private static func makeRow(_ fact: ProjectedFact, timeZone: TimeZone) -> PersonFactRow {
        let label = originLabel(fact.origin)
        let day = Timestamp.parse(fact.observedAt).map { format($0, pattern: "MM-dd", timeZone: timeZone) }
        var parts = [label, "seq \(fact.sourceSeq)"]
        if let day { parts.append(day) }
        let line = "· \(fact.statement)（\(parts.joined(separator: " · "))）"
        return PersonFactRow(
            factID: fact.id,
            statement: fact.statement,
            topic: fact.topic,
            origin: fact.origin,
            originLabel: label,
            isInference: fact.origin == "inference",
            seq: fact.sourceSeq,
            observedAt: fact.observedAt,
            observedDay: day,
            weight: fact.weight,
            line: line
        )
    }

    /// 来源标签：`user_said` →「你说过」、`inference` →「推断」、`tool_output` →「查到」、其它原样。
    public static func originLabel(_ origin: String) -> String {
        switch origin {
        case "user_said": return "你说过"
        case "inference": return "推断"
        case "tool_output": return "查到"
        default: return origin
        }
    }

    private static func format(_ date: Date, pattern: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
