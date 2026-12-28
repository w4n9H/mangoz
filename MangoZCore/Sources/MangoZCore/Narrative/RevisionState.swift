import Foundation

/// 冻结判定（P2 §6 / §8.5）：最后一个 `growth(freeze|unfreeze)` 说了算；没有则未冻结。
public enum RevisionState {
    public static func isFrozen(events: [LedgerEvent]) -> Bool {
        for event in events.sorted(by: { $0.seq > $1.seq }) where event.type == .growth {
            let payload = GrowthPayload(json: event.payload)
            if payload.op == "freeze" { return true }
            if payload.op == "unfreeze" { return false }
        }
        return false
    }

    /// 投影直查（P10.5）：只看最后一条 `growth(freeze|unfreeze)`，不读全量事件。
    public static func isFrozen(projector: Projector) throws -> Bool {
        try projector.lastGrowthFreezeOp() == "freeze"
    }
}
