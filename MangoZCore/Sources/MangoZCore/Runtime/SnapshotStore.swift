import Foundation

public enum SnapshotError: Error, Equatable, CustomStringConvertible {
    case compressionFailed(code: Int32)
    case decompressionFailed(code: Int32)
    case corruptFile(String)

    public var description: String {
        switch self {
        case .compressionFailed(let code): return "快照压缩失败（zlib \(code)）"
        case .decompressionFailed(let code): return "快照解压失败（zlib \(code)）"
        case .corruptFile(let name): return "快照文件坏了：\(name)"
        }
    }
}

/// 一轮真正发出去的上下文（全文版）。同 hash 去重不重写（P1 §8）。
public struct SnapshotDocument: Codable, Equatable, Sendable {
    public let hash: String
    public let systemVersion: String
    public let model: String
    public let messages: [ChatMessage]
    public let blocks: [ContextSnapshotPayload.Block]
    /// P2b：思考档 token（旧文档缺字段解码为 nil；nil 不写键）
    public let thinking: String?
    /// P2b：实际请求顶层附加参数（如 `reasoning_split` / `reasoning_effort`，不含 key）
    public let requestParams: JSONValue?
    /// P3.4：当轮工具表（`ToolRegistry.digest(webEnabled:)`）——配 / 未配 DeepSeek key 的 tools 不同；nil 不写键
    public let toolsDigest: String?

    enum CodingKeys: String, CodingKey {
        case hash, systemVersion, model, messages, blocks, thinking
        case requestParams = "request_params"
        case toolsDigest = "tools_digest"
    }

    public init(
        hash: String,
        systemVersion: String,
        model: String,
        messages: [ChatMessage],
        blocks: [ContextSnapshotPayload.Block],
        thinking: String? = nil,
        requestParams: JSONValue? = nil,
        toolsDigest: String? = nil
    ) {
        self.hash = hash
        self.systemVersion = systemVersion
        self.model = model
        self.messages = messages
        self.blocks = blocks
        self.thinking = thinking
        self.requestParams = requestParams
        self.toolsDigest = toolsDigest
    }
}

/// `~/.mangoz/snapshots/<hash 前 16 位>.json.gz`；默认保留最近 200 份或 30 天，先到先删。
public struct SnapshotStore: Sendable {
    public let directory: URL
    public let maxCount: Int
    public let maxAge: TimeInterval

    public init(directory: URL, maxCount: Int = 200, maxAge: TimeInterval = 30 * 24 * 3600) {
        self.directory = directory
        self.maxCount = maxCount
        self.maxAge = maxAge
    }

    public func fileURL(forHash hash: String) -> URL {
        directory.appending(path: "\(hash.prefix(16)).json.gz")
    }

    /// 写快照；文件已存在（同 hash）直接复用不重写。
    @discardableResult
    public func write(_ document: SnapshotDocument) throws -> URL {
        let url = fileURL(forHash: document.hash)
        if FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = try encoder.encode(document)
        let compressed = try Gzip.compress(json)
        try compressed.write(to: url, options: .atomic)
        return url
    }

    public func read(hash: String) throws -> SnapshotDocument? {
        let url = fileURL(forHash: hash)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let json = try Gzip.decompress(data)
        do {
            return try JSONDecoder().decode(SnapshotDocument.self, from: json)
        } catch {
            throw SnapshotError.corruptFile(url.lastPathComponent)
        }
    }

    /// 先删超龄（> maxAge），再按修改时间保留最新 `maxCount` 份；非 `.json.gz` 文件不碰。
    @discardableResult
    public func prune(now: Date = Date()) throws -> [URL] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        let cutoff = now.addingTimeInterval(-maxAge)
        var entries: [(url: URL, modified: Date)] = []
        for name in names where name.hasSuffix(".json.gz") {
            let url = directory.appending(path: name)
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let modified = (attrs?[.modificationDate] as? Date) ?? .distantPast
            entries.append((url, modified))
        }
        entries.sort { lhs, rhs in
            if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
            return lhs.url.lastPathComponent > rhs.url.lastPathComponent
        }
        var kept = 0
        var removed: [URL] = []
        for entry in entries {
            let tooOld = entry.modified < cutoff
            let overCount = kept >= maxCount
            if tooOld || overCount {
                try? fm.removeItem(at: entry.url)
                removed.append(entry.url)
            } else {
                kept += 1
            }
        }
        return removed
    }
}
