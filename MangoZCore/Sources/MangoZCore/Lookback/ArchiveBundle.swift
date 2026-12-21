import Foundation
import MangoZKit

/// 导出 / 导回的错误（P5 §7.5）。
public enum ArchiveError: Error, Equatable, CustomStringConvertible {
    case unsupportedFormat(String)
    case unsupportedVersion(Int?)
    case badLine(volume: String, index: Int)
    case invalidVolumeName(String)
    case blobVerifyFailed(String)
    case targetNotEmpty
    case notArchive(String)

    public var description: String {
        switch self {
        case .unsupportedFormat(let format):
            return "不是 MangoZ 导出包（format = \(format)）"
        case .unsupportedVersion(let version):
            return "不支持的导出包版本：\(version.map(String.init) ?? "缺 version")"
        case .badLine(let volume, let index):
            return "导出包坏行：\(volume) 第 \(index) 行不是合法事件信封"
        case .invalidVolumeName(let name):
            return "导出包含非法卷名：\(name)"
        case .blobVerifyFailed(let sha):
            return "导出包 blob 校验失败：\(sha)"
        case .targetNotEmpty:
            return "目标不是空目录（--force 才会覆盖）"
        case .notArchive(let part):
            return "不是合法的导出包（\(part)）"
        }
    }
}

/// 导出选项（默认带承诺与朋友、不带 blobs）。
public struct ArchiveOptions: Equatable, Sendable {
    public var people: Bool
    public var prospects: Bool
    public var blobs: Bool

    public init(people: Bool = true, prospects: Bool = true, blobs: Bool = false) {
        self.people = people
        self.prospects = prospects
        self.blobs = blobs
    }

    public init(json: JSONValue) {
        people = json["people"]?.boolValue ?? true
        prospects = json["prospects"]?.boolValue ?? true
        blobs = json["blobs"]?.boolValue ?? false
    }

    public var json: JSONValue {
        .object([
            "people": .bool(people),
            "prospects": .bool(prospects),
            "blobs": .bool(blobs),
        ])
    }
}

/// 一卷导出数据：卷名 + 原始行文本（无 `\n`）。
public struct ArchiveVolume: Equatable, Sendable {
    public var name: String
    public var lines: [String]

    public init(name: String, lines: [String]) {
        self.name = name
        self.lines = lines
    }
}

/// `.mangozpack` 的内存形态（gzip JSON 单文件）。
public struct ArchiveBundle: Equatable, Sendable {
    public static let formatName = "mangoz-export"
    public static let formatVersion = 1

    public var exportedAt: String
    public var options: ArchiveOptions
    public var volumes: [ArchiveVolume]
    /// sha256 → base64（默认空）
    public var blobs: [String: String]
    public var missingBlobs: [String]

    public init(
        exportedAt: String,
        options: ArchiveOptions = ArchiveOptions(),
        volumes: [ArchiveVolume] = [],
        blobs: [String: String] = [:],
        missingBlobs: [String] = []
    ) {
        self.exportedAt = exportedAt
        self.options = options
        self.volumes = volumes
        self.blobs = blobs
        self.missingBlobs = missingBlobs
    }
}

// MARK: - 校验

extension ArchiveBundle {
    /// 卷名必须是单层文件名（防路径穿越）：`<stem>-XXXX.jsonl`。
    public static func isValidVolumeName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"),
              !name.contains(".."), name.hasSuffix(".jsonl") else { return false }
        let stem = String(name.dropLast(".jsonl".count))
        guard let dash = stem.lastIndex(of: "-") else { return false }
        let digits = stem[stem.index(after: dash)...]
        let prefix = stem[..<dash]
        guard !prefix.isEmpty, digits.count == 4, digits.allSatisfy(\.isNumber) else { return false }
        return prefix.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-" || ch == ".")
        }
    }

    /// 内容校验：卷名合法、每行可解成完整信封、blob base64 且 sha256 一致。
    public static func validate(_ bundle: ArchiveBundle) throws {
        for volume in bundle.volumes {
            guard isValidVolumeName(volume.name) else {
                throw ArchiveError.invalidVolumeName(volume.name)
            }
            for (index, line) in volume.lines.enumerated() {
                guard LedgerCodec.isValidLine(Data(line.utf8)) else {
                    throw ArchiveError.badLine(volume: volume.name, index: index)
                }
            }
        }
        for (sha, encoded) in bundle.blobs.sorted(by: { $0.key < $1.key }) {
            guard let data = Data(base64Encoded: encoded), BlobStore.sha256Hex(data) == sha else {
                throw ArchiveError.blobVerifyFailed(sha)
            }
        }
    }
}

