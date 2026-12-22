import XCTest
@testable import MangoZCore

/// 计数版内存钥匙串驱动：记下每个 service 读 / 写几次，验证「合并成一条」与「迁移后不再回读老条目」。
final class CountingKeychainDriver: KeychainDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var reads: [String: Int] = [:]
    private var writes: [String: Int] = [:]

    func seed(service: String, account: String = "apiKey", value: String) {
        lock.lock(); defer { lock.unlock() }
        storage["\(service)|\(account)"] = Data(value.utf8)
    }

    func value(service: String, account: String = "apiKey") -> String? {
        lock.lock(); defer { lock.unlock() }
        return storage["\(service)|\(account)"].flatMap { String(data: $0, encoding: .utf8) }
    }

    func allKeys() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return storage.keys.sorted()
    }

    func readCount(service: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return reads[service, default: 0]
    }

    func writeCount(service: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return writes[service, default: 0]
    }

    func read(service: String, account: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        reads[service, default: 0] += 1
        return storage["\(service)|\(account)"]
    }

    func save(service: String, account: String, data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        writes[service, default: 0] += 1
        storage["\(service)|\(account)"] = data
    }

    func delete(service: String, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: "\(service)|\(account)")
    }
}

/// 合并钥匙串条目（对齐 MangoX `SecretVault`）：两把 key 共用 `app.mangoz.vault / v1` 一条，
/// 每次重新编译只授权一次（而不是 MiniMax + DeepSeek 各弹一次）。
final class KeychainVaultTests: XCTestCase {
    func testBothKeysLiveInSingleVaultEntry() throws {
        let driver = CountingKeychainDriver()
        let vault = KeychainVault(driver: driver)
        try vault.save("mm-key", for: KeychainVault.minimaxKey)
        try vault.save("ds-key", for: KeychainVault.deepseekKey)
        // 钥匙串里真的只有一条
        XCTAssertEqual(driver.allKeys(), ["app.mangoz.vault|v1"])
        // 模拟重启：新实例从同一条读回两把 key
        let restarted = KeychainVault(driver: driver)
        XCTAssertEqual(restarted.read(KeychainVault.minimaxKey), "mm-key")
        XCTAssertEqual(restarted.read(KeychainVault.deepseekKey), "ds-key")
        XCTAssertEqual(driver.allKeys(), ["app.mangoz.vault|v1"])
    }

    func testVaultReadsKeychainOnlyOncePerProcess() throws {
        let driver = CountingKeychainDriver()
        driver.seed(
            service: KeychainVault.service,
            account: KeychainVault.account,
            value: "{\"minimax\":\"mm\",\"deepseek\":\"ds\"}"
        )
        let vault = KeychainVault(driver: driver)
        XCTAssertEqual(vault.read(KeychainVault.minimaxKey), "mm")
        XCTAssertEqual(vault.read(KeychainVault.minimaxKey), "mm")
        XCTAssertEqual(vault.read(KeychainVault.deepseekKey), "ds")
        XCTAssertEqual(driver.readCount(service: KeychainVault.service), 1)
    }

    func testLegacyEntriesMigrateIntoVaultOnceAndNeverComeBack() throws {
        let driver = CountingKeychainDriver()
        driver.seed(service: "app.mangoz.minimax", value: "old-mm")
        driver.seed(service: "app.mangoz.deepseek", value: "old-ds")
        let vault = KeychainVault(driver: driver)
        XCTAssertEqual(vault.read(KeychainVault.minimaxKey), "old-mm")
        XCTAssertEqual(vault.read(KeychainVault.deepseekKey), "old-ds")
        // 两条老 key 已拷进唯一的 vault 条目（老条目保留不删）
        let stored = try XCTUnwrap(driver.value(service: KeychainVault.service, account: KeychainVault.account))
        XCTAssertTrue(stored.contains("old-mm"))
        XCTAssertTrue(stored.contains("old-ds"))
        XCTAssertEqual(driver.value(service: "app.mangoz.minimax"), "old-mm")
        XCTAssertEqual(driver.value(service: "app.mangoz.deepseek"), "old-ds")
        // 模拟重启：只读 vault 一条，不再碰两条老条目（否则又会多弹两次授权）
        let legacyReadsBefore = (
            driver.readCount(service: "app.mangoz.minimax"),
            driver.readCount(service: "app.mangoz.deepseek")
        )
        let restarted = KeychainVault(driver: driver)
        XCTAssertEqual(restarted.read(KeychainVault.minimaxKey), "old-mm")
        XCTAssertEqual(restarted.read(KeychainVault.deepseekKey), "old-ds")
        XCTAssertEqual(driver.readCount(service: "app.mangoz.minimax"), legacyReadsBefore.0)
        XCTAssertEqual(driver.readCount(service: "app.mangoz.deepseek"), legacyReadsBefore.1)
    }

