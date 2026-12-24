import XCTest
import MangoZKit
@testable import MangoZCore

/// P5.5：导出 / 导回（`ArchiveBundle` · `.mangozpack` gzip JSON）。
final class ArchiveBundleTests: XCTestCase {
    private var base: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)
    private let blobData = Data("png-bytes-for-archive".utf8)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-archive-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func ev(
        _ seq: Int64, _ type: EventType, _ source: EventSource, _ payload: JSONValue,
        turn: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq,
            ts: String(format: "2026-12-21T10:%02d:00.000+08:00", seq),
            turn: turn, type: type, source: source, payload: payload
        )
    }

    private var blobRef: BlobRef {
        BlobRef(sha256: BlobStore.sha256Hex(blobData), bytes: blobData.count, mime: "image/png")
    }

    private func allEvents() -> [LedgerEvent] {
        let due = "2026-12-22T10:00:00.000+08:00"
        return [
            ev(1, .system, .system, SystemPayload(op: "start").json),
            ev(2, .userMessage, .user, UserMessagePayload(text: "你好", channel: "s").json, turn: "t_1"),
            ev(3, .assistantMessage, .assistant, AssistantMessagePayload(text: "你好呀", ctxHash: "ctx-1").json, turn: "t_1"),
            ev(4, .episode, .nightly, EpisodePayload(
                id: "ep_4", day: "2026-12-21", title: "打招呼", body: "她问好。", fromSeq: 2, toSeq: 3
            ).json),
            ev(5, .growth, .nightly, GrowthPayload(
                op: "apply", tool: "relationship_propose", proposalID: "gp_5",
                args: .object(["name": .string("阿哲"), "rel": .string("朋友")]), evidence: [2]
            ).json),
            ev(6, .correction, .user, CorrectionPayload(
                about: "p_5", topic: "吃", statement: "不吃辣", sourceSeq: 2
            ).json),
            ev(7, .correction, .user, CorrectionPayload(
                about: "self", topic: "咖啡", statement: "爱拿铁", sourceSeq: 2
            ).json),
            ev(8, .prospect, .nightly, ProspectPayload(
                op: "add", id: "p_8", kind: "promise", title: "交房租", dueAt: due
            ).json),
            ev(9, .wake, .assistant, WakePayload(
                op: "schedule", id: "wk_9", prospectiveID: "p_8", source: "self_scheduled",
                because: "交房租", check: "交了吗", dueAt: due
            ).json),
            ev(10, .userMessage, .user, UserMessagePayload(text: "看图", channel: "s", blob: blobRef).json, turn: "t_2"),
            ev(11, .assistantMessage, .assistant, AssistantMessagePayload(text: "收到", ctxHash: "ctx-2").json, turn: "t_2"),
        ]
    }

    /// 造 home（账本 + 重建投影 + 可选存 blob）；返回 root。
    private func buildHome(_ name: String, storeBlob: Bool = true) throws -> URL {
        let root = base.appending(path: name, directoryHint: .isDirectory)
        try AppPaths.prepare(root: root)
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        for event in allEvents() {
            _ = try log.appendLine(try LedgerCodec.encodeLine(event))
        }
        if storeBlob {
            try BlobStore(root: root).put(data: blobData, mime: "image/png")
        }
        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        try projector.rebuild(from: allEvents(), clock: FixedClock(fixedDate))
        projector.close()
        return root
    }

    private func emptyTarget(_ name: String) throws -> URL {
        let root = base.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func rawLines(_ root: URL) throws -> [String] {
        let data = try Data(contentsOf: AppPaths.ledgerDirectory(root: root).appending(path: "ledger-0001.jsonl"))
        return data.split(separator: 0x0A, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private func gzipJSON(_ json: JSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try Gzip.compress(try encoder.encode(json))
    }

    // MARK: - 默认导出 → 新 home 导入：字节 + 投影逐表相等

    func testDefaultRoundTripVolumesAndProjectionEqual() async throws {
        let home1 = try buildHome("home1")
        let report = try ArchiveBundle.export(root: home1, clock: FixedClock(fixedDate))
        XCTAssertEqual(report.bundle.options, ArchiveOptions(people: true, prospects: true, blobs: false))
        XCTAssertEqual(report.volumeCount, 1)
        XCTAssertEqual(report.eventCount, 11)
        XCTAssertEqual(report.blobCount, 0)
        XCTAssertTrue(report.bundle.blobs.isEmpty, "默认包 blobs 为空")
        XCTAssertTrue(report.bundle.missingBlobs.isEmpty)
        XCTAssertTrue(report.stripped == 0)
        XCTAssertEqual(Array(report.data.prefix(2)), [0x1F, 0x8B], "gzip 魔数")
        XCTAssertEqual(try ArchiveBundle.decode(report.data), report.bundle, "encode / decode 往返")
        XCTAssertEqual(report.bundle.exportedAt, Timestamp.string(from: fixedDate, timeZone: .current))

        // bundle JSON 可读（gzip -dc）：format / version / options
        let raw = try Gzip.decompress(report.data)
        let json = try JSONDecoder().decode(JSONValue.self, from: raw)
        XCTAssertEqual(json["format"]?.stringValue, "mangoz-export")
        XCTAssertEqual(json["version"]?.intValue, 1)
        XCTAssertEqual(json["options"]?["people"]?.boolValue, true)
        XCTAssertEqual(json["options"]?["prospects"]?.boolValue, true)
        XCTAssertEqual(json["options"]?["blobs"]?.boolValue, false)
        XCTAssertEqual(json["blobs"]?.objectValue?.count, 0)

        let target = try emptyTarget("target")
        let imported = try await ArchiveBundle.importArchive(
            from: report.data, root: target, clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(imported.volumes, 1)
        XCTAssertEqual(imported.events, 11)
        XCTAssertEqual(imported.blobs, 0)
        XCTAssertNil(imported.backedUpTo)
        XCTAssertTrue(imported.summaryLine.contains("volumes: 1"))
        XCTAssertTrue(imported.summaryLine.contains("events: 11"))
        XCTAssertTrue(imported.summaryLine.contains("blobs: 0"))
        XCTAssertTrue(imported.summaryLine.contains("rebuilt: ok"))

        // 卷字节 ==
        let originalBytes = try Data(contentsOf: AppPaths.ledgerDirectory(root: home1).appending(path: "ledger-0001.jsonl"))
        let importedBytes = try Data(contentsOf: AppPaths.ledgerDirectory(root: target).appending(path: "ledger-0001.jsonl"))
        XCTAssertEqual(importedBytes, originalBytes, "导入即还原，账本字节与导出时一致")

        // 重建投影逐表 ==
        let p1 = try Projector(databaseURL: AppPaths.databaseURL(root: home1))
        defer { p1.close() }
        let p2 = try Projector(databaseURL: AppPaths.databaseURL(root: target))
        defer { p2.close() }
        XCTAssertEqual(try p2.tableDump(), try p1.tableDump(), "导入后 tableDump 逐表逐行相等")
        XCTAssertEqual(try p2.people().map(\.name), ["阿哲"])
        XCTAssertEqual(try p2.prospects().map(\.id), ["p_8"])
        XCTAssertEqual(try p2.messages().count, 4)
    }

    // MARK: - 选项剥离

    func testWithoutProspectsStripsProspectAndWakeLines() async throws {
        let home1 = try buildHome("home1")
        let originalLines = try rawLines(home1)
        let report = try ArchiveBundle.export(
            root: home1, options: ArchiveOptions(people: true, prospects: false, blobs: false),
            clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(report.bundle.options, ArchiveOptions(people: true, prospects: false, blobs: false))
        XCTAssertEqual(report.stripped, 2)
        let lines = report.bundle.volumes[0].lines
        XCTAssertEqual(lines.count, 11)
        for (index, line) in lines.enumerated() {
            if index == 7 || index == 8 { // seq 8 prospect / seq 9 wake
                let shell = try LedgerCodec.decodeLine(Data(line.utf8))
                XCTAssertEqual(shell.seq, Int64(index + 1))
                XCTAssertTrue(LedgerRedaction.isShell(shell))
                XCTAssertEqual(SystemPayload(json: shell.payload).op, "redacted")
                XCTAssertEqual(SystemPayload(json: shell.payload).detail, "export:without_prospects")
            } else {
                XCTAssertEqual(line, originalLines[index], "其余行逐字节不变")
            }
        }

        let target = try emptyTarget("target")
        _ = try await ArchiveBundle.importArchive(from: report.data, root: target, clock: FixedClock(fixedDate))
        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: target))
        defer { projector.close() }
        XCTAssertTrue(try projector.prospects().isEmpty, "prospects 表空")
        XCTAssertTrue(try projector.wakes().isEmpty, "wakes 表空")
        XCTAssertEqual(try projector.people().count, 1, "people 不受影响")
        let importedLines = try rawLines(target)
        XCTAssertEqual(importedLines, lines)
        // 其他行字节不变
        XCTAssertEqual(importedLines[1], originalLines[1])
    }

    func testWithoutPeopleStripsRelationshipAndPersonFacts() async throws {
        let home1 = try buildHome("home1")
        let originalLines = try rawLines(home1)
        let report = try ArchiveBundle.export(
            root: home1, options: ArchiveOptions(people: false, prospects: true, blobs: false),
            clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(report.stripped, 2, "relationship_propose + about p_ 的 correction")
        let lines = report.bundle.volumes[0].lines
        for index in [4, 5] { // seq 5 / seq 6
            let shell = try LedgerCodec.decodeLine(Data(lines[index].utf8))
            XCTAssertTrue(LedgerRedaction.isShell(shell))
            XCTAssertEqual(SystemPayload(json: shell.payload).detail, "export:without_people")
            XCTAssertEqual(shell.seq, Int64(index + 1))
        }
        for index in [0, 1, 2, 3, 6, 7, 8, 9, 10] {
            XCTAssertEqual(lines[index], originalLines[index], "第 \(index) 行逐字节不变")
        }
        XCTAssertTrue(lines[6].contains("爱拿铁"), "self fact 不剥")

        let target = try emptyTarget("target")
        _ = try await ArchiveBundle.importArchive(from: report.data, root: target, clock: FixedClock(fixedDate))
        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: target))
        defer { projector.close() }
        XCTAssertTrue(try projector.people().isEmpty, "people 空")
        XCTAssertTrue(try projector.facts(about: "p_5").isEmpty, "人物 fact 不出")
        XCTAssertEqual(try projector.facts(about: "self").map(\.statement), ["爱拿铁"])
        XCTAssertEqual(try projector.messages().count, 4, "消息不动")
    }

    // MARK: - blobs

    func testWithBlobsExportsReferencedBlobAndReportsMissing() async throws {
        let home1 = try buildHome("home1")
        let sha = blobRef.sha256

        // 默认不带 blobs
        let defaultReport = try ArchiveBundle.export(root: home1, clock: FixedClock(fixedDate))
        XCTAssertEqual(defaultReport.blobCount, 0)
        XCTAssertTrue(defaultReport.bundle.blobs.isEmpty)

        // --with-blobs
        let withBlobs = try ArchiveBundle.export(
            root: home1, options: ArchiveOptions(people: true, prospects: true, blobs: true),
            clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(withBlobs.blobCount, 1)
        XCTAssertEqual(withBlobs.bundle.blobs[sha], blobData.base64EncodedString())
        XCTAssertTrue(withBlobs.bundle.options.blobs)
        let decoded = try ArchiveBundle.decode(withBlobs.data)
        XCTAssertEqual(decoded, withBlobs.bundle)

        let target = try emptyTarget("target")
        let imported = try await ArchiveBundle.importArchive(
            from: withBlobs.data, root: target, clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(imported.blobs, 1)
        let restored = try Data(contentsOf: BlobStore(root: target).url(sha256: sha))
        XCTAssertEqual(restored, blobData, "blob 字节还原")

        // 缺 blob：跳过、记 missing_blobs、不失败
        try FileManager.default.removeItem(at: BlobStore(root: home1).url(sha256: sha))
        let missing = try ArchiveBundle.export(
            root: home1, options: ArchiveOptions(people: true, prospects: true, blobs: true),
            clock: FixedClock(fixedDate)
        )
        XCTAssertEqual(missing.blobCount, 0)
        XCTAssertEqual(missing.missingBlobs, [sha])
        XCTAssertEqual(missing.bundle.missingBlobs, [sha])
        XCTAssertTrue(missing.bundle.blobs.isEmpty)
        let decodedMissing = try ArchiveBundle.decode(missing.data)
        XCTAssertEqual(decodedMissing.missingBlobs, [sha])
        let target2 = try emptyTarget("target2")
        let imported2 = try await ArchiveBundle.importArchive(from: missing.data, root: target2, clock: FixedClock(fixedDate))
        XCTAssertEqual(imported2.blobs, 0)
    }

    // MARK: - 目标非空 / --force

    func testImportRejectsNonEmptyTargetAndForceBacksUpOldData() async throws {
        let home1 = try buildHome("home1")
        let report = try ArchiveBundle.export(root: home1, clock: FixedClock(fixedDate))

        // 目标已有账本卷 → 拒绝
        let target = try buildHome("target", storeBlob: false)
        let oldBytes = try Data(contentsOf: AppPaths.ledgerDirectory(root: target).appending(path: "ledger-0001.jsonl"))
        do {
            _ = try await ArchiveBundle.importArchive(from: report.data, root: target, clock: FixedClock(fixedDate))
            XCTFail("非空目录应拒绝")
        } catch {
            XCTAssertEqual(error as? ArchiveError, .targetNotEmpty)
        }
        XCTAssertEqual(
            try Data(contentsOf: AppPaths.ledgerDirectory(root: target).appending(path: "ledger-0001.jsonl")),
            oldBytes, "拒绝时零写入"
        )

        // --force：旧 ledger / db / snapshots / blobs 进 backup/import-<stamp>/
        let snapDir = AppPaths.snapshotsDirectory(root: target)
        try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        try Data("snap".utf8).write(to: snapDir.appending(path: "old.json.gz"))
        let blobFile = BlobStore(root: target).url(sha256: "oldsha")
        try FileManager.default.createDirectory(at: AppPaths.blobsDirectory(root: target), withIntermediateDirectories: true)
        try Data("oldblob".utf8).write(to: blobFile)

        let forced = try await ArchiveBundle.importArchive(
            from: report.data, root: target, force: true, clock: FixedClock(fixedDate)
        )
        let backup = try XCTUnwrap(forced.backedUpTo)
        XCTAssertTrue(backup.path.contains("backup/import-"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appending(path: "ledger/ledger-0001.jsonl").path))
        XCTAssertEqual(
            try Data(contentsOf: backup.appending(path: "ledger/ledger-0001.jsonl")), oldBytes, "旧账本进备份"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appending(path: "db/mangoz.sqlite").path), "旧库进备份")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appending(path: "snapshots/old.json.gz").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appending(path: "blobs/oldsha").path))
        XCTAssertEqual(
            try rawLines(target),
            try rawLines(home1),
            "新账本 = 导入包"
        )
        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: target))
        defer { projector.close() }
        XCTAssertEqual(try projector.people().map(\.name), ["阿哲"])
    }

    // MARK: - 坏包拒绝且目标零写入

    func testImportRejectsBadFormatVersionAndBadContentWithoutWriting() async throws {
        let home1 = try buildHome("home1")
        let report = try ArchiveBundle.export(root: home1, clock: FixedClock(fixedDate))
        let baseJSON = try JSONDecoder().decode(JSONValue.self, from: try Gzip.decompress(report.data))

        func expect(_ expected: ArchiveError, _ data: Data, file: StaticString = #filePath, line: UInt = #line) async throws {
            let target = try emptyTarget("reject-\(UUID().uuidString)")
            do {
                _ = try await ArchiveBundle.importArchive(from: data, root: target, clock: FixedClock(fixedDate))
                XCTFail("应拒绝 \(expected)", file: file, line: line)
            } catch {
                XCTAssertEqual(error as? ArchiveError, expected, file: file, line: line)
            }
            let remaining = (try? FileManager.default.contentsOfDirectory(atPath: target.path)) ?? []
            XCTAssertTrue(remaining.isEmpty, "坏包拒绝且目标零写入（实际：\(remaining)）", file: file, line: line)
        }

        // format 不符
        var badFormat = baseJSON
        if case .object(var obj) = badFormat { obj["format"] = .string("mango-export"); badFormat = .object(obj) }
        try await expect(.unsupportedFormat("mango-export"), try gzipJSON(badFormat))

        // 版本缺失
        var noVersion = baseJSON
        if case .object(var obj) = noVersion { obj.removeValue(forKey: "version"); noVersion = .object(obj) }
        try await expect(.unsupportedVersion(nil), try gzipJSON(noVersion))

        // 版本不支持
        var future = baseJSON
        if case .object(var obj) = future { obj["version"] = .int(2); future = .object(obj) }
        try await expect(.unsupportedVersion(2), try gzipJSON(future))

        // 坏行
        var badLine = report.bundle
        badLine.volumes[0].lines.append("not json")
        try await expect(.badLine(volume: "ledger-0001.jsonl", index: 11), try ArchiveBundle.encode(badLine))

        // 非法卷名（防路径穿越）
        var badName = report.bundle
        badName.volumes[0].name = "../evil.jsonl"
        try await expect(.invalidVolumeName("../evil.jsonl"), try ArchiveBundle.encode(badName))

        // 坏 blob（base64 不合法 / sha 不匹配）
        var badBlob = report.bundle
        badBlob.blobs[String(repeating: "a", count: 64)] = "!!!notbase64!!!"
        try await expect(.blobVerifyFailed(String(repeating: "a", count: 64)), try ArchiveBundle.encode(badBlob))

        var wrongSha = report.bundle
        wrongSha.blobs[String(repeating: "b", count: 64)] = Data("hello".utf8).base64EncodedString()
        try await expect(.blobVerifyFailed(String(repeating: "b", count: 64)), try ArchiveBundle.encode(wrongSha))
    }

    // MARK: - 编解码错误 / 锁 / 只读

    func testDecodeErrorsAndGzipRoundTrip() throws {
        let bundle = ArchiveBundle(
            exportedAt: "2026-12-21T10:00:00.000+08:00",
            options: ArchiveOptions(),
            volumes: [ArchiveVolume(name: "ledger-0001.jsonl", lines: [])],
            blobs: [:], missingBlobs: []
        )
        let data = try ArchiveBundle.encode(bundle)
        XCTAssertEqual(try ArchiveBundle.decode(data), bundle)

        do {
            _ = try ArchiveBundle.decode(Data("not-gzip".utf8))
            XCTFail("非 gzip 应拒绝")
        } catch {
            XCTAssertEqual(error as? ArchiveError, .notArchive("gzip"))
        }
        do {
            _ = try ArchiveBundle.decode(try Gzip.compress(Data("not json".utf8)))
            XCTFail("非 JSON 应拒绝")
        } catch {
            XCTAssertEqual(error as? ArchiveError, .notArchive("json"))
        }
    }

    func testExportDoesNotTakeLockWhileImportDoes() async throws {
        let home1 = try buildHome("home1")
        let report = try ArchiveBundle.export(root: home1, clock: FixedClock(fixedDate))

        let lock1 = try InstanceLock(url: AppPaths.lockFile(root: home1))
        defer { lock1.release() }
        // export 只读快照，不抢锁
        let held = try ArchiveBundle.export(root: home1, clock: FixedClock(fixedDate))
        XCTAssertEqual(held.data, report.data)

        // import 抢锁：被占 → alreadyLocked，零写入
        let target = try emptyTarget("target")
        let lock2 = try InstanceLock(url: AppPaths.lockFile(root: target))
        defer { lock2.release() }
        do {
            _ = try await ArchiveBundle.importArchive(from: report.data, root: target, clock: FixedClock(fixedDate))
            XCTFail("锁被占应失败")
        } catch {
            XCTAssertEqual(error as? InstanceLockError, .alreadyLocked(path: AppPaths.lockFile(root: target).path))
        }
        XCTAssertNil(try? FileManager.default.contentsOfDirectory(atPath: AppPaths.ledgerDirectory(root: target).path))
    }
}
