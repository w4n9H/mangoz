import Foundation

/// 四周 dogfood 档位（`meta.eval.profile`；缺省 `.steady` = 与 P6 行为逐项一致）。
public enum DogfoodProfile: String, Codable, Equatable, CaseIterable, Sendable {
    case w1
    case w2
    case w3
    case w4
    case steady

    public var title: String {
        switch self {
        case .w1: return "W1 只读周"
        case .w2: return "W2 影子周"
        case .w3: return "W3 开口周"
        case .w4: return "W4 伸出去周"
        case .steady: return "稳定"
        }
    }

    public var summary: String {
        switch self {
        case .w1: return "只读问答 + 记分卡；连接器 / 心跳 / 简报 / 自定唤醒 / 修订全关"
        case .w2: return "心跳只记不说；连接器只读；夜间提案只挂待审"
        case .w3: return "清晨简报 / 自定唤醒 / 承诺 / 周记 / 记分卡送报；连接器写仍关"
        case .w4: return "连接器写（审批卡）/ 朋友抽屉 / 成长修订全开"
        case .steady: return "与 P6 一致：全部既有能力照旧"
        }
    }

    public var next: DogfoodProfile {
        switch self {
        case .w1: return .w2
        case .w2: return .w3
        case .w3: return .w4
        case .w4: return .steady
        case .steady: return .steady
        }
    }
}

/// 能力档开关表（唯一判断点；`DogfoodProfile` 派生，不散落 if）。
public struct CapabilityProfile: Equatable, Sendable {
    public let stage: DogfoodProfile
    public let connectorRead: Bool
    public let connectorWrite: Bool
    public let heartbeat: Bool
    public let heartbeatShadow: Bool
    public let morningBrief: Bool
    public let selfScheduledWake: Bool
    public let promiseDrawer: Bool
    public let weeklyReview: Bool
    public let nightlyProposals: Bool
    public let revisionTools: Bool
    public let friendDrawer: Bool
    public let scorecard: Bool
    /// W3 起周报单独发一条 `assistant_message(kind:"scorecard")`
    public let deliverScorecard: Bool

    public init(stage: DogfoodProfile) {
        self.stage = stage
        switch stage {
        case .w1:
            connectorRead = false; connectorWrite = false
            heartbeat = false; heartbeatShadow = false
            morningBrief = false; selfScheduledWake = false
            promiseDrawer = false; weeklyReview = false
            nightlyProposals = false; revisionTools = false
            friendDrawer = false; scorecard = true; deliverScorecard = false
        case .w2:
            connectorRead = true; connectorWrite = false
            heartbeat = true; heartbeatShadow = true
            morningBrief = false; selfScheduledWake = false
            promiseDrawer = false; weeklyReview = false
            nightlyProposals = true; revisionTools = false
            friendDrawer = false; scorecard = true; deliverScorecard = false
        case .w3:
            connectorRead = true; connectorWrite = false
            heartbeat = true; heartbeatShadow = false
            morningBrief = true; selfScheduledWake = true
            promiseDrawer = true; weeklyReview = true
            nightlyProposals = true; revisionTools = false
            friendDrawer = false; scorecard = true; deliverScorecard = true
        case .w4, .steady:
            connectorRead = true; connectorWrite = true
            heartbeat = true; heartbeatShadow = false
            morningBrief = true; selfScheduledWake = true
            promiseDrawer = true; weeklyReview = true
            nightlyProposals = true; revisionTools = true
            friendDrawer = true; scorecard = true; deliverScorecard = true
        }
    }

    public static let steady = CapabilityProfile(stage: .steady)

    /// 连接器订阅工具只在 W4 / steady 开放（W2–W3 事件由连接时默认订阅提供）。
    public var connectorSubscribe: Bool { connectorWrite }
}
