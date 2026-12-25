import Foundation

/// 订阅额度套餐（设置层「订阅额度」可切；`meta.quota` 持久化，缺省 Token Plan）：
/// - `.tokenPlan`：Token Plan / Coding Plan 订阅 Key（`GET /v1/token_plan/remains`，百分比为「剩余」或旧版计数）；
/// - `.mPlan`：M Plan 订阅 Key（`GET /backend/account/token_plan/remains_percent`，百分比为「已用」）。
/// 两者都是 5 小时窗口 + 周窗口、各窗口独立重置不结转；订阅 Key 与普通按量 Key 不通用。
public enum QuotaPlan: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case tokenPlan = "token_plan"
    case mPlan = "m_plan"

    public var title: String {
        switch self {
        case .tokenPlan: return "Token Plan"
        case .mPlan: return "M Plan"
        }
    }

    public var detail: String {
        switch self {
        case .tokenPlan: return "Token Plan / Coding Plan 订阅 Key（/v1/token_plan/remains）"
        case .mPlan: return "M Plan 订阅 Key（/backend/account/token_plan/remains_percent）"
        }
    }

    /// 只走国内接口（项目本身用国内开放平台）；按顺序尝试，网络 / 超时 / 404 / 5xx / 鉴权失败 / 无法解析
    /// 换下一个路径再试；业务错误如 2062 无订阅不重试。
    public var endpoints: [URL] {
        switch self {
        case .tokenPlan:
            return [
                URL(string: "https://api.minimaxi.com/v1/token_plan/remains")!,
                URL(string: "https://www.minimaxi.com/v1/token_plan/remains")!,
                // 旧 Coding Plan 订阅 Key 的兼容路径（同一套 model_remains 计数 schema）
                URL(string: "https://www.minimaxi.com/v1/api/openplatform/coding_plan/remains")!,
            ]
        case .mPlan:
            return [
                URL(string: "https://api.minimax.cn/backend/account/token_plan/remains_percent")!,
            ]
        }
    }
}

/// 单个窗口（5 小时 / 周）的额度：内部统一成「已用百分比」0…100。
public struct QuotaWindow: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        case normal
        /// `status == 2` 或已用 100%
        case exhausted
        /// `status == 3`：无此窗口限制（如 M Plan Scale 只有周窗口）
        case unlimited
        case unknown
    }

    /// 已用百分比（0…100）；接口未给 / 该窗口无限制时为 nil。
    public var usedPercent: Double?
    /// 上游状态码：1 正常 / 2 已用尽 / 3 无此限制。
    public var status: Int?
    /// 窗口重置时间（绝对时间）。
    public var resetsAt: Date?
    /// 接口额外给的剩余秒数（仅供显示 / 兜底）。
    public var remainingSeconds: Int?

    public init(
        usedPercent: Double? = nil, status: Int? = nil,
        resetsAt: Date? = nil, remainingSeconds: Int? = nil
    ) {
        self.usedPercent = usedPercent
        self.status = status
        self.resetsAt = resetsAt
        self.remainingSeconds = remainingSeconds
    }

    public var state: State {
        if status == 3 { return .unlimited }
        if status == 2 { return .exhausted }
        if let usedPercent, usedPercent >= 100 { return .exhausted }
        if usedPercent != nil || resetsAt != nil || status == 1 { return .normal }
        return .unknown
    }

    /// 剩余百分比（0…100）；无限制 / 未返回为 nil。
    public var remainingPercent: Double? {
        switch state {
        case .unlimited:
            return nil
        case .exhausted:
            return 0
        default:
            guard let usedPercent else { return nil }
            return max(0, 100 - min(100, max(0, usedPercent)))
        }
    }

    public var hasData: Bool {
        usedPercent != nil || status != nil || resetsAt != nil
    }
}

/// 一次额度查询的结果（只在内存，不写账本）。
public struct QuotaSnapshot: Equatable, Sendable {
    public var plan: QuotaPlan
    public var fiveHour: QuotaWindow
    public var weekly: QuotaWindow
    public var fetchedAt: Date

    public init(
        plan: QuotaPlan, fiveHour: QuotaWindow, weekly: QuotaWindow, fetchedAt: Date
    ) {
        self.plan = plan
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.fetchedAt = fetchedAt
    }
}

/// `meta.quota` 配置（缺省 / 坏值回落 Token Plan）。
public struct QuotaConfig: Equatable, Sendable {
    public static let metaKey = "quota"
    public var plan: QuotaPlan

    public init(plan: QuotaPlan = .tokenPlan) {
        self.plan = plan
    }