// MARK: - 编解码

extension ArchiveBundle {
    /// 编成 `.mangozpack` 字节（gzip JSON；键排序）。编码本身不校验内容（校验在 `decode` / 导入时做，
    /// 这样测试与「把坏包喂给 import 看它拒绝」的路径一致）。
    public static func encode(_ bundle: ArchiveBundle) throws -> Data {
        var blobObject: [String: JSONValue] = [:]
        for (sha, encoded) in bundle.blobs {
            blobObject[sha] = .string(encoded)
        }
        let volumes: [JSONValue] = bundle.volumes.map { volume in
            .object([
                "name": .string(volume.name),
                "lines": .array(volume.lines.map { .string($0) }),
            ])
        }
        let json = JSONValue.object([
            "format": .string(formatName),
            "version": .int(Int64(formatVersion)),
            "exported_at": .string(bundle.exportedAt),
            "options": bundle.options.json,
            "volumes": .array(volumes),
            "blobs": .object(blobObject),
            "missing_blobs": .array(bundle.missingBlobs.map { .string($0) }),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try Gzip.compress(try encoder.encode(json))
    }

    /// 解 `.mangozpack`：先 gzip、再 JSON、校验 format / version，最后全量内容校验。
    public static func decode(_ data: Data) throws -> ArchiveBundle {
        let raw: Data
        do {
            raw = try Gzip.decompress(data)
        } catch {
            throw ArchiveError.notArchive("gzip")
        }
        let json: JSONValue
        do {
            json = try JSONDecoder().decode(JSONValue.self, from: raw)
        } catch {
            throw ArchiveError.notArchive("json")
        }
        guard let object = json.objectValue else {
            throw ArchiveError.notArchive("json")
        }

        guard let format = object["format"]?.stringValue, format == formatName else {
            throw ArchiveError.unsupportedFormat(object["format"]?.stringValue ?? "")
        }
        guard let version = object["version"]?.intValue else {
            throw ArchiveError.unsupportedVersion(nil)
        }
        guard version == Int64(formatVersion) else {
            throw ArchiveError.unsupportedVersion(Int(version))
        }

        guard let volumesRaw = object["volumes"]?.arrayValue else {
            throw ArchiveError.notArchive("volumes")
        }
        var volumes: [ArchiveVolume] = []
        for item in volumesRaw {
            let name = item["name"]?.stringValue ?? ""
            guard let linesRaw = item["lines"]?.arrayValue else {
                throw ArchiveError.notArchive("lines")
            }
            var lines: [String] = []
            lines.reserveCapacity(linesRaw.count)
            for line in linesRaw {
                guard let text = line.stringValue else {
                    throw ArchiveError.notArchive("line")
                }
                lines.append(text)
            }
            volumes.append(ArchiveVolume(name: name, lines: lines))
        }

        var blobs: [String: String] = [:]
        if let blobsRaw = object["blobs"] {
            guard let blobObject = blobsRaw.objectValue else {
                throw ArchiveError.notArchive("blobs")
            }
            for (sha, value) in blobObject {
                guard let encoded = value.stringValue else {
                    throw ArchiveError.notArchive("blobs")
                }
                blobs[sha] = encoded
            }
        }

        var missing: [String] = []
        if let missingRaw = object["missing_blobs"]?.arrayValue {
            missing = missingRaw.compactMap { $0.stringValue }
        }

        let bundle = ArchiveBundle(
            exportedAt: object["exported_at"]?.stringValue ?? "",
            options: ArchiveOptions(json: object["options"] ?? .object([:])),
            volumes: volumes,
            blobs: blobs,
            missingBlobs: missing
        )
        try validate(bundle)
        return bundle
    }
}

// MARK: - 导出报告

public struct ExportReport: Equatable, Sendable {
    public let bundle: ArchiveBundle
    public let data: Data
    public let blobCount: Int
    public let volumeCount: Int
    public let eventCount: Int
    /// 被剥离换成壳的行数
    public let stripped: Int
    public let missingBlobs: [String]

    public init(
        bundle: ArchiveBundle, data: Data, blobCount: Int, volumeCount: Int,
        eventCount: Int, stripped: Int, missingBlobs: [String]
    ) {
        self.bundle = bundle
        self.data = data
        self.blobCount = blobCount
        self.volumeCount = volumeCount
        self.eventCount = eventCount
        self.stripped = stripped
        self.missingBlobs = missingBlobs
    }
}

// MARK: - 导入报告

public struct ImportReport: Equatable, Sendable {
    public let volumes: Int
    public let events: Int
    public let blobs: Int
    public let backedUpTo: URL?

    public init(volumes: Int, events: Int, blobs: Int, backedUpTo: URL?) {
        self.volumes = volumes
        self.events = events
        self.blobs = blobs
        self.backedUpTo = backedUpTo
    }

    public var summaryLine: String {
        var line = "volumes: \(volumes) · events: \(events) · blobs: \(blobs) · rebuilt: ok"
        if let backedUpTo {
            line += " · backup: \(backedUpTo.path)"
        }
        return line
    }
}

// MARK: - export / import

extension ArchiveBundle {
    public static let backupDirectoryName = "backup"

    /// 只读导出（不抢 `InstanceLock`）：读全部卷原始行 → 按选项换壳 → 打成 `.mangozpack`。
    public static func export(
        root: URL,
        options: ArchiveOptions = ArchiveOptions(),
        clock: Clock = SystemClock()
    ) throws -> ExportReport {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let indexes = log.volumeIndexes()

        var volumes: [ArchiveVolume] = []
        var stripped = 0
        var eventCount = 0
        var referencedShas: Set<String> = []

        for index in indexes {
            let url = log.volumeURL(index)
            guard let data = try? Data(contentsOf: url) else { continue }
            let rawLines = data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
            var outLines: [String] = []
            outLines.reserveCapacity(rawLines.count)
            for line in rawLines {
                let originalText = String(decoding: line, as: UTF8.self)
                guard let event = try? LedgerCodec.decodeLine(line) else {
                    // 坏行不收进包（收了整包都过不了 decode 校验）
                    continue
                }
                eventCount += 1
                if let ref = event.payload["blob"].flatMap({ BlobRef(json: $0) }), !ref.sha256.isEmpty {
                    referencedShas.insert(ref.sha256)
                }
                if let detail = stripDetail(for: event, options: options) {
                    let shell = try LedgerRedaction.shellLine(
                        for: event, op: LedgerRedaction.redactedOp, detail: detail
                    )
                    outLines.append(String(decoding: shell, as: UTF8.self))
                    stripped += 1
                } else {
                    outLines.append(originalText)
                }
            }
            volumes.append(ArchiveVolume(name: url.lastPathComponent, lines: outLines))
        }

        var blobs: [String: String] = [:]
        var missing: [String] = []
        if options.blobs {
            let store = BlobStore(root: root)
            for sha in referencedShas.sorted() {
                if let data = try? Data(contentsOf: store.url(sha256: sha)) {
                    blobs[sha] = data.base64EncodedString()
                } else {
                    missing.append(sha)
                }
            }
        }

        let bundle = ArchiveBundle(
            exportedAt: Timestamp.string(from: clock.now(), timeZone: .current),
            options: options,
            volumes: volumes,
            blobs: blobs,
            missingBlobs: missing
        )
        let data = try encode(bundle)
        return ExportReport(
            bundle: bundle,
            data: data,
            blobCount: blobs.count,
            volumeCount: volumes.count,
            eventCount: eventCount,
            stripped: stripped,
            missingBlobs: missing
        )
    }

    /// 该行是否该按导出选项剥成壳；返回壳 `detail`（nil = 保留原行）。
    private static func stripDetail(for event: LedgerEvent, options: ArchiveOptions) -> String? {
        if !options.people {
            switch event.type {
            case .growth:
                let payload = GrowthPayload(json: event.payload)
                if payload.op == "apply", payload.tool == "relationship.propose" {
                    return "export:without_people"
                }
            case .correction:
                if let about = CorrectionPayload(json: event.payload).about, about.hasPrefix("p_") {
                    return "export:without_people"
                }
            default:
                break
            }
        }
        if !options.prospects {
            switch event.type {
            case .prospect, .wake:
                return "export:without_prospects"
            default:
                break
            }
        }
        return nil
    }

    /// 导回（P5 §7.5）：先校验包，再抢 `InstanceLock`；目标 `ledger/` 非空拒绝（`--force` 先备份）；
    /// 写回卷与 blobs → 删旧库 → 全量重建投影；不追加新事件。
    public static func importArchive(
        from data: Data,
        root: URL,
        force: Bool = false,
        clock: Clock = SystemClock()
    ) async throws -> ImportReport {
        // 1) 先校验（坏包零写入：目标目录不建任何东西）
        let bundle = try decode(data)

        // 2) 抢锁（先建 root 目录本身；不建子目录）
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = try InstanceLock(url: AppPaths.lockFile(root: root))
        defer { lock.release() }

        // 3) 目标 ledger/ 非空拒绝（除非 --force）
        let ledgerDir = AppPaths.ledgerDirectory(root: root)
        let existingLog = EventLog(directory: ledgerDir)
        if !force && !existingLog.volumeIndexes().isEmpty {
            throw ArchiveError.targetNotEmpty
        }

        // 4) --force：旧数据进 backup/import-<stamp>/
        var backedUpTo: URL?
        let managed = ["ledger", "db", "snapshots", "blobs"]
        let fm = FileManager.default
        let existing = managed.filter { name in
            let url = root.appending(path: name, directoryHint: .isDirectory)
            guard let contents = try? fm.contentsOfDirectory(atPath: url.path) else { return false }
            return !contents.isEmpty
        }
        if force && !existing.isEmpty {
            let stamp = Timestamp.fileStamp(from: clock.now(), timeZone: .current)
            let backupDir = root
                .appending(path: backupDirectoryName, directoryHint: .isDirectory)
                .appending(path: "import-\(stamp)", directoryHint: .isDirectory)
            try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
            for name in existing {
                let source = root.appending(path: name, directoryHint: .isDirectory)
                let destination = backupDir.appending(path: name, directoryHint: .isDirectory)
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: source, to: destination)
            }
            backedUpTo = backupDir
        }

        // 5) 写回卷
        try AppPaths.prepare(root: root)
        let ledgerURL = AppPaths.ledgerDirectory(root: root)
        for volume in bundle.volumes {
            var text = volume.lines.joined(separator: "\n")
            if !volume.lines.isEmpty { text += "\n" }
            try Data(text.utf8).write(to: ledgerURL.appending(path: volume.name), options: .atomic)
        }

        // 6) 写回 blobs（校验已在 decode 完成）
        if !bundle.blobs.isEmpty {
            let blobsDir = AppPaths.blobsDirectory(root: root)
            try fm.createDirectory(at: blobsDir, withIntermediateDirectories: true)
            for (sha, encoded) in bundle.blobs {
                guard let blob = Data(base64Encoded: encoded) else {
                    throw ArchiveError.blobVerifyFailed(sha)
                }
                try blob.write(to: blobsDir.appending(path: sha), options: .atomic)
            }
        }

        // 7) 删旧库 → 全量重建投影（不追加 rebuild 事件）
        let dbDir = AppPaths.databaseDirectory(root: root)
        for name in ["mangoz.sqlite", "mangoz.sqlite-wal", "mangoz.sqlite-shm", "mangoz.sqlite.bak"] {
            let url = dbDir.appending(path: name)
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
        }
        _ = try await ProjectionSync.catchUp(
            databaseURL: AppPaths.databaseURL(root: root),
            reader: LedgerReader(log: EventLog(directory: ledgerDir)),
            writer: nil,
            clock: clock
        )

        let events = bundle.volumes.reduce(0) { $0 + $1.lines.count }
        return ImportReport(
            volumes: bundle.volumes.count,
            events: events,
            blobs: bundle.blobs.count,
            backedUpTo: backedUpTo
        )
    }
}
