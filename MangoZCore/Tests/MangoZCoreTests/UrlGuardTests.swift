import XCTest
import MangoZKit

/// P3.3：UrlGuard（外发前本地预检）。
final class UrlGuardTests: XCTestCase {
    func testValidPublicURLsPass() throws {
        XCTAssertEqual(try UrlGuard.validate("https://example.com/page?a=1").host, "example.com")
        XCTAssertEqual(try UrlGuard.validate("  http://www.weather.com.cn/x  ").host, "www.weather.com.cn")
        XCTAssertNoThrow(try UrlGuard.validate("https://[2001:4860:4860::8888]/"))
    }

    func testSchemeAndShapeRejected() {
        XCTAssertThrowsError(try UrlGuard.validate("")) { XCTAssertEqual($0 as? UrlGuardError, .empty) }
        XCTAssertThrowsError(try UrlGuard.validate("ftp://example.com")) { XCTAssertEqual($0 as? UrlGuardError, .scheme("ftp")) }
        XCTAssertThrowsError(try UrlGuard.validate("example.com")) { XCTAssertEqual($0 as? UrlGuardError, .notAbsolute) }
        XCTAssertThrowsError(try UrlGuard.validate("https://")) { XCTAssertEqual($0 as? UrlGuardError, .noHost) }
        let long = "https://example.com/" + String(repeating: "a", count: 8200)
        XCTAssertThrowsError(try UrlGuard.validate(long)) {
            XCTAssertEqual($0 as? UrlGuardError, .tooLong(long.count))
        }
    }

    func testCredentialsRejected() {
        XCTAssertThrowsError(try UrlGuard.validate("https://user:pass@example.com/x")) {
            XCTAssertEqual($0 as? UrlGuardError, .credentials)
        }
        XCTAssertThrowsError(try UrlGuard.validate("https://user@example.com/x")) {
            XCTAssertEqual($0 as? UrlGuardError, .credentials)
        }
    }

    func testInternalHostsRejected() {
        let hosts = [
            "localhost", "127.0.0.1", "127.1", "2130706433", "0x7f.0.0.1", "0177.0.0.1",
            "0.0.0.0", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1",
            "169.254.1.1", "100.64.0.1", "printer.local", "x.internal", "nas.lan",
            "[::1]", "[fe80::1]", "[::ffff:127.0.0.1]", "127.0.0.1.", "0x7f000001",
        ]
        for host in hosts {
            let url = "http://\(host)/x"
            XCTAssertThrowsError(try UrlGuard.validate(url), "应拒绝内网地址 \(url)") { error in
                guard case .internalHost = error as? UrlGuardError else {
                    return XCTFail("\(url) 应是 internalHost，得到 \(error)")
                }
            }
        }
    }

    func testPublicNumericAndIPv6Pass() {
        XCTAssertNoThrow(try UrlGuard.validate("http://8.8.8.8/"))
        XCTAssertNoThrow(try UrlGuard.validate("http://172.15.0.1/"))
        XCTAssertNoThrow(try UrlGuard.validate("http://11.0.0.1/"))
        XCTAssertNoThrow(try UrlGuard.validate("https://[2400:cb00::1]/"))
    }
}
