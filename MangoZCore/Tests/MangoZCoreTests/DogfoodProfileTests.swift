import XCTest
@testable import MangoZCore

/// P7.2 §7 dogfood 档位与能力表（唯一开关表）。
final class DogfoodProfileTests: XCTestCase {
    func testProfiles() {
        XCTAssertEqual(DogfoodProfile.allCases, [.w1, .w2, .w3, .w4, .steady])
        XCTAssertEqual(DogfoodProfile.w1.title, "W1 只读周")
        XCTAssertEqual(DogfoodProfile.w2.title, "W2 影子周")
        XCTAssertEqual(DogfoodProfile.w3.title, "W3 开口周")
        XCTAssertEqual(DogfoodProfile.w4.title, "W4 伸出去周")
        XCTAssertEqual(DogfoodProfile.steady.title, "稳定")
        XCTAssertEqual(DogfoodProfile.w1.next, .w2)
        XCTAssertEqual(DogfoodProfile.w2.next, .w3)
        XCTAssertEqual(DogfoodProfile.w3.next, .w4)
        XCTAssertEqual(DogfoodProfile.w4.next, .steady)
        XCTAssertEqual(DogfoodProfile.steady.next, .steady)
        for p in DogfoodProfile.allCases {
            XCTAssertFalse(p.title.isEmpty)
            XCTAssertFalse(p.summary.isEmpty)
            XCTAssertEqual(DogfoodProfile(rawValue: p.rawValue), p)
        }
        XCTAssertEqual(DogfoodProfile.w1.rawValue, "w1")
        XCTAssertEqual(DogfoodProfile.steady.rawValue, "steady")
    }

    func testW1Capabilities() {
        let c = CapabilityProfile(stage: .w1)
        XCTAssertFalse(c.connectorRead)
        XCTAssertFalse(c.connectorWrite)
        XCTAssertFalse(c.connectorSubscribe)
        XCTAssertFalse(c.heartbeat)
        XCTAssertFalse(c.heartbeatShadow)
        XCTAssertFalse(c.morningBrief)
        XCTAssertFalse(c.selfScheduledWake)
        XCTAssertFalse(c.promiseDrawer)
        XCTAssertFalse(c.weeklyReview)
        XCTAssertFalse(c.nightlyProposals)
        XCTAssertFalse(c.revisionTools)
        XCTAssertFalse(c.friendDrawer)
        XCTAssertTrue(c.scorecard, "W1 也记分")
        XCTAssertFalse(c.deliverScorecard)
    }

    func testW2Capabilities() {
        let c = CapabilityProfile(stage: .w2)
        XCTAssertTrue(c.connectorRead)
        XCTAssertFalse(c.connectorWrite)
        XCTAssertFalse(c.connectorSubscribe)
        XCTAssertTrue(c.heartbeat)
        XCTAssertTrue(c.heartbeatShadow, "W2 心跳只记不说")
        XCTAssertFalse(c.morningBrief)
        XCTAssertFalse(c.selfScheduledWake)
        XCTAssertFalse(c.promiseDrawer)
        XCTAssertFalse(c.weeklyReview)
        XCTAssertTrue(c.nightlyProposals)
        XCTAssertFalse(c.revisionTools)
        XCTAssertFalse(c.friendDrawer)
        XCTAssertTrue(c.scorecard)
        XCTAssertFalse(c.deliverScorecard)
    }

    func testW3Capabilities() {
        let c = CapabilityProfile(stage: .w3)
        XCTAssertTrue(c.connectorRead)
        XCTAssertFalse(c.connectorWrite)
        XCTAssertFalse(c.connectorSubscribe)
        XCTAssertTrue(c.heartbeat)
        XCTAssertFalse(c.heartbeatShadow)
        XCTAssertTrue(c.morningBrief)
        XCTAssertTrue(c.selfScheduledWake)
        XCTAssertTrue(c.promiseDrawer)
        XCTAssertTrue(c.weeklyReview)
        XCTAssertTrue(c.nightlyProposals)
        XCTAssertFalse(c.revisionTools)
        XCTAssertFalse(c.friendDrawer)
        XCTAssertTrue(c.scorecard)
        XCTAssertTrue(c.deliverScorecard)
    }

    func testW4AndSteadyCapabilities() {
        for stage in [DogfoodProfile.w4, .steady] {
            let c = CapabilityProfile(stage: stage)
            XCTAssertTrue(c.connectorRead, stage.rawValue)
            XCTAssertTrue(c.connectorWrite, stage.rawValue)
            XCTAssertTrue(c.connectorSubscribe, stage.rawValue)
            XCTAssertTrue(c.heartbeat, stage.rawValue)
            XCTAssertFalse(c.heartbeatShadow, stage.rawValue)
            XCTAssertTrue(c.morningBrief, stage.rawValue)
            XCTAssertTrue(c.selfScheduledWake, stage.rawValue)
            XCTAssertTrue(c.promiseDrawer, stage.rawValue)
            XCTAssertTrue(c.weeklyReview, stage.rawValue)
            XCTAssertTrue(c.nightlyProposals, stage.rawValue)
            XCTAssertTrue(c.revisionTools, stage.rawValue)
            XCTAssertTrue(c.friendDrawer, stage.rawValue)
            XCTAssertTrue(c.scorecard, stage.rawValue)
            XCTAssertTrue(c.deliverScorecard, stage.rawValue)
        }
        XCTAssertEqual(CapabilityProfile.steady.stage, .steady)
    }
}
