import Foundation
import MangoZKit

// MARK: - 用户模型（「她/他眼中的你」）

/// 用户模型卡一行（P5.8 §9.1）：active `facts(about: "self")` + 派生标签；
/// 置信度 / 有效期都由现有 `weight` / `origin` 推导，不加 schema 字段、不迁移。
public struct UserModelFactRow: Equatable, Sendable {
    public var factID: String
    public var statement: String
    public var topic: String?
    /// `user_said | inference | tool_output | 其它`
    public var origin: String
    public var weight: Double
    /// 来源事件 `source_seq`
    public var seq: Int64
    public var observedAt: String
    /// `MM-dd`（解析失败 nil）
    public var observedDay: String?
    /// `来源 · MM-dd seq N`（无日期时 `来源 · seq N`）
    public var sourceLabel: String
    /// `高 | 中 | 低`
    public var confidence: String
    /// `置信度 高` / `置信度 中` / `置信度 低`
    public var confidenceLabel: String
    /// `已降权 | 推断 · 待确认 | 长期有效 | 持续观察`
    public var validityLabel: String
    public var isInference: Bool
    public var isDemoted: Bool

    public init(
        factID: String, statement: String, topic: String? = nil, origin: String,
        weight: Double, seq: Int64, observedAt: String, observedDay: String? = nil,
        sourceLabel: String, confidence: String, confidenceLabel: String,
        validityLabel: String, isInference: Bool, isDemoted: Bool
    ) {
        self.factID = factID
        self.statement = statement
        self.topic = topic
        self.origin = origin
        self.weight = weight
        self.seq = seq
        self.observedAt = observedAt
        self.observedDay = observedDay
        self.sourceLabel = sourceLabel
        self.confidence = confidence
        self.confidenceLabel = confidenceLabel
        self.validityLabel = validityLabel
        self.isInference = isInference
        self.isDemoted = isDemoted
    }
}

/// 用户模型读模型（P5.8 §9.1）：`facts(about: "self")` active 行，按 `source_seq DESC, observed_at DESC, id ASC`。
public struct UserModelBoard: Equatable, Sendable {
    public static let defaultHeading = "她眼中的你"
    public static let subtitle = "核心层 · 带来源 / 置信度"
    public static let emptyNotice = "还没形成关于你的画像"
    public static let footer = "每条都带来源、置信度、有效期；改的是叙事投影，原始档案只追加。"

    /// 标题随自我设定的代词（默认「她」）：`她/他眼中的你`。
    public static func heading(pronoun: String = "她") -> String {
        "\(pronoun)眼中的你"
    }

    public var facts: [UserModelFactRow]

    public var isEmpty: Bool { facts.isEmpty }

    public init(facts: [UserModelFactRow] = []) {
        self.facts = facts
    }

    public static func build(
        projector: Projector,
        timeZone: TimeZone = .current
    ) throws -> UserModelBoard {
        let raw = try projector.facts(about: "self")
        let rows = raw.map { fact -> UserModelFactRow in
            let day = Timestamp.parse(fact.observedAt).map {
                format($0, pattern: "MM-dd", timeZone: timeZone)
            }
            let confidence = confidence(forWeight: fact.weight)
            return UserModelFactRow(
                factID: fact.id,
                statement: fact.statement,
                topic: fact.topic,
                origin: fact.origin,
                weight: fact.weight,
                seq: fact.sourceSeq,
                observedAt: fact.observedAt,
                observedDay: day,
                sourceLabel: sourceLabel(seq: fact.sourceSeq, observedAt: fact.observedAt, timeZone: timeZone),
                confidence: confidence,
                confidenceLabel: "置信度 \(confidence)",
                validityLabel: validityLabel(origin: fact.origin, weight: fact.weight),
                isInference: fact.origin == "inference",
                isDemoted: fact.weight < 0.5
            )
        }
        return UserModelBoard(facts: rows)
    }

    /// 置信度档位：`weight >= 0.9` 高、`>= 0.5` 中、否则低。
    public static func confidence(forWeight weight: Double) -> String {
        if weight >= 0.9 { return "高" }
        if weight >= 0.5 { return "中" }
        return "低"
    }

