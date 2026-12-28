import Foundation

/// append-only 的 JSONL 事件流在磁盘上的形态（技术方案① §03/§05）。
///
/// 三条硬规矩：
/// 1. **只追加**：只往卷尾追加，永不改写、永不删行（撤销 / 纠正都是新行）；
/// 2. **每行一次 fsync**：落盘成功才返回（调用方据此推进 `seq`）；
/// 3. **读不因一行坏掉而中断**：坏行原样交给上层去跳过；尾行坏了由 `repairTail` 截掉。
///
/// 多卷：`<directory>/<baseName>-0001.jsonl`、`-0002.jsonl` …（4 位卷号）；当前卷写满
/// `maxVolumeBytes` 后，下一条换到下一卷，全局 seq 由上层保证连续。
public struct EventLog: Sendable {
    public let directory: URL
    public let baseName: String
    public let maxVolumeBytes: Int64

    public init(directory: URL, baseName: String = "ledger", maxVolumeBytes: Int64 = 64 * 1024 * 1024) {
        self.directory = directory
        self.baseName = baseName
        self.maxVolumeBytes = maxVolumeBytes
    }

    public struct AppendOutcome: Equatable, Sendable {
        public let volume: Int
        public let bytes: Int
    }

    public struct TailRepair: Equatable, Sendable {
        /// 被修的卷号；没有卷时为 nil
        public let volume: Int?
        /// 被截掉的原始字节（按原顺序），交上层的 `logs/ledger-corrupt-*.log` 留档
        public let removed: Data
        public let removedLines: Int
    }

    // MARK: - 卷

    public func volumeURL(_ index: Int) -> URL {
        directory.appending(path: "\(baseName)-\(String(format: "%04d", index)).jsonl")
    }

