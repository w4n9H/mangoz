import Foundation
import CryptoKit

/// 大对象按内容寻址存 `~/.mangoz/blobs/<sha256 hex>`（P2a §4）。
public struct BlobRef: Equatable, Codable, Sendable {
    public let sha256: String
    public let bytes: Int
    public let mime: String

    public init(sha256: String, bytes: Int, mime: String) {
        self.sha256 = sha256
        self.bytes = bytes
        self.mime = mime
    }

    /// 宽松读 payload 里的 blob 段；缺字段 / 空 sha 一律 nil。
    public init?(json: JSONValue) {
        let sha = json.string("sha256")
        guard !sha.isEmpty else { return nil }
        self.sha256 = sha
        self.bytes = json.int("bytes")
        self.mime = json.string("mime")
    }

    public var json: JSONValue {
        .object([
            "sha256": .string(sha256),
            "bytes": .int(Int64(bytes)),
            "mime": .string(mime),
        ])
    }
}

public enum BlobStoreError: Error, Equatable, CustomStringConvertible {
    case verifyFailed(sha256: String)
    case writeFailed(String)

    public var description: String {
        switch self {
        case .verifyFailed(let sha): return "图片没存住（sha256 校验失败：\(sha.prefix(8))…）"
        case .writeFailed(let reason): return "图片没存住：\(reason)"
        }
    }
}

/// `blobs/` 目录：原图字节；文件名 = sha256（64 位小写 hex），mime 记在引用里。
public struct BlobStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public init(root: URL) {
        self.directory = AppPaths.blobsDirectory(root: root)
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func url(for ref: BlobRef) -> URL {
        directory.appending(path: ref.sha256)
    }

    public func url(sha256: String) -> URL {
        directory.appending(path: sha256)
    }

    public func exists(_ ref: BlobRef) -> Bool {
        FileManager.default.fileExists(atPath: url(for: ref).path)
    }

    /// 存原图：内容寻址幂等；已存在同 sha 文件则直接返回引用；写完读回校验 sha。
    @discardableResult
    public func put(data: Data, mime: String) throws -> BlobRef {
        let sha = Self.sha256Hex(data)
        let ref = BlobRef(sha256: sha, bytes: data.count, mime: mime)
        let target = url(for: ref)
        if !FileManager.default.fileExists(atPath: target.path) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let tmp = directory.appending(path: "\(sha).tmp-\(UUID().uuidString.prefix(8))")
                try data.write(to: tmp, options: .atomic)
                if FileManager.default.fileExists(atPath: target.path) {
                    try? FileManager.default.removeItem(at: tmp)
                } else {
                    try FileManager.default.moveItem(at: tmp, to: target)
                }
            } catch {
                throw BlobStoreError.writeFailed(error.localizedDescription)
            }
        }
        guard let readBack = try? Data(contentsOf: target), Self.sha256Hex(readBack) == sha else {
            throw BlobStoreError.verifyFailed(sha256: sha)
        }
        return ref
    }

    /// 读不到（被删 / 文件缺失）返回 nil，不抛。
    public func read(_ ref: BlobRef) -> Data? {
        try? Data(contentsOf: url(for: ref))
    }
}
