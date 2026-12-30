import Foundation
import MangoZKit

/// 硬删前的问题（人话原因；报错即零写入）。
public enum ScrubError: Error, Equatable, CustomStringConvertible {
    case seqNotFound(Int64)
    case protectedLine(Int64)

    public var description: String {
        switch self {
        case .seqNotFound(let seq):
            return "账本里没有 seq \(seq)"
        case .protectedLine(let seq):
            return "seq \(seq) 是审计 / 壳行，不能抹除"
        }
    }
}

/// 硬删计划（只读校验结果；`plan` 不写任何文件）。
public struct ScrubPlan: Equatable, Sendable {
    /// 去重升序的有效待抹 seq（不含已是壳的）
    public var targets: [Int64]
    /// 已经是壳、跳过的 seq
    public var already: [Int64]
    /// 供终端确认的摘要行（`seq N · type · 摘要`）
    public var previewLines: [String]
    /// 派生要写 `forget(delete)` 的 id（facts / episodes / procedures，去重排序）
    public var derivedDeleteIDs: [String]
    /// 目标行带到的 blob sha256（去重排序）
    public var blobShas: [String]
    /// 目标里 `assistant_message.ctx_hash`（用于清对应快照）
    public var contextHashes: [String]
    /// 目标行原文本（用于快照子串匹配；含原始行与消息正文）
    public var originalTexts: [String]
}

/// 硬删报告（P5 §7.4 step 7）。
public struct ScrubReport: Equatable, Sendable {
    public var scrubbed: Int
    public var already: Int
    public var derivedDeleteIDs: [String]
    public var snapshotsRemoved: Int
    public var blobsRemoved: Int
    public var backupDirectory: URL?
    public var logs: [String]

    public init(
        scrubbed: Int = 0, already: Int = 0, derivedDeleteIDs: [String] = [],
        snapshotsRemoved: Int = 0, blobsRemoved: Int = 0,
        backupDirectory: URL? = nil, logs: [String] = []
    ) {
        self.scrubbed = scrubbed
        self.already = already
        self.derivedDeleteIDs = derivedDeleteIDs
        self.snapshotsRemoved = snapshotsRemoved
        self.blobsRemoved = blobsRemoved
        self.backupDirectory = backupDirectory
        self.logs = logs
    }

    /// `scrubbed: N · derived forget: M · snapshots removed: K · blobs removed: B · backup: <path>`
    public var summaryLine: String {
        "scrubbed: \(scrubbed) · derived forget: \(derivedDeleteIDs.count) · snapshots removed: \(snapshotsRemoved) · blobs removed: \(blobsRemoved) · backup: \(backupDirectory?.path ?? "-")"
    }
}

/// 硬删（P5 §7.4）：`mangozctl scrub` 的核心。
///
/// 只抹点名 seq 的原行 + 派生 `forget(delete)` 投影态；先备份、再换壳、重建投影、清快照 / blob；
/// 全程持 `InstanceLock`；重复 scrub 同一 seq → `already` 幂等。
public enum Scrubber {
    public static let backupDirectoryName = "backup"

    // MARK: - 计划（只读）