    /// 已存在的卷号（升序）。名字不合 `baseName-XXXX.jsonl` 的条目忽略。
    public func volumeIndexes() -> [Int] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        let prefix = "\(baseName)-"
        let suffix = ".jsonl"
        return names.compactMap { name -> Int? in
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
            let mid = name.dropFirst(prefix.count).dropLast(suffix.count)
            guard mid.count == 4, mid.allSatisfy(\.isNumber), let index = Int(mid), index >= 1 else { return nil }
            return index
        }.sorted()
    }

    // MARK: - 写

    /// 追加一行（不含换行；`\n` 由这里补）。
    ///
    /// - 当前卷不存在 → 卷 1；已存在且 `>= maxVolumeBytes` → 开下一卷；
    /// - 文件末尾没有 `\n`（上次崩在半个 JSON 上）→ 先补一个 `\n` 把坏行封口，
    ///   不然新行会粘在坏行后面，把「一条坏行」变成「两条坏事」；
    /// - `write` 循环写全 + `fsync`，失败抛错，调用方不得推进 `seq`。
    @discardableResult
    public func appendLine(_ line: Data) throws -> AppendOutcome {
        if line.contains(0x0A) { throw EventLogError.lineNotSingleLine }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let index: Int
        if let latest = volumeIndexes().last {
            if currentSize(latest) >= maxVolumeBytes {
                index = latest + 1
            } else {
                index = latest
            }
        } else {
            index = 1
        }

        let url = volumeURL(index)
        let path = url.path
        let fd = open(path, O_RDWR | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { throw EventLogError.openFailed(path: path, code: errno) }
        defer { close(fd) }

        var payload = line
        if endsWithoutNewline(fd: fd) { payload.insert(0x0A, at: 0) }
        payload.append(0x0A)

        var written = 0
        while written < payload.count {
            let n = payload.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return write(fd, base.advanced(by: written), payload.count - written)
            }
            if n <= 0 { throw EventLogError.writeFailed(path: path, code: errno) }
            written += n
        }
        guard fsync(fd) == 0 else { throw EventLogError.writeFailed(path: path, code: errno) }
        return AppendOutcome(volume: index, bytes: payload.count)
    }

    private func currentSize(_ index: Int) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: volumeURL(index).path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 最后一个字节不是 `\n`（或文件为空）就返回 true。
    private func endsWithoutNewline(fd: Int32) -> Bool {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { return false }
        var last: UInt8 = 0
        return pread(fd, &last, 1, info.st_size - 1) == 1 && last != 0x0A
    }

    // MARK: - 读

    /// 读一卷的原始行（不含换行；空行丢弃；末尾没有换行的半行也会作为一行返回，由上层判坏）。
    public func readVolume(_ index: Int) throws -> [Data] {
        try readLines(at: volumeURL(index))
    }

    /// 增量读游标：从某卷某字节起只读新落盘的完整行（卷只追加，读过的字节不再重读）。
    public struct ReadCursor: Equatable, Sendable {
        /// 下一段要读的卷号（0 表示从第一卷头开始）
        public var volume: Int
        /// 该卷内已消费到的字节偏移
        public var offset: Int64

        public init(volume: Int = 0, offset: Int64 = 0) {
            self.volume = volume
            self.offset = offset
        }
    }

    /// 从 `cursor` 起读新追加的**完整行**（以 `\n` 收尾），并推进 `cursor`。
    /// 末尾没有 `\n` 的残行不消费（留给下次追加补全后再读）；空行丢弃。
    public func readLines(from cursor: inout ReadCursor) throws -> [Data] {
        let volumes = volumeIndexes()
        var out: [Data] = []
        for index in volumes where index >= cursor.volume {
            let url = volumeURL(index)
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            let size: Int64
            do {
                size = Int64(try handle.seekToEnd())
            } catch {
                try? handle.close()
                continue
            }
            var start: Int64 = index == cursor.volume ? cursor.offset : 0
            if index == cursor.volume, start > size {
                // 该卷被截短 / 重建：从该卷头重读，交给上层按 seq 去重
                start = 0
            }
            guard start < size else {
                try? handle.close()
                cursor = ReadCursor(volume: index, offset: size)
                continue
            }
            do {
                try handle.seek(toOffset: UInt64(start))
            } catch {
                try? handle.close()
                continue
            }
            let data = (try? handle.readToEnd()) ?? Data()
            try? handle.close()
            guard !data.isEmpty else {
                cursor = ReadCursor(volume: index, offset: start)
                continue
            }
            guard let lastNewline = data.lastIndex(of: 0x0A) else {
                // 只有未收尾残行：停在这里，等下次追加出 \n 再读
                cursor = ReadCursor(volume: index, offset: start)
                continue
            }
            for line in data[...lastNewline].split(separator: 0x0A, omittingEmptySubsequences: true) {
                out.append(Data(line))
            }
            cursor = ReadCursor(volume: index, offset: start + Int64(lastNewline) + 1)
        }
        return out
    }

    /// 只读一卷末尾最多 `maxBytes` 字节内的行（按原顺序；文件不足窗口时为整卷）。
    /// 窗口起点落在行中间时丢掉那半行（起点恰在行首则保留整行）；末尾未收尾的行照常返回（由上层判坏）。
    public func readVolumeTail(_ index: Int, maxBytes: Int = 256 * 1024) throws -> [Data] {
        let url = volumeURL(index)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = Int64(try handle.seekToEnd())
        guard size > 0 else { return [] }
        let window = Int64(max(1, maxBytes))
        let start = size > window ? size - window : 0
        // start > 0 时多读前一个字节，用来判断窗口起点是否正好在行首（前一字节是 \n）
        let readStart = start > 0 ? start - 1 : 0
        try handle.seek(toOffset: UInt64(readStart))
        guard let raw = try handle.readToEnd(), !raw.isEmpty else { return [] }
        var slice = raw[...]
        if start > 0 {
            if slice.first == 0x0A {
                // 窗口起点就是行首：去掉多读的那个换行，保留整段
                slice = slice.dropFirst()
            } else {
                // 丢掉窗口起点被截断的半行
                guard let newline = slice.firstIndex(of: 0x0A),
                      slice.index(after: newline) < slice.endIndex
                else { return [] }
                slice = slice[slice.index(after: newline)...]
            }
        }
        return slice.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    }

    /// 按卷序拼出全部原始行。
    public func readAllLines() throws -> [Data] {
        try volumeIndexes().flatMap { try readVolume($0) }
    }

    private func readLines(at url: URL) throws -> [Data] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    }

    // MARK: - 坏尾行修复

    /// 只修**最后一卷**的尾部：从末尾往前，删掉不满足 `validate` 的行（含没有 `\n` 收尾的残行），
    /// 截到最后一个合法行的 `\n` 处；中途的坏行不动（由读方跳过）。
    /// 返回被删掉的原始字节，由上层留档。
    public func repairTail(validate: (Data) -> Bool) throws -> TailRepair {
        guard let index = volumeIndexes().last else {
            return TailRepair(volume: nil, removed: Data(), removedLines: 0)
        }
        let url = volumeURL(index)
        let data = try Data(contentsOf: url)

        var cut = data.count
        var removedLines = 0
        while cut > 0 {
            let endsWithNewline = data[cut - 1] == 0x0A
            let contentEnd = endsWithNewline ? cut - 1 : cut
            let start: Int
            if contentEnd == 0 {
                start = 0
            } else if let prev = data[..<contentEnd].lastIndex(of: 0x0A) {
                start = prev + 1
            } else {
                start = 0
            }
            let line = data[start..<contentEnd]
            if endsWithNewline && !line.isEmpty && validate(Data(line)) { break }
            removedLines += 1
            cut = start
        }

        guard cut < data.count else {
            return TailRepair(volume: index, removed: Data(), removedLines: 0)
        }
        let removed = Data(data[cut...])
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(cut))
        try handle.close()
        return TailRepair(volume: index, removed: removed, removedLines: removedLines)
    }
}

public enum EventLogError: Error, Equatable, CustomStringConvertible {
    case openFailed(path: String, code: Int32)
    case writeFailed(path: String, code: Int32)
    case lineNotSingleLine

    public var description: String {
        switch self {
        case .openFailed(let path, let code): return "打不开事件流 \(path)（errno \(code)）"
        case .writeFailed(let path, let code): return "写入事件流失败 \(path)（errno \(code)）"
        case .lineNotSingleLine: return "一行只能是一个 JSON 对象，不能含换行"
        }
    }
}
