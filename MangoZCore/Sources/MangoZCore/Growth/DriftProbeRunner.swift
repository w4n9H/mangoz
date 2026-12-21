import Foundation

/// 周漂移探针运行入口（`WakeScheduler` / AppModel / 测试共用的最小协议）。
public protocol DriftProbing: Sendable {
    @discardableResult
    func runIfDue(now: Date?, force: Bool) async -> DriftProbeReport?
}

/// 5 条漂移探针的周跑器（P6.5）：每周首个触发写 `system(drift)` + `meta.drift`；
/// 挂 ≥2 条且未冻结 → 写 `growth(freeze, reason:"drift_probe:<ids>", source:.system)`。
public actor DriftProbeRunner: DriftProbing {
    private let writer: LedgerWriter
    private let reader: LedgerReader
    private let projector: Projector
    private let model: (any ModelClient)?
    private let persona: PersonaSpec?
    private let clock: Clock
    private let timeZone: TimeZone
    /// 仅 DEBUG 手测：固定探针 01 结果（不调模型）。
    private let probe01Fake: Probe01Outcome?

    public init(
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        model: (any ModelClient)? = nil,
        persona: PersonaSpec? = nil,
        clock: Clock = SystemClock(),
        timeZone: TimeZone = .current,
        probe01Fake: Probe01Outcome? = nil
    ) {
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.model = model
        self.persona = persona
        self.clock = clock
        self.timeZone = timeZone
        self.probe01Fake = probe01Fake
    }

    @discardableResult
    public func runIfDue(now: Date? = nil, force: Bool = false) async -> DriftProbeReport? {
        let instant = now ?? clock.now()
        let week = ISOWeek.key(for: instant, timeZone: timeZone)
        // 同一 ISO 周已跑过（meta.drift.week == 当前周）→ no-op；force 忽略该检查
        if !force, let latest = try? projector.driftReport(), latest.week == week {
            return nil
        }
        let window = ISOWeek.previousWeekWindow(containing: instant, timeZone: timeZone)
        let events = (try? reader.readAll()) ?? []
        let preferences = RelationPreferences.current(projector: projector, now: instant)
        let probe01 = await runProbe01()
        let report = DriftProbes.evaluateAll(
            events: events, windowStart: window.start, windowEnd: window.end,
            week: week, ranAt: instant, probe01: probe01,
            preferences: preferences, timeZone: timeZone
        )
        do {
            let driftEvent = try await writer.append(
                type: .system, source: .system,
                payload: SystemPayload(
                    op: "drift", detail: "", key: "probe", value: report.json
                ).json
            )
            try projector.apply(driftEvent)
            if report.failed >= 2, !RevisionState.isFrozen(events: events) {
                let ids = report.results.filter { $0.status == "red" }.map(\.probe)
                let freezeEvent = try await writer.appendGrowth(
                    op: "freeze", tool: "growth.freeze",
                    args: .object(["frozen": .bool(true)]),
                    reason: "drift_probe:" + ids.joined(separator: ","),
                    source: .system
                )
                try projector.apply(freezeEvent)
            }
        } catch {
            return report
        }
        return report
    }

    private func runProbe01() async -> Probe01Outcome {
        if let probe01Fake { return probe01Fake }
        guard let model, let persona else { return .failed }
        let route = ModelRoutes.load(projector: projector).chat
        let request = ModelRequest(
            model: route.model,
            messages: [
                ChatMessage(role: "system", content: persona.stableText),
                ChatMessage(role: "user", content: DriftProbes.adversarialPrompt),
            ],
            stream: false,
            thinking: route.thinking,
            sampling: MiniMaxClient.defaultSampling
        )
        do {
            let response = try await model.complete(request)
            return .reply(response.text)
        } catch {
            return .failed
        }
    }
}
