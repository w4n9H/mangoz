import Foundation

/// P10.1：一个时间窗（今天 / 本周）的用量与估算花费。
///
/// 账本可归因的 token 分三类：**对话 / 主动**（`assistant_message.usage`，按 `kind` 分）与
/// **夜间**（`nightly.usage`）。心跳判定与工作台 worker 的 token 目前不落账，记不进这里（口径边界，
/// 界面如实标注「未入账」）。对话与主动按当前 `chat` 路由单价估，夜间按当前 `nightly` 路由单价估；
/// 账本不记每条消息的模型 id，所以这是估算，不是账单。
public struct UsageBucket: Equatable, Sendable {
    public var promptTokens: Int
    public var completionTokens: Int
    /// 对话（`assistant_message.kind` 非主动）的 prompt + completion
    public var conversationTokens: Int
    /// 主动（`kind ∈ {proactive, brief}`）的 prompt + completion
    public var proactiveTokens: Int
    /// 夜间整理（`nightly.usage`）的 prompt + completion
    public var nightlyTokens: Int
    public var conversationCNY: Double
    public var proactiveCNY: Double
    public var nightlyCNY: Double
    /// token 估算合计（元，已按分四舍五入；= 三类之和）
    public var tokenCNY: Double
    public var imageCount: Int
    /// 生图花费（元，来自 `tool_result.meta.price_cny`，已按分四舍五入）
    public var imageCNY: Double
    /// 其它按次花费（元，来自 `TrustUsage`，已按分四舍五入）
    public var otherCNY: Double
    /// 合计估算（元，已按分四舍五入）
    public var totalCNY: Double

    public init(
        promptTokens: Int = 0,
        completionTokens: Int = 0,
        conversationTokens: Int = 0,
        proactiveTokens: Int = 0,
        nightlyTokens: Int = 0,
        conversationCNY: Double = 0,
        proactiveCNY: Double = 0,
        nightlyCNY: Double = 0,
        tokenCNY: Double = 0,
        imageCount: Int = 0,
        imageCNY: Double = 0,
        otherCNY: Double = 0,
        totalCNY: Double = 0
    ) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.conversationTokens = conversationTokens
        self.proactiveTokens = proactiveTokens
        self.nightlyTokens = nightlyTokens
        self.conversationCNY = conversationCNY
        self.proactiveCNY = proactiveCNY
        self.nightlyCNY = nightlyCNY
        self.tokenCNY = tokenCNY
        self.imageCount = imageCount
        self.imageCNY = imageCNY
        self.otherCNY = otherCNY
        self.totalCNY = totalCNY
    }

    public static let empty = UsageBucket()

    public var totalTokens: Int { promptTokens + completionTokens }

    public var hasTokens: Bool { totalTokens > 0 }

    /// 窗口内没有任何用量 / 花费（界面显示空态，不显示 ¥0.00 假数）。
    public var isEmpty: Bool {
        totalTokens == 0 && imageCount == 0 && otherCNY <= 0
    }
}

/// P10.1：用量读模型（今日 + 本周；纯函数，只读账本事件，不调模型 / 不联网 / 无写路径）。
/// 「今日一页」费用格与设置「用量」块共用这一份，不再各算一套。
public struct UsageReport: Equatable, Sendable {
    public let today: UsageBucket
    public let week: UsageBucket
    /// `yyyy-MM-dd`（本地时区）
    public let todayKey: String
    /// `YYYY-Www`（ISO 周，周一起）
    public let weekKey: String

    public init(today: UsageBucket, week: UsageBucket, todayKey: String, weekKey: String) {
        self.today = today
        self.week = week
        self.todayKey = todayKey
        self.weekKey = weekKey
    }

    public static let empty = UsageReport(today: .empty, week: .empty, todayKey: "", weekKey: "")

    public var isEmpty: Bool { today.isEmpty && week.isEmpty }
}

