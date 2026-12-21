import XCTest
@testable import MangoZCore

/// 真打 MiniMax 的 smoke：默认跳过；`MANGOZ_LIVE_SMOKE=1` 且 Keychain 已配 key 时才跑（门禁不联网）。
final class MiniMaxLiveSmokeTests: XCTestCase {
    func testLiveMiniMaxRoundTrip() async throws {
        guard ProcessInfo.processInfo.environment["MANGOZ_LIVE_SMOKE"] == "1" else {
            throw XCTSkip("设 MANGOZ_LIVE_SMOKE=1 且 Keychain 有 app.mangoz.vault/v1（minimax 键）时才真打 MiniMax")
        }
        guard let key = MiniMaxKeychain.readAPIKey() else {
            throw XCTSkip("Keychain 未配 \(KeychainVault.service)/\(KeychainVault.account) 的 minimax 键")
        }
        let client = MiniMaxClient(apiKeyProvider: { key })
        let response = try await client.complete(
            ModelRequest(
                model: ModelCatalog.chat,
                messages: [
                    ChatMessage(role: "system", content: "你是测试助手。"),
                    ChatMessage(role: "user", content: "只回两个字：你好"),
                ],
                stream: false
            )
        )
        XCTAssertFalse(response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertGreaterThan(response.usage.prompt, 0)
        XCTAssertGreaterThan(response.usage.completion, 0)
    }
}
