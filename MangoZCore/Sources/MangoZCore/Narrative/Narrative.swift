import Foundation

/// 画像读模型（P2 §8.2）：每轮从投影现读现拼 `# 当前画像`（四节固定顺序 + 空态 + 上限 + 截断）。
/// 只读，不写缓存、不写库；空画像 / 截断都有固定文案。
public struct Narrative: Sendable {
    public struct Limits: Sendable {
        public var facts: Int
        public var prospects: Int
        public var people: Int
        public var procedures: Int
        public var tokenBudget: Int

        public init(facts: Int = 20, prospects: Int = 5, people: Int = 10, procedures: Int = 10, tokenBudget: Int = 2000) {
            self.facts = facts
            self.prospects = prospects
            self.people = people
            self.procedures = procedures
            self.tokenBudget = tokenBudget
        }
    }

    public static let defaultLimits = Limits()
    public static let emptySection = "（暂无）"
    public static let truncatedMarker = "（画像过长，已截断）"

    private let projector: Projector

    public init(projector: Projector) {
        self.projector = projector
    }

    /// 当前画像全文（含 `# 当前画像` 头；超预算从末尾逐条丢并追加截断标记）。
    public func profile(limits: Limits = Narrative.defaultLimits) throws -> String {
        let facts = try activeFacts(limit: limits.facts)
        let prospects = try openProspects(limit: limits.prospects)
        let people = try people(limit: limits.people)
        let procedures = try procedures(limit: limits.procedures)
        let onboarding = try projector.onboardingAnswers()

        let factLines = facts.map(Self.renderFact)
        let prospectLines = prospects.map(Self.renderProspect)
        let peopleLines = people.map(Self.renderPerson)
        let procedureLines = procedures.map(Self.renderProcedure)

        var sections: [(title: String, lines: [String])] = []
        if let selfProfile = SelfProfileConfig.configured(projector: projector) {
            sections.append(("关于我自己", Self.renderSelf(selfProfile)))
        }
        if let onboarding {
            sections.append(("关系初始", Self.renderRelationInitial(onboarding)))
        }
        sections += [
            ("关于你", factLines),
            ("挂着的承诺", prospectLines),
            ("人物", peopleLines),
            ("程序", procedureLines),
        ]
        var text = Self.render(sections)
        guard Self.estimateTokens(text) > limits.tokenBudget else { return text }

        // 从末尾逐条丢（程序 → 人物 → 挂着的承诺 → 关于你），保留截断标记后 ≤ 预算
        while Self.estimateTokens(text + "\n" + Self.truncatedMarker) > limits.tokenBudget {
            guard let index = sections.lastIndex(where: { !$0.lines.isEmpty }) else { break }
            sections[index].lines.removeLast()
            text = Self.render(sections)
        }
        return text + "\n" + Self.truncatedMarker
    }

    // MARK: - 内部（读投影）

    struct FactLine {
        let id: String
        let topic: String?
        let statement: String
        let origin: String
        let weight: Double
        let sourceSeq: Int64
        let observedAt: String
    }

    struct ProspectLine {
        let id: String
        let kind: String
        let title: String
        let dueAt: String?
        let sourceSeq: Int64
    }

    struct PersonLine {
        let id: String
        let name: String
        let rel: String?
    }

    struct ProcedureLine {
        let id: String
        let name: String
        let whenToUse: String?
    }

    private func activeFacts(limit: Int) throws -> [FactLine] {
        guard limit > 0 else { return [] }
        return try projector.readLocked { box in
            try box.rows("""
                SELECT id, topic, statement, origin, weight, source_seq, observed_at
                FROM facts WHERE status = 'active' AND about = 'self'
                ORDER BY weight DESC, source_seq DESC, id ASC LIMIT ?;
                """, [.int(Int64(limit))]).compactMap { row in
                guard let id = row[0].stringValue, let statement = row[2].stringValue,
                      let origin = row[3].stringValue, let weight = row[4].doubleValue,
                      let sourceSeq = row[5].intValue, let observedAt = row[6].stringValue else { return nil }
                return FactLine(
                    id: id, topic: row[1].stringValue, statement: statement,
                    origin: origin, weight: weight, sourceSeq: sourceSeq, observedAt: observedAt
                )
            }
        }
    }

    private func openProspects(limit: Int) throws -> [ProspectLine] {
        guard limit > 0 else { return [] }
        return try projector.readLocked { box in
            try box.rows("""
                SELECT id, kind, title, due_at, source_seq
                FROM prospects WHERE status = 'open'
                ORDER BY (due_at IS NULL) ASC, due_at ASC, created_seq ASC LIMIT ?;
                """, [.int(Int64(limit))]).compactMap { row in
                guard let id = row[0].stringValue, let kind = row[1].stringValue,
                      let title = row[2].stringValue, let sourceSeq = row[4].intValue else { return nil }
                return ProspectLine(id: id, kind: kind, title: title, dueAt: row[3].stringValue, sourceSeq: sourceSeq)
            }
        }
    }