    func testClearedLegacyKeyDoesNotResurrectFromOldEntries() throws {
        let driver = CountingKeychainDriver()
        driver.seed(service: "app.mangoz.minimax", value: "old-mm")
        driver.seed(service: "app.mangoz.deepseek", value: "old-ds")
        let vault = KeychainVault(driver: driver)
        XCTAssertEqual(vault.read(KeychainVault.deepseekKey), "old-ds")
        try vault.clear(KeychainVault.deepseekKey)
        let restarted = KeychainVault(driver: driver)
        XCTAssertNil(restarted.read(KeychainVault.deepseekKey))
        XCTAssertEqual(restarted.read(KeychainVault.minimaxKey), "old-mm")
    }

    func testClearingOnlyKeyKeepsEmptyVaultEntrySoLegacyStaysDead() throws {
        let driver = CountingKeychainDriver()
        driver.seed(service: "app.mangoz.deepseek", value: "old-ds")
        let vault = KeychainVault(driver: driver)
        XCTAssertEqual(vault.read(KeychainVault.deepseekKey), "old-ds")
        try vault.clear(KeychainVault.deepseekKey)
        // 条目还在（空 JSON 字典），不是删掉——否则下次启动会再从老条目迁回来
        XCTAssertNotNil(driver.value(service: KeychainVault.service, account: KeychainVault.account))
        let restarted = KeychainVault(driver: driver)
        XCTAssertNil(restarted.read(KeychainVault.deepseekKey))
        XCTAssertEqual(driver.readCount(service: "app.mangoz.deepseek"), 1)
    }

    func testEmptySaveRejectedWithoutTouchingKeychain() {
        let driver = CountingKeychainDriver()
        let vault = KeychainVault(driver: driver)
        XCTAssertThrowsError(try vault.save("  \n\t ", for: KeychainVault.minimaxKey)) { error in
            XCTAssertEqual(error as? KeychainStoreError, .emptyKey)
        }
        XCTAssertTrue(driver.allKeys().isEmpty)
        XCTAssertEqual(driver.readCount(service: KeychainVault.service), 0)
    }

    func testBothKeychainFacadesPointAtSameVault() {
        XCTAssertEqual(KeychainVault.service, "app.mangoz.vault")
        XCTAssertEqual(KeychainVault.account, "v1")
        XCTAssertEqual(MiniMaxKeychain.vaultKey, KeychainVault.minimaxKey)
        XCTAssertEqual(DeepSeekKeychain.vaultKey, KeychainVault.deepseekKey)
        // 老 service 名只作迁移读取位置
        XCTAssertEqual(MiniMaxKeychain.service, "app.mangoz.minimax")
        XCTAssertEqual(DeepSeekKeychain.service, "app.mangoz.deepseek")
        XCTAssertEqual(MiniMaxKeychain.account, "apiKey")
        XCTAssertEqual(DeepSeekKeychain.account, "apiKey")
        // 连接器凭证也在这唯一一条里（逻辑键 connectors.mail），不再单独占条目
        XCTAssertEqual(ConnectorKeychain.service, KeychainVault.service)
        XCTAssertEqual(ConnectorKeychain.account, KeychainVault.account)
        XCTAssertEqual(ConnectorKeychain.vaultKey, KeychainVault.connectorsKey)
    }
}
