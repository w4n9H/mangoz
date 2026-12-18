import XCTest
@testable import MangoZKit

final class KitTests: XCTestCase {
    func testModuleIdentity() {
        XCTAssertEqual(MangoZKitIdentity.module, "MangoZKit")
    }
}