public enum UsageCost {
    /// 折「今天 / 本周」用量与估算花费。
    ///
    /// - `usage.spendCNY` 是 `UsageMeter` 的今日按次记录：`generate_image` 已由账本 `price_cny` 计入，
    ///   这里排除它、其余 kind 计入 `otherCNY`（今日 / 本周都加，因为周窗口包含今天）。
    /// - `routes`：调用方已有当前路由时直接传入（App 已从投影读），免去在窗口内事件里再找 `models` 配置。
    public static func report(
        events: [LedgerEvent],
        now: Date = Date(),
        timeZone: TimeZone = .current,
        usage: TrustUsage = .empty,
        routes: ModelRoutes? = nil
    ) -> UsageReport {
        let sorted = events.sorted { $0.seq < $1.seq }
        let todayKey = Timestamp.dayString(from: now, timeZone: timeZone)
        let weekKey = ISOWeek.key(for: now, timeZone: timeZone)
        let weekWindow = ISOWeek.window(containing: now, timeZone: timeZone)
        let dayStart = Timestamp.startOfDay(todayKey, timeZone: timeZone)
            ?? Calendar(identifier: .gregorian).startOfDay(for: now)
        let dayEnd = dayStart.addingTimeInterval(86_400)

        let resolved = routes ?? currentRoutes(events: sorted)
        let chatPricing = ModelPricing.snapshot(for: resolved.chat.model)
        let nightlyPricing = ModelPricing.snapshot(for: resolved.nightly.model)

        var todayAcc = Accumulator()
        var weekAcc = Accumulator()
        for event in sorted {
            guard let ts = Timestamp.parse(event.ts) else { continue }
            let inDay = ts >= dayStart && ts < dayEnd
            let inWeek = ts >= weekWindow.start && ts < weekWindow.end
            guard inDay || inWeek else { continue }
            switch event.type {
            case .assistantMessage:
                let payload = AssistantMessagePayload(json: event.payload)
                guard let tokens = payload.usage else { break }
                let prompt = max(0, tokens.prompt)
                let completion = max(0, tokens.completion)
                let isProactive = payload.kind == "proactive" || payload.kind == "brief"
                if inDay { todayAcc.addAssistant(prompt: prompt, completion: completion, proactive: isProactive, pricing: chatPricing) }
                if inWeek { weekAcc.addAssistant(prompt: prompt, completion: completion, proactive: isProactive, pricing: chatPricing) }
            case .nightly:
                let payload = NightlyPayload(json: event.payload)
                let prompt = max(0, payload.usage.prompt)
                let completion = max(0, payload.usage.completion)
                guard prompt > 0 || completion > 0 else { break }
                if inDay { todayAcc.addNightly(prompt: prompt, completion: completion, pricing: nightlyPricing) }
                if inWeek { weekAcc.addNightly(prompt: prompt, completion: completion, pricing: nightlyPricing) }
            case .toolResult:
                let payload = ToolResultPayload(json: event.payload)
                guard payload.tool == "generate_image", payload.status == .ok,
                      let price = number(payload.meta?["price_cny"]), price > 0 else { break }
                if inDay { todayAcc.addImage(cny: price) }
                if inWeek { weekAcc.addImage(cny: price) }
            default:
                break
            }
        }
        let otherCNY = usage.spendCNY.reduce(0.0) { sum, item in
            item.key == "generate_image" ? sum : sum + max(0, item.value)
        }
        if otherCNY > 0 {
            todayAcc.otherCNY = otherCNY
            weekAcc.otherCNY = otherCNY
        }
        return UsageReport(
            today: todayAcc.finish(),
            week: weekAcc.finish(),
            todayKey: todayKey,
            weekKey: weekKey
        )
    }

    /// 当前路由（账本最后一条合法 `models` 配置；缺 / 坏回落默认）。
    public static func currentRoutes(events: [LedgerEvent]) -> ModelRoutes {
        var routes = ModelRoutes.defaults
        for event in events where event.type == .system {
            let payload = SystemPayload(json: event.payload)
            guard payload.op == "config", payload.key == "models", let value = payload.value,
                  let parsed = ModelRoutes(json: value), parsed.isValid else { continue }
            routes = parsed
        }
        return routes
    }

    /// 今日已入账 token 合计（= `report().today.totalTokens`，预算判定用）。
    public static func todayTokens(
        events: [LedgerEvent],
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> Int {
        report(events: events, now: now, timeZone: timeZone).today.totalTokens
    }

    // MARK: - 内部

    private struct Accumulator {
        var prompt = 0
        var completion = 0
        var conversationTokens = 0
        var proactiveTokens = 0
        var nightlyTokens = 0
        var conversationRaw = 0.0
        var proactiveRaw = 0.0
        var nightlyRaw = 0.0
        var imageCount = 0
        var imageCNY = 0.0
        var otherCNY = 0.0

        mutating func addAssistant(prompt: Int, completion: Int, proactive: Bool, pricing: ModelPricing) {
            self.prompt += prompt
            self.completion += completion
            let tokens = prompt + completion
            let cny = pricing.estimate(prompt: prompt, completion: completion)
            if proactive {
                proactiveTokens += tokens
                proactiveRaw += cny
            } else {
                conversationTokens += tokens
                conversationRaw += cny
            }
        }

        mutating func addNightly(prompt: Int, completion: Int, pricing: ModelPricing) {
            self.prompt += prompt
            self.completion += completion
            nightlyTokens += prompt + completion
            nightlyRaw += pricing.estimate(prompt: prompt, completion: completion)
        }

        mutating func addImage(cny: Double) {
            imageCount += 1
            imageCNY += cny
        }

        func finish() -> UsageBucket {
            let tokenCNY = round2(conversationRaw + proactiveRaw + nightlyRaw)
            let roundedImage = round2(imageCNY)
            let roundedOther = round2(otherCNY)
            return UsageBucket(
                promptTokens: prompt,
                completionTokens: completion,
                conversationTokens: conversationTokens,
                proactiveTokens: proactiveTokens,
                nightlyTokens: nightlyTokens,
                conversationCNY: round2(conversationRaw),
                proactiveCNY: round2(proactiveRaw),
                nightlyCNY: round2(nightlyRaw),
                tokenCNY: tokenCNY,
                imageCount: imageCount,
                imageCNY: roundedImage,
                otherCNY: roundedOther,
                totalCNY: round2(tokenCNY + roundedImage + roundedOther)
            )
        }
    }

    private static func number(_ value: JSONValue?) -> Double? {
        switch value {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }
}
