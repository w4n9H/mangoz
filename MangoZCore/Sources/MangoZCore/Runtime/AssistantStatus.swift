import Foundation

/// S 状态行（P1 §9）：五种，全部读投影 / 运行时状态，不现推。
public enum AssistantStatus: Equatable, Sendable {
    case idle
    case writing
    case failed(String)
    case missingKey
    case offline

    public var text: String {
        switch self {
        case .idle: return "在的"
        case .writing: return "在写…"
        case .failed(let reason): return "没连上模型：\(reason)"
        case .missingKey: return "还没配 key（打开设置…）"
        case .offline: return "离线"
        }
    }

    public var isAlert: Bool {
        switch self {
        case .idle, .writing: return false
        case .failed, .missingKey, .offline: return true
        }
    }
}
