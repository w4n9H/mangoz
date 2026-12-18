import XCTest
@testable import MangoZCore

/// P2b.1 探针结论：三只模型都用 `reasoning_effort`；取值 low/medium/high/xhigh/max；
/// 仅 DeepSeek-Flash 支持关（`none`，实测两次无 reasoning_content）。
final class ThinkingEncodingTests: XCTestCase {
    private let allSupported: [ThinkingLevel] = [.low, .medium, .high, .xhigh, .max]

    func testSupportedLevelsEncodeToReasoningEffort() {
        for requestID in ["MiniMax-M4", "MiniMax-M3.1-Flash"] {
            for level in allSupported {
                let param = ThinkingEncoding.param(requestID: requestID, level: level)
                XCTAssertEqual(param?.field, "reasoning_effort", "\(requestID) \(level.rawValue)")
                XCTAssertEqual(param?.value, .string(level.rawValue), "\(requestID) \(level.rawValue)")
            }
        }
    }

    func testDeepSeekOffEncodesToNone() {
        let off = ThinkingEncoding.param(requestID: "DeepSeek-Flash", level: .off)
        XCTAssertEqual(off?.field, "reasoning_effort")
        XCTAssertEqual(off?.value, .string("none"))
        for level in allSupported {
            XCTAssertEqual(
                ThinkingEncoding.param(requestID: "DeepSeek-Flash", level: level)?.value,
                .string(level.rawValue)
            )
        }
    }

    func testUnsupportedLevelReturnsNil() {
        for level in [ThinkingLevel.off, .minimal] {
            XCTAssertNil(ThinkingEncoding.param(requestID: "MiniMax-M4", level: level))
            XCTAssertNil(ThinkingEncoding.param(requestID: "MiniMax-M3.1-Flash", level: level))
        }
        XCTAssertNil(ThinkingEncoding.param(requestID: "DeepSeek-Flash", level: .minimal))
    }

    func testUnknownModelReturnsNil() {
        XCTAssertNil(ThinkingEncoding.param(requestID: "MiniMax-M3", level: .low))
        XCTAssertNil(ThinkingEncoding.param(requestID: "DeepSeek-Flash-1214", level: .low))
    }

    func testWireParamsMergesSamplingAndThinking() throws {
        let sampling = JSONValue.object(["reasoning_split": .bool(true)])
        let params = try ThinkingEncoding.wireParams(
            requestID: "MiniMax-M4", thinking: .medium, sampling: sampling
        )
        XCTAssertEqual(params, .object([
            "reasoning_split": .bool(true),
            "reasoning_effort": .string("medium"),
        ]))
    }

    func testWireParamsThrowsForUnknownModel() {
        XCTAssertThrowsError(try ThinkingEncoding.wireParams(
            requestID: "MiniMax-M3", thinking: nil, sampling: nil
        )) { error in
            XCTAssertEqual(error as? ModelClientError, .unknownModel(name: "MiniMax-M3"))
        }
    }

    func testWireParamsThrowsForUnsupportedLevel() {
        XCTAssertThrowsError(try ThinkingEncoding.wireParams(
            requestID: "MiniMax-M4", thinking: .off, sampling: nil
        )) { error in
            XCTAssertEqual(
                error as? ModelClientError,
                .unsupportedThinking(model: "MiniMax-M4", level: "off")
            )
        }
    }

    func testWireParamsWithoutThinkingOmitsField() throws {
        let params = try ThinkingEncoding.wireParams(
            requestID: "DeepSeek-Flash", thinking: nil, sampling: JSONValue.object(["reasoning_split": .bool(true)])
        )
        XCTAssertEqual(params, .object(["reasoning_split": .bool(true)]))
    }
}
