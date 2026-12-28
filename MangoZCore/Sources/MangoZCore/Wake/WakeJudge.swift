import Foundation

/// 连接器注入事件（P4 §4 / §6）：P4 只留标准接口，真适配器 P7 接。
public struct ConnectorEvent: Equatable, Sendable {
    public let id: String
    public let kind: String
    public let title: String
    public let summary: String
    public let payload: JSONValue
    public let at: Date
    public let evidenceSeqs: [Int64]

    public init(
        id: String,
        kind: String,
        title: String,
        summary: String = "",
        payload: JSONValue = .object([:]),
        at: Date,
        evidenceSeqs: [Int64] = []
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.summary = summary
        self.payload = payload
        self.at = at
        self.evidenceSeqs = evidenceSeqs
    }
}

/// 连接器相关度判定（`heartbeat` 路由 · Flash/low）：不相关直接走人。
public struct ConnectorVerdict: Equatable, Sendable {
    public let relevant: Bool
    public let why: String

    public init(relevant: Bool, why: String = "") {
        self.relevant = relevant
        self.why = why
    }
}

/// 心跳预筛候选（纯函数产出，零模型成本）。
public struct HeartbeatCandidate: Equatable, Sendable {
    public let refSeq: Int64
    public let kind: String
    public let summary: String

    public init(refSeq: Int64, kind: String, summary: String) {
        self.refSeq = refSeq
        self.kind = kind
        self.summary = summary
    }
}

public struct HeartbeatItem: Equatable, Sendable {
    public let refSeq: Int64
    public let why: String

    public init(refSeq: Int64, why: String) {
        self.refSeq = refSeq
        self.why = why
    }
}

/// 心跳判定（`heartbeat` 路由）：`matter == false` → 侧账 no_matter，不调 chat 模型。
public struct HeartbeatVerdict: Equatable, Sendable {
    public let matter: Bool
    public let items: [HeartbeatItem]

    public init(matter: Bool, items: [HeartbeatItem] = []) {
        self.matter = matter
        self.items = items
    }
}

/// 调度器的判定口（生产 `ModelWakeJudge`；测试可注入假实现）。
public protocol WakeJudging: Sendable {
    func judgeConnector(_ event: ConnectorEvent) async -> ConnectorVerdict?
    func judgeHeartbeat(_ candidates: [HeartbeatCandidate]) async -> HeartbeatVerdict?
    /// P10.1 预算降级：按指定路由判（`UsageBudget` 给出便宜 Flash 档）；旧实现走默认实现忽略路由。
    func judgeConnector(_ event: ConnectorEvent, route: ModelRoute) async -> ConnectorVerdict?
    func judgeHeartbeat(_ candidates: [HeartbeatCandidate], route: ModelRoute) async -> HeartbeatVerdict?
}

public extension WakeJudging {
    func judgeConnector(_ event: ConnectorEvent, route: ModelRoute) async -> ConnectorVerdict? {
        await judgeConnector(event)
    }

    func judgeHeartbeat(_ candidates: [HeartbeatCandidate], route: ModelRoute) async -> HeartbeatVerdict? {
        await judgeHeartbeat(candidates)
    }
}

/// 夜间整理窄口（`NightlyOrganizer` 实现；调度器 `.dayRhythmNight` 调用）。
public protocol NightlyRunning: Sendable {
    func runDueNightly(now: Date) async -> NightlyOrganizer.RunOutcome
}

extension NightlyOrganizer: NightlyRunning {
    public func runDueNightly(now: Date) async -> NightlyOrganizer.RunOutcome {
        await runIfDue(now: now)
    }
}

/// 生产判定器：用 `ModelRoutes.heartbeat` 路由（Flash/low）发一次非流式请求，严格 JSON 解析。
/// 解析失败 / 网络错 / 超时 → nil（调度器记 `judge_failed`，不猜、不重试）。
public struct ModelWakeJudge: WakeJudging {
    private let model: any ModelClient
    private let projector: Projector
    private let timeZone: TimeZone