    public static func confidenceLabel(forWeight weight: Double) -> String {
        "置信度 \(confidence(forWeight: weight))"
    }

    /// 有效期标签：`weight < 0.5` → 已降权；`inference` → 推断 · 待确认；
    /// `user_said` 且高权重 → 长期有效；其它 → 持续观察。
    public static func validityLabel(origin: String, weight: Double) -> String {
        if weight < 0.5 { return "已降权" }
        if origin == "inference" { return "推断 · 待确认" }
        if origin == "user_said" && weight >= 0.9 { return "长期有效" }
        return "持续观察"
    }

    /// `来源 · MM-dd seq N`（日期解析失败时省略日期）。
    public static func sourceLabel(seq: Int64, observedAt: String, timeZone: TimeZone) -> String {
        if let date = Timestamp.parse(observedAt) {
            return "来源 · \(format(date, pattern: "MM-dd", timeZone: timeZone)) seq \(seq)"
        }
        return "来源 · seq \(seq)"
    }

    static func format(_ date: Date, pattern: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

// MARK: - 情景

/// 情景卡一行（P5.8 §9.1）：`MM-dd` + 标题 + `src seq from–to`（相等单个）+ 摘要。
public struct EpisodeRow: Equatable, Sendable {
    public var id: String
    /// `yyyy-MM-dd` 原文
    public var day: String
    /// `MM-dd`（`day` 不可解析时原样）
    public var dayLabel: String
    public var title: String
    public var body: String
    public var fromSeq: Int64
    public var toSeq: Int64
    /// `src seq 12–15` / `src seq 20`
    public var seqLabel: String
    public var createdSeq: Int64

    public init(
        id: String, day: String, dayLabel: String, title: String, body: String,
        fromSeq: Int64, toSeq: Int64, seqLabel: String, createdSeq: Int64
    ) {
        self.id = id
        self.day = day
        self.dayLabel = dayLabel
        self.title = title
        self.body = body
        self.fromSeq = fromSeq
        self.toSeq = toSeq
        self.seqLabel = seqLabel
        self.createdSeq = createdSeq
    }
}

/// 情景读模型（P5.8 §9.1）：`episodes` 表 active 行，按 `created_seq DESC, id ASC`；只读。
public struct EpisodesBoard: Equatable, Sendable {
    public static let heading = "情景记忆"
    public static let subtitle = "带时间 · 衰减快"
    public static let emptyNotice = "还没有情景摘要（夜间整理后出现）"
    public static let footer = "事件原样留在原始档案；这里只放带时间、地点、人物的回忆。"

    public var episodes: [EpisodeRow]

    public var isEmpty: Bool { episodes.isEmpty }

    public init(episodes: [EpisodeRow] = []) {
        self.episodes = episodes
    }

    public static func build(projector: Projector) throws -> EpisodesBoard {
        let rows = try projector.episodes().map { episode in
            EpisodeRow(
                id: episode.id,
                day: episode.day,
                dayLabel: dayLabel(episode.day),
                title: episode.title,
                body: episode.body,
                fromSeq: episode.fromSeq,
                toSeq: episode.toSeq,
                seqLabel: seqLabel(from: episode.fromSeq, to: episode.toSeq),
                createdSeq: episode.createdSeq
            )
        }
        return EpisodesBoard(episodes: rows)
    }

    /// `yyyy-MM-dd` → `MM-dd`（格式不符时原样返回）。
    public static func dayLabel(_ day: String) -> String {
        let trimmed = day.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 10 {
            let parts = trimmed.split(separator: "-")
            if parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].prefix(2).count == 2 {
                return "\(parts[1])-\(parts[2].prefix(2))"
            }
        }
        return trimmed
    }

    /// `src seq from–to`；`from == to` 时单个 seq。
    public static func seqLabel(from: Int64, to: Int64) -> String {
        from == to ? "src seq \(from)" : "src seq \(from)–\(to)"
    }
}

// MARK: - 程序

/// 程序卡（P5.8 §9.1）：`name` + `when_to_use` + 步骤（逐条）+ 来源 seq。
public struct ProcedureCard: Equatable, Sendable {
    public var id: String
    public var name: String
    public var whenToUse: String
    public var steps: [String]
    public var sourceSeq: Int64?
    /// `来源 seq N`（无来源 seq 时 nil）
    public var sourceLabel: String?
    public var updatedSeq: Int64