    /// 校验 + 生成计划：每个 seq ∈ 账本；拒绝 `system(start/stop/rebuild/scrub/redacted)` 与 `forget`；
    /// 已是壳 → `already`；重复 seq 去重。任一非法抛 `ScrubError`（此时还没写任何东西）。
    public static func plan(root: URL, seqs: [Int64]) throws -> ScrubPlan {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let rawLines = try log.readAllLines()
        var events: [(seq: Int64, event: LedgerEvent, line: Data)] = []
        var bySeq: [Int64: LedgerEvent] = [:]
        for line in rawLines {
            guard let event = try? LedgerCodec.decodeLine(line) else { continue }
            events.append((event.seq, event, line))
            bySeq[event.seq] = event
        }

        var targets: [Int64] = []
        var already: [Int64] = []
        for seq in Array(Set(seqs)).sorted() {
            guard let event = bySeq[seq] else { throw ScrubError.seqNotFound(seq) }
            if LedgerRedaction.isShell(event) {
                already.append(seq)
                continue
            }
            if LedgerRedaction.isProtected(event) {
                throw ScrubError.protectedLine(seq)
            }
            targets.append(seq)
        }
        let targetSet = Set(targets)

        // 派生 id：facts.source_seq / episodes 范围 / procedures.source_seq ∈ targets
        var derived: Set<String> = []
        for (seq, event, _) in events {
            switch event.type {
            case .correction:
                let payload = CorrectionPayload(json: event.payload)
                if targetSet.contains(payload.sourceSeq) {
                    derived.insert("f_\(seq)")
                }
            case .growth:
                let payload = GrowthPayload(json: event.payload)
                guard payload.op == "apply" else { break }
                let sourceSeq = payload.evidence.first ?? seq
                guard targetSet.contains(sourceSeq) else { break }
                switch payload.tool {
                case "user_model_propose", "style_note", "memory_merge":
                    derived.insert("f_\(seq)")
                case "procedural_learn":
                    derived.insert("pr_\(seq)")
                default:
                    break
                }
            case .episode:
                let payload = EpisodePayload(json: event.payload)
                let low = min(payload.fromSeq, payload.toSeq)
                let high = max(payload.fromSeq, payload.toSeq)
                if targets.contains(where: { $0 >= low && $0 <= high }) {
                    derived.insert(payload.id)
                }
            default:
                break
            }
        }

        var blobShas: Set<String> = []
        var contextHashes: Set<String> = []
        var texts: Set<String> = []
        var previewLines: [String] = []
        for seq in targets {
            guard let event = bySeq[seq], let raw = events.first(where: { $0.seq == seq })?.line else { continue }
            if let sha = event.payload["blob"].flatMap({ BlobRef(json: $0) })?.sha256, !sha.isEmpty {
                blobShas.insert(sha)
            }
            if event.type == .assistantMessage {
                let ctxHash = AssistantMessagePayload(json: event.payload).ctxHash
                if !ctxHash.isEmpty { contextHashes.insert(ctxHash) }
            }
            if let rawText = String(data: raw, encoding: .utf8), !rawText.isEmpty {
                texts.insert(rawText)
            }
            let summary = previewText(event)
            if !summary.isEmpty { texts.insert(summary) }
            previewLines.append("seq \(seq) · \(event.type.rawValue) · \(summary)")
        }

        return ScrubPlan(
            targets: targets,
            already: already,
            previewLines: previewLines,
            derivedDeleteIDs: derived.sorted(),
            blobShas: blobShas.sorted(),
            contextHashes: contextHashes.sorted(),
            originalTexts: texts.sorted()
        )
    }

    // MARK: - 执行

    /// 一步到位（抢锁 → prepare → plan → execute）；抢不到锁抛 `InstanceLockError.alreadyLocked`。
    public static func scrub(
        root: URL,
        seqs: [Int64],
        clock: Clock = SystemClock()
    ) async throws -> ScrubReport {
        try AppPaths.prepare(root: root)
        let lock = try InstanceLock(url: AppPaths.lockFile(root: root))
        defer { lock.release() }
        let plan = try plan(root: root, seqs: seqs)
        return try await execute(root: root, plan: plan, clock: clock)
    }

    /// 执行计划（调用方必须已持 `InstanceLock`；`plan` 与执行之间不应有其他写者）。
    public static func execute(
        root: URL,
        plan: ScrubPlan,
        clock: Clock = SystemClock()
    ) async throws -> ScrubReport {
        guard !plan.targets.isEmpty else {
            return ScrubReport(already: plan.already.count)
        }
        try AppPaths.prepare(root: root)
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        let targetSet = Set(plan.targets)

        // 0) 找受影响卷（含任一目标行的卷）
        let volumeIndexes = log.volumeIndexes()
        var affectedVolumes: Set<Int> = []
        for index in volumeIndexes {
            let data = try Data(contentsOf: log.volumeURL(index))
            for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
                guard let event = try? LedgerCodec.decodeLine(Data(line)) else { continue }
                if targetSet.contains(event.seq) {
                    affectedVolumes.insert(index)
                }
            }
        }
        guard !affectedVolumes.isEmpty else {
            // 计划之后账本被改过、目标已不在：按无事返回
            return ScrubReport(already: plan.already.count)
        }

