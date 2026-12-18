import XCTest
@testable import MangoZCore

/// P2b.1 探针产物（2026-12-18 真 key 实测 `GET /v1/models` + `POST /v1/chat/completions`）。
final class ModelCatalogTests: XCTestCase {
    func testCatalogHasThreeOfficialModels() {
        XCTAssertEqual(ModelCatalog.all.map(\.displayName), ["M4", "DeepSeek-Flash-1214", "M3.1-Flash"])
        XCTAssertEqual(
            ModelCatalog.all.map(\.requestID),
            ["MiniMax-M4", "DeepSeek-Flash", "MiniMax-M3.1-Flash"]
        )
        XCTAssertEqual(Set(ModelCatalog.all.map(\.requestID)).count, 3)
    }

    func testLegacyConstantsMatchRequestIDs() {
        XCTAssertEqual(ModelCatalog.chat, "MiniMax-M4")
        XCTAssertEqual(ModelCatalog.flash, "MiniMax-M3.1-Flash")
    }

    func testSupportedThinkingSubsetAndDefaultSupported() {
        for spec in ModelCatalog.all {
            XCTAssertFalse(spec.supportedThinking.isEmpty, "\(spec.displayName) 支持档不能为空")
            XCTAssertTrue(Set(spec.supportedThinking).isSubset(of: Set(ThinkingLevel.allCases)))
            XCTAssertTrue(spec.supportedThinking.contains(spec.defaultThinking), "\(spec.displayName) 默认档必须受支持")
            XCTAssertEqual(spec.supportedThinking, spec.supportedThinking.sorted())
        }
    }

    /// 探针读数：三只都只接受 low/medium/high/xhigh/max（服务端 allowed 列表）；
    /// `minimal` 服务端 allowed 未列（按未支持处理）；只有 DeepSeek-Flash 允许 off（`reasoning_effort: "none"`）。
    func testProbedSupportedLevelsAndDefaults() {
        let m4 = ModelCatalog.spec(requestID: "MiniMax-M4")
        XCTAssertEqual(m4?.supportedThinking, [.low, .medium, .high, .xhigh, .max])
        XCTAssertEqual(m4?.defaultThinking, .medium)

        let ds = ModelCatalog.spec(requestID: "DeepSeek-Flash")
        XCTAssertEqual(ds?.supportedThinking, [.off, .low, .medium, .high, .xhigh, .max])
        XCTAssertEqual(ds?.defaultThinking, .low)

        let m31 = ModelCatalog.spec(requestID: "MiniMax-M3.1-Flash")
        XCTAssertEqual(m31?.supportedThinking, [.low, .medium, .high, .xhigh, .max])
        XCTAssertEqual(m31?.defaultThinking, .low)
    }

    func testLookupByRequestIDAndDisplayName() {
        XCTAssertEqual(ModelCatalog.spec(requestID: "DeepSeek-Flash")?.displayName, "DeepSeek-Flash-1214")
        XCTAssertEqual(ModelCatalog.spec(displayName: "M4")?.requestID, "MiniMax-M4")
        XCTAssertNil(ModelCatalog.spec(requestID: "MiniMax-M3"))
        XCTAssertNil(ModelCatalog.spec(requestID: "DeepSeek-Flash-1214"))
        XCTAssertNil(ModelCatalog.spec(displayName: "不存在"))
    }

    func testPolicyHelpers() {
        let m4 = ModelCatalog.spec(requestID: "MiniMax-M4")!
        XCTAssertTrue(m4.supports(.high))
        XCTAssertFalse(m4.supports(.off))
        XCTAssertFalse(m4.supports(.minimal))
        XCTAssertEqual(ModelCatalog.clamp(.off, for: m4), .medium, "不支持 → 回落默认档")
        XCTAssertEqual(ModelCatalog.clamp(.xhigh, for: m4), .xhigh)
        XCTAssertEqual(ThinkingLevel.displayName(.off), "关")
        XCTAssertEqual(ThinkingLevel.displayName(.minimal), "极简")
        XCTAssertEqual(ThinkingLevel.displayName(.low), "低")
        XCTAssertEqual(ThinkingLevel.displayName(.medium), "中")
        XCTAssertEqual(ThinkingLevel.displayName(.high), "高")
        XCTAssertEqual(ThinkingLevel.displayName(.xhigh), "超高")
        XCTAssertEqual(ThinkingLevel.displayName(.max), "最高")
    }
}
