import Foundation

/// 夜间整理（P2 §8.5）：六步（取数 / 情景 / 提案 / 到期 / 抽检 + 收尾 / 落账），
/// 分步幂等：当天已有 `episode` / `growth(propose)` / `nightly(ok)` 不重复调模型。
/// 派生物一律先写账本事件再折投影；失败写 `nightly(failed)`，不自动重试（force 可重跑）。
public actor NightlyOrganizer {
    public struct RunOutcome: Equatable, Sendable {
        public enum Status: Equatable, Sendable {
            case notDue
            case alreadyDone
            case ok
            case failed(String)
        }

        public let day: String?
        public let status: Status
        public let payload: NightlyPayload?

        public init(day: String?, status: Status, payload: NightlyPayload? = nil) {
            self.day = day
            self.status = status
            self.payload = payload
        }
    }

    public static let maxEpisodes = 5
    public static let maxProposals = 3
    public static let maxAuditItems = 3
    public static let segmentWindow: TimeInterval = 2 * 3600
    public static let segmentMaxCount = 15

    private let writer: LedgerWriter
    private let reader: LedgerReader
    private let projector: Projector
    private let model: any ModelClient
    private let clock: Clock
    private let timeZone: TimeZone
    private let idGen: IDGen
    private let snapshots: SnapshotStore
    private let cacheDirectory: URL
    private let usageMeter: UsageMeter
    private var isRunning = false
    /// P2b：一次夜间运行开始时从投影读定的 nightly 路由，三次调用共用
    private var activeRoute: ModelRoute = ModelRoutes.defaults.nightly

    public init(
        root: URL,
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        model: any ModelClient,
        clock: Clock = SystemClock(),
        timeZone: TimeZone = .current,
        idGen: IDGen = IDGen(),
        snapshotStore: SnapshotStore? = nil,
        usageMeter: UsageMeter? = nil
    ) {
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.model = model
        self.clock = clock
        self.timeZone = timeZone
        self.idGen = idGen
        self.snapshots = snapshotStore ?? SnapshotStore(directory: AppPaths.snapshotsDirectory(root: root))
        self.cacheDirectory = AppPaths.cacheDirectory(root: root)
        self.usageMeter = usageMeter ?? UsageMeter(clock: clock, timeZone: timeZone)
    }

    // MARK: - 入口

    /// 自动路径：按 `NightlySchedule.dueDay` 判定；pending 秒内已失败 / 已完成 / 无业务事件 → 不动。
    public func runIfDue(now: Date? = nil) async -> RunOutcome {
        let instant = now ?? clock.now()
        let outcomes = await runAllDue(now: instant)
        return outcomes.last ?? RunOutcome(day: nil, status: .notDue)
    }

    /// 把窗口内所有漏掉的夜间日按旧 → 新各补跑一次（幂等；已有 ok / failed 的日跳过）。
    /// 供 App 关屏 / 退出几天后回来一次补齐；返回逐日结果。
    public func runAllDue(now: Date? = nil) async -> [RunOutcome] {
        let instant = now ?? clock.now()
        let days = NightlySchedule.dueDays(now: instant, projector: projector, timeZone: timeZone)
        var outcomes: [RunOutcome] = []
        for day in days {
            outcomes.append(await run(day: day, force: false))
        }
        return outcomes
    }

    /// 跑某一天：`force` 跳过 `nightly(failed)` 检查（手动重跑），仍尊重 `nightly(ok)`（幂等）。
    public func run(day: String, force: Bool = false) async -> RunOutcome {
        if isRunning { return RunOutcome(day: day, status: .alreadyDone) }
        isRunning = true
        defer { isRunning = false }
        activeRoute = ModelRoutes.load(projector: projector).nightly

        let nightlyOfDay: [ProjectedEvent]
        do {
            nightlyOfDay = try projector.events(type: .nightly).filter {
                NightlyPayload(json: $0.payload).day == day
            }
        } catch {
            return RunOutcome(day: day, status: .failed("\(error)"))
        }
        if nightlyOfDay.contains(where: { NightlyPayload(json: $0.payload).status == "ok" }) {
            return RunOutcome(day: day, status: .alreadyDone)
        }
        if !force && nightlyOfDay.contains(where: { NightlyPayload(json: $0.payload).status == "failed" }) {
            return RunOutcome(day: day, status: .alreadyDone)
        }

        guard let dayStart = Timestamp.startOfDay(day, timeZone: timeZone) else {
            return RunOutcome(day: day, status: .failed("日期不合法：\(day)"))
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(86_400)
        let dayEvents: [LedgerEvent]
        do {
            dayEvents = try projector.events(from: dayStart, to: dayEnd)
                .compactMap { $0.ledgerEvent() }
        } catch {
            return RunOutcome(day: day, status: .failed("\(error)"))
        }
        let business = dayEvents.filter { $0.type != .system && $0.type != .nightly }

        // 1. 取数：空日直接 ok（不调模型）
        if business.isEmpty {
            return await finish(NightlyPayload(day: day, status: "ok"))
        }

        // P10.1 预算闸（后台 / 非常驻）：超限先降便宜 Flash 档；已是 Flash 低档则今夜跳过，
        // 写一条 nightly(failed) 说明（force 可手动重跑），并记当日降级标记。
        let instant = clock.now()
        let usageConfig = UsageConfig.load(projector: projector)
        let budgetAction = UsageBudget.action(
            scene: .background,
            todayTokens: await usageMeter.todayTokens(),
            budget: usageConfig.effectiveBudget,
            current: activeRoute
        )
        switch budgetAction {
        case .allow:
            break
        case .degrade(let cheaper):
            activeRoute = cheaper
            try? await UsageDegradeMarker.markIfNeeded(
                writer: writer, projector: projector, now: instant, timeZone: timeZone
            )
        case .skip:
            try? await UsageDegradeMarker.markIfNeeded(
                writer: writer, projector: projector, now: instant, timeZone: timeZone
            )
            return await finish(NightlyPayload(
                day: day, status: "failed", error: "今天用量已到预算，夜间整理跳过"
            ))
        }

        let daySeqSet = Set(dayEvents.map(\.seq))
        var usage = NightlyUsage()
        var audit = NightlyAudit()
        var proposalsWritten = 0
        var episodesWritten = 0
        var due: [String] = []
        let now = clock.now()

        do {
            // 2. 压情景（当天已有 episode → 跳过模型）
            let existingEpisodes = business.filter { $0.type == .episode }
            let episodes: [EpisodeDraft]
            if existingEpisodes.isEmpty {
                let result = try await requestEpisodes(business: business, daySeqSet: daySeqSet)
                addUsage(result.usage, to: &usage)
                episodes = result.episodes
                for draft in episodes {
                    let event = try await writer.appendEpisode(
                        id: idGen.entityID(prefix: "ep_"), day: day,
                        title: draft.title, body: draft.body,
                        fromSeq: draft.fromSeq, toSeq: draft.toSeq
                    )
                    try projector.apply(event)
                }
                episodesWritten = episodes.count
            } else {
                episodes = existingEpisodes.map { event in
                    let payload = EpisodePayload(json: event.payload)
                    return EpisodeDraft(
                        title: payload.title, body: payload.body,
                        fromSeq: payload.fromSeq, toSeq: payload.toSeq
                    )
                }
                episodesWritten = existingEpisodes.count
            }

            // 3. 拟提案（冻结 / 当天已有 growth(propose) → 跳过）
            let existingProposals = business.filter {
                $0.type == .growth && GrowthPayload(json: $0.payload).op == "propose"
            }
            let capabilities = CapabilityProfile(
                stage: (try? projector.evalProfile()) ?? .steady
            )
            if !existingProposals.isEmpty {
                proposalsWritten = existingProposals.count
            } else if !((try? RevisionState.isFrozen(projector: projector)) ?? false),
                      capabilities.nightlyProposals {
                let result = try await requestProposals(
                    business: business, episodes: episodes, daySeqSet: daySeqSet,
                    events: dayEvents
                )
                addUsage(result.usage, to: &usage)
                let accepted = Array(result.proposals.prefix(Self.maxProposals))
                for proposal in accepted {
                    let event = try await writer.appendGrowth(
                        op: "propose", tool: proposal.tool,
                        proposalID: idGen.entityID(prefix: "gp_"),
                        args: proposal.args, evidence: proposal.evidence,
                        source: .nightly
                    )
                    try projector.apply(event)
                }
                proposalsWritten = accepted.count
            }

            // 4. 到期扫描（expire_at < now → prospect(expire)；余下 due_at ≤ 当天 24:00 进 due）
            let openRows = try projector.readLocked { box in
                try box.rows("SELECT id, expire_at, due_at FROM prospects WHERE status = 'open' ORDER BY id;")
            }
            var expiredIDs = Set<String>()
            for row in openRows {
                guard let id = row[0].stringValue else { continue }
                guard let expireText = row[1].stringValue, !expireText.isEmpty,
                      let expireDate = Timestamp.parse(expireText), expireDate < now else { continue }
                let event = try await writer.appendProspect(op: "expire", id: id, source: .nightly)
                try projector.apply(event)
                expiredIDs.insert(id)
            }
            var duePairs: [(Date, String)] = []
            for row in openRows {
                guard let id = row[0].stringValue, !expiredIDs.contains(id) else { continue }
                guard let dueText = row[2].stringValue, !dueText.isEmpty,
                      let dueDate = Timestamp.parse(dueText), dueDate <= dayEnd else { continue }
                duePairs.append((dueDate, id))
            }
            duePairs.sort { lhs, rhs in
                lhs.0 != rhs.0 ? lhs.0 < rhs.0 : lhs.1 < rhs.1
            }
            due = duePairs.map(\.1)

            // 5. 抽检 + 收尾（当天 assistant_message 前 3 条）
            let assistantEvents = Array(business.filter { $0.type == .assistantMessage }.prefix(Self.maxAuditItems))
            var gradable: [AuditItem] = []
            for event in assistantEvents {
                let payload = AssistantMessagePayload(json: event.payload)
                guard !payload.ctxHash.isEmpty,
                      let document = try? snapshots.read(hash: payload.ctxHash) else {
                    audit.snapshotMissing += 1
                    continue
                }
                gradable.append(AuditItem(
                    seq: event.seq,
                    recallSeqs: Self.recallSeqs(in: document),
                    reply: payload.text
                ))
            }
            audit.checked = assistantEvents.count
            if !gradable.isEmpty {
                let result = try await requestAudit(items: gradable)
                addUsage(result.usage, to: &usage)
                let graded = result.items
                audit.unsupported = graded.reduce(0) { $0 + $1.unsupported }
                audit.citationsWrong = graded.filter { !$0.citationsOK }.count
            }
            try SQLiteRecallIndex(projector: projector).optimize()
            try? Self.clearCache(directory: cacheDirectory)

            // 6. 落账
            let payload = NightlyPayload(
                day: day, status: "ok", proposals: proposalsWritten, episodes: episodesWritten,
                usage: usage, audit: audit, due: due
            )
            return await finish(payload)
        } catch {
            let reason: String
            if let modelError = error as? ModelClientError {
                reason = modelError.shortReason
            } else if let nightlyError = error as? NightlyError {
                reason = nightlyError.description
            } else {
                reason = "\(error)"
            }
            let payload = NightlyPayload(
                day: day, status: "failed", proposals: proposalsWritten, episodes: episodesWritten,
                usage: usage, audit: audit, due: [], error: reason
            )
            let outcome = await finish(payload)
            if case .ok = outcome.status {
                return RunOutcome(day: day, status: .failed(reason), payload: payload)
            }
            return outcome
        }
    }

    // MARK: - 模型请求

    private struct EpisodeDraft {
        let title: String
        let body: String
        let fromSeq: Int64
        let toSeq: Int64
    }

    private struct ProposalDraft {
        let tool: String
        let args: JSONValue
        let evidence: [Int64]
    }

    private struct AuditItem {
        let seq: Int64
        let recallSeqs: [Int64]
        let reply: String
    }

    private struct AuditGrade {
        let unsupported: Int
        let citationsOK: Bool
    }

    private static let allowedTools: Set<String> = [
        "user_model_propose", "style_note", "procedural_learn", "relationship_propose", "prospective_add",
    ]
    private static let systemPrompt = "你是 MangoZ 的夜间整理器。只输出严格 JSON，不要输出解释或代码块之外的多余文字。"

    private func request(_ userPrompt: String) -> ModelRequest {
        ModelRequest(
            model: activeRoute.model,
            messages: [
                ChatMessage(role: "system", content: Self.systemPrompt),
                ChatMessage(role: "user", content: userPrompt),
            ],
            stream: false,
            thinking: activeRoute.thinking,
            sampling: MiniMaxClient.defaultSampling
        )
    }

    private func requestEpisodes(
        business: [LedgerEvent], daySeqSet: Set<Int64>
    ) async throws -> (episodes: [EpisodeDraft], usage: TokenUsage) {
        let messages = business.filter { $0.type == .userMessage || $0.type == .assistantMessage }
        let segments = Self.segment(messages)
        var lines: [String] = []
        for (index, segment) in segments.enumerated() {
            lines.append("段 \(index + 1):")
            for event in segment {
                let text: String
                if event.type == .userMessage {
                    text = UserMessagePayload(json: event.payload).text
                } else {
                    text = AssistantMessagePayload(json: event.payload).text
                }
                let role = event.type == .userMessage ? "user" : "assistant"
                lines.append("[seq \(event.seq)] \(role): \(text)")
            }
        }
        let prompt = """
        【任务：压情景】
        把下面这一天按时间段压成 1–5 条情景摘要（同一段内不超过 2 小时 / 15 条）。
        输出严格 JSON：{"episodes":[{"title":"…","body":"…","from_seq":N,"to_seq":M}]}
        from_seq / to_seq 必须落在当天账本 seq（\(daySeqSet.sorted().map(String.init).joined(separator: ","))）内且 from_seq ≤ to_seq。

        \(lines.joined(separator: "\n"))
        """
        let response = try await model.complete(request(prompt))
        guard let object = Self.decodeJSONObject(from: response.text),
              let array = object["episodes"]?.arrayValue else {
            throw NightlyError.invalidModelOutput("情景 JSON 不合法")
        }
        var drafts: [EpisodeDraft] = []
        for item in array {
            guard let from = item.optionalInt64("from_seq"), let to = item.optionalInt64("to_seq"),
                  daySeqSet.contains(from), daySeqSet.contains(to), from <= to else { continue }
            drafts.append(EpisodeDraft(
                title: item.string("title"), body: item.string("body"), fromSeq: from, toSeq: to
            ))
            if drafts.count == Self.maxEpisodes { break }
        }
        guard !drafts.isEmpty else {
            throw NightlyError.invalidModelOutput("情景 0 条")
        }
        return (drafts, response.usage)
    }

    private func requestProposals(
        business: [LedgerEvent], episodes: [EpisodeDraft], daySeqSet: Set<Int64>,
        events: [LedgerEvent]
    ) async throws -> (proposals: [ProposalDraft], usage: TokenUsage) {
        let episodeLines = episodes.map { "- \($0.title)：\($0.body)（seq \($0.fromSeq)–\($0.toSeq)）" }
            .joined(separator: "\n")
        let facts = try projector.readLocked { box in
            try box.rows("""
                SELECT COALESCE(topic, ''), statement FROM facts
                WHERE status = 'active' AND about = 'self'
                ORDER BY weight DESC, source_seq DESC, id ASC LIMIT 20;
                """)
        }
        let factLines = facts.compactMap { row -> String? in
            guard let statement = row[1].stringValue else { return nil }
            let topic = row[0].stringValue ?? ""
            return topic.isEmpty ? "- \(statement)" : "- \(topic)：\(statement)"
        }
        let dialogue = business
            .filter { $0.type == .userMessage || $0.type == .assistantMessage }
            .map { event -> String in
                let text = event.type == .userMessage
                    ? UserMessagePayload(json: event.payload).text
                    : AssistantMessagePayload(json: event.payload).text
                let role = event.type == .userMessage ? "user" : "assistant"
                return "[seq \(event.seq)] \(role): \(text)"
            }
            .joined(separator: "\n")
        let prompt = """
        【任务：拟提案】
        根据今天的情景摘要与现有用户画像，提出最多 3 条修订提案（只提案，不生效）。没有把握就少提或不提。
        只能从这些工具里选：user_model_propose / style_note / procedural_learn / relationship_propose / prospective_add。
        args 形状：user_model_propose {topic, statement}；style_note {trait, note}；procedural_learn {name, when_to_use, steps:[…]}；relationship_propose {name, rel, privacy?}；prospective_add {kind, title, due_at, expire_at?}。
        选择口径：多步骤流程 / 做法 → procedural_learn；语气、长短、用词等个人偏好 → style_note；具体的人或宠物 → relationship_propose；自己的情况 → user_model_propose；承诺 / 待办 → prospective_add。
        Output JSON: {"proposals":[{"tool":"…","args":{…},"evidence":[seq]}]}
        evidence 必须非空且每个 seq 都在当天账本 seq（\(daySeqSet.sorted().map(String.init).joined(separator: ","))）里。

        【今天的情景】
        \(episodeLines.isEmpty ? "（无）" : episodeLines)

        【现有画像】
        \(factLines.isEmpty ? "（暂无）" : factLines.joined(separator: "\n"))

        【今天的对话】
        \(dialogue)
        """
        let response = try await model.complete(request(prompt))
        guard let object = Self.decodeJSONObject(from: response.text),
              let array = object["proposals"]?.arrayValue else {
            throw NightlyError.invalidModelOutput("提案 JSON 不合法")
        }
        var drafts: [ProposalDraft] = []
        for item in array {
            let tool = item.string("tool")
            guard Self.allowedTools.contains(tool) else { continue }
            guard let args = item["args"]?.objectValue, !args.isEmpty else { continue }
            let evidence = (item["evidence"]?.arrayValue ?? []).compactMap(\.intValue)
            guard !evidence.isEmpty, evidence.allSatisfy({ daySeqSet.contains($0) }) else { continue }
            // P6.4：过统一证据门（孤儿 / 自己话 / 非法 conf / origin / 非 7 工具等一律丢弃）
            guard GrowthGate.validateProposal(
                tool: tool, args: .object(args), evidence: evidence, events: events
            ) == nil else { continue }
            drafts.append(ProposalDraft(tool: tool, args: .object(args), evidence: evidence))
        }
        return (drafts, response.usage)
    }

    private func requestAudit(items: [AuditItem]) async throws -> (items: [AuditGrade], usage: TokenUsage) {
        let blocks = items.map { item in
            "- seq \(item.seq)：上下文召回 seq [\(item.recallSeqs.map(String.init).joined(separator: ","))]；回复原文：\(item.reply)"
        }
        let prompt = """
        【任务：抽检】
        逐条判断回复里有没有「无来源断言」以及引用是否对得上；unsupported 是无来源断言条数，citations_ok 是引用是否一致（true/false）。
        Output JSON: {"items":[{"seq":N,"unsupported":0,"citations_ok":true}]}
        只评这些 seq：\(items.map(\.seq).map(String.init).joined(separator: ","))

        \(blocks.joined(separator: "\n"))
        """
        let response = try await model.complete(request(prompt))
        guard let object = Self.decodeJSONObject(from: response.text),
              let array = object["items"]?.arrayValue else {
            throw NightlyError.invalidModelOutput("抽检 JSON 不合法")
        }
        let wanted = Set(items.map(\.seq))
        var grades: [AuditGrade] = []
        for item in array {
            guard let seq = item.optionalInt64("seq"), wanted.contains(seq) else { continue }
            grades.append(AuditGrade(
                unsupported: max(0, item.int("unsupported")),
                citationsOK: item.bool("citations_ok", default: true)
            ))
        }
        return (grades, response.usage)
    }

    // MARK: - 收尾 / 工具

    private func finish(_ payload: NightlyPayload) async -> RunOutcome {
        // P10.1：把本次入账的 token 记进共享用量计（与落账 `nightly.usage` 同口径）
        if payload.usage.prompt > 0 || payload.usage.completion > 0 {
            await usageMeter.recordTokens(TokenUsage(
                prompt: payload.usage.prompt, completion: payload.usage.completion
            ))
        }
        do {
            // P6.4：每天夜间顺带扫一次 7 天过期提案（冻结时也扫，过期与冻结无关）
            if payload.status == "ok" {
                await sweepExpiredProposals(now: clock.now())
            }
            let event = try await writer.appendNightly(payload)
            try projector.apply(event)
            if payload.status == "ok" {
                return RunOutcome(day: payload.day, status: .ok, payload: payload)
            }
            return RunOutcome(day: payload.day, status: .failed(payload.error ?? "failed"), payload: payload)
        } catch {
            return RunOutcome(day: payload.day, status: .failed("\(error)"), payload: payload)
        }
    }

    /// P6.4：`proposed` 且超过 7 天的提案补写 `growth(reject, reason:"expired", source:.system)`；幂等。
    private func sweepExpiredProposals(now: Date) async {
        guard let proposals = try? projector.growthProposals() else { return }
        let seqs = proposals.filter { $0.status == "proposed" }.map(\.createdSeq)
        var createdEventTs: [Int64: Date] = [:]
        if !seqs.isEmpty, let subset = try? projector.events(seqs: seqs) {
            for (seq, event) in subset {
                guard event.type == EventType.growth.rawValue,
                      GrowthPayload(json: event.payload).op == "propose",
                      let ts = Timestamp.parse(event.ts)
                else { continue }
                createdEventTs[seq] = ts
            }
        }
        let ids = RevisionSweep.expiredIDs(
            proposals: proposals, createdEventTs: createdEventTs, now: now
        )
        for id in ids {
            guard let proposal = proposals.first(where: { $0.id == id }),
                  proposal.status == "proposed" else { continue }
            if let event = try? await writer.appendGrowth(
                op: "reject", tool: proposal.tool, proposalID: proposal.id,
                args: proposal.args, evidence: proposal.evidence,
                reason: "expired", source: .system
            ) {
                try? projector.apply(event)
            }
        }
    }

    private func addUsage(_ delta: TokenUsage, to usage: inout NightlyUsage) {
        usage.prompt += delta.prompt
        usage.completion += delta.completion
        usage.calls += 1
    }

    /// 切段：同一段内首条与末条时间差 ≤ 2 小时，且 ≤ 15 条。
    static func segment(_ events: [LedgerEvent]) -> [[LedgerEvent]] {
        var segments: [[LedgerEvent]] = []
        for event in events {
            guard var current = segments.popLast() else {
                segments.append([event])
                continue
            }
            let first = current[0]
            let withinWindow: Bool
            if let start = Timestamp.parse(first.ts), let next = Timestamp.parse(event.ts) {
                withinWindow = next.timeIntervalSince(start) <= segmentWindow
            } else {
                withinWindow = true
            }
            if withinWindow && current.count < segmentMaxCount {
                current.append(event)
                segments.append(current)
            } else {
                segments.append(current)
                segments.append([event])
            }
        }
        return segments
    }

    static func decodeJSONObject(from text: String) -> JSONValue? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}") {
            trimmed = String(trimmed[start...end])
        }
        guard let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// 从快照的当前 user 消息里解析 `【想起的事】` 的 seq 列表（每行 `- [seq N · …]`）。
    static func recallSeqs(in document: SnapshotDocument) -> [Int64] {
        for message in document.messages.reversed() where message.role == "user" {
            guard let range = message.content.range(of: ContextAssembler.recallHeader) else { continue }
            var tail = String(message.content[range.upperBound...])
            if let end = tail.range(of: "\n\n【用户说】") {
                tail = String(tail[..<end.lowerBound])
            }
            var seqs: [Int64] = []
            for line in tail.components(separatedBy: "\n") where line.hasPrefix("- [seq ") {
                let rest = line.dropFirst("- [seq ".count)
                let digits = rest.prefix { $0.isNumber }
                if let value = Int64(digits) { seqs.append(value) }
            }
            return seqs
        }
        return []
    }

    static func clearCache(directory: URL) throws {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names {
            try? fm.removeItem(at: directory.appending(path: name))
        }
    }
}

public enum NightlyError: Error, Equatable, CustomStringConvertible {
    case invalidModelOutput(String)

    public var description: String {
        switch self {
        case .invalidModelOutput(let message): return "夜间输出不合法：\(message)"
        }
    }
}