        // 1) 备份受影响卷整卷
        let stamp = Timestamp.fileStamp(from: clock.now())
        let backupDir = root
            .appending(path: backupDirectoryName, directoryHint: .isDirectory)
            .appending(path: "scrub-\(stamp)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        for index in affectedVolumes.sorted() {
            let source = log.volumeURL(index)
            let destination = backupDir.appending(path: source.lastPathComponent)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: source, to: destination)
        }

        // 2) 派生 forget(delete)（无派生跳过）
        if !plan.derivedDeleteIDs.isEmpty {
            let writer = LedgerWriter(log: log, clock: clock)
            _ = try await writer.appendForget(op: "delete", ids: plan.derivedDeleteIDs, source: .user)
        }

        // 3) 换壳：只替换目标行的下标，其它行逐字节不变（同一卷、不重编号）
        var logs: [String] = []
        for index in affectedVolumes.sorted() {
            let url = log.volumeURL(index)
            let data = try Data(contentsOf: url)
            let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
            var replaced = 0
            var rebuilt = Data()
            for line in lines {
                var out = line
                if let event = try? LedgerCodec.decodeLine(line),
                   targetSet.contains(event.seq), !LedgerRedaction.isShell(event) {
                    out = try LedgerRedaction.shellLine(for: event)
                    replaced += 1
                }
                rebuilt.append(out)
                rebuilt.append(0x0A)
            }
            if replaced > 0 {
                try rebuilt.write(to: url, options: .atomic)
            }
        }
        do {
            // 兜底：所有目标都应在上面被换壳
            let remaining = try log.readAllLines().compactMap { try? LedgerCodec.decodeLine($0) }
            let left = remaining.filter { targetSet.contains($0.seq) && !LedgerRedaction.isShell($0) }
            if !left.isEmpty {
                logs.append("warning: \(left.count) target(s) not rewritten")
            }
        }

        // 4) 清投影 / FTS：旧库移入 backup/db/，从换壳后的账本全量重建
        let dbFiles = ["mangoz.sqlite", "mangoz.sqlite-wal", "mangoz.sqlite-shm"]
        let dbBackupDir = backupDir.appending(path: "db", directoryHint: .isDirectory)
        for name in dbFiles {
            let fileURL = AppPaths.databaseDirectory(root: root).appending(path: name)
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            try FileManager.default.createDirectory(at: dbBackupDir, withIntermediateDirectories: true)
            let destination = dbBackupDir.appending(path: name)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: fileURL, to: destination)
        }
        _ = try await ProjectionSync.catchUp(
            databaseURL: AppPaths.databaseURL(root: root),
            reader: LedgerReader(log: log),
            writer: nil,
            clock: clock
        )

        // 5) 清快照：含被抹原文本或对应被抹 assistant_message.ctx_hash 的快照删除；坏文件跳过记日志
        var snapshotsRemoved = 0
        let snapshotDirectory = AppPaths.snapshotsDirectory(root: root)
        let snapshotStore = SnapshotStore(directory: snapshotDirectory)
        let ctxFileNames = Set(plan.contextHashes.map { snapshotStore.fileURL(forHash: $0).lastPathComponent })
        if let names = try? FileManager.default.contentsOfDirectory(atPath: snapshotDirectory.path) {
            for name in names.sorted() where name.hasSuffix(".json.gz") {
                let url = snapshotDirectory.appending(path: name)
                if ctxFileNames.contains(name) {
                    try? FileManager.default.removeItem(at: url)
                    snapshotsRemoved += 1
                    continue
                }
                let data: Data
                do {
                    data = try Data(contentsOf: url)
                } catch {
                    logs.append("skip unreadable snapshot \(name)")
                    continue
                }
                let json: Data
                do {
                    json = try Gzip.decompress(data)
                } catch {
                    logs.append("skip bad snapshot \(name)")
                    continue
                }
                let text = String(decoding: json, as: UTF8.self)
                if plan.originalTexts.contains(where: { text.contains($0) }) {
                    try? FileManager.default.removeItem(at: url)
                    snapshotsRemoved += 1
                }
            }
        }

        // 6) 清 blob：目标带 blob 且账本其余行不再引用同一 sha256 → 删
        var blobsRemoved = 0
        if !plan.blobShas.isEmpty {
            let remainingText = try log.readAllLines()
                .map { String(decoding: $0, as: UTF8.self) }
                .joined(separator: "\n")
            let blobStore = BlobStore(root: root)
            for sha in plan.blobShas where !remainingText.contains(sha) {
                let url = blobStore.url(sha256: sha)
                if FileManager.default.fileExists(atPath: url.path) {
                    try? FileManager.default.removeItem(at: url)
                    blobsRemoved += 1
                }
            }
        }

        let scrubbedCount = plan.targets.count
        return ScrubReport(
            scrubbed: scrubbedCount,
            already: plan.already.count,
            derivedDeleteIDs: plan.derivedDeleteIDs,
            snapshotsRemoved: snapshotsRemoved,
            blobsRemoved: blobsRemoved,
            backupDirectory: backupDir,
            logs: logs
        )
    }

    // MARK: - 摘要

    private static func previewText(_ event: LedgerEvent) -> String {
        switch event.type {
        case .userMessage:
            return LookbackFeed.summarized(UserMessagePayload(json: event.payload).text, limit: 40)
        case .assistantMessage:
            return LookbackFeed.summarized(AssistantMessagePayload(json: event.payload).text, limit: 40)
        case .correction:
            return LookbackFeed.summarized(CorrectionPayload(json: event.payload).statement, limit: 40)
        case .episode:
            return LookbackFeed.summarized(EpisodePayload(json: event.payload).title, limit: 40)
        case .system:
            let payload = SystemPayload(json: event.payload)
            return payload.op + (payload.detail.isEmpty ? "" : " · \(payload.detail)")
        case .forget:
            let payload = ForgetPayload(json: event.payload)
            return "\(payload.op)（\(payload.ids.count) 条）"
        default:
            return event.type.rawValue
        }
    }
}
