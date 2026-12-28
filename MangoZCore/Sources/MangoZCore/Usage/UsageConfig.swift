import Foundation

/// P10.1 用量配置（`system(config, key:"usage")` → `meta.usage`；不新增事件类型 / 表列）。
///
/// - `daily_token_budget`：每日 token 预算（今日已入账 token 合计到达即超限）；缺失 = 不设限。
/// - `degraded_day` / `reason`：当日首次降级标记（给「今日一页」解释用；按日期自动失效，次日无需清理）。
///
/// 默认口径（Q1）：**全新安装（`meta.usage` 还不存在）默认 100 万 token/天**；用户在设置里留空保存会
/// 写出一份不带 `daily_token_budget` 的配置（= 明确不设限，不会被默认值覆盖）。
public struct UsageConfig: Equatable, Sendable {
    public static let defaultDailyTokenBudget = 1_000_000
    public static let budgetDegradeReason = "daily_token_budget"

    public var dailyTokenBudget: Int?
    public var degradedDay: String?
    public var reason: String?

    public init(dailyTokenBudget: Int? = nil, degradedDay: String? = nil, reason: String? = nil) {
        self.dailyTokenBudget = dailyTokenBudget
        self.degradedDay = degradedDay
        self.reason = reason
    }

    /// 全新安装的默认配置（默认预算 100 万 token/天）。
    public static let defaultConfig = UsageConfig(dailyTokenBudget: defaultDailyTokenBudget)

    /// 明确「不设限」的配置（用户留空保存）。
    public static let unlimited = UsageConfig(dailyTokenBudget: nil)

    public init?(json: JSONValue) {
        guard case .object = json else { return nil }
        self.dailyTokenBudget = json.optionalInt("daily_token_budget")
        self.degradedDay = json.optionalString("degraded_day")
        self.reason = json.optionalString("reason")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [:]
        if let dailyTokenBudget { object["daily_token_budget"] = .int(Int64(dailyTokenBudget)) }
        if let degradedDay { object["degraded_day"] = .string(degradedDay) }
        if let reason { object["reason"] = .string(reason) }
        return .object(object)
    }

    public var canonicalText: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? "{}"
    }

    /// 生效预算（nil = 不设限；<= 0 视作不设限）。
    public var effectiveBudget: Int? {
        guard let dailyTokenBudget, dailyTokenBudget > 0 else { return nil }
        return dailyTokenBudget
    }

    public func isDegraded(on day: String) -> Bool {
        degradedDay == day
    }

    public func withBudget(_ tokens: Int?) -> UsageConfig {
        var next = self
        next.dailyTokenBudget = tokens.flatMap { $0 > 0 ? $0 : nil }
        return next
    }

    public func markingDegraded(day: String, reason: String = UsageConfig.budgetDegradeReason) -> UsageConfig {
        var next = self
        next.degradedDay = day
        next.reason = reason
        return next
    }

    /// 读投影：`meta.usage` 不存在（全新安装）→ 默认 100 万/天；存在但坏 → 也回落默认；存在且合法 → 原样
    /// （显式留空保存写出的 `{}` 解析为「不设限」）。
    public static func load(projector: Projector) -> UsageConfig {
        guard let text = try? projector.metaValue("usage") else { return .defaultConfig }
        guard let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let config = UsageConfig(json: json)
        else { return .defaultConfig }
        return config
    }
}

/// 预算判定时的调用类别。
public enum UsageScene: String, Equatable, Sendable {
    /// 用户发起的对话：**永不拦、不降档**。
    case chat
    /// 主动开口（心跳 / 定时唤醒 / 事件唤醒 / 清晨简报 / 周记）：超预算 → 停。
    case proactive
    /// 后台 / 非常驻（夜间整理、心跳判定、工作台 worker、周跑评估）：超预算 → 先降 Flash 档，已是最便宜档则跳过。
    case background
}

/// 预算闸的判定结果。
public enum UsageBudgetAction: Equatable, Sendable {
    case allow
    /// 降到更便宜的 Flash 档（目标路由）。
    case degrade(to: ModelRoute)
    /// 本次调用跳过（不调模型）。
    case skip
}

/// P10.1 预算判定（纯函数）：**只回答要不要降 / 停**，不读写账本；降级顺序见 `docs/P10-functional-design.md` §4.2。
public enum UsageBudget {
    /// 超限判定：今日已入账 token ≥ 预算（预算 nil / <= 0 = 不设限）。
    public static func isOver(todayTokens: Int, budget: Int?) -> Bool {
        guard let budget, budget > 0 else { return false }
        return todayTokens >= budget
    }

    /// 给定场景与当前路由，超预算时该怎么降。
    public static func action(
        scene: UsageScene,
        todayTokens: Int,
        budget: Int?,
        current: ModelRoute? = nil
    ) -> UsageBudgetAction {
        guard isOver(todayTokens: todayTokens, budget: budget) else { return .allow }
        switch scene {
        case .chat:
            // 人在问必须回：对话永不拦、不降档（界面只做提示）。
            return .allow
        case .proactive:
            // 停纯主动（心跳 / 定时 / 事件 / 简报 / 周记）：静默记账，不产生消息。
            return .skip
        case .background:
            guard let current else { return .skip }
            if let cheaper = cheaperFlash(from: current) {
                return .degrade(to: cheaper)
            }
            return .skip
        }
    }

    /// 便宜 Flash 档：已是 Flash 档且低思考档 → nil（只能跳过）；
    /// 否则目标：当前已是 Flash 档 → 思考降到 low；非 Flash 档 → 切 `MiniMax-M3.1-Flash / low`
    /// （MiniMax 主线必有 key，不依赖可选的 DeepSeek key）。
    public static func cheaperFlash(from route: ModelRoute) -> ModelRoute? {
        let flashIDs: Set<String> = [
            ModelCatalog.deepSeekFlash.requestID,
            ModelCatalog.m31Flash.requestID,
        ]
        if flashIDs.contains(route.model) {
            guard route.thinking != .low else { return nil }
            return ModelRoute(model: route.model, thinking: .low)
        }
        return ModelRoute(model: ModelCatalog.m31Flash.requestID, thinking: .low)
    }

    /// 后台 / 非常驻调用是否已被预算压到「只能跳过」（用于工作台失败原因等文案）。
    public static func isBudgetExhausted(action: UsageBudgetAction) -> Bool {
        if case .skip = action { return true }
        return false
    }
}

/// 当日首次降级标记（幂等）：写一条 `system(config, key:"usage", value:{…, degraded_day:"YYYY-MM-DD",
/// reason:"daily_token_budget"})` 并折库；当天已写过 / 预算未设 → 不再写。次日读侧按日期自动失效。
public enum UsageDegradeMarker {
    @discardableResult
    public static func markIfNeeded(
        writer: LedgerWriter,
        projector: Projector,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) async throws -> LedgerEvent? {
        let config = UsageConfig.load(projector: projector)
        guard config.effectiveBudget != nil else { return nil }
        let day = Timestamp.dayString(from: now, timeZone: timeZone)
        guard !config.isDegraded(on: day) else { return nil }
        let next = config.markingDegraded(day: day)
        let event = try await writer.appendSystemConfig(key: "usage", value: next.json)
        try projector.apply(event)
        return event
    }
}
