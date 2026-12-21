import XCTest
@testable import MangoZCore

/// 内存钥匙串驱动（测试不碰真实登录钥匙串）。
final class InMemoryKeychainDriver: KeychainDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    func read(service: String, account: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return storage["\(service)|\(account)"]
    }

    func save(service: String, account: String, data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        storage["\(service)|\(account)"] = data
    }

    func delete(service: String, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: "\(service)|\(account)")
    }
}

final class DeepSeekKeychainTests: XCTestCase {
    func testBothKeysShareSingleVaultEntryNotMangoY() {
        // 两把 key 合在一条 `app.mangoz.vault / v1`（每次重编只授权一次）；
        // 老 service 名只作一次性迁移的读取位置，不共用 MangoY 的 `cn.mangoy.secrets`。
        XCTAssertEqual(KeychainVault.service, "app.mangoz.vault")
        XCTAssertEqual(KeychainVault.account, "v1")
        XCTAssertNotEqual(KeychainVault.service, "cn.mangoy.secrets")
        XCTAssertNotEqual(KeychainVault.service, "cn.mangoy.vault")
        XCTAssertEqual(DeepSeekKeychain.vaultKey, KeychainVault.deepseekKey)
        XCTAssertEqual(MiniMaxKeychain.vaultKey, KeychainVault.minimaxKey)
    }

    func testStoreSaveReadClearWithInMemoryDriver() throws {
        let driver = InMemoryKeychainDriver()
        let store = KeychainStore(service: "test.deepseek", account: "apiKey", driver: driver)
        XCTAssertNil(store.read())
        try store.save("  sk-abc123  ")
        XCTAssertEqual(store.read(), "sk-abc123")
        // 覆盖保存
        try store.save("sk-new")
        XCTAssertEqual(store.read(), "sk-new")
        try store.clear()
        XCTAssertNil(store.read())
        // 清不存在的条目不报错（幂等）
        XCTAssertNoThrow(try store.clear())
    }

    func testStoreRejectsEmptyKeyWithoutWriting() {
        let driver = InMemoryKeychainDriver()
        let store = KeychainStore(service: "test.deepseek", account: "apiKey", driver: driver)
        XCTAssertThrowsError(try store.save("  \n\t ")) { error in
            XCTAssertEqual(error as? KeychainStoreError, .emptyKey)
        }
        XCTAssertNil(store.read())
    }

    func testDeepSeekKeychainEmptySaveRejected() {
        XCTAssertThrowsError(try DeepSeekKeychain.saveAPIKey("  \n ")) { error in
            XCTAssertEqual(error as? KeychainStoreError, .emptyKey)
        }
    }
}
