import XCTest
@testable import MangoZCore

final class BlobStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-blob-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testPutIsContentAddressedAndReadRoundTrips() throws {
        let store = BlobStore(root: root)
        let data = Data("fake-png-bytes".utf8)
        let ref = try store.put(data: data, mime: "image/png")
        XCTAssertEqual(ref.sha256, BlobStore.sha256Hex(data))
        XCTAssertEqual(ref.sha256.count, 64)
        XCTAssertEqual(ref.bytes, data.count)
        XCTAssertEqual(ref.mime, "image/png")
        XCTAssertEqual(store.url(for: ref).lastPathComponent, ref.sha256)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.url(for: ref).path))
        XCTAssertEqual(store.read(ref), data)
        XCTAssertTrue(store.exists(ref))
        XCTAssertEqual(ref.json.string("sha256"), ref.sha256)
        XCTAssertEqual(BlobRef(json: ref.json), ref)
    }

    func testPutSameContentTwiceIsIdempotent() throws {
        let store = BlobStore(root: root)
        let data = Data("same".utf8)
        let a = try store.put(data: data, mime: "image/jpeg")
        let attrs1 = try FileManager.default.attributesOfItem(atPath: store.url(for: a).path)
        let b = try store.put(data: data, mime: "image/jpeg")
        let attrs2 = try FileManager.default.attributesOfItem(atPath: store.url(for: b).path)
        XCTAssertEqual(a, b)
        XCTAssertEqual((attrs1[.modificationDate] as? Date), (attrs2[.modificationDate] as? Date))
    }

    func testReadMissingReturnsNil() throws {
        let store = BlobStore(root: root)
        let ref = BlobRef(sha256: String(repeating: "a", count: 64), bytes: 3, mime: "image/png")
        XCTAssertNil(store.read(ref))
        XCTAssertFalse(store.exists(ref))
    }

    func testBlobRefJSONIsStrictOnMissingSha() {
        XCTAssertNil(BlobRef(json: .object(["bytes": .int(3), "mime": .string("image/png")])))
        XCTAssertNil(BlobRef(json: .object(["sha256": .string("")])))
        let ref = BlobRef(json: .object([
            "sha256": .string("abc"), "bytes": .int(2), "mime": .string("image/png"),
        ]))
        XCTAssertEqual(ref, BlobRef(sha256: "abc", bytes: 2, mime: "image/png"))
    }
}
