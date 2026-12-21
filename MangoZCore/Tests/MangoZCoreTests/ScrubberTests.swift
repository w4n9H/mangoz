import XCTest
import MangoZKit
@testable import MangoZCore

/// P5.4：硬删 `mangozctl scrub`（`LedgerRedaction` + `Scrubber`）。
final class ScrubberTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)
    private let hashH = String(repeating: "ab", count: 32)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-scrubber-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - 夹具

    private func ts(_ minute: Int) -> String {
        String(format: "2026-12-21T10:%02d:00.000+08:00", minute)
    }

    private func blobRef(_ text: String) -> BlobRef {
        let data = Data(text.utf8)
        return BlobRef(sha256: BlobStore.sha256Hex(data), bytes: data.count, mime: "image/png")
    }

    /// 20+ 事件：user / assistant / snapshot / tool / episode / fact / procedure / blob / 保护行。
    private func allEvents() -> [LedgerEvent] {
        let blobA = blobRef("blob-a")
        let blobB = blobRef("blob-b")
        return [
            LedgerEvent(seq: 1, ts: ts(0), type: .system, source: .system,
                        payload: SystemPayload(op: "start").json),
            LedgerEvent(seq: 2, ts: ts(1), turn: "t_1", type: .userMessage, source: .user,
                        payload: UserMessagePayload(text: "你上周说要去大理", channel: "s").json),
            LedgerEvent(seq: 3, ts: ts(2), turn: "t_1", type: .assistantMessage, source: .assistant,
                        payload: AssistantMessagePayload(
                            text: "记住了，大理。", ctxHash: hashH,
                            usage: TokenUsage(prompt: 10, completion: 3)
                        ).json),
            LedgerEvent(seq: 4, ts: ts(3), turn: "t_1", type: .contextSnapshot, source: .system,
                        payload: ContextSnapshotPayload(
                            hash: "snap-4", systemVersion: "p1", blocks: [.init(name: "system", tokens: 5)]
                        ).json),
            LedgerEvent(seq: 5, ts: ts(4), turn: "t_1", type: .toolCall, source: .tool,
                        payload: ToolCallPayload(
                            callID: "call_1", tool: "datetime.now", args: .object([:]),
                            effect: .read, gate: .auto
                        ).json),
            LedgerEvent(seq: 6, ts: ts(5), turn: "t_1", type: .toolResult, source: .tool,
                        payload: ToolResultPayload(
                            callID: "call_1", tool: "datetime.now", status: .ok, content: "2026-12-21"
                        ).json),
            LedgerEvent(seq: 7, ts: ts(6), type: .episode, source: .nightly,
                        payload: EpisodePayload(
                            id: "ep_7", day: "2026-12-21", title: "聊旅行", body: "她想去大理。",
                            fromSeq: 2, toSeq: 3
                        ).json),
            LedgerEvent(seq: 8, ts: ts(7), type: .correction, source: .user,
                        payload: CorrectionPayload(
                            about: "self", topic: "旅行", statement: "想去大理", sourceSeq: 2
                        ).json),
            LedgerEvent(seq: 9, ts: ts(8), type: .growth, source: .nightly,
                        payload: GrowthPayload(
                            op: "apply", tool: "procedural.learn", proposalID: "gp_9",
                            args: .object(["name": .string("订票"), "when_to_use": .string("出行"),
                                           "steps": .array([.string("看时间")])]),
                            evidence: [2]
                        ).json),
            LedgerEvent(seq: 10, ts: ts(9), turn: "t_2", type: .userMessage, source: .user,
                        payload: UserMessagePayload(text: "看这张图", channel: "s", blob: blobA).json),
            LedgerEvent(seq: 11, ts: ts(10), turn: "t_2", type: .userMessage, source: .user,
                        payload: UserMessagePayload(text: "发你一张", channel: "s", blob: blobB).json),
            LedgerEvent(seq: 12, ts: ts(11), turn: "t_2", type: .assistantMessage, source: .assistant,
                        payload: AssistantMessagePayload(
                            text: "图收到", ctxHash: "ctx-12",
                            usage: TokenUsage(prompt: 8, completion: 2)
                        ).json),
            LedgerEvent(seq: 13, ts: ts(12), turn: "t_3", type: .userMessage, source: .user,
                        payload: UserMessagePayload(text: "再发一张", channel: "s", blob: blobA).json),
            LedgerEvent(seq: 14, ts: ts(13), turn: "t_3", type: .assistantMessage, source: .assistant,
                        payload: AssistantMessagePayload(
                            text: "又是这张", ctxHash: "ctx-14",
                            usage: TokenUsage(prompt: 8, completion: 2)
                        ).json),
            LedgerEvent(seq: 15, ts: ts(14), type: .system, source: .system,
                        payload: SystemPayload(op: "stop").json),
            LedgerEvent(seq: 16, ts: ts(15), type: .forget, source: .user,
                        payload: ForgetPayload(op: "delete", ids: ["f_999"]).json),
            LedgerEvent(seq: 17, ts: ts(16), type: .system, source: .system,
                        payload: SystemPayload(op: "rebuild", detail: "manual").json),
            LedgerEvent(seq: 18, ts: ts(17), type: .system, source: .system,
                        payload: SystemPayload(op: "config", key: "lookback", value: LookbackConfig().json).json),
            LedgerEvent(seq: 19, ts: ts(18), type: .nightly, source: .nightly,
                        payload: NightlyPayload(day: "2026-12-21", status: "ok", proposals: 0, episodes: 1).json),
            LedgerEvent(seq: 20, ts: ts(19), type: .system, source: .system,
                        payload: SystemPayload(op: "scrub", detail: "redacted").json),
        ]
    }

    private var ledgerDir: URL { AppPaths.ledgerDirectory(root: root) }
    private var lockURL: URL { AppPaths.lockFile(root: root) }

    @discardableResult
    private func makeHome(events: [LedgerEvent], buildProjection: Bool = true) throws -> EventLog {
        try AppPaths.prepare(root: root)
        let log = EventLog(directory: ledgerDir)
        for event in events {
            _ = try log.appendLine(try LedgerCodec.encodeLine(event))
        }
        if buildProjection {
            let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
            try projector.rebuild(from: events, clock: FixedClock(fixedDate))
            projector.close()
        }
        return log
    }

    private func originalLines(_ log: EventLog) throws -> [Data] {
        try log.readVolume(1)
    }

    private func backupFileURLs() -> [URL] {
        let dir = root.appending(path: "backup")
        guard let subs = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        return subs.flatMap { sub in
            ((try? FileManager.default.contentsOfDirectory(
                at: sub, includingPropertiesForKeys: [.isDirectoryKey]
            )) ?? []).filter { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
            }
        }
    }

    // MARK: - LedgerRedaction

    func testShellLineFormatAndDetection() throws {
        let original = LedgerEvent(
            seq: 42, ts: ts(1), turn: "t_1", type: .userMessage, source: .user,
            payload: UserMessagePayload(text: "敏感原文", channel: "s").json
        )
        let line = try LedgerRedaction.shellLine(for: original)
        let text = String(decoding: line, as: UTF8.self)
        XCTAssertFalse(text.contains("敏感原文"))
        let shell = try LedgerCodec.decodeLine(line)
        XCTAssertEqual(shell.v, 1)
        XCTAssertEqual(shell.seq, 42, "seq 保留")
        XCTAssertEqual(shell.ts, ts(1), "ts 保留")
        XCTAssertEqual(shell.type, .system)
        XCTAssertEqual(shell.source, .system)
        XCTAssertNil(shell.turn)
        XCTAssertNil(shell.originSeq)
        XCTAssertEqual(SystemPayload(json: shell.payload).op, "scrub")
        XCTAssertEqual(SystemPayload(json: shell.payload).detail, "redacted")
        XCTAssertTrue(LedgerRedaction.isShell(shell))
        XCTAssertEqual(try LedgerRedaction.shellLine(for: original), line, "确定性字节")

        let redacted = LedgerEvent(
            seq: 43, ts: ts(2), type: .system, source: .system,
            payload: SystemPayload(op: "redacted", detail: "export:without_people").json
        )
        XCTAssertTrue(LedgerRedaction.isShell(redacted))
        XCTAssertFalse(LedgerRedaction.isShell(original))
        XCTAssertFalse(LedgerRedaction.isShell(LedgerEvent(
            seq: 44, ts: ts(3), type: .system, source: .system,
            payload: SystemPayload(op: "start").json
        )))

        for protected: (EventType, JSONValue) in [
            (.system, SystemPayload(op: "start").json),
            (.system, SystemPayload(op: "stop").json),
            (.system, SystemPayload(op: "rebuild").json),
            (.system, SystemPayload(op: "scrub", detail: "redacted").json),
            (.system, SystemPayload(op: "redacted", detail: "export").json),
            (.forget, ForgetPayload(op: "delete", ids: ["f_1"]).json),
        ] {
            let event = LedgerEvent(seq: 45, ts: ts(4), type: protected.0, source: .system, payload: protected.1)
            XCTAssertTrue(LedgerRedaction.isProtected(event), "\(protected.0.rawValue) 应受保护")
        }
        XCTAssertFalse(LedgerRedaction.isProtected(original))
        XCTAssertFalse(LedgerRedaction.isProtected(LedgerEvent(
            seq: 46, ts: ts(5), type: .system, source: .system,
            payload: SystemPayload(op: "config", key: "lookback", value: LookbackConfig().json).json
        )))
    }

    // MARK: - 换壳 + 备份

    func testScrubUserMessageTurnsLineIntoshellAndOtherLinesUnchanged() async throws {
        let events = allEvents()
        let log = try makeHome(events: events)
        let before = try originalLines(log)
        XCTAssertEqual(before.count, events.count)

        let report = try await Scrubber.scrub(root: root, seqs: [2], clock: FixedClock(fixedDate))
        XCTAssertEqual(report.scrubbed, 1)
        XCTAssertEqual(report.already, 0)
        XCTAssertEqual(Set(report.derivedDeleteIDs), Set(["ep_7", "f_8", "pr_9"]))
        XCTAssertEqual(report.summaryLine.contains("scrubbed: 1"), true)
        XCTAssertEqual(report.summaryLine.contains("derived forget: 3"), true)
        XCTAssertTrue(report.summaryLine.contains("backup: "), report.summaryLine)

        let after = try originalLines(log)
        XCTAssertEqual(after.count, before.count + 1, "追加一条派生 forget(delete)")
        // 非目标行逐字节不变
        for index in before.indices where index != 1 {
            XCTAssertEqual(after[index], before[index], "第 \(index) 行逐字节不变")
        }
        // 目标行变壳（seq 2 → index 1）
        let shellLine = after[1]
        let shell = try LedgerCodec.decodeLine(shellLine)
        XCTAssertEqual(shell.seq, 2)
        XCTAssertEqual(shell.ts, ts(1))
        XCTAssertEqual(shell.type, .system)
        XCTAssertEqual(SystemPayload(json: shell.payload).op, "scrub")
        XCTAssertEqual(SystemPayload(json: shell.payload).detail, "redacted")
        XCTAssertEqual(shellLine, try LedgerRedaction.shellLine(for: events[1]))
        XCTAssertFalse(String(decoding: shellLine, as: UTF8.self).contains("大理"))

        // 追加的 forget(delete)
        let forget = try LedgerCodec.decodeLine(try XCTUnwrap(after.last))
        XCTAssertEqual(forget.seq, 21)
        XCTAssertEqual(forget.type, .forget)
        XCTAssertEqual(forget.source, .user)
        let forgetPayload = ForgetPayload(json: forget.payload)
        XCTAssertEqual(forgetPayload.op, "delete")
        XCTAssertEqual(Set(forgetPayload.ids), Set(["ep_7", "f_8", "pr_9"]))

        // 备份：受影响卷整卷复制
        let backupDir = try XCTUnwrap(report.backupDirectory)
        XCTAssertTrue(backupDir.path.contains("backup/scrub-"))
        let backupFiles = backupFileURLs()
        XCTAssertEqual(backupFiles.count, 1)
        XCTAssertEqual(backupFiles.first?.lastPathComponent, "ledger-0001.jsonl")
        let backupData = try Data(contentsOf: try XCTUnwrap(backupFiles.first))
        let expected = before.map { $0 + Data([0x0A]) }.reduce(Data(), +)
        XCTAssertEqual(backupData, expected, "备份是原卷逐字节")
    }

    func testScrubWithoutDerivedKeepsMaxSeqAndNextAppendContinues() async throws {
        let events = allEvents()
        let log = try makeHome(events: events)
        // seq 11 的 blob B 只被自己引用、也不是任何 fact / episode / procedure 的来源
        let report = try await Scrubber.scrub(root: root, seqs: [11], clock: FixedClock(fixedDate))
        XCTAssertEqual(report.scrubbed, 1)
        XCTAssertTrue(report.derivedDeleteIDs.isEmpty, "没有派生 delete 就不写 forget")

        let lines = try originalLines(log)
        XCTAssertEqual(lines.count, events.count, "不追加任何事件")
        XCTAssertEqual(try LedgerReader(log: log).lastSeq(), 20, "max(seq) 不变")
        let shell = try LedgerCodec.decodeLine(lines[10])
        XCTAssertEqual(shell.seq, 11, "空号保留在壳行上，不重排")
        XCTAssertTrue(LedgerRedaction.isShell(shell))

        // 新 append 从 max(seq)+1 接续
        let writer = LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_x" }))
        let appended = try await writer.appendSystem(op: "stop")
        XCTAssertEqual(appended.seq, 21)
        XCTAssertEqual(try originalLines(log).count, events.count + 1)
    }

    // MARK: - 派生 forget + 投影重建

    func testDerivedForgetUpdatesProjectionAndFTS() async throws {
        let events = allEvents()
        _ = try makeHome(events: events)
        let report = try await Scrubber.scrub(root: root, seqs: [2], clock: FixedClock(fixedDate))
        XCTAssertEqual(Set(report.derivedDeleteIDs), Set(["ep_7", "f_8", "pr_9"]))

        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        defer { projector.close() }
        XCTAssertEqual(try projector.fact(id: "f_8")?.status, "deleted")
        let episodeStatus = try projector.readLocked { box in
            try box.scalar("SELECT status FROM episodes WHERE id = 'ep_7';").stringValue
        }
        XCTAssertEqual(episodeStatus, "deleted")
        let procedureStatus = try projector.readLocked { box in
            try box.scalar("SELECT status FROM procedures WHERE id = 'pr_9';").stringValue
        }
        XCTAssertEqual(procedureStatus, "deleted")
        for ref in ["f_8", "ep_7", "pr_9"] {
            let count = try projector.readLocked { box in
                try box.scalar("SELECT COUNT(*) FROM recall_fts WHERE ref_id = ?;", [.text(ref)]).intValue ?? 0
            }
            XCTAssertEqual(count, 0, "\(ref) 的 FTS 行已删")
        }
        // 被抹的 user_message 也不再在 messages / message FTS 里
        XCTAssertFalse(try projector.messages().contains { $0.seq == 2 })
        let messageFTSCount = try projector.readLocked { box in
            try box.scalar("SELECT COUNT(*) FROM recall_fts WHERE ref_id = '2';").intValue ?? 0
        }
        XCTAssertEqual(messageFTSCount, 0)
        XCTAssertEqual(try projector.events().first { $0.seq == 2 }?.type, "system")

        // 现库 == 用换壳后的账本重建
        let rebuilt = try Projector(databaseURL: root.appending(path: "db/rebuilt-compare.sqlite"))
        defer { rebuilt.close() }
        try rebuilt.rebuild(from: try LedgerReader(log: EventLog(directory: ledgerDir)).readAll(),
                            clock: FixedClock(fixedDate))
        XCTAssertEqual(normalized(try projector.tableDump()), normalized(try rebuilt.tableDump()),
                       "scrub 后现库与重建逐表逐行相等")
        XCTAssertEqual(try projector.metaValue("last_seq"), String(try LedgerReader(log: EventLog(directory: ledgerDir)).lastSeq() ?? 0))
    }

    func testScrubRebuildsProjectionWhenDatabaseMissing() async throws {
        let events = allEvents()
        _ = try makeHome(events: events, buildProjection: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AppPaths.databaseURL(root: root).path))

        let report = try await Scrubber.scrub(root: root, seqs: [2], clock: FixedClock(fixedDate))
        XCTAssertEqual(report.scrubbed, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: AppPaths.databaseURL(root: root).path),
                      "缺库时也由 ProjectionSync 从换壳后的账本重建")

        let projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        defer { projector.close() }
        XCTAssertEqual(try projector.lastSeq(), 21)
        XCTAssertFalse(try projector.messages().contains { $0.seq == 2 })
        XCTAssertEqual(try projector.events().first { $0.seq == 2 }?.payload["op"]?.stringValue, "scrub")
    }

    // MARK: - 快照 / blob

    func testSnapshotsContainingTargetTextOrCtxHashRemovedOthersKept() async throws {
        let events = allEvents()
        _ = try makeHome(events: events)
        let store = SnapshotStore(directory: AppPaths.snapshotsDirectory(root: root))

        // 1) 对应被抹 assistant_message 的 ctx_hash
        let byHash = SnapshotDocument(
            hash: hashH, systemVersion: "p1", model: ModelCatalog.chat,
            messages: [ChatMessage(role: "user", content: "完全无关的话")],
            blocks: [.init(name: "system", tokens: 1)]
        )
        // 2) 内容含被抹 user_message 文本
        let byText = SnapshotDocument(
            hash: String(repeating: "cd", count: 32), systemVersion: "p1", model: ModelCatalog.chat,
            messages: [ChatMessage(role: "user", content: "对话历史：你上周说要去大理")],
            blocks: [.init(name: "system", tokens: 1)]
        )
        // 3) 无关快照
        let unrelated = SnapshotDocument(
            hash: String(repeating: "ef", count: 32), systemVersion: "p1", model: ModelCatalog.chat,
            messages: [ChatMessage(role: "user", content: "今天天气不错")],
            blocks: [.init(name: "system", tokens: 1)]
        )
        let urlHash = try store.write(byHash)
        let urlText = try store.write(byText)
        let urlUnrelated = try store.write(unrelated)
        // 4) 坏文件：跳过并记日志
        let badURL = AppPaths.snapshotsDirectory(root: root).appending(path: "bad.json.gz")
        try Data("not-gzip".utf8).write(to: badURL)

        let report = try await Scrubber.scrub(root: root, seqs: [2, 3], clock: FixedClock(fixedDate))
        XCTAssertEqual(report.scrubbed, 2)
        XCTAssertEqual(report.snapshotsRemoved, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlHash.path), "ctx_hash 对应快照删除")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlText.path), "含被抹文本的快照删除")
        XCTAssertTrue(FileManager.default.fileExists(atPath: urlUnrelated.path), "无关快照保留")
        XCTAssertTrue(FileManager.default.fileExists(atPath: badURL.path), "坏文件不删")
        XCTAssertTrue(report.logs.contains { $0.contains("bad.json.gz") }, "坏快照跳过并记日志")
    }

    func testBlobRemovedOnlyWhenNoRemainingReference() async throws {
        let events = allEvents()
        _ = try makeHome(events: events)
        let store = BlobStore(root: root)
        let dataA = Data("blob-a".utf8)
        let dataB = Data("blob-b".utf8)
        let refA = try store.put(data: dataA, mime: "image/png")
        let refB = try store.put(data: dataB, mime: "image/png")
        XCTAssertTrue(store.exists(refA))
        XCTAssertTrue(store.exists(refB))

        // seq 10 / 11 是带 blob 的 user_message；blobA 还被 seq 13 引用 → 留；blobB 只此一份 → 删
        let report = try await Scrubber.scrub(root: root, seqs: [10, 11], clock: FixedClock(fixedDate))
        XCTAssertEqual(report.scrubbed, 2)
        XCTAssertEqual(report.blobsRemoved, 1)
        XCTAssertTrue(store.exists(refA), "仍被其余行引用 → 保留")
        XCTAssertFalse(store.exists(refB), "无引用 → 删除")
    }

    // MARK: - 锁 / 幂等 / 校验

    func testLockHeldFailsWithNoWrites() async throws {
        let events = allEvents()
        let log = try makeHome(events: events)
        let before = try originalLines(log)

        let lock = try InstanceLock(url: lockURL)
        defer { lock.release() }
        do {
            _ = try await Scrubber.scrub(root: root, seqs: [2], clock: FixedClock(fixedDate))
            XCTFail("锁被占应失败")
        } catch {
            XCTAssertEqual(error as? InstanceLockError, .alreadyLocked(path: lockURL.path))
        }
        XCTAssertEqual(try originalLines(log), before, "零写入")
        XCTAssertTrue(backupFileURLs().isEmpty, "未建备份")
    }

    func testRescrubSameSeqIsIdempotentAlready() async throws {
        let events = allEvents()
        let log = try makeHome(events: events)
        let first = try await Scrubber.scrub(root: root, seqs: [2], clock: FixedClock(fixedDate))
        XCTAssertEqual(first.scrubbed, 1)
        let afterFirst = try originalLines(log)

        let second = try await Scrubber.scrub(root: root, seqs: [2], clock: FixedClock(fixedDate))
        XCTAssertEqual(second.scrubbed, 0)
        XCTAssertEqual(second.already, 1)
        XCTAssertTrue(second.derivedDeleteIDs.isEmpty)
        XCTAssertNil(second.backupDirectory, "无事不建备份")
        XCTAssertEqual(try originalLines(log), afterFirst, "重复 scrub 幂等")
        XCTAssertEqual(backupFileURLs().count, 1, "只有第一次的备份")

        // 混合：已壳 + 新目标
        let mixed = try await Scrubber.scrub(root: root, seqs: [2, 11], clock: FixedClock(fixedDate))
        XCTAssertEqual(mixed.scrubbed, 1)
        XCTAssertEqual(mixed.already, 1)
    }

    func testRejectsProtectedLinesAndUnknownSeqWithoutWriting() async throws {
        let events = allEvents()
        let log = try makeHome(events: events)
        let before = try originalLines(log)

        for protected: Int64 in [1, 15, 16, 17] {
            do {
                _ = try await Scrubber.scrub(root: root, seqs: [2, protected], clock: FixedClock(fixedDate))
                XCTFail("seq \(protected) 应拒绝")
            } catch {
                XCTAssertEqual(error as? ScrubError, .protectedLine(protected), "seq \(protected)")
            }
        }
        // 已是壳 → already 跳过（不报错、不写、不建备份）
        let shellOnly = try await Scrubber.scrub(root: root, seqs: [20], clock: FixedClock(fixedDate))
        XCTAssertEqual(shellOnly.scrubbed, 0)
        XCTAssertEqual(shellOnly.already, 1)
        XCTAssertNil(shellOnly.backupDirectory)
        do {
            _ = try await Scrubber.scrub(root: root, seqs: [999], clock: FixedClock(fixedDate))
            XCTFail("不存在 seq 应报错")
        } catch {
            XCTAssertEqual(error as? ScrubError, .seqNotFound(999))
        }
        XCTAssertEqual(try originalLines(log), before, "任一非法 → 零写入（合法目标也不动）")
        XCTAssertTrue(backupFileURLs().isEmpty)
    }

    func testPlanPreviewIsReadOnly() throws {
        let events = allEvents()
        let log = try makeHome(events: events)
        let before = try originalLines(log)
        let plan = try Scrubber.plan(root: root, seqs: [2, 2, 20, 11])
        XCTAssertEqual(plan.targets, [2, 11], "去重升序、去掉已是壳的")
        XCTAssertEqual(plan.already, [20])
        XCTAssertEqual(plan.derivedDeleteIDs.count, 3)
        XCTAssertTrue(plan.previewLines.contains { $0.contains("seq 2") && $0.contains("user_message") })
        XCTAssertEqual(try originalLines(log), before, "plan 不写任何文件")
    }

    private func normalized(_ dump: [String: [[SQLValue]]]) -> [String: [[SQLValue]]] {
        var out = dump
        out["meta"] = out["meta"]?.filter { row in
            !(row.count >= 2 && row[0].stringValue == "rebuilt_at")
        }
        return out
    }
}
