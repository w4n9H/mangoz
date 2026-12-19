import XCTest
@testable import MangoZCore

final class SnapshotStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-snap-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func document(hash: String, text: String = "早") -> SnapshotDocument {
        SnapshotDocument(
            hash: hash, systemVersion: "p1-draft", model: ModelCatalog.chat,
            messages: [
                ChatMessage(role: "system", content: "sys"),
                ChatMessage(role: "user", content: "【此刻】2026-12-18 09:31 · 渠道 S\n\n【用户说】\(text)"),
            ],
            blocks: [.init(name: "system", tokens: 1), .init(name: "history", tokens: 0), .init(name: "current", tokens: 12)]
        )
    }

    func testGzipRoundTripAndMagicHeader() throws {
        let original = Data("今天天气不错，适合睡懒觉。".utf8)
        let compressed = try Gzip.compress(original)
        XCTAssertEqual(Array(compressed.prefix(2)), [0x1F, 0x8B], "gzip 魔数")
        XCTAssertNotEqual(compressed, original)
        XCTAssertEqual(try Gzip.decompress(compressed), original)

        let empty = Data()
        XCTAssertEqual(try Gzip.decompress(try Gzip.compress(empty)), empty)
    }

    func testWriteReadAndDedupeByHash() throws {
        let store = SnapshotStore(directory: root)
        let doc = document(hash: String(repeating: "ab", count: 32))
        let url = try store.write(doc)
        XCTAssertEqual(url.lastPathComponent, String(repeating: "ab", count: 8) + ".json.gz")
        XCTAssertEqual(try store.read(hash: doc.hash), doc)

        let marker = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01
        try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: url.path)
        let again = try store.write(doc)
        XCTAssertEqual(again, url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.modificationDate] as? Date), marker, "同 hash 不得重写")
        XCTAssertEqual(try store.read(hash: String(repeating: "ff", count: 32)), nil)
    }

    func testDefaultsAre200And30Days() {
        let store = SnapshotStore(directory: root)
        XCTAssertEqual(store.maxCount, 200)
        XCTAssertEqual(store.maxAge, 30 * 24 * 3600)
    }

    func testPruneRemovesOldAndOverflowFiles() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = SnapshotStore(directory: root, maxCount: 2, maxAge: 30 * 24 * 3600)
        let fm = FileManager.default

        let ages: [(String, TimeInterval)] = [
            ("aaaa000000000001", -3600),          // 最近 → 留
            ("aaaa000000000002", -7200),          // 第二近 → 留
            ("aaaa000000000003", -10800),         // 超数量 → 删
            ("aaaa000000000004", -40 * 86400),    // 超龄 → 删
            ("aaaa000000000005", -31 * 86400),    // 超龄 → 删
        ]
        for (prefix, offset) in ages {
            let url = try store.write(document(hash: prefix + String(repeating: "0", count: 48)))
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(offset)], ofItemAtPath: url.path)
        }
        let stray = root.appending(path: "notes.txt")
        try Data("keep me".utf8).write(to: stray)

        let removed = try store.prune(now: now)
        XCTAssertEqual(removed.map(\.lastPathComponent).sorted(), [
            "aaaa000000000003.json.gz", "aaaa000000000004.json.gz", "aaaa000000000005.json.gz",
        ])
        let remaining = try fm.contentsOfDirectory(atPath: root.path).sorted()
        XCTAssertEqual(remaining, [
            "aaaa000000000001.json.gz", "aaaa000000000002.json.gz", "notes.txt",
        ])
    }

    func testPruneOnMissingDirectoryIsNoOp() throws {
        let store = SnapshotStore(directory: root.appending(path: "does-not-exist"))
        XCTAssertEqual(try store.prune(now: Date()), [])
    }

    // MARK: - P2b.3 thinking / request_params

    func testDocumentCarriesThinkingAndRequestParamsKeys() throws {
        let store = SnapshotStore(directory: root)
        let hash = String(repeating: "cd", count: 32)
        let doc = SnapshotDocument(
            hash: hash, systemVersion: "persona@v0.2+seed@v0.2", model: "DeepSeek-Flash",
            messages: [ChatMessage(role: "user", content: "早")],
            blocks: [],
            thinking: "low",
            requestParams: .object(["reasoning_effort": .string("low"), "reasoning_split": .bool(true)])
        )
        _ = try store.write(doc)
        XCTAssertEqual(try store.read(hash: hash), doc)

        let raw = try Gzip.decompress(Data(contentsOf: store.fileURL(forHash: hash)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "DeepSeek-Flash")
        XCTAssertEqual(json["thinking"] as? String, "low")
        let params = try XCTUnwrap(json["request_params"] as? [String: Any])
        XCTAssertEqual(params["reasoning_effort"] as? String, "low")
        XCTAssertEqual(params["reasoning_split"] as? Bool, true)
        XCTAssertEqual(json["systemVersion"] as? String, "persona@v0.2+seed@v0.2", "旧键名不变")
    }

    func testOldDocumentWithoutNewFieldsDecodesAsNil() throws {
        let store = SnapshotStore(directory: root)
        let hash = String(repeating: "ef", count: 32)
        let legacy = """
        {"hash":"\(hash)","systemVersion":"persona@v0.2+seed@v0.2","model":"MiniMax-M4",
         "messages":[{"role":"user","content":"早"}],"blocks":[{"name":"system","tokens":1}]}
        """
        let url = store.fileURL(forHash: hash)
        try Gzip.compress(Data(legacy.utf8)).write(to: url)
        let doc = try XCTUnwrap(try store.read(hash: hash))
        XCTAssertEqual(doc.model, "MiniMax-M4")
        XCTAssertEqual(doc.messages, [ChatMessage(role: "user", content: "早")])
        XCTAssertNil(doc.thinking)
        XCTAssertNil(doc.requestParams)
        XCTAssertNil(doc.toolsDigest, "旧快照缺 tools_digest 照常读")

        // 现有构造方式（不带新参数）不得写出新键
        let plain = document(hash: String(repeating: "12", count: 32))
        let plainURL = try store.write(plain)
        let raw = try Gzip.decompress(Data(contentsOf: plainURL))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertNil(json["thinking"])
        XCTAssertNil(json["request_params"])
        XCTAssertNil(json["tools_digest"])
    }

    // MARK: - P3.4 tools_digest

    func testToolsDigestRoundTripsAndNilOmitsKey() throws {
        let store = SnapshotStore(directory: root)
        let hash = String(repeating: "ab", count: 32)
        let digest = String(repeating: "cd", count: 32)
        let doc = SnapshotDocument(
            hash: hash, systemVersion: "persona@v0.2+seed@v0.2+tools@cdcdcdcd",
            model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")],
            blocks: [], toolsDigest: digest
        )
        _ = try store.write(doc)
        XCTAssertEqual(try store.read(hash: hash), doc)
        let raw = try Gzip.decompress(Data(contentsOf: store.fileURL(forHash: hash)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(json["tools_digest"] as? String, digest)

        let nilDoc = document(hash: String(repeating: "ef", count: 32))
        let nilURL = try store.write(nilDoc)
        let nilRaw = try Gzip.decompress(Data(contentsOf: nilURL))
        let nilJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: nilRaw) as? [String: Any])
        XCTAssertNil(nilJSON["tools_digest"], "nil 不写键")
    }
}
