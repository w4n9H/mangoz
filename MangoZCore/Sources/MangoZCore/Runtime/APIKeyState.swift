import Foundation

/// 设置窗的 key 状态行（P1 §9）：已配 / 未配 / 校验失败（最近一次请求 401）。
public enum APIKeyState: String, Equatable, Sendable {
    case configured
    case missing
    case rejected

    public var text: String {
        switch self {
        case .configured: return "已配"
        case .missing: return "未配"
        case .rejected: return "校验失败"
        }
    }

    public var isAlert: Bool { self == .rejected }
}