    public init(
        id: String, name: String, whenToUse: String, steps: [String],
        sourceSeq: Int64?, sourceLabel: String?, updatedSeq: Int64
    ) {
        self.id = id
        self.name = name
        self.whenToUse = whenToUse
        self.steps = steps
        self.sourceSeq = sourceSeq
        self.sourceLabel = sourceLabel
        self.updatedSeq = updatedSeq
    }
}

/// 程序读模型（P5.8 §9.1）：`procedures` 表 active 行，按 `updated_seq DESC, id ASC`；只读。
public struct ProceduresBoard: Equatable, Sendable {
    public static let heading = "程序记忆"
    public static let subtitle = "做事的方式 · 改前确认 · 可回滚"
    public static let emptyNotice = "还没有提炼出做事程序"
    public static let footer = "从反复成功的协作里提炼；自然语言改不动的习惯，才叫程序记忆。"

    public var procedures: [ProcedureCard]

    public var isEmpty: Bool { procedures.isEmpty }

    public init(procedures: [ProcedureCard] = []) {
        self.procedures = procedures
    }

    public static func build(projector: Projector) throws -> ProceduresBoard {
        let rows = try projector.procedures().map { procedure in
            ProcedureCard(
                id: procedure.id,
                name: procedure.name,
                whenToUse: procedure.whenToUse,
                steps: decodeSteps(procedure.stepsText),
                sourceSeq: procedure.sourceSeq,
                sourceLabel: procedure.sourceSeq.map { "来源 seq \($0)" },
                updatedSeq: procedure.updatedSeq
            )
        }
        return ProceduresBoard(procedures: rows)
    }

    /// `procedures.steps` 列：JSON 字符串数组；解析失败时按原样文本一条（空串 → 空）。
    public static func decodeSteps(_ text: String) -> [String] {
        if let data = text.data(using: .utf8),
           let json = try? JSONDecoder().decode(JSONValue.self, from: data) {
            if let items = json.arrayValue { return items.compactMap(\.stringValue) }
            if let single = json.stringValue { return single.isEmpty ? [] : [single] }
        }
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? [] : [raw]
    }
}

// MARK: - 原始档案概览

/// 「今天」顶部的档案概览（P5.8 §9.1）：账本卷数（`ledger-XXXX.jsonl`，`ticks.jsonl` 不计）/ 最后 seq / 路径。
public struct ArchiveOverview: Equatable, Sendable {
    public var volumeCount: Int
    public var lastSeq: Int64
    /// 数据根下 `ledger/` 的展示路径（家目录前缀缩写为 `~`）
    public var path: String

    public init(volumeCount: Int = 0, lastSeq: Int64 = 0, path: String = "~/.mangoz/ledger") {
        self.volumeCount = volumeCount
        self.lastSeq = lastSeq
        self.path = path
    }

    /// `账本 N 卷 · 最后 seq M · 路径 ~/.mangoz/ledger`
    public var line: String {
        "账本 \(volumeCount) 卷 · 最后 seq \(lastSeq) · 路径 \(path)"
    }

    public static func build(
        root: URL,
        lastSeq: Int64,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ArchiveOverview {
        let ledger = AppPaths.ledgerDirectory(root: root)
        let log = EventLog(directory: ledger, baseName: "ledger")
        let full = ledger.path
        let home = homeDirectory.path
        let display: String
        if full == home {
            display = "~"
        } else if full.hasPrefix(home + "/") {
            display = "~" + full.dropFirst(home.count)
        } else {
            display = full
        }
        return ArchiveOverview(volumeCount: log.volumeIndexes().count, lastSeq: lastSeq, path: display)
    }
}
