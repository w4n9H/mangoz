import Foundation

/// 周跑记分卡结果（P7.5；设置层「跑一次周报」/ 调度器周一清晨调用）。
public enum ScorecardRunStatus: Equatable, Sendable {
    /// 本次新算出并写入（`sent` = 是否同时写了周一清晨的记分卡消息）。
    case computed(sent: Bool)
    /// 本周已算过（幂等，不重复写）；可能补发了之前被静默顺延的消息（`sent`）。
    case alreadyDone(sent: Bool)
    case notDue
    case failed(String)
}

public struct ScorecardRunOutcome: Equatable, Sendable {
    public let week: String?
    public let status: ScorecardRunStatus
    public let scorecard: Scorecard?

    public init(week: String?, status: ScorecardRunStatus, scorecard: Scorecard? = nil) {
        self.week = week
        self.status = status
        self.scorecard = scorecard
    }
}

/// 五维记分卡周跑（actor，P7.5）：周一 08:00 后算上一完整 ISO 周 → 写 `system(eval scorecard)` →
/// 红线动作（`RedlineActions` 幂等）→ 闸门（`DogfoodGate`，连续两周不过回退档位）→
/// W3 起周一清晨写 1 条 `assistant_message(kind:"scorecard")`（不调模型、不占主动开口预算；
/// 落在静默时段则顺延到静默结束后的第一个清晨窗口）。
public actor ScorecardRunner {
    private let writer: LedgerWriter
    private let reader: LedgerReader
    private let projector: Projector
    private let ticks: TickLedger
    private let clock: Clock
    private let timeZone: TimeZone

    public init(
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        ticks: TickLedger,
        clock: Clock = SystemClock(),
        timeZone: TimeZone = .current
    ) {
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.ticks = ticks
        self.clock = clock
        self.timeZone = timeZone
    }

    /// 周一 08:00 后跑上一周；`force` = 手动「跑一次周报」（任意时刻重算并重写，仍幂等红线动作）。
    public func runIfDue(now: Date? = nil, force: Bool = false) async -> ScorecardRunOutcome {
        let instant = now ?? clock.now()
        let window = ISOWeek.previousWeekWindow(containing: instant, timeZone: timeZone)
        let weekKey = ISOWeek.key(for: window.start, timeZone: timeZone)
        let existing = try? projector.scorecard()
        let existingThisWeek = existing?.week == weekKey
        if !force {
            // 周跑窗口：周一 08:00 后；或上一周记分卡已算出但被静默顺延 → 之后每天 08:00 后的清晨窗口补发
            let mondayWindow = isRunWindow(instant)
            let pendingMorning = !mondayWindow && existingThisWeek && isMorning(instant)
            guard mondayWindow || pendingMorning else {
                return ScorecardRunOutcome(week: nil, status: .notDue)
            }
        }
        let stageBefore = currentStage()
        let capabilities = CapabilityProfile(stage: stageBefore)

        var card: Scorecard
        if let existing, existing.week == weekKey, !force {
            let sent = await deliverIfNeeded(
                card: existing, weekKey: weekKey, now: instant, capabilities: capabilities
            )
            return ScorecardRunOutcome(
                week: weekKey, status: .alreadyDone(sent: sent), scorecard: existing
            )
        }

        do {
            let events = try reader.readAll()
            let feedback = try projector.evalFeedback()
            var built = ScorecardBuilder.compute(
                events: events, ticks: ticks.read(), feedback: feedback,
                now: instant, timeZone: timeZone,
                pronoun: SelfProfileConfig.load(projector: projector).pronoun
            )
            let hits = RedlineGuard.evaluate(
                built, pronoun: SelfProfileConfig.load(projector: projector).pronoun
            )
            built.redlines = hits.map(\.message)
            if !hits.isEmpty {
                try await applyRedlines(hits, week: weekKey, now: instant)
            }
            let previousFailed = previousWeekGateFailed(events: events, now: instant)
            let report = DogfoodGate.evaluate(
                week: weekKey, stage: stageBefore, scorecard: built,
                now: instant, consecutiveFailures: previousFailed ? 2 : 1
            )
            built.gate = report
            let event = try await writer.appendEval(
                key: "scorecard", value: Self.json(built), source: .system
            )
            try projector.apply(event)
            if let fallback = report.fallbackTo, fallback != stageBefore {
                let profile = try await writer.appendEval(
                    key: "profile",
                    value: .object([
                        "stage": .string(fallback.rawValue),
                        "reason": .string("gate_failed_twice"),
                        "changed_at": .string(Timestamp.string(from: instant)),
                    ]),
                    source: .system
                )
                try projector.apply(profile)
            }
            card = built
        } catch {
            return ScorecardRunOutcome(week: weekKey, status: .failed("\(error)"))
        }

        let stageAfter = currentStage()
        let sent = await deliverIfNeeded(
            card: card, weekKey: weekKey, now: instant,
            capabilities: CapabilityProfile(stage: stageAfter)
        )
        return ScorecardRunOutcome(
            week: weekKey, status: .computed(sent: sent), scorecard: card
        )
    }

    // MARK: - 内部

    private func currentStage() -> DogfoodProfile {
        (try? projector.evalProfile()) ?? .steady
    }

    /// 本地 08:00 后（静默顺延的清晨窗口）。
    private func isMorning(_ now: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0) >= 8 * 60
    }

    /// 周一且本地 08:00 后。
    private func isRunWindow(_ now: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard calendar.component(.weekday, from: now) == 2 else { return false }
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        let minuteOfDay = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return minuteOfDay >= 8 * 60
    }

    /// 红线动作（幂等）：同周同 id 的 redline 记录不重写；policy 合并；撤写 scope 仅对仍有写授权的连接器写。
    private func applyRedlines(_ hits: [RedlineHit], week: String, now: Date) async throws {
        let existing = (try? projector.evalRedlines()) ?? []
        let existingIDs = Set(existing.filter { $0.week == week }.map(\.id))
        let fresh = hits.filter { !existingIDs.contains($0.id.rawValue) }
        guard !fresh.isEmpty else { return }
        let policy = (try? projector.evalPolicy()) ?? .empty
        let result = RedlineActions.apply(
            hits: fresh, week: week, now: now, currentPolicy: policy
        )
        if !result.policyPatch.isEmpty {
            let event = try await writer.appendEval(
                key: "policy", value: result.policyPatch.json, source: .system
            )
            try projector.apply(event)
        }
        if !result.revokeWriteConnectors.isEmpty {
            let states = (try? projector.connectorStates()) ?? [:]
            for hint in result.revokeWriteConnectors {
                let ids = hint.map { [$0] } ?? ConnectorManifests.all.map(\.id)
                for id in ids {
                    guard let state = states[id], state.status == .connected,
                          let manifest = ConnectorManifests.manifest(id: id) else { continue }
                    for scope in manifest.scopes where scope.isWrite && state.hasScope(scope.id) {
                        let event = try await writer.appendConnector(
                            op: "revoke_scope", connector: id,
                            value: .object(["scope": .string(scope.id)]), source: .system
                        )
                        try projector.apply(event)
                    }
                }
            }
        }
        for record in result.records where !existingIDs.contains(record.id) {
            let event = try await writer.appendEval(
                key: "redline", value: record.json, source: .system
            )
            try projector.apply(event)
        }
    }

    /// 上一周记分卡的闸门是否未过（连续两周不过 → 本周回退）。
    private func previousWeekGateFailed(events: [LedgerEvent], now: Date) -> Bool {
        let window = ISOWeek.previousWeekWindow(containing: now, timeZone: timeZone)
        let prevWindow = ISOWeek.previousWeekWindow(
            containing: window.start.addingTimeInterval(-1), timeZone: timeZone
        )
        let prevKey = ISOWeek.key(for: prevWindow.start, timeZone: timeZone)
        for event in events.reversed() where event.type == .system {
            let payload = SystemPayload(json: event.payload)
            guard payload.op == "eval", payload.key == "scorecard",
                  let value = payload.value else { continue }
            guard value.string("week") == prevKey else { continue }
            let passed = value["gate"]?["passed"]?.boolValue ?? true
            return !passed
        }
        return false
    }

    /// W3 起周一清晨写记分卡消息（纯函数文本、不调模型、不占主动开口预算）；静默时段顺延。
    private func deliverIfNeeded(
        card: Scorecard, weekKey: String, now: Date, capabilities: CapabilityProfile
    ) async -> Bool {
        guard capabilities.deliverScorecard else { return false }
        if WakeSchedule.isQuiet(now: now, timeZone: timeZone) { return false }
        let window = ISOWeek.previousWeekWindow(containing: now, timeZone: timeZone)
        let alreadySent = ((try? projector.messages()) ?? []).contains { message in
            guard message.kind == "scorecard", let ts = Timestamp.parse(message.ts) else {
                return false
            }
            return ts >= window.end
        }
        guard !alreadySent else { return false }
        let turn = await writer.newTurnID()
        let grounding: JSONValue = .object([
            "week": .string(weekKey),
            "evidence_seqs": .array([]),
        ])
        guard let message = try? await writer.appendAssistantMessage(
            text: ScorecardRender.render(card), ctxHash: "", usage: nil, turn: turn,
            kind: "scorecard", grounding: grounding
        ) else { return false }
        try? projector.apply(message)
        return true
    }

    static func json(_ card: Scorecard) -> JSONValue {
        guard let data = try? JSONEncoder().encode(card),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .object([:]) }
        return value
    }
}
