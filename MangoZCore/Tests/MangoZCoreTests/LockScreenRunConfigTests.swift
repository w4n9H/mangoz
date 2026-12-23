import XCTest
import MangoZKit
@testable import MangoZCore

/// 设置层「允许锁屏运行」：三档文案与 `system(config, key:"power")` 配置编解码。
final class LockScreenRunConfigTests: XCTestCase {
    func testModesAndCopyAreStable() {
        XCTAssertEqual(LockScreenRunMode.allCases, [.off, .keepAwake, .keepDisplayOn])
        XCTAssertEqual(LockScreenRunMode.off.title, "关闭")
        XCTAssertEqual(LockScreenRunMode.keepAwake.title, "熄屏后保持唤醒")
        XCTAssertEqual(LockScreenRunMode.keepDisplayOn.title, "保持屏幕常亮")
        XCTAssertTrue(LockScreenRunMode.off.detail.contains("正常休眠"))
        XCTAssertTrue(LockScreenRunMode.keepAwake.detail.contains("屏幕会正常熄灭"))
        XCTAssertTrue(LockScreenRunMode.keepAwake.detail.contains("较省电"))
        XCTAssertTrue(LockScreenRunMode.keepDisplayOn.detail.contains("屏幕不会熄灭"))
        XCTAssertTrue(LockScreenRunMode.keepDisplayOn.detail.contains("较耗电"))
        XCTAssertEqual(LockScreenRunMode(rawValue: "keep_awake"), .keepAwake)
        XCTAssertEqual(LockScreenRunMode(rawValue: "keep_display_on"), .keepDisplayOn)
    }

    func testConfigDefaultsAndJSONRoundtrip() {
        XCTAssertEqual(LockScreenRunConfig().mode, .keepAwake, "默认熄屏后保持唤醒（与 WorkBuddy 同名设置一致）")
        for mode in LockScreenRunMode.allCases {
            let config = LockScreenRunConfig(mode: mode)
            XCTAssertEqual(LockScreenRunConfig(json: config.json), config)
        }
        XCTAssertNil(LockScreenRunConfig(json: .object(["mode": .string("nope")])))
        XCTAssertNil(LockScreenRunConfig(json: .object([:])))
        XCTAssertTrue(LockScreenRunConfig(mode: .keepDisplayOn).canonicalText.contains("keep_display_on"))
    }

    func testConfigFoldsIntoMetaAndBadValueKeepsPrevious() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-lock-screen-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projector = try Projector(databaseURL: root.appending(path: "db/mangoz.sqlite"))
        XCTAssertEqual(LockScreenRunConfig.load(projector: projector), LockScreenRunConfig(), "无配置读默认")

        func config(_ seq: Int64, _ key: String, _ value: JSONValue) -> LedgerEvent {
            LedgerEvent(
                seq: seq, ts: "2026-12-23T10:00:0\(seq).000+08:00", type: .system, source: .system,
                payload: SystemPayload(op: "config", detail: "", key: key, value: value).json
            )
        }

        try projector.apply([config(1, "power", .object(["mode": .string("keep_display_on")]))])
        XCTAssertEqual(LockScreenRunConfig.load(projector: projector).mode, .keepDisplayOn)
        XCTAssertEqual(
            try projector.metaValue("power"),
            LockScreenRunConfig(mode: .keepDisplayOn).canonicalText
        )

        // 坏值忽略：保留旧值
        try projector.apply([
            config(2, "power", .object(["mode": .string("nope")])),
            config(3, "power", .object(["mode": .string("off")])),
        ])
        XCTAssertEqual(LockScreenRunConfig.load(projector: projector).mode, .off)
        XCTAssertEqual(
            try projector.metaValue("power"),
            LockScreenRunConfig(mode: .off).canonicalText
        )
    }
}
