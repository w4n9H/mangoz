import Foundation

/// 壳行（P5 §7.4 / §7.5）：硬删 / 导出剥离后的占位行
/// `system(op:"scrub", detail:"redacted")` 与 `system(op:"redacted", detail:"export:…")`。
///
/// 壳是合法 8 字段信封：保留原 `seq` 与 `ts`，其余清空；`seq` 空号保留、不重排。
public enum LedgerRedaction {
    public static let scrubOp = "scrub"
    public static let redactedOp = "redacted"
    public static let scrubDetail = "redacted"

    /// 合法壳行：`system` 且 `op ∈ {scrub, redacted}`。
    public static func isShell(_ event: LedgerEvent) -> Bool {
        guard event.type == .system else { return false }
        let payload = SystemPayload(json: event.payload)
        return payload.op == scrubOp || payload.op == redactedOp
    }

    /// 拒绝被 scrub 的行：`forget`（审计）与 `system(start/stop/rebuild/scrub/redacted)`（壳）。
    public static func isProtected(_ event: LedgerEvent) -> Bool {
        switch event.type {
        case .forget:
            return true
        case .system:
            let op = SystemPayload(json: event.payload).op
            return op == "start" || op == "stop" || op == "rebuild" || op == scrubOp || op == redactedOp
        default:
            return false
        }
    }

    /// 壳事件：同 `seq`、同 `ts`，其余清空。
    public static func shellEvent(
        seq: Int64, ts: String, op: String = scrubOp, detail: String = scrubDetail
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .system, source: .system,
            payload: SystemPayload(op: op, detail: detail).json
        )
    }

    /// 把原事件换成壳（同 `seq` / `ts`）。
    public static func shellEvent(
        for original: LedgerEvent, op: String = scrubOp, detail: String = scrubDetail
    ) -> LedgerEvent {
        shellEvent(seq: original.seq, ts: original.ts, op: op, detail: detail)
    }

    /// 壳行字节（单行、键排序、无换行；确定性）。
    public static func shellLine(
        for original: LedgerEvent, op: String = scrubOp, detail: String = scrubDetail
    ) throws -> Data {
        try LedgerCodec.encodeLine(shellEvent(for: original, op: op, detail: detail))
    }
}
