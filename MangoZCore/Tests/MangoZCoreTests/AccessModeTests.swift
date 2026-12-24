import XCTest
import MangoZKit
@testable import MangoZCore

/// 访问模式（M 输入条底部「普通模式 / 允许完全访问」）：配置持久化 + 执行器免确认卡 + 硬边界保留 + 成长确认修订直接生效。
final class AccessModeTests: XCTestCase {
    private final class FixedClock: Clock, @unchecked Sendable {
        let fixed: Date
        init(_ date: Date) { fixed = date }
        func now() -> Date { fixed }
    }

    private final class SeqIDs: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func next(_ prefix: String) -> String {
            lock.lock()
            defer { lock.unlock() }
            n += 1
            return prefix + String(format: "%04x", n)
        }
    }

    private var base: URL!
    private var home: URL!
    private var work: URL!
    private var writer: LedgerWriter!
    private var reader: LedgerReader!
    private var projector: Projector!
    private var executor: ToolExecutor!

    override func setUpWithError() throws {
        let fm = FileManager.default
        base = fm.temporaryDirectory
            .appending(path: "mangoz-access-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: home.appending(path: "Documents", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        let clock = FixedClock(Date(timeIntervalSince1970: 1_800_000_000))
        let ids = SeqIDs()
        let idGen = IDGen(turn: { ids.next("t_") }, entity: { ids.next($0) })
        let log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(log: log, clock: clock, idGen: idGen)
        reader = LedgerReader(log: log)
        projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        let center = ApprovalCenter(writer: writer, reader: reader, projector: projector, clock: clock)
        executor = ToolExecutor(
            writer: writer, reader: reader, projector: projector, clock: clock, idGen: idGen,
            home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil }, webRetry: .immediate(), approvalTTL: 1_800,
            approvals: center, usageMeter: UsageMeter(clock: clock),
            minimaxKeyProvider: { nil }
        )
    }

    override func tearDownWithError() throws {
        projector?.close()
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: - 辅助

    private func enableFullAccess() async throws {
        let event = try await writer.appendSystemConfig(
            key: "access", value: AccessConfig(mode: .fullAccess).json
        )
        try projector.apply(event)
    }

    private func approvalEvents() throws -> [ApprovalPayload] {
        try reader.readAll()
            .filter { $0.type == .approval }
            .map { ApprovalPayload(json: $0.payload) }
    }

    // MARK: - 配置

    func testAccessConfigDefaultsRoundtripAndFoldsMeta() throws {
        XCTAssertEqual(AccessMode.allCases, [.normal, .fullAccess])
        XCTAssertEqual(AccessMode.normal.title, "普通模式")
        XCTAssertEqual(AccessMode.fullAccess.title, "完全访问")
        XCTAssertEqual(AccessMode.normal.menuTitle, "普通模式 · 动手前先问")
        XCTAssertEqual(AccessMode.fullAccess.menuTitle, "完全访问 · 不弹确认卡直接做")
        XCTAssertEqual(AccessMode.normal.rawValue, "normal")
        XCTAssertEqual(AccessMode.fullAccess.rawValue, "full_access")
        XCTAssertTrue(AccessMode.normal.detail.contains("确认卡"))
        XCTAssertTrue(AccessMode.fullAccess.detail.contains("不再弹确认卡"))
        XCTAssertTrue(AccessMode.fullAccess.detail.contains("仍会被拒"))
        XCTAssertEqual(AccessConfig().mode, .normal, "缺省普通模式")
        for mode in AccessMode.allCases {
            let config = AccessConfig(mode: mode)
            XCTAssertEqual(AccessConfig(json: config.json), config)
        }
        XCTAssertNil(AccessConfig(json: .object(["mode": .string("nope")])))
        XCTAssertNil(AccessConfig(json: .object([:])))
        XCTAssertTrue(AccessConfig(mode: .fullAccess).canonicalText.contains("full_access"))

        let cfgRoot = base.appending(path: "cfg", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cfgRoot, withIntermediateDirectories: true)
        let cfgProjector = try Projector(databaseURL: cfgRoot.appending(path: "db.sqlite"))
        defer { cfgProjector.close() }
        XCTAssertEqual(AccessConfig.load(projector: cfgProjector), AccessConfig(), "无配置读默认普通模式")

        func config(_ seq: Int64, _ value: JSONValue) -> LedgerEvent {
            LedgerEvent(
                seq: seq, ts: "2026-12-23T10:00:0\(seq).000+08:00",
                type: .system, source: .system,
                payload: SystemPayload(op: "config", detail: "", key: "access", value: value).json
            )
        }

        try cfgProjector.apply([
            config(1, AccessConfig(mode: .fullAccess).json)
        ])
        XCTAssertEqual(AccessConfig.load(projector: cfgProjector).mode, .fullAccess)
        XCTAssertEqual(
            try cfgProjector.metaValue("access"),
            AccessConfig(mode: .fullAccess).canonicalText
        )

        // 坏值忽略：保留旧值
        try cfgProjector.apply([
            config(2, .object(["mode": .string("nope")])),
        ])
        XCTAssertEqual(AccessConfig.load(projector: cfgProjector).mode, .fullAccess)

        // 切回普通模式：持久化覆盖
        try cfgProjector.apply([
            config(3, AccessConfig(mode: .normal).json)
        ])
        XCTAssertEqual(AccessConfig.load(projector: cfgProjector).mode, .normal)
        XCTAssertEqual(
            try cfgProjector.metaValue("access"),
            AccessConfig(mode: .normal).canonicalText
        )
    }

    // MARK: - 普通模式不变 / 完全访问免卡

    func testNormalModeStillPopsCards() async throws {
        XCTAssertFalse(executor.allowsFullAccess())
        let write = try await executor.execute(
            callID: "c_write", tool: "write",
            arguments: .object([
                "path": .string("../home/Documents/normal.txt"),
                "content": .string("nope"),
            ]),
            turn: "t_0001"
        )
        XCTAssertEqual(write.status, .pendingApproval)
        XCTAssertNotNil(write.approvalID)

        let shell = try await executor.execute(
            callID: "c_shell", tool: "shell_run",
            arguments: .object(["command": .string("touch normal.txt")]),
            turn: "t_0001"
        )
        XCTAssertEqual(shell.status, .pendingApproval)
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appending(path: "normal.txt").path))
        XCTAssertEqual(try approvalEvents().count, 2)
        XCTAssertTrue(try approvalEvents().allSatisfy { $0.status == .requested })
    }

    func testFullAccessAutoApprovesWriteEditTrashShellAndJobs() async throws {
        try await enableFullAccess()
        XCTAssertTrue(executor.allowsFullAccess())

        // 出工作区写：直接执行并落盘
        let write = try await executor.execute(
            callID: "c_write", tool: "write",
            arguments: .object([
                "path": .string("../home/Documents/auto.txt"),
                "content": .string("自动写入\n"),
            ]),
            turn: "t_0001"
        )
        XCTAssertEqual(write.status, .ok, write.message ?? "")
        XCTAssertNil(write.approvalID)
        XCTAssertEqual(
            try String(contentsOf: home.appending(path: "Documents/auto.txt"), encoding: .utf8),
            "自动写入\n"
        )

        // 出工作区改：直接执行
        try Data("hello there".utf8).write(to: home.appending(path: "Documents/edit.txt"))
        let edit = try await executor.execute(
            callID: "c_edit", tool: "edit",
            arguments: .object([
                "path": .string("../home/Documents/edit.txt"),
                "old": .string("hello"),
                "new": .string("world"),
            ]),
            turn: "t_0001"
        )
        XCTAssertEqual(edit.status, .ok, edit.message ?? "")
        XCTAssertEqual(
            try String(contentsOf: home.appending(path: "Documents/edit.txt"), encoding: .utf8),
            "world there"
        )

        // trash：不再出卡（不存在的文件 → 普通模式 pendingApproval；完全访问直接执行并报错，不碰真实回收站）
        let trash = try await executor.execute(
            callID: "c_trash", tool: "trash",
            arguments: .object(["path": .string("missing-trash.txt")]),
            turn: "t_0001"
        )
        XCTAssertEqual(trash.status, .error)
        XCTAssertTrue(trash.message?.contains("移不进回收站") ?? false, trash.message ?? "")

        // shell_run 写档：不再出卡
        let touch = try await executor.execute(
            callID: "c_shell_w", tool: "shell_run",
            arguments: .object(["command": .string("touch touched.txt")]),
            turn: "t_0001"
        )
        XCTAssertEqual(touch.status, .ok, touch.message ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appending(path: "touched.txt").path))

        // shell_run 不可逆：不再出卡直接执行
        try FileManager.default.createDirectory(
            at: work.appending(path: "nested", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        try Data("x".utf8).write(to: work.appending(path: "nested/x.txt"))
        let rm = try await executor.execute(
            callID: "c_shell_ir", tool: "shell_run",
            arguments: .object(["command": .string("rm -rf nested")]),
            turn: "t_0001"
        )
        XCTAssertEqual(rm.status, .ok, rm.message ?? "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appending(path: "nested").path))

        // job（start）：不再出卡直接起任务
        let job = try await executor.execute(
            callID: "c_job", tool: "job",
            arguments: .object(["action": .string("start"), "command": .string("echo done")]),
            turn: "t_0001"
        )
        XCTAssertEqual(job.status, .ok, job.message ?? "")
        XCTAssertNotNil(job.meta?["job_id"]?.stringValue ?? job.pointer?["job_id"]?.stringValue)

        XCTAssertTrue(try approvalEvents().isEmpty, "完全访问不写任何 approval(requested)")
    }

    func testFullAccessSkipsImageCardAndKeepsHardBoundaries() async throws {
        try await enableFullAccess()

        // 生图：跳过确认卡（无 key 直接报没配 key，而非 pendingApproval）
        let image = try await executor.execute(
            callID: "c_img", tool: "generate_image",
            arguments: .object(["prompt": .string("a cat")]),
            turn: "t_0001"
        )
        XCTAssertEqual(image.status, .error)
        XCTAssertTrue(image.message?.contains("没配 MiniMax key") ?? false, image.message ?? "")

        // 提权命令仍硬拒（无卡）
        let sudo = try await executor.execute(
            callID: "c_sudo", tool: "shell_run",
            arguments: .object(["command": .string("sudo ls")]),
            turn: "t_0001"
        )
        XCTAssertEqual(sudo.status, .denied)
        XCTAssertTrue(sudo.message?.contains("提权命令一律拒绝") ?? false, sudo.message ?? "")

        // 工作区外读仍拒（不读取内容）
        try Data("secret".utf8).write(to: home.appending(path: "Documents/secret.txt"))
        let read = try await executor.execute(
            callID: "c_read", tool: "read",
            arguments: .object(["path": .string("../home/Documents/secret.txt")]),
            turn: "t_0001"
        )
        XCTAssertEqual(read.status, .denied)
        XCTAssertTrue(read.message?.contains("不在工作区里") ?? false, read.message ?? "")

        // ~/Library 硬边界仍拒
        let library = try await executor.execute(
            callID: "c_lib", tool: "write",
            arguments: .object([
                "path": .string("~/Library/auto.txt"),
                "content": .string("x"),
            ]),
            turn: "t_0001"
        )
        XCTAssertEqual(library.status, .denied)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: home.appending(path: "Library/auto.txt").path
        ))
        XCTAssertTrue(try approvalEvents().isEmpty)
    }

    // MARK: - 成长确认三件套

    func testFullAccessGrowthConfirmRevisionsApplyWithoutCards() async throws {
        let user = try await writer.appendUserMessage(text: "记一下我的安排", channel: "s", turn: "t_0001")
        try projector.apply(user)

        // 普通模式仍出确认卡
        let pending = try await executor.execute(
            callID: "c_rel", tool: "relationship_propose",
            arguments: .object(["name": .string("阿哲"), "rel": .string("朋友")]),
            turn: "t_0001"
        )
        XCTAssertEqual(pending.status, .pendingApproval)
        XCTAssertNotNil(pending.approvalID)
        XCTAssertEqual(try approvalEvents().count, 1)

        try await enableFullAccess()

        let prospect = try await executor.execute(
            callID: "c_prospect", tool: "prospective_add",
            arguments: .object([
                "kind": .string("promise"),
                "title": .string("周五交房租"),
            ]),
            turn: "t_0001"
        )
        XCTAssertEqual(prospect.status, .ok, prospect.message ?? "")
        XCTAssertNil(prospect.approvalID)
        let prospectID = try XCTUnwrap(prospect.meta?["prospect_id"]?.stringValue)
        XCTAssertTrue(prospectID.hasPrefix("p_"))
        XCTAssertEqual(prospect.content, "记住承诺：周五交房租（承诺 \(prospectID)）")
        XCTAssertEqual(try projector.prospects().last?.title, "周五交房租")

        let relationship = try await executor.execute(
            callID: "c_rel_auto", tool: "relationship_propose",
            arguments: .object(["name": .string("小满"), "rel": .string("同事")]),
            turn: "t_0001"
        )
        XCTAssertEqual(relationship.status, .ok, relationship.message ?? "")
        XCTAssertEqual(relationship.content, "记住关系：小满")

        let model = try await executor.execute(
            callID: "c_model", tool: "user_model_propose",
            arguments: .object([
                "topic": .string("作息"),
                "statement": .string("习惯晚睡"),
                "evidence": .array([.int(user.seq)]),
                "origin": .string("user_said"),
            ]),
            turn: "t_0001"
        )
        XCTAssertEqual(model.status, .ok, model.message ?? "")
        XCTAssertEqual(model.content, "记下关于你：作息")

        // 证据门仍生效：不存在的证据 seq 拒绝，不落 growth
        let bad = try await executor.execute(
            callID: "c_bad", tool: "user_model_propose",
            arguments: .object([
                "topic": .string("x"),
                "statement": .string("y"),
                "evidence": .array([.int(999_999)]),
                "origin": .string("user_said"),
            ]),
            turn: "t_0001"
        )
        XCTAssertEqual(bad.status, .error)
        XCTAssertEqual(bad.errorKind, .toolInvalidArgs)

        XCTAssertEqual(try approvalEvents().count, 1, "只有普通模式那一张；完全访问不再出卡")
        let applies = try reader.readAll().filter {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "apply"
        }
        XCTAssertEqual(applies.count, 3)
        XCTAssertTrue(applies.allSatisfy { $0.source == .assistant }, "自动生效来源记为 assistant")
        XCTAssertEqual(Set(try projector.people().map(\.name)), ["小满"], "待确认的阿哲不生效")
    }
}