    private func people(limit: Int) throws -> [PersonLine] {
        guard limit > 0 else { return [] }
        return try projector.readLocked { box in
            try box.rows(
                "SELECT id, name, rel FROM people ORDER BY created_seq ASC LIMIT ?;",
                [.int(Int64(limit))]
            ).compactMap { row in
                guard let id = row[0].stringValue, let name = row[1].stringValue else { return nil }
                return PersonLine(id: id, name: name, rel: row[2].stringValue)
            }
        }
    }

    private func procedures(limit: Int) throws -> [ProcedureLine] {
        guard limit > 0 else { return [] }
        return try projector.readLocked { box in
            try box.rows("""
                SELECT id, name, when_to_use FROM procedures WHERE status = 'active'
                ORDER BY name ASC LIMIT ?;
                """, [.int(Int64(limit))]).compactMap { row in
                guard let id = row[0].stringValue, let name = row[1].stringValue else { return nil }
                return ProcedureLine(id: id, name: name, whenToUse: row[2].stringValue)
            }
        }
    }

    // MARK: - 渲染

    /// 自我设定（设置层「成长与人格 · 自我设定」）：性别 → 代词、主要性格、补充性格。
    /// 只在用户显式保存过 `meta.self` 时渲染，未配置时画像与旧版逐字一致。
    static func renderSelf(_ profile: SelfProfileConfig) -> [String] {
        var lines: [String] = []
        let pronoun = profile.pronoun
        var genderLine = "- 性别：\(profile.gender.title) · 代词：\(pronoun)"
        if pronoun != "她" {
            genderLine += "（前文里的「她」一律读作「\(pronoun)」）"
        }
        lines.append(genderLine)
        if !profile.traits.isEmpty {
            lines.append("- 主要性格：\(profile.traits.joined(separator: "、"))")
        }
        if !profile.customTraits.isEmpty {
            lines.append("- 补充性格：\(profile.customTraits.joined(separator: "、"))")
        }
        return lines
    }

    /// 关系初始（P6 §4.4 / 7 题版）：文本跳过 / 空不渲染；选项、静默时段与主动程度总是渲染实际生效值。
    /// 旧字段 `avoid` / `ritual` 仅兼容解码，不再渲染。
    static func renderRelationInitial(_ answers: OnboardingAnswers) -> [String] {
        let skipped = Set(answers.skipped)
        var lines: [String] = []
        if let name = answers.name, !skipped.contains("name") {
            lines.append("- 称呼：\(name)")
        }
        if let focus = answers.focus, !skipped.contains("focus") {
            lines.append("- 在忙：\(focus)")
        }
        lines.append("- 沟通风格：\(answers.replyStyle.label)")
        lines.append("- 回答长度：\(answers.answerLength.label)")
        lines.append("- 存在感：\(answers.presence.label)")
        lines.append("- 静默时段：\(answers.quietStart)–\(answers.quietEnd)")
        lines.append("- 主动程度：\(answers.proactive.label)（每天最多 \(answers.proactive.dailyProactiveLimit) 次主动开口）")
        return lines
    }

    static func renderFact(_ fact: FactLine) -> String {
        let body = (fact.topic?.isEmpty == false) ? "\(fact.topic!)：\(fact.statement)" : fact.statement
        let day = String(fact.observedAt.prefix(10))
        var line = "- \(body)（\(fact.origin) · seq \(fact.sourceSeq) · \(day)）"
        if fact.origin == "inference" { line += " · 推断" }
        return line
    }

    static func renderProspect(_ prospect: ProspectLine) -> String {
        let due = prospect.dueAt.map { "[due \(String($0.prefix(10)))] " } ?? ""
        return "- \(due)\(prospect.title)（\(prospect.kind) · seq \(prospect.sourceSeq)）"
    }

    static func renderPerson(_ person: PersonLine) -> String {
        if let rel = person.rel, !rel.isEmpty { return "- \(person.name)（\(rel)）" }
        return "- \(person.name)"
    }

    static func renderProcedure(_ procedure: ProcedureLine) -> String {
        if let when = procedure.whenToUse, !when.isEmpty { return "- \(procedure.name)：\(when)" }
        return "- \(procedure.name)"
    }

    static func render(_ sections: [(title: String, lines: [String])]) -> String {
        var out = "# 当前画像"
        for section in sections {
            out += "\n## \(section.title)"
            if section.lines.isEmpty {
                out += "\n\(emptySection)"
            } else {
                for line in section.lines { out += "\n\(line)" }
            }
        }
        return out
    }

    /// 与 `ContextAssembler.estimateTokens` 同一口径：ceil(chars / 4)。
    static func estimateTokens(_ text: String) -> Int {
        (text.count + 3) / 4
    }
}