    public init?(json: JSONValue) {
        guard let raw = json["plan"]?.stringValue,
              let plan = QuotaPlan(rawValue: raw)
        else { return nil }
        self.plan = plan
    }

    public var json: JSONValue {
        .object(["plan": .string(plan.rawValue)])
    }

    public var canonicalText: String {
        (try? LedgerCodec.encodePayloadText(json)) ?? #"{"plan":"token_plan"}"#
    }

    public static func load(projector: Projector) -> QuotaConfig {
        guard let text = try? projector.metaValue(metaKey),
              let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let config = QuotaConfig(json: json)
        else { return QuotaConfig() }
        return config
    }
}

/// 额度查询失败归类：区分「Key 无效 / 不是订阅 Key / 网络」等，界面按短句提示而不是报红炸。
public enum QuotaError: Error, Equatable, Sendable {
    case missingKey
    /// Key 无效 / 已失效（base_resp 1016、1004、2049 或 HTTP 401）
    case invalidKey
    /// 有 Key 但不能查订阅额度（base_resp 1003 或 HTTP 403：普通按量 Key / 套餐不匹配 / GroupId 不匹配）
    case notSubscription
    /// 已认证但当前账号没有生效中的订阅套餐（base_resp 2062）
    case noSubscription
    case rateLimited
    case server(status: Int)
    case http(status: Int)
    case api(code: Int, message: String)
    case invalidResponse
    case network
    case timeout

    public var message: String {
        switch self {
        case .missingKey:
            return "还没配 MiniMax API key"
        case .invalidKey:
            return "Key 无效或已失效（需要当前套餐的订阅 Key）"
        case .notSubscription:
            return "这把 Key 不能查订阅额度（可能是普通按量 Key，或与套餐不匹配）"
        case .noSubscription:
            return "当前账号没有生效中的订阅套餐（可能已到期或尚未开通）"
        case .rateLimited:
            return "查询太频繁了，稍后再试"
        case .server(let status):
            return "额度服务暂时不可用（HTTP \(status)）"
        case .http(let status):
            return "额度接口返回 HTTP \(status)"
        case .api(let code, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "额度接口返回错误（\(code)）" : "\(trimmed)（\(code)）"
        case .invalidResponse:
            return "额度接口返回了无法解析的数据"
        case .network:
            return "网络连接失败，稍后再试"
        case .timeout:
            return "查询超时，稍后再试"
        }
    }
}

/// MiniMax 订阅额度客户端：按选择的套餐只读查询 5 小时 / 周窗口用量（只走国内接口）。
/// - Token Plan `GET https://api.minimaxi.com/v1/token_plan/remains`（`model_remains[]`：百分比为「剩余」，
///   旧版计数里 `*_usage_count` 实为「剩余」而 `*_total_count` 为总量；备选 www 域名与旧 Coding Plan 路径）；
/// - M Plan `GET https://api.minimax.cn/backend/account/token_plan/remains_percent`
///   （`current_interval_used_percent` / `current_weekly_used_percent` 为「已用」）。
/// 容错解析多种 schema（百分比 / 剩余百分比 / 计数），优先 `model_name == "general"` 行；
/// 失败抛 `QuotaError`；不写账本、不把 Key 打到日志。
public struct MiniMaxQuotaClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let transport: Transport
    private let now: @Sendable () -> Date

