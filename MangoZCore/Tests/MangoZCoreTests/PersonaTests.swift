import XCTest
import CryptoKit
@testable import MangoZCore

final class PersonaTests: XCTestCase {
    private let constitutionBody = "<!-- persona: constitution v0.2 -->\n# 宪法\n1. 我是 AI。"
    private let seedBody = "<!-- persona: seed v0.2 -->\n# 出厂人格\n- 名字：MangoZ"

    private func sha(_ text: String) -> String {
        let data = Data(text.utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private var expected: [String: String] {
        [
            PersonaSpec.constitutionFile: sha(constitutionBody),
            PersonaSpec.seedFile: sha(seedBody),
        ]
    }

    private func makeDirectory(
        constitution: String?,
        seed: String?
    ) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-persona-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        if let constitution {
            try constitution.write(
                to: dir.appending(path: PersonaSpec.constitutionFile),
                atomically: true, encoding: .utf8
            )
        }
        if let seed {
            try seed.write(
                to: dir.appending(path: PersonaSpec.seedFile),
                atomically: true, encoding: .utf8
            )
        }
        return dir
    }

    func testLoadValidSpecFixture() throws {
        let dir = try makeDirectory(constitution: constitutionBody, seed: seedBody)
        let spec = try PersonaSpec.load(directory: dir, expectedSHA256: expected)

        XCTAssertEqual(spec.version, "persona@v0.2+seed@v0.2")
        XCTAssertEqual(spec.constitution, "# 宪法\n1. 我是 AI。")
        XCTAssertEqual(spec.seed, "# 出厂人格\n- 名字：MangoZ")
        XCTAssertEqual(spec.contract, PersonaSpec.outputContract)
        XCTAssertTrue(spec.stableText.hasPrefix(spec.constitution + "\n\n" + spec.seed))
        XCTAssertTrue(spec.stableText.contains(PersonaSpec.outputContract))
        XCTAssertFalse(spec.stableText.contains("<!-- persona:"))
        XCTAssertTrue(spec.stableText.hasSuffix("\n"))

        // 同输入两次加载逐字节一致
        let again = try PersonaSpec.load(directory: dir, expectedSHA256: expected)
        XCTAssertEqual(spec.stableText, again.stableText)
    }

    func testTamperedByteThrowsHashMismatch() throws {
        let dir = try makeDirectory(constitution: constitutionBody, seed: seedBody + "x")
        XCTAssertThrowsError(try PersonaSpec.load(directory: dir, expectedSHA256: expected)) { error in
            guard case PersonaSpecError.hashMismatch(let file, _, _)? = error as? PersonaSpecError else {
                return XCTFail("期望 hashMismatch，实际 \(error)")
            }
            XCTAssertEqual(file, PersonaSpec.seedFile)
        }
    }

    func testMissingFileThrowsMissing() throws {
        let dir = try makeDirectory(constitution: constitutionBody, seed: nil)
        XCTAssertThrowsError(try PersonaSpec.load(directory: dir, expectedSHA256: expected)) { error in
            guard case PersonaSpecError.missing(let file, _)? = error as? PersonaSpecError else {
                return XCTFail("期望 missing，实际 \(error)")
            }
            XCTAssertEqual(file, PersonaSpec.seedFile)
        }
    }

    func testMissingVersionMarkerThrowsInvalidVersion() throws {
        let noMarker = "# 宪法\n1. 我是 AI。"
        let dir = try makeDirectory(constitution: noMarker, seed: seedBody)
        var hashes = expected
        hashes[PersonaSpec.constitutionFile] = sha(noMarker)
        XCTAssertThrowsError(try PersonaSpec.load(directory: dir, expectedSHA256: hashes)) { error in
            guard case PersonaSpecError.invalidVersion(let file)? = error as? PersonaSpecError else {
                return XCTFail("期望 invalidVersion，实际 \(error)")
            }
            XCTAssertEqual(file, PersonaSpec.constitutionFile)
        }
    }

    func testFixedEmptyHashIsRejected() throws {
        let dir = try makeDirectory(constitution: constitutionBody, seed: seedBody)
        XCTAssertThrowsError(try PersonaSpec.load(directory: dir, expectedSHA256: [:])) { error in
            guard case PersonaSpecError.hashMismatch(let file, let exp, _)? = error as? PersonaSpecError else {
                return XCTFail("期望 hashMismatch，实际 \(error)")
            }
            XCTAssertEqual(file, PersonaSpec.constitutionFile)
            XCTAssertTrue(exp.isEmpty)
        }
    }

    func testRealPersonaFilesMatchPinnedHashesAndBudget() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MangoZCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // MangoZCore
            .deletingLastPathComponent() // repo root
        let dir = root.appending(path: "mangoz/persona", directoryHint: .isDirectory)
        let spec = try PersonaSpec.load(directory: dir)

        XCTAssertEqual(PersonaSpec.expectedSHA256.count, 2)
        XCTAssertEqual(spec.version, "persona@v0.3+seed@v0.3")
        XCTAssertTrue(spec.constitution.contains("8. **可以变，但只能按规矩变**"))
        XCTAssertTrue(spec.constitution.contains("9. **说人话：窄窗聊天，不是写文档**"))
        XCTAssertTrue(spec.seed.contains("像发消息"))
        XCTAssertTrue(spec.contract.contains("像发消息"))
        XCTAssertTrue(spec.contract.contains("不写标题"))
        XCTAssertTrue(spec.seed.contains("**禁语**"))
        XCTAssertLessThanOrEqual(
            ContextAssembler.estimateTokens(spec.stableText),
            PersonaSpec.tokenBudget
        )
        XCTAssertFalse(spec.stableText.contains("<!-- persona:"))
    }
}