    public init(model: any ModelClient, projector: Projector, timeZone: TimeZone = .current) {
        self.model = model
        self.projector = projector
        self.timeZone = timeZone
    }

    public func judgeConnector(_ event: ConnectorEvent) async -> ConnectorVerdict? {
        await judgeConnector(event, route: ModelRoutes.load(projector: projector).heartbeat)
    }

    public func judgeConnector(_ event: ConnectorEvent, route: ModelRoute) async -> ConnectorVerdict? {
        let pronoun = SelfProfileConfig.load(projector: projector).pronoun
        let system = """
        你是\(pronoun)的心跳预筛。判断这条连接器事件是否「出现了\(pronoun)不知道、\(pronoun)会关心的新东西」。
        只回一个 JSON 对象，不要解释：{"relevant": true|false, "why": "一句短因"}
        """
        let eventJSON: JSONValue = .object([
            "id": .string(event.id),
            "kind": .string(event.kind),
            "title": .string(event.title),
            "summary": .string(event.summary),
        ])
        let user = "事件：" + (Self.encodeText(eventJSON) ?? "{}")
        guard let json = await call(route: route, system: system, user: user) else { return nil }
        guard let relevant = json["relevant"]?.boolValue else { return nil }
        return ConnectorVerdict(relevant: relevant, why: json["why"]?.stringValue ?? "")
    }

    public func judgeHeartbeat(_ candidates: [HeartbeatCandidate]) async -> HeartbeatVerdict? {
        await judgeHeartbeat(candidates, route: ModelRoutes.load(projector: projector).heartbeat)
    }

    public func judgeHeartbeat(_ candidates: [HeartbeatCandidate], route: ModelRoute) async -> HeartbeatVerdict? {
        let pronoun = SelfProfileConfig.load(projector: projector).pronoun
        let system = """
        你是\(pronoun)的心跳预筛。看这些候选：到期/逾期前瞻、挂着的卡、待办。
        判断其中是否有「真的有事、值得\(pronoun)醒一次检查」的项。
        只回一个 JSON 对象，不要解释：
        {"matter": true|false, "items": [{"ref_seq": 数字, "why": "一句短因"}]}
        """
        let list: JSONValue = .array(candidates.map { candidate in
            .object([
                "ref_seq": .int(candidate.refSeq),
                "kind": .string(candidate.kind),
                "summary": .string(candidate.summary),
            ])
        })
        let user = "候选：" + (Self.encodeText(list) ?? "[]")
        guard let json = await call(route: route, system: system, user: user) else { return nil }
        guard let matter = json["matter"]?.boolValue else { return nil }
        let items = (json["items"]?.arrayValue ?? []).compactMap { item -> HeartbeatItem? in
            guard let seq = item["ref_seq"]?.intValue else { return nil }
            return HeartbeatItem(refSeq: seq, why: item["why"]?.stringValue ?? "")
        }
        return HeartbeatVerdict(matter: matter, items: items)
    }

    private func call(route: ModelRoute, system: String, user: String) async -> JSONValue? {
        let request = ModelRequest(
            model: route.model,
            messages: [
                ChatMessage(role: "system", content: system),
                ChatMessage(role: "user", content: user),
            ],
            stream: false,
            thinking: route.thinking
        )
        guard let response = try? await model.complete(request) else { return nil }
        return Self.parseJSONObject(response.text)
    }

    private static func encodeText(_ value: JSONValue) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 宽松取 JSON：允许 ```json 围栏 / 前后废话，只取第一个 `{` 到最后一个 `}`。
    static func parseJSONObject(_ text: String) -> JSONValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              start <= end else { return nil }
        let slice = String(trimmed[start...end])
        guard let data = slice.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object = value
        else { return nil }
        return value
    }
}
