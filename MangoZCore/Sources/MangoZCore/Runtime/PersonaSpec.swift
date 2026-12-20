import Foundation
import CryptoKit

/// 只读人设 spec 的加载 / 校验错误（P2 §8.6）。
public enum PersonaSpecError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case missing(file: String, directory: String)
    case unreadable(file: String)
    case invalidVersion(file: String)
    case hashMismatch(file: String, expected: String, actual: String)

    public var description: String {
        switch self {
        case .missing(let file, let directory):
            return "缺人格文件 \(file)（\(directory)）"
        case .unreadable(let file):
            return "人格文件 \(file) 不是有效 UTF-8"
        case .invalidVersion(let file):
            return "人格文件 \(file) 缺版本标记（首行应为 <!-- persona: name vX.Y -->）"
        case .hashMismatch(let file, let expected, let actual):
            return "人格文件 \(file) 被改过：期望 sha256 \(expected.prefix(12))…，实际 \(actual.prefix(12))…"
        }
    }

    public var errorDescription: String? { description }
}

/// 宪法 + 出厂人格（稳定层，P0 D3 / P2 §8.2）：`mangoz/persona/*.md` 是只读资源，
/// 启动时算 sha256 与代码常量比对，对不上不启动；`stableText` 逐字节稳定（prefix cache）。
public struct PersonaSpec: Equatable, Sendable {
    public static let constitutionFile = "constitution.md"
    public static let seedFile = "seed.md"
    public static let constitutionName = "constitution"
    public static let seedName = "seed"

    /// `mangoz/persona/{constitution,seed}.md` 的 sha256（2026-12-20 v0.3 实算；改文件必须同步改这里）。
    public static let expectedSHA256: [String: String] = [
        constitutionFile: "0d56f0ef6efe4dbbae20ea23bf9347e80a2de28d57afc6f78dcceda0d698fa12",
        seedFile: "c39277997d811e9704ab79caee49699366935acb66abf451a9d90e8216adf970",
    ]

    /// 输出契约（稳定层末尾；与宪法 / seed 同版本号）。
    public static let outputContract = """
    ## 输出契约
    - 你在窄小的聊天窗里说话（S 小窗 / M 面板）：像发消息，不像写文档。
    - 默认 1–3 句、结论先行；S 里尽量一句话，M 里不超过两三句；只有用户明确要「详细 / 步骤 / 完整」才展开。
    - 不写标题、不写长列表、不贴大段代码、不复述工具输出全文；做完事只报结果与回执（如「改好了：…」）。
    - 不确定就直说「不知道 / 不记得了」；短不等于编。
    - 分清「你说过」「我查到」「我推测」；无来源不陈述；你自己说过的话不算证据。
    - 记得的事带出处（seq）；记不得就说记不得。
    """

    /// D3 稳定层 token 预算（≤ 6k）。
    public static let tokenBudget = 6000

    public let constitutionVersion: String
    public let seedVersion: String
    public let constitution: String
    public let seed: String
    public let contract: String
    public let stableText: String

    /// 快照里的 `system_version`，如 `persona@v0.3+seed@v0.3`。
    public var version: String {
        "persona@\(constitutionVersion)+seed@\(seedVersion)"
    }

    /// 从目录加载 `constitution.md` + `seed.md`：缺文件 / sha256 对不上 / 缺版本标记 → 抛错。
    public static func load(
        directory: URL,
        expectedSHA256: [String: String] = PersonaSpec.expectedSHA256,
        contract: String = PersonaSpec.outputContract
    ) throws -> PersonaSpec {
        let constitution = try loadFile(constitutionFile, in: directory, expected: expectedSHA256)
        let seed = try loadFile(seedFile, in: directory, expected: expectedSHA256)
        let trimmedContract = contract.trimmingCharacters(in: .whitespacesAndNewlines)
        let stable = [constitution.body, seed.body, trimmedContract]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n") + "\n"
        return PersonaSpec(
            constitutionVersion: constitution.version,
            seedVersion: seed.version,
            constitution: constitution.body,
            seed: seed.body,
            contract: trimmedContract,
            stableText: stable
        )
    }

    /// App bundle 的 `Contents/Resources/persona/`（Xcode folder reference 拷入）。
    public static func bundled(in bundle: Bundle = .main) throws -> PersonaSpec {
        guard let resources = bundle.resourceURL else {
            throw PersonaSpecError.missing(file: constitutionFile, directory: "<no resourceURL>")
        }
        return try load(
            directory: resources.appending(path: "persona", directoryHint: .isDirectory)
        )
    }

    // MARK: - 内部

    private struct LoadedFile {
        let version: String
        let body: String
    }

    private static func loadFile(
        _ file: String,
        in directory: URL,
        expected: [String: String]
    ) throws -> LoadedFile {
        let url = directory.appending(path: file)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PersonaSpecError.missing(file: file, directory: directory.path)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PersonaSpecError.missing(file: file, directory: directory.path)
        }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let expectedHash = expected[file] ?? ""
        guard !expectedHash.isEmpty, actual == expectedHash else {
            throw PersonaSpecError.hashMismatch(file: file, expected: expectedHash, actual: actual)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw PersonaSpecError.unreadable(file: file)
        }
        let parsed = try parse(text, file: file)
        return LoadedFile(version: parsed.version, body: parsed.body)
    }

    /// 首行 `<!-- persona: constitution v0.3 -->` / `<!-- persona: seed v0.3 -->`；标记行不进 stableText。
    private static func parse(_ text: String, file: String) throws -> (version: String, body: String) {
        var lines = text.components(separatedBy: "\n")
        guard let first = lines.first else {
            throw PersonaSpecError.invalidVersion(file: file)
        }
        let markerPrefix = "<!-- persona: "
        let markerSuffix = " -->"
        guard first.hasPrefix(markerPrefix), first.hasSuffix(markerSuffix) else {
            throw PersonaSpecError.invalidVersion(file: file)
        }
        let inner = first.dropFirst(markerPrefix.count).dropLast(markerSuffix.count)
        let fields = inner.split(separator: " ").map(String.init)
        let expectedName = file == constitutionFile ? constitutionName : seedName
        guard fields.count == 2, fields[0] == expectedName else {
            throw PersonaSpecError.invalidVersion(file: file)
        }
        let version = fields[1]
        let rest = version.dropFirst()
        guard version.hasPrefix("v"), !rest.isEmpty,
              rest.allSatisfy({ $0.isNumber || $0 == "." }) else {
            throw PersonaSpecError.invalidVersion(file: file)
        }
        lines.removeFirst()
        let body = lines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (version, body)
    }
}
