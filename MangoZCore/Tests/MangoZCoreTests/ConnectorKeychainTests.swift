import XCTest
@testable import MangoZCore

/// 连接器凭证和 API key 共用唯一钥匙串条目 `app.mangoz.vault / v1`（逻辑键 `connectors.mail`），
/// 不再单独占 `app.mangoz.connectors` 条目（一次重编最多只授权一次）。
final class ConnectorKeychainTests: XCTestCase {
    private let creds = MailCredentials(user: "u@qq.com", password: "app-code")

    private func seedVault(_ driver: CountingKeychainDriver, _ object: [String: JSONValue]) {
        let text = (try? LedgerCodec.encodePayloadText(.object(object))) ?? "{}"
        driver.seed(service: KeychainVault.service, account: KeychainVault.account, value: text)
    }

    func testMailLivesInSameVaultEntryAsApiKeys() throws {
        let driver = CountingKeychainDriver()
        seedVault(driver, ["minimax": .string("mm")])
        let store = ConnectorKeychain(driver: driver)
        try store.saveMail(creds)
        // 钥匙串里只有 vault 一条，旧 connectors 条目一次都不碰
        XCTAssertEqual(driver.allKeys(), ["app.mangoz.vault|v1"])
        XCTAssertEqual(driver.readCount(service: "app.mangoz.connectors"), 0)
        let raw = try XCTUnwrap(driver.value(service: KeychainVault.service, account: KeychainVault.account))
        XCTAssertTrue(raw.contains("minimax"))
        XCTAssertTrue(raw.contains("u@qq.com"))
        // 模拟重启：新实例从同一条读回
        let restarted = ConnectorKeychain(driver: driver)
        XCTAssertEqual(restarted.readMail(), creds)
    }

    func testReadsVaultOnlyOncePerProcess() {
        let driver = CountingKeychainDriver()
        seedVault(driver, [
            "minimax": .string("mm"),
            KeychainVault.connectorsKey: .object(["mail": creds.json]),
        ])
        let store = ConnectorKeychain(driver: driver)
        XCTAssertEqual(store.readMail(), creds)
        XCTAssertEqual(store.readMail(), creds)
        XCTAssertEqual(store.readMail(), creds)
        XCTAssertEqual(driver.readCount(service: KeychainVault.service), 1)
        XCTAssertEqual(driver.readCount(service: "app.mangoz.connectors"), 0)
    }

    func testDeleteRemovesMailButKeepsApiKeys() throws {
        let driver = CountingKeychainDriver()
        seedVault(driver, ["minimax": .string("mm")])
        let store = ConnectorKeychain(driver: driver)
        try store.saveMail(creds)
        XCTAssertEqual(store.readMail(), creds)
        try store.deleteMail()
        XCTAssertNil(store.readMail())
        let raw = try XCTUnwrap(driver.value(service: KeychainVault.service, account: KeychainVault.account))
        XCTAssertTrue(raw.contains("minimax"))
        XCTAssertFalse(raw.contains("u@qq.com"))
        XCTAssertEqual(driver.allKeys(), ["app.mangoz.vault|v1"])
    }

    func testDeleteOnlyMailKeepsEmptyVaultEntrySoLegacyNeverResurrects() throws {
        let driver = CountingKeychainDriver()
        let store = ConnectorKeychain(driver: driver)
        try store.saveMail(creds)
        try store.deleteMail()
        XCTAssertNil(store.readMail())
        XCTAssertNotNil(driver.value(service: KeychainVault.service, account: KeychainVault.account))
        let restarted = ConnectorKeychain(driver: driver)
        XCTAssertNil(restarted.readMail())
        XCTAssertEqual(driver.readCount(service: "app.mangoz.connectors"), 0)
    }

    func testGenericConnectorCredentialsShareVault() throws {
        let driver = CountingKeychainDriver()
        let store = ConnectorKeychain(driver: driver)
        let value: JSONValue = .object(["token": .string("t1"), "kind": .string("oauth")])
        try store.saveValue(value, for: "sample")
        XCTAssertEqual(store.readValue(for: "sample"), value)
        XCTAssertNil(store.readValue(for: "missing"))
        XCTAssertEqual(driver.allKeys(), ["app.mangoz.vault|v1"], "通用凭证与 API key 共用同一条目")

        let restarted = ConnectorKeychain(driver: driver)
        XCTAssertEqual(restarted.readValue(for: "sample"), value)
        let raw = try XCTUnwrap(driver.value(service: KeychainVault.service, account: KeychainVault.account))
        XCTAssertTrue(raw.contains("sample"))
        XCTAssertTrue(raw.contains("oauth"))

        try store.deleteValue(for: "sample")
        XCTAssertNil(store.readValue(for: "sample"))
        XCTAssertThrowsError(try store.saveValue(.string("not-object"), for: "bad"))

        let memory = InMemoryConnectorCredentials()
        try memory.saveValue(value, for: "sample")
        XCTAssertEqual(memory.readValue(for: "sample"), value)
        try memory.deleteValue(for: "sample")
        XCTAssertNil(memory.readValue(for: "sample"))
    }
}
