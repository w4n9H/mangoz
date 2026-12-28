import XCTest
import MangoZKit
@testable import MangoZCore

/// 访问三档（M 输入条底部「普通模式 / 时间盒 30 分钟 / 完全访问」）：
/// 配置持久化（含时间盒到期回落 + 留痕）+ 执行器免确认卡 + 不可逆恒确认 + 硬边界保留 + 审批卡来源标记。
final class AccessModeTests: XCTestCase {
    private final class FixedClock: Clock, @unchecked Sendable {
        private let lock = NSLock()
        private var instant: Date
        init(_ date: Date) { instant = date }
        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return instant
        }
        func set(_ date: Date) {
            lock.lock()
            instant = date
            lock.unlock()
        }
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
    private var clock: FixedClock!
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
        clock = FixedClock(Date(timeIntervalSince1970: 1_800_000_000))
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

    private func enableTimeBox(now: Date? = nil) async throws {
        let event = try await writer.appendSystemConfig(
            key: "access", value: AccessConfig.timeBox(now: now ?? clock.now()).json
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
        XCTAssertEqual(AccessMode.allCases, [.normal, .timeBoxed, .fullAccess])
        XCTAssertEqual(AccessMode.normal.title, "普通模式")
        XCTAssertEqual(AccessMode.timeBoxed.title, "时间盒")
        XCTAssertEqual(AccessMode.fullAccess.title, "完全访问")
        XCTAssertEqual(AccessMode.normal.menuTitle, "普通模式 · 动手前先问")
        XCTAssertEqual(AccessMode.timeBoxed.menuTitle, "时间盒 30 分钟 · 暂时免确认卡")
        XCTAssertEqual(AccessMode.fullAccess.menuTitle, "完全访问 · 不弹确认卡直接做")
        XCTAssertEqual(AccessMode.normal.rawValue, "normal")
        XCTAssertEqual(AccessMode.timeBoxed.rawValue, "time_boxed")
        XCTAssertEqual(AccessMode.fullAccess.rawValue, "full_access")
        XCTAssertTrue(AccessMode.normal.detail.contains("确认卡"))
        XCTAssertTrue(AccessMode.fullAccess.detail.contains("不再弹确认卡"))
        XCTAssertTrue(AccessMode.fullAccess.detail.contains("仍会被拒"))
        XCTAssertTrue(AccessMode.fullAccess.detail.contains("不可逆动作仍会问一次"))
        XCTAssertTrue(AccessMode.timeBoxed.detail.contains("30 分钟"))
        XCTAssertTrue(AccessMode.timeBoxed.detail.contains("仍会被拒"))
        XCTAssertEqual(AccessConfig().mode, .normal, "缺省普通模式")
        for mode in [AccessMode.normal, .fullAccess] {
            let config = AccessConfig(mode: mode)
            XCTAssertEqual(AccessConfig(json: config.json), config)
            // 旧值解码原样（只有 mode 一个键；时间盒以外不带 expires_at）
            XCTAssertNil(config.json["expires_at"])
            XCTAssertNil(config.json["expired_from"])
        }
        let box = AccessConfig.timeBox(now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(AccessConfig(json: box.json), box)
        XCTAssertNotNil(box.json["expires_at"]?.stringValue)
        XCTAssertNil(AccessConfig(json: .object(["mode": .string("nope")])))
        XCTAssertNil(AccessConfig(json: .object([:])))
        // `expires_at` 缺失或非法 → 回落普通模式
        let missing = AccessConfig(json: .object(["mode": .string("time_boxed")]))
        XCTAssertEqual(missing?.mode, .normal)
        XCTAssertNil(missing?.expiresAt)
        let badExpiry = AccessConfig(
            json: .object(["mode": .string("time_boxed"), "expires_at": .string("not-a-date")])
        )
        XCTAssertEqual(badExpiry?.mode, .normal)
        XCTAssertNil(badExpiry?.expiresAt)
        XCTAssertTrue(AccessConfig(mode: .fullAccess).canonicalText.contains("full_access"))
        XCTAssertTrue(box.canonicalText.contains("time_boxed"))
        XCTAssertTrue(box.canonicalText.contains("expires_at"))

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

        // shell_run 不可逆：P9.2 起仍至少确认一次（不再直接执行）；批准一次后执行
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
        XCTAssertEqual(rm.status, .pendingApproval, rm.message ?? "")
        let rmApprovalID = try XCTUnwrap(rm.approvalID)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: work.appending(path: "nested").path),
            "不可逆动作未确认前不执行"
        )
        let rmPayload = try XCTUnwrap(try approvalEvents().last)
        XCTAssertEqual(rmPayload.tool, "shell_run")
        XCTAssertEqual(rmPayload.preview.effect, "irreversible")
        XCTAssertEqual(rmPayload.stage, 1)
        let rmApproved = try await executor.executeApproved(
            approvalID: rmApprovalID, callID: "c_shell_ir_2", tool: "shell_run",
            arguments: .object(["command": .string("rm -rf nested")]),
            turn: "t_0001", approvalSeq: nil
        )
        XCTAssertEqual(rmApproved.status, .ok, rmApproved.message ?? "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appending(path: "nested").path))

        // job（start）：不再出卡直接起任务
        let job = try await executor.execute(
            callID: "c_job", tool: "job",
            arguments: .object(["action": .string("start"), "command": .string("echo done")]),
            turn: "t_0001"
        )
        XCTAssertEqual(job.status, .ok, job.message ?? "")
        XCTAssertNotNil(job.meta?["job_id"]?.stringValue ?? job.pointer?["job_id"]?.stringValue)

        // 只有不可逆动作那一张确认卡（其余全部免卡）
        let cards = try approvalEvents()
        XCTAssertEqual(cards.count, 1, "完全访问只给不可逆动作出一张确认卡")
        XCTAssertEqual(cards.first?.tool, "shell_run")
        XCTAssertEqual(cards.first?.preview.effect, "irreversible")
        XCTAssertTrue(cards.allSatisfy { $0.status == .requested })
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

    // MARK: - P9.2 时间盒边界 / 到期回落

    func testTimeBoxBoundaryAndEffectiveMode() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let box = AccessConfig.timeBox(now: now)
        XCTAssertEqual(box.mode, .timeBoxed)
        XCTAssertEqual(box.expiresAt, now.addingTimeInterval(AccessConfig.timeBoxDuration))
        XCTAssertEqual(AccessConfig.timeBoxDuration, 1_800, "时间盒固定 30 分钟")
        XCTAssertEqual(box.json["expires_at"]?.stringValue, Timestamp.string(from: try XCTUnwrap(box.expiresAt)))

        // 提前 1 秒仍有效；正好到期 / 过期 1 秒视为普通
        XCTAssertEqual(box.effectiveMode(now: now.addingTimeInterval(1_799)), .timeBoxed)
        XCTAssertEqual(box.effectiveMode(now: now.addingTimeInterval(1_800)), .normal)
        XCTAssertEqual(box.effectiveMode(now: now.addingTimeInterval(1_801)), .normal)
        XCTAssertTrue(box.isElevated(now: now.addingTimeInterval(1_799)))
        XCTAssertFalse(box.isElevated(now: now.addingTimeInterval(1_801)))
        XCTAssertFalse(box.needsExpiryTrace(now: now.addingTimeInterval(1_799)))
        XCTAssertTrue(box.needsExpiryTrace(now: now.addingTimeInterval(1_800)))
        XCTAssertEqual(box.effectiveMode(now: now.addingTimeInterval(1_801)), .normal)
        // 普通 / 完全访问不受时间影响
        XCTAssertEqual(AccessConfig(mode: .normal).effectiveMode(now: now), .normal)
        XCTAssertEqual(AccessConfig(mode: .fullAccess).effectiveMode(now: now), .fullAccess)
        XCTAssertTrue(AccessConfig(mode: .fullAccess).isElevated(now: now))
        XCTAssertFalse(AccessConfig(mode: .normal).needsExpiryTrace(now: now))

        // 留痕配置：mode 仍是 normal，expired_from 只展示不参与判定
        let trace = AccessConfig.expiredTrace
        XCTAssertEqual(trace.mode, .normal)
        XCTAssertEqual(trace.expiredFrom, "time_boxed")
        XCTAssertEqual(AccessConfig(json: trace.json), trace)
        XCTAssertEqual(AccessConfig.jsonRoundtrip(trace), trace.json)
        XCTAssertFalse(trace.needsExpiryTrace(now: now))
        XCTAssertFalse(trace.isElevated(now: now))
    }

    func testTimeBoxExpiresToNormalAndTraceWrittenOnce() async throws {
        let now = clock.now()
        let boxEvent = try await writer.appendSystemConfig(
            key: "access", value: AccessConfig.timeBox(now: now).json
        )
        try projector.apply(boxEvent)
        XCTAssertEqual(AccessConfig.load(projector: projector, now: now).mode, .timeBoxed)
        XCTAssertEqual(AccessConfig.load(projector: projector, now: now).expiresAt, now.addingTimeInterval(1_800))
        XCTAssertEqual(AccessConfig.load(projector: projector, now: now.addingTimeInterval(1_799)).mode, .timeBoxed)
        XCTAssertEqual(AccessConfig.load(projector: projector, now: now.addingTimeInterval(1_800)).mode, .normal)
        XCTAssertEqual(AccessConfig.rawLoad(projector: projector).mode, .timeBoxed, "读侧不写投影")

        let expired = now.addingTimeInterval(1_801)
        let firstTrace = try await AccessExpiry.shared.expireIfNeeded(
            projector: projector, writer: writer, now: expired
        )
        XCTAssertTrue(firstTrace)
        let secondTrace = try await AccessExpiry.shared.expireIfNeeded(
            projector: projector, writer: writer, now: expired.addingTimeInterval(10)
        )
        XCTAssertFalse(secondTrace, "幂等：只写一次回落留痕")
        XCTAssertEqual(
            try projector.metaValue("access"),
            AccessConfig.expiredTrace.canonicalText
        )
        let traceEvents = try reader.readAll().filter { event in
            guard event.type == .system else { return false }
            let payload = SystemPayload(json: event.payload)
            return payload.op == "config" && payload.key == "access"
                && payload.value?["expired_from"]?.stringValue == "time_boxed"
        }
        XCTAssertEqual(traceEvents.count, 1)
        let value = try XCTUnwrap(SystemPayload(json: traceEvents[0].payload).value)
        XCTAssertEqual(value["mode"]?.stringValue, "normal")
        XCTAssertEqual(value["expired_from"]?.stringValue, "time_boxed")
        XCTAssertEqual(AccessConfig.load(projector: projector, now: expired).mode, .normal)

        // 重建一致：新投影重放同一本账，meta.access 逐字节一致
        let rebuildRoot = base.appending(path: "rebuild", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: rebuildRoot, withIntermediateDirectories: true)
        let rebuilt = try Projector(databaseURL: rebuildRoot.appending(path: "db.sqlite"))
        defer { rebuilt.close() }
        try rebuilt.apply(try reader.readAll())
        XCTAssertEqual(try rebuilt.metaValue("access"), AccessConfig.expiredTrace.canonicalText)
        XCTAssertEqual(AccessConfig.load(projector: rebuilt, now: expired).mode, .normal)
    }

    // MARK: - P9.2 时间盒免卡、到期即恢复出卡、不可逆恒确认

    func testTimeBoxSkipsCardsUntilExpiryAndKeepsIrreversibleConfirm() async throws {
        let now = clock.now()
        try await enableTimeBox(now: now)
        XCTAssertFalse(executor.allowsFullAccess())
        XCTAssertTrue(executor.allowsElevatedAccess())

        // 写 / 命令：免确认卡直接执行
        let write = try await executor.execute(
            callID: "c_tb_write", tool: "write",
            arguments: .object([
                "path": .string("../home/Documents/timebox.txt"),
                "content": .string("时间盒写入\n"),
            ]),
            turn: "t_0001"
        )
        XCTAssertEqual(write.status, .ok, write.message ?? "")
        XCTAssertNil(write.approvalID)
        XCTAssertEqual(
            try String(contentsOf: home.appending(path: "Documents/timebox.txt"), encoding: .utf8),
            "时间盒写入\n"
        )
        let touch = try await executor.execute(
            callID: "c_tb_shell", tool: "shell_run",
            arguments: .object(["command": .string("touch timebox-touch.txt")]),
            turn: "t_0001"
        )
        XCTAssertEqual(touch.status, .ok, touch.message ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appending(path: "timebox-touch.txt").path))

        // 不可逆：仍出一张确认卡（不自动执行）
        try FileManager.default.createDirectory(
            at: work.appending(path: "tb_nested", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        let rm = try await executor.execute(
            callID: "c_tb_rm", tool: "shell_run",
            arguments: .object(["command": .string("rm -rf tb_nested")]),
            turn: "t_0001"
        )
        XCTAssertEqual(rm.status, .pendingApproval, rm.message ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appending(path: "tb_nested").path))
        let rmCard = try XCTUnwrap(try approvalEvents().last)
        XCTAssertEqual(rmCard.preview.effect, "irreversible")
        XCTAssertEqual(try approvalEvents().count, 1)

        // 到期（正好 30 分钟）：立即恢复普通模式出卡，并写一条回落留痕
        clock.set(now.addingTimeInterval(1_800))
        XCTAssertFalse(executor.allowsElevatedAccess())
        let afterExpiry = try await executor.execute(
            callID: "c_tb_expired", tool: "write",
            arguments: .object([
                "path": .string("../home/Documents/after-expiry.txt"),
                "content": .string("nope"),
            ]),
            turn: "t_0002"
        )
        XCTAssertEqual(afterExpiry.status, .pendingApproval, afterExpiry.message ?? "")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: home.appending(path: "Documents/after-expiry.txt").path
        ))
        XCTAssertEqual(try approvalEvents().count, 2)
        XCTAssertEqual(
            try projector.metaValue("access"),
            AccessConfig.expiredTrace.canonicalText
        )
        let traceCount = try reader.readAll().filter { event in
            guard event.type == .system else { return false }
            let payload = SystemPayload(json: event.payload)
            return payload.op == "config" && payload.key == "access"
                && payload.value?["expired_from"]?.stringValue == "time_boxed"
        }.count
        XCTAssertEqual(traceCount, 1, "到期回落只写一次留痕")
    }

    // MARK: - P9.2 三档下硬边界仍拒

    func testHardBoundariesHoldInAllThreeModes() async throws {
        try Data("secret".utf8).write(to: home.appending(path: "Documents/secret.txt"))
        let now = clock.now()
        let configs: [(String, JSONValue)] = [
            ("normal", AccessConfig(mode: .normal).json),
            ("time_boxed", AccessConfig.timeBox(now: now).json),
            ("full_access", AccessConfig(mode: .fullAccess).json),
        ]
        for (label, value) in configs {
            let event = try await writer.appendSystemConfig(key: "access", value: value)
            try projector.apply(event)
            let sudo = try await executor.execute(
                callID: "c_sudo_\(label)", tool: "shell_run",
                arguments: .object(["command": .string("sudo ls")]),
                turn: "t_0001"
            )
            XCTAssertEqual(sudo.status, .denied, label)
            XCTAssertTrue(sudo.message?.contains("提权命令一律拒绝") ?? false, label)

            let library = try await executor.execute(
                callID: "c_lib_\(label)", tool: "write",
                arguments: .object([
                    "path": .string("~/Library/mangoz-boundary.txt"),
                    "content": .string("x"),
                ]),
                turn: "t_0001"
            )
            XCTAssertEqual(library.status, .denied, label)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: home.appending(path: "Library/mangoz-boundary.txt").path
            ), label)

            let read = try await executor.execute(
                callID: "c_read_\(label)", tool: "read",
                arguments: .object(["path": .string("../home/Documents/secret.txt")]),
                turn: "t_0001"
            )
            XCTAssertEqual(read.status, .denied, label)
            XCTAssertTrue(read.message?.contains("不在工作区里") ?? false, label)
        }
        XCTAssertTrue(try approvalEvents().isEmpty, "硬边界直接拒，不出卡")
    }

    // MARK: - P9.2 审批卡来源标记

    func testApprovalCardMarksExternalContext() async throws {
        try Data("hello".utf8).write(to: work.appending(path: "note.txt"))
        // 同回合先读文件（结果会包 <untrusted source="file">）→ 随后出的卡带来源标记
        let read = try await executor.execute(
            callID: "c_read", tool: "read",
            arguments: .object(["path": .string("note.txt")]),
            turn: "t_ext"
        )
        XCTAssertEqual(read.status, .ok, read.message ?? "")
        let write = try await executor.execute(
            callID: "c_write", tool: "write",
            arguments: .object([
                "path": .string("../home/Documents/marked.txt"),
                "content": .string("x"),
            ]),
            turn: "t_ext"
        )
        XCTAssertEqual(write.status, .pendingApproval, write.message ?? "")
        let marked = try XCTUnwrap(try approvalEvents().last)
        XCTAssertEqual(marked.tool, "write")
        XCTAssertTrue(marked.preview.external, "含 <untrusted> 的回合 → 卡带来源标记")
        XCTAssertEqual(marked.preview.json["external"]?.boolValue, true)
        XCTAssertEqual(ApprovalPreview(json: marked.preview.json), marked.preview, "标记随预览 JSON 往返")

        // 纯用户指令回合（没有任何外部工具结果）→ 不带标记
        let plain = try await executor.execute(
            callID: "c_write_plain", tool: "write",
            arguments: .object([
                "path": .string("../home/Documents/plain.txt"),
                "content": .string("y"),
            ]),
            turn: "t_plain"
        )
        XCTAssertEqual(plain.status, .pendingApproval, plain.message ?? "")
        let plainCard = try XCTUnwrap(try approvalEvents().last)
        XCTAssertEqual(plainCard.tool, "write")
        XCTAssertFalse(plainCard.preview.external, "纯用户指令 → 卡不带来源标记")
        XCTAssertNil(plainCard.preview.json["external"])
    }
}

private extension AccessConfig {
    /// 测试辅助：JSON 经 `canonicalText` 往返后的值（验证 canonical 编码可逆）。
    static func jsonRoundtrip(_ config: AccessConfig) -> JSONValue {
        guard let text = try? LedgerCodec.encodePayloadText(config.json),
              let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .null }
        return json
    }
}
