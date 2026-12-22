import XCTest
@testable import MangoZCore

/// 连接器凭证（`app.mangoz.connectors / v1`）：进程内只读一次（避免每次刷新/启动都弹钥匙串授权）。
final class ConnectorKeychainTests: XCTestCase {
    private let creds = MailCredentials(user: "u@qq.com", password: "app-code")

    private func seed(_ driver: CountingKeychainDriver, _ credentials: MailCredentials) {
        let text = (try? LedgerCodec.encodePayloadText(.object(["mail": credentials.json]))) ?? "{}"
        driver.seed(service: ConnectorKeychain.service, account: ConnectorKeychain.account, value: text)
    }

    func testReadsKeychainOnlyOncePerProcess() {
        let driver = CountingKeychainDriver()
        seed(driver, creds)
        let store = ConnectorKeychain(driver: driver)
        XCTAssertEqual(store.readMail(), creds)
        XCTAssertEqual(store.readMail(), creds)
        XCTAssertEqual(store.readMail(), creds)
        XCTAssertEqual(driver.readCount(service: ConnectorKeychain.service), 1)
    }

    func testSaveRoundTripUpdatesCache() throws {
        let driver = CountingKeychainDriver()
        let store = ConnectorKeychain(driver: driver)
        XCTAssertNil(store.readMail())
        try store.saveMail(creds)
        XCTAssertEqual(store.readMail(), creds)
        XCTAssertEqual(store.readMail(), creds)
        XCTAssertEqual(driver.readCount(service: ConnectorKeychain.service), 1)
        XCTAssertEqual(driver.writeCount(service: ConnectorKeychain.service), 1)
        // 模拟重启：新实例从钥匙串读回
        let restarted = ConnectorKeychain(driver: driver)
        XCTAssertEqual(restarted.readMail(), creds)
    }

    func testDeleteRemovesEntryAndCache() throws {
        let driver = CountingKeychainDriver()
        let store = ConnectorKeychain(driver: driver)
        try store.saveMail(creds)
        try store.deleteMail()
        XCTAssertNil(store.readMail())
        XCTAssertNil(driver.value(service: ConnectorKeychain.service, account: ConnectorKeychain.account))
        XCTAssertTrue(driver.allKeys().isEmpty)
    }
}
