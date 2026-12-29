import Foundation

/// 四档 effect（按效果分、不按工具名分；`[T §01]` / P0 D4）。
///
/// 同一 effect 同一待遇：read 自动 / write 工作区内自动、出区或删东西先确认 /
/// external 每次一张确认卡带预览 + 回执 / irreversible 双确认。
public enum Effect: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case read, write, external, irreversible
}

/// 闸门门槛（`ToolSpec.gate`，`[R §04]`）。
///
/// - `auto`：直接做，不等你（read 档；`job` 的 cancel 这类停自己起的活）
/// - `inWorkspace`：工作区内自动；出工作区先确认（`write` / `edit`）
/// - `confirm`：每次一张审批卡（`external`、`trash`、`job` 的 start、`shell_run` 写类）
/// - `doubleConfirm`：双确认（`irreversible`）
public enum GatePolicy: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case auto, inWorkspace, confirm, doubleConfirm
}

/// 工具失败 / 拒绝的归类（`[R §07]` 七种；写进 `tool_result.error_kind`）。
public enum ToolErrorKind: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case net
    case rateLimit = "rate_limit"
    case timeout
    case toolInvalidArgs = "tool_invalid_args"
    case toolFailed = "tool_failed"
    case cancelled
    case budgetExceeded = "budget_exceeded"
}

/// `tool_result.status`（P3 设计 §7.2 七值）。
public enum ToolResultStatus: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case ok
    case denied
    case pendingApproval = "pending_approval"
    case pendingAnswer = "pending_answer"
    case error
    case timeout
    case cancelled
}

/// 一个工具（注册表项）：名字、一句话说明、参数 JSON Schema、effect、闸门、超时。
///
/// 注册表启动时校验（`ToolRegistry.assert()`）：名字唯一、schema 是对象、effect 非空、
/// gate 与 effect 相容、禁名不存在。
public struct ToolSpec: Equatable, Sendable {
    /// 全局唯一：`read` / `narrative_read` / `generate_image` ……
    public let name: String
    /// 一句话；给模型看（进 `tools[].function.description`），也直接显示在界面上
    public let summary: String
    /// 参数 schema，直接进 `tools[].function.parameters`（`JSONSchema`）
    public let schema: JSONSchema
    /// 静态 effect（`dynamicEffect == true` 时只是基线占位，见下）
    public let effect: Effect
    /// 闸门门槛（`dynamicEffect == true` 时留 `.auto`，实际由 `effectOf(args)` 决定）
    public let gate: GatePolicy
    /// 单工具超时（秒）；`job` 10 s、`generate_image` 620 s（H3 最长 600 s + 20 s）等按表
    public let timeoutSeconds: Int
    /// 内容决定 effect 的工具（`shell_run` / `job`）：P3.3 `effectOf(args)` 判 read/write/irreversible；
    /// 静态 `effect`/`gate` 只是占位（`.read` + `.auto`），lint 对它豁免 gate 相容检查。
    public let dynamicEffect: Bool

    public init(
        name: String,
        summary: String,
        schema: JSONSchema,
        effect: Effect,
        gate: GatePolicy,
        timeoutSeconds: Int,
        dynamicEffect: Bool = false
    ) {
        self.name = name
        self.summary = summary
        self.schema = schema
        self.effect = effect
        self.gate = gate
        self.timeoutSeconds = timeoutSeconds
        self.dynamicEffect = dynamicEffect
    }

    /// 进请求 `tools[]` 的 OpenAI function 形状。
    public var wire: JSONValue {
        .object([
            "type": .string("function"),
            "function": .object([
                "name": .string(name),
                "description": .string(summary),
                "parameters": schema.json,
            ]),
        ])
    }
}

/// 手写 loop 的工具执行口（P3.4）：`AgentRuntime` 只依赖这两件事——
/// 执行一条工具（落 `tool_call` / `tool_result` / 可选 `approval`）与判断是否只读类（可并发批）。
/// 生产实现是 `ToolExecutor`；测试可包一层记录并发度 / 注入延迟。
public protocol ToolRunning: Sendable {
    func execute(
        callID: String, tool: String, arguments: JSONValue, turn: String?
    ) async throws -> ToolExecution

    /// 只读批（最多 4 并发）判定：`read` 档且 `gate == .auto`；动态 effect 按真实参数判。
    func isReadOnly(tool: String, arguments: JSONValue) -> Bool

    /// 批准后执行（P3.5 `runApproved`）：跳过确认卡（已批），仍重新校参数 / 过硬边界；
    /// 落 `tool_result(approval: <id>, receipt_id: rcpt_<id>)`。`approvalSeq` 写进新 `tool_call.origin_seq`。
    func executeApproved(
        approvalID: String,
        callID: String,
        tool: String,
        arguments: JSONValue,
        turn: String?,
        approvalSeq: Int64?
    ) async throws -> ToolExecution

    /// 醒来回合只读闸（P4.5）：写 / 外部 / 不可逆调用不执行，只落 `tool_call` +
    /// `tool_result(error, "醒来回合只读…")`。默认实现给测试假执行器用（不落账）。
    func rejectWakeTool(
        callID: String,
        tool: String,
        arguments: JSONValue,
        turn: String?
    ) async throws -> ToolExecution

    /// 当前是否「允许完全访问」模式（`meta.access == full_access`）：醒来回合只读闸在此模式下放开。
    func allowsFullAccess() -> Bool

    /// P9.2：当前是否属于「免确认卡」档位（完全访问，或时间盒 30 分钟有效期内）：醒来回合只读闸对这两档放开。
    func allowsElevatedAccess() -> Bool
}

public extension ToolRunning {
    /// 默认：普通模式。
    func allowsFullAccess() -> Bool { false }

    /// 默认：退回 `allowsFullAccess()`（测试假执行器只实现完全访问也能跑）。
    func allowsElevatedAccess() -> Bool { allowsFullAccess() }

    /// 默认：不支持批准后执行（测试用的假执行器不实现也不会崩；生产实现是 `ToolExecutor`）。
    func executeApproved(
        approvalID: String,
        callID: String,
        tool: String,
        arguments: JSONValue,
        turn: String?,
        approvalSeq: Int64?
    ) async throws -> ToolExecution {
        ToolExecution(
            status: .error, content: "", summary: "",
            message: "这个执行器不支持批准后执行", errorKind: .toolFailed,
            approvalID: approvalID
        )
    }

    func rejectWakeTool(
        callID: String,
        tool: String,
        arguments: JSONValue,
        turn: String?
    ) async throws -> ToolExecution {
        let message = "醒来回合只读：\(tool) 不能在这里调用，只允许 read 档工具、wake_schedule、self_note 和 wake_manage"
        return ToolExecution(
            status: .error, content: "", summary: "",
            message: message, errorKind: .toolFailed, modelContent: message
        )
    }
}