    public init(
        session: URLSession = .shared,
        timeout: TimeInterval = 12,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.now = now
        self.transport = { request in
            var req = request
            req.timeoutInterval = timeout
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: req)
            } catch let error as URLError where error.code == .timedOut {
                throw QuotaError.timeout
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                if Task.isCancelled { throw CancellationError() }
                throw QuotaError.network
            } catch {
                throw QuotaError.network
            }
            guard let http = response as? HTTPURLResponse else {
                throw QuotaError.invalidResponse
            }
            return (data, http)
        }
    }

    public init(
        transport: @escaping Transport,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.now = now
    }

    public func fetch(apiKey: String, plan: QuotaPlan) async throws -> QuotaSnapshot {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw QuotaError.missingKey }
        var lastError: QuotaError = .network
        var authError: QuotaError?
        for endpoint in plan.endpoints {
            if Task.isCancelled { throw CancellationError() }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "GET"
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let (data, http) = try await transport(request)
                let status = http.statusCode
                if (200..<300).contains(status) {
                    do {
                        return try Self.parse(data: data, plan: plan, now: now())
                    } catch let error as QuotaError {
                        switch error {
                        case .invalidKey, .notSubscription:
                            // 鉴权 / 套餐不匹配：可能是旧路径或 www 域名端点不同，换下一个路径再试；
                            // 全部路径都拒才判定 Key / 套餐问题。
                            if authError == nil || error == .notSubscription { authError = error }
                            continue
                        case .invalidResponse, .api:
                            // 该域返回了不同 schema / 未知业务码（例如旧路径或代理页）：试下一个
                            lastError = error
                            continue
                        default:
                            throw error
                        }
                    }
                }
                switch status {
                case 401, 403:
                    let error: QuotaError = status == 401 ? .invalidKey : .notSubscription
                    if authError == nil || error == .notSubscription { authError = error }
                    continue
                case 429:
                    throw QuotaError.rateLimited
                case 404:
                    lastError = .http(status: status)
                    continue
                case 500...:
                    lastError = .server(status: status)
                    continue
                default:
                    throw QuotaError.http(status: status)
                }
            } catch let error as QuotaError {
                switch error {
                case .network, .timeout, .server:
                    lastError = error
                    continue
                default:
                    throw error
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = .network
                continue
            }
        }
        if let authError { throw authError }
        throw lastError
    }

    // MARK: - 解析

    /// 解析一次响应（测试直接喂 JSON；业务错误码抛 `QuotaError`）。
    public static func parse(data: Data, plan: QuotaPlan, now: Date) throws -> QuotaSnapshot {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw QuotaError.invalidResponse
        }
        if let base = root["base_resp"] ?? root["baseResp"] {
            if let code = intValue(base["status_code"] ?? base["statusCode"] ?? base["code"]), code != 0 {
                throw mapAPIError(
                    code: code,
                    message: stringValue(base["status_msg"] ?? base["statusMsg"] ?? base["message"])
                )
            }
        }
        let row = try selectRow(root: root)
        let fiveHour = window(
            from: row,
            usedKeys: ["current_interval_used_percent"],
            remainingPercentKeys: ["current_interval_remaining_percent"],
            totalKeys: ["current_interval_total_count"],
            remainingCountKeys: [
                "current_interval_usage_count",
                "current_interval_remaining_count",
                "current_interval_remains_count",
            ],
            usedCountKeys: ["current_interval_used_count"],
            statusKeys: ["current_interval_status"],
            endTimeKeys: ["end_time", "interval_end_time", "current_interval_end_time", "reset_time"],
            remainsKeys: ["remains_time", "interval_remains_time", "current_interval_remains_time"],
            now: now
        )
        let weekly = window(
            from: row,
            usedKeys: ["current_weekly_used_percent"],
            remainingPercentKeys: ["current_weekly_remaining_percent"],
            totalKeys: ["current_weekly_total_count"],
            remainingCountKeys: [
                "current_weekly_usage_count",
                "current_weekly_remaining_count",
                "current_weekly_remains_count",
            ],
            usedCountKeys: ["current_weekly_used_count"],
            statusKeys: ["current_weekly_status"],
            endTimeKeys: ["weekly_end_time", "current_weekly_end_time", "weekly_reset_time"],
            remainsKeys: ["weekly_remains_time", "current_weekly_remains_time"],
            now: now
        )
        guard fiveHour.hasData || weekly.hasData else { throw QuotaError.invalidResponse }
        return QuotaSnapshot(plan: plan, fiveHour: fiveHour, weekly: weekly, fetchedAt: now)
    }

    private static func mapAPIError(code: Int, message: String) -> QuotaError {
        switch code {
        case 1016, 1004, 2049:
            return .invalidKey
        case 1003:
            return .notSubscription
        case 2062:
            return .noSubscription
        case 429:
            return .rateLimited
        default:
            return .api(code: code, message: message)
        }
    }

    /// 从响应里挑出承载窗口数据的对象：优先 `model_remains` 里的 `general` 行（视频等其它池不算），
    /// 其次 `data.model_remains` / `data` / 根对象自身（兼容扁平 schema）。
    private static func selectRow(root: JSONValue) throws -> JSONValue {
        var rows: [JSONValue] = []
        if let list = root["model_remains"]?.arrayValue {
            rows = list
        } else if let data = root["data"] {
            if let list = data["model_remains"]?.arrayValue {
                rows = list
            } else if let list = data.arrayValue {
                rows = list
            } else if data.objectValue != nil {
                return data
            }
        }
        if rows.isEmpty {
            if isFlatQuotaRow(root) { return root }
            if let code = intValue(root["code"] ?? root["status_code"] ?? root["statusCode"]), code != 0 {
                throw mapAPIError(
                    code: code,
                    message: stringValue(root["msg"] ?? root["message"] ?? root["status_msg"])
                )
            }
            throw QuotaError.invalidResponse
        }
        if let general = rows.first(where: { $0["model_name"]?.stringValue == "general" }) {
            return general
        }
        return rows[0]
    }

    private static func isFlatQuotaRow(_ value: JSONValue) -> Bool {
        let keys = [
            "current_interval_used_percent", "current_interval_remaining_percent",
            "current_interval_total_count", "current_interval_usage_count",
            "current_weekly_used_percent", "current_weekly_remaining_percent",
            "current_weekly_total_count", "current_weekly_usage_count",
        ]
        return keys.contains { value[$0] != nil }
    }

    private static func window(
        from row: JSONValue,
        usedKeys: [String],
        remainingPercentKeys: [String],
        totalKeys: [String],
        remainingCountKeys: [String],
        usedCountKeys: [String],
        statusKeys: [String],
        endTimeKeys: [String],
        remainsKeys: [String],
        now: Date
    ) -> QuotaWindow {
        let status = first(statusKeys, in: row).flatMap { value -> Int? in
            if let i = value.intValue { return Int(i) }
            if let s = value.stringValue { return Int(s.trimmingCharacters(in: .whitespaces)) }
            return nil
        }
        let remainsMS = first(remainsKeys, in: row).flatMap(number).flatMap { ms -> Double? in
            ms > 0 ? ms : nil
        }
        let remainingSeconds = remainsMS.map { Int($0 / 1000) }
        var used: Double?
        if status != 3 {
            if let direct = first(usedKeys, in: row).flatMap(percent) {
                used = direct
            } else if let remaining = first(remainingPercentKeys, in: row).flatMap(percent) {
                used = clamp(100 - remaining)
            } else if let total = first(totalKeys, in: row).flatMap(number), total > 0 {
                if let usedCount = first(usedCountKeys, in: row).flatMap(number) {
                    used = clamp(usedCount / total * 100)
                } else if let remainingCount = first(remainingCountKeys, in: row).flatMap(number) {
                    // Token Plan 旧字段：`*_usage_count` 实为「剩余」
                    used = clamp((total - remainingCount) / total * 100)
                }
            }
        }
        var resetsAt = first(endTimeKeys, in: row).flatMap(epochDate)
        if resetsAt == nil, let ms = remainsMS {
            resetsAt = now.addingTimeInterval(ms / 1000)
        }
        return QuotaWindow(
            usedPercent: used, status: status, resetsAt: resetsAt,
            remainingSeconds: remainingSeconds
        )
    }

    private static func first(_ keys: [String], in value: JSONValue) -> JSONValue? {
        for key in keys {
            if let found = value[key] { return found }
        }
        return nil
    }

    private static func stringValue(_ value: JSONValue?) -> String {
        if let s = value?.stringValue { return s }
        if let i = value?.intValue { return "\(i)" }
        return ""
    }

    private static func intValue(_ value: JSONValue?) -> Int? {
        guard let value else { return nil }
        if let i = value.intValue { return Int(i) }
        if let s = value.stringValue { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func number(_ value: JSONValue?) -> Double? {
        guard let value else { return nil }
        switch value {
        case .double(let d): return d
        case .int(let i): return Double(i)
        case .string(let s):
            return Double(s.trimmingCharacters(in: .whitespaces))
        default:
            return nil
        }
    }

    /// 百分比字段：数字或 `"8%"` / `"8.5％"` 字符串 → 0…100（越界夹紧）。
    private static func percent(_ value: JSONValue?) -> Double? {
        guard let value else { return nil }
        let raw: Double?
        switch value {
        case .double(let d):
            raw = d
        case .int(let i):
            raw = Double(i)
        case .string(let s):
            let text = s
                .replacingOccurrences(of: "%", with: "")
                .replacingOccurrences(of: "％", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            raw = Double(text)
        default:
            raw = nil
        }
        guard let raw, raw.isFinite else { return nil }
        return clamp(raw)
    }

    private static func clamp(_ value: Double) -> Double {
        max(0, min(100, value))
    }

    /// 重置时间：Unix 毫秒 / 秒，或 ISO 字符串；0 / 负数 / 不可解析 → nil。
    private static func epochDate(_ value: JSONValue?) -> Date? {
        if let n = number(value) {
            guard n.isFinite, n > 0 else { return nil }
            if n > 100_000_000_000 { return Date(timeIntervalSince1970: n / 1000) }
            if n > 1_000_000_000 { return Date(timeIntervalSince1970: n) }
            return nil
        }
        guard let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: text) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }
}
