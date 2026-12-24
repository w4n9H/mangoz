import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import MangoZKit
@testable import MangoZCore

private final class ApprovalTestClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) {
        self.current = date
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class ApprovalIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var turn = 0
    private var entity = 0

    func nextTurn() -> String {
        lock.lock()
        defer { lock.unlock() }
        turn += 1
        return String(format: "t_%04x", turn)
    }

    func nextEntity(_ prefix: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        entity += 1
        return prefix + String(format: "%04x", entity)
    }
}

private final class ApprovalMockModel: ModelClient, @unchecked Sendable {
    typealias Handler = @Sendable (ModelRequest, Int) async throws -> ModelResponse
    private let lock = NSLock()
    private var recorded: [ModelRequest] = []
    private var count = 0
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        recorded.append(request)
        count += 1
        let index = count - 1
        lock.unlock()
        return try await handler(request, index)
    }
}

/// P3.5：异步卡 Core（`ApprovalCenter` / `runApproved`）——过期默认拒、批准只执行一次 + 回执、
/// 拒绝 24 h 记忆、取消 / 模型失败不写半条。
final class ApprovalTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var work: URL!
    private var outFile: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var projector: Projector!
    private var reader: LedgerReader!
    private var clock: ApprovalTestClock!
    private var center: ApprovalCenter!
    private var executor: ToolExecutor!
    private var persona: PersonaSpec!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    private static let outArgs: JSONValue = .object([
        "path": .string("../home/Documents/approved.txt"),
        "content": .string("批准后写入\n"),
    ])

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-approval-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        outFile = home.appending(path: "Documents/approved.txt")
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: "Documents", directoryHint: .isDirectory), withIntermediateDirectories: true)
        persona = try TestFixtures.loadPersona()
        clock = ApprovalTestClock(fixedDate)
        let ids = ApprovalIDBox()
        log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(
            log: log, clock: clock,
            idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) })
        )
        projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        reader = LedgerReader(log: log)
        center = ApprovalCenter(writer: writer, reader: reader, projector: projector, clock: clock)
        executor = ToolExecutor(
            writer: writer, reader: reader, projector: projector,
            clock: clock, idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) }),
            home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil }, webRetry: .immediate(),
            approvalTTL: 1_800, approvals: center,
            usageMeter: UsageMeter(clock: clock)
        )
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeRuntime(model: any ModelClient) -> AgentRuntime {
        AgentRuntime(
            root: base, writer: writer, projector: projector, model: model,
            clock: clock, persona: persona, tools: executor,
            deepSeekKeyProvider: { nil }, approvalCenter: center, maxSteps: 10
        )
    }

    private static func toolCall(_ id: String, _ name: String, _ args: JSONValue) -> ModelToolCall {
        let data = (try? JSONEncoder().encode(args)) ?? Data("{}".utf8)
        return ModelToolCall(id: id, name: name, arguments: String(decoding: data, as: UTF8.self))
    }

    private func events() throws -> [LedgerEvent] {
        try reader.readAll()
    }

    private func pendingWrite() async throws -> (runtime: AgentRuntime, model: ApprovalMockModel, approvalID: String) {
        let model = ApprovalMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [Self.toolCall("c1", "write", Self.outArgs)]
                )
            }
            return ModelResponse(text: "不应该再请求模型", usage: TokenUsage(prompt: 1, completion: 1))
        }
        let runtime = makeRuntime(model: model)
        let result = try await runtime.send("把结果写到工作区外")
        let approvalID = try XCTUnwrap(result.pendingApprovalID)
        XCTAssertNil(result.reply)
        XCTAssertNil(result.assistantSeq)
        return (runtime, model, approvalID)
    }

    // MARK: - 过期

    func testExpiredApprovalIsFilledOnStartupAndNotExecuted() async throws {
        let (runtime, _, approvalID) = try await pendingWrite()
        XCTAssertFalse(FileManager.default.fileExists(atPath: outFile.path), "审批前不能落盘")
        let before = try XCTUnwrap(try events().last)
        XCTAssertEqual(before.type, .approval)
        XCTAssertEqual(ApprovalPayload(json: before.payload).status, .requested)

        // 过了 30 min：模拟重启后新中心扫描投影补写 expired
        clock.advance(31 * 60)
        let restarted = ApprovalCenter(writer: writer, reader: reader, projector: projector, clock: clock)
        let filled = try await restarted.reconcileExpired()
        XCTAssertEqual(filled.count, 1)
        let expiredEvent = try XCTUnwrap(filled.first)
        XCTAssertEqual(expiredEvent.type, .approval)
        XCTAssertEqual(ApprovalPayload(json: expiredEvent.payload).status, .expired)
        XCTAssertEqual(expiredEvent.originSeq, before.seq)

        let row = try XCTUnwrap(try projector.approvals().first)
        XCTAssertEqual(row.status, "expired")
        XCTAssertEqual(row.decidedSeq, expiredEvent.seq)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outFile.path), "过期默认拒，不能执行")
        XCTAssertTrue(try events().filter { $0.type == .toolResult }.allSatisfy {
            ToolResultPayload(json: $0.payload).status == .pendingApproval
        })
        do {
            _ = try await runtime.runApproved(approvalID: approvalID)
            XCTFail("过期卡不能再执行")
        } catch let error as AgentRuntimeError {
            XCTAssertEqual(error, .approvalNotApproved(approvalID, .expired))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outFile.path))
    }

    func testExpiryTimerWritesExpired() async throws {
        let (_, _, approvalID) = try await pendingWrite()
        clock.advance(31 * 60)
        let timerCenter = ApprovalCenter(writer: writer, reader: reader, projector: projector, clock: clock)
        await timerCenter.startExpiryTimer(interval: 0.02)
        defer { Task { await timerCenter.stopExpiryTimer() } }
        var status = "requested"
        for _ in 0..<100 {
            if let row = try projector.approvals().first(where: { $0.id == approvalID }) {
                status = row.status
            }
            if status == "expired" { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        await timerCenter.stopExpiryTimer()
        XCTAssertEqual(status, "expired", "30 min 定时器到点补写 approval(expired)")
    }

    // MARK: - 批准 / 幂等 / 回执

    func testApproveExecutesOnceWritesReceiptAndModelReply() async throws {
        let model = ApprovalMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [Self.toolCall("c1", "write", Self.outArgs)]
                )
            }
            return ModelResponse(text: "已经写好了。", usage: TokenUsage(prompt: 20, completion: 4))
        }
        let runtime = makeRuntime(model: model)
        let first = try await runtime.send("把结果写到工作区外")
        let approvalID = try XCTUnwrap(first.pendingApprovalID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outFile.path))

        let approved = try await center.approve(approvalID)
        XCTAssertEqual(approved.status, "approved")
        XCTAssertNotNil(approved.decidedSeq)
        let approvedSeq = try XCTUnwrap(approved.decidedSeq)

        let ran = try await runtime.runApproved(approvalID: approvalID)
        let result = try XCTUnwrap(ran)
        XCTAssertEqual(result.reply, "已经写好了。")
        XCTAssertNotNil(result.assistantSeq)
        XCTAssertNil(result.pendingApprovalID)
        XCTAssertEqual(try String(contentsOf: outFile, encoding: .utf8), "批准后写入\n")

        let all = try events()
        let okResults = all.filter {
            $0.type == .toolResult &&
            ToolResultPayload(json: $0.payload).approval == approvalID &&
            ToolResultPayload(json: $0.payload).status == .ok
        }
        XCTAssertEqual(okResults.count, 1, "批准只执行一次")
        let okPayload = ToolResultPayload(json: okResults[0].payload)
        XCTAssertEqual(okPayload.receiptID, "rcpt_\(approvalID)")
        XCTAssertEqual(okPayload.tool, "write")
        XCTAssertTrue(okPayload.content.contains("已写入"))
        XCTAssertEqual(okPayload.approval, approvalID)

        // 新回合的 tool_call.origin_seq = 批准事件 seq
        let newCall = try XCTUnwrap(all.last { $0.type == .toolCall && $0.seq > approvedSeq })
        XCTAssertEqual(newCall.originSeq, approvedSeq)
        XCTAssertEqual(ToolCallPayload(json: newCall.payload).args, Self.outArgs)

        // 模型看到 assistant(tool_calls) + role:"tool" 回执，再回一句
        XCTAssertEqual(model.callCount, 2)
        let request = try XCTUnwrap(model.requests.last)
        XCTAssertTrue(request.stream)
        XCTAssertFalse(request.tools.isEmpty)
        let assistant = try XCTUnwrap(request.messages.last { $0.role == "assistant" })
        XCTAssertEqual(assistant.toolCalls?.first?.id, "c1")
        XCTAssertEqual(assistant.toolCalls?.first?.name, "write")
        let toolMessage = try XCTUnwrap(request.messages.last { $0.role == "tool" })
        XCTAssertEqual(toolMessage.toolCallID, "c1")
        XCTAssertTrue(toolMessage.content.contains("已写入"), toolMessage.content)
        let userMessage = try XCTUnwrap(request.messages.last { $0.role == "user" })
        XCTAssertTrue(userMessage.content.contains("（已批准：写文件 · 工作区外）"), userMessage.content)

        let assistantEvent = try XCTUnwrap(all.last { $0.type == .assistantMessage })
        let grounding = AssistantMessagePayload(json: assistantEvent.payload).grounding
        XCTAssertEqual(grounding["tool_seqs"]?.arrayValue?.compactMap(\.intValue), [okResults[0].seq])

        // 已批准 / 重启重放：不再执行（删掉文件验证）
        try FileManager.default.removeItem(at: outFile)
        let again = try await runtime.runApproved(approvalID: approvalID)
        XCTAssertNil(again)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outFile.path), "重复批准不能再写一次")

        let restartCenter = ApprovalCenter(writer: writer, reader: reader, projector: projector, clock: clock)
        let restartedModel = ApprovalMockModel { _, _ in
            XCTFail("已执行过的 approval 不该再请求模型")
            return ModelResponse(text: "不应该")
        }
        let restarted = AgentRuntime(
            root: base, writer: writer, projector: projector, model: restartedModel,
            clock: clock, persona: persona, tools: executor,
            deepSeekKeyProvider: { nil }, approvalCenter: restartCenter, maxSteps: 10
        )
        let replay = try await restarted.runApproved(approvalID: approvalID)
        XCTAssertNil(replay)
        XCTAssertEqual(restartedModel.callCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outFile.path))
        XCTAssertEqual(
            try events().filter {
                $0.type == .toolResult &&
                ToolResultPayload(json: $0.payload).approval == approvalID &&
                ToolResultPayload(json: $0.payload).status == .ok
            }.count,
            1
        )
    }

    /// 回归（2026-12-22）：历史里有带图消息时，批准后回合也要先 materialize 字节再请求模型；
    /// 否则 MiniMaxClient.encodeBody 遇到 image.data == nil 会抛 missingImage →「没连上模型：图片字节缺失」。
    func testApprovedTurnMaterializesHistoryImageBytes() async throws {
        let model = ApprovalMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [Self.toolCall("c1", "write", Self.outArgs)]
                )
            }
            return ModelResponse(text: "记下了。", usage: TokenUsage(prompt: 20, completion: 4))
        }
        let runtime = makeRuntime(model: model)
        let pending = try makePendingImage()
        let first = try await runtime.send("看这张，再写到工作区外", image: pending)
        let approvalID = try XCTUnwrap(first.pendingApprovalID)
        _ = try await center.approve(approvalID)
        let ran = try await runtime.runApproved(approvalID: approvalID)
        XCTAssertNotNil(ran)

        let request = try XCTUnwrap(model.requests.last)
        let images = request.messages.compactMap(\.image)
        XCTAssertFalse(images.isEmpty, "历史图仍要带进批准后回合的请求")
        for image in images {
            XCTAssertNotNil(image.data, "批准后回合不能把 ref-only 图片消息直接发给模型")
        }
        XCTAssertEqual(images.first?.ref.sha256, BlobStore.sha256Hex(pending.data))
    }

    private func makePendingImage() throws -> PendingImage {
        let context = CGContext(
            data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
        let image = context.makeImage()!
        let buffer = NSMutableData()
        let dest = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return try ImageNormalizer.validate(buffer as Data)
    }

    // MARK: - 拒绝 24 h 记忆

    func testRejectRemembersSameActionFor24Hours() async throws {
        let model = ApprovalMockModel { _, _ in
            ModelResponse(text: "不该到这")
        }
        _ = model
        let first = try await executor.execute(
            callID: "c1", tool: "write", arguments: Self.outArgs, turn: "t_0001"
        )
        XCTAssertEqual(first.status, .pendingApproval)
        let approvalID = try XCTUnwrap(first.approvalID)
        let rejected = try await center.reject(approvalID)
        XCTAssertEqual(rejected.status, "rejected")
        XCTAssertNotNil(rejected.decidedSeq)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outFile.path))

        let blocked = try await executor.execute(
            callID: "c2", tool: "write", arguments: Self.outArgs, turn: "t_0002"
        )
        XCTAssertEqual(blocked.status, .denied)
        XCTAssertTrue(blocked.message?.contains("24 小时") ?? false, blocked.message ?? "")
        XCTAssertEqual(try projector.approvals().count, 1, "24h 内不重复出卡")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outFile.path))

        // 过了 24 h：可以重新出卡
        clock.advance(24 * 3_600 + 1)
        let fresh = try await executor.execute(
            callID: "c3", tool: "write", arguments: Self.outArgs, turn: "t_0003"
        )
        XCTAssertEqual(fresh.status, .pendingApproval)
        XCTAssertEqual(try projector.approvals().count, 2)
    }

    // MARK: - 取消 / 模型失败

    func testCancelDuringApprovedRunKeepsOkResultAndDoesNotRerun() async throws {
        let model = ApprovalMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [Self.toolCall("c1", "write", Self.outArgs)]
                )
            }
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return ModelResponse(text: "不该到这")
        }
        let runtime = makeRuntime(model: model)
        let first = try await runtime.send("写到外面")
        let approvalID = try XCTUnwrap(first.pendingApprovalID)
        _ = try await center.approve(approvalID)

        let task = Task { try await runtime.runApproved(approvalID: approvalID) }
        // 等执行完成：投影回填了 receipt_id
        var executed = false
        for _ in 0..<100 {
            if try projector.approvals().first?.receiptID != nil {
                executed = true
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(executed, "批准的动作应已执行并留回执")
        await runtime.cancelCurrentTurn()
        do {
            _ = try await task.value
            XCTFail("取消应抛 cancelled")
        } catch let error as AgentRuntimeError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("应抛 AgentRuntimeError.cancelled，实际 \(error)")
        }
        XCTAssertEqual(try String(contentsOf: outFile, encoding: .utf8), "批准后写入\n")
        let all = try events()
        XCTAssertTrue(all.filter { $0.type == .assistantMessage }.isEmpty, "取消不写半条 assistant")
        XCTAssertEqual(
            all.filter {
                $0.type == .toolResult &&
                ToolResultPayload(json: $0.payload).approval == approvalID &&
                ToolResultPayload(json: $0.payload).status == .ok
            }.count,
            1
        )

        // 取消过的 approval 不自动执行（再调 runApproved 返回 nil）
        try FileManager.default.removeItem(at: outFile)
        let replay = try await runtime.runApproved(approvalID: approvalID)
        XCTAssertNil(replay)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outFile.path))
    }

    func testModelFailureAfterApprovedExecutionLeavesResultButNoHalfReply() async throws {
        let model = ApprovalMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [Self.toolCall("c1", "write", Self.outArgs)]
                )
            }
            throw ModelClientError.emptyReply
        }
        let runtime = makeRuntime(model: model)
        let first = try await runtime.send("写到外面")
        let approvalID = try XCTUnwrap(first.pendingApprovalID)
        _ = try await center.approve(approvalID)

        do {
            _ = try await runtime.runApproved(approvalID: approvalID)
            XCTFail("模型失败应抛出")
        } catch {
            // expected
        }
        XCTAssertEqual(try String(contentsOf: outFile, encoding: .utf8), "批准后写入\n")
        let all = try events()
        XCTAssertTrue(all.filter { $0.type == .assistantMessage }.isEmpty, "回合失败不写半条 assistant")
        XCTAssertEqual(
            all.filter {
                $0.type == .toolResult &&
                ToolResultPayload(json: $0.payload).approval == approvalID &&
                ToolResultPayload(json: $0.payload).status == .ok
            }.count,
            1,
            "工具结果已落账（带回执）"
        )
    }

    // MARK: - P6.3 修订工具确认卡与 growth(reject)

    private static func prospectiveArgs(title: String) -> JSONValue {
        .object([
            "kind": .string("promise"),
            "title": .string(title),
        ])
    }

    func testRejectAndExpireNonRevisionToolsWriteNoGrowth() async throws {
        let first = try await executor.execute(
            callID: "c1", tool: "write", arguments: Self.outArgs, turn: "t_0001"
        )
        XCTAssertEqual(first.status, .pendingApproval)
        let writeID = try XCTUnwrap(first.approvalID)
        _ = try await center.reject(writeID)
        XCTAssertTrue(try events().filter { $0.type == .growth }.isEmpty, "非修订工具拒绝不写 growth")

        let second = try await executor.execute(
            callID: "c2", tool: "trash",
            arguments: .object(["path": .string("flash.txt")]), turn: "t_0002"
        )
        XCTAssertEqual(second.status, .pendingApproval)
        clock.advance(31 * 60)
        let filled = try await center.reconcileExpired()
        XCTAssertEqual(filled.count, 1, "非修订工具过期只写 approval(expired)")
        XCTAssertTrue(try events().filter { $0.type == .growth }.isEmpty, "非修订工具过期不写 growth")
    }

    func testConfirmRevisionApprovalWritesGrowthApplyAndReceipt() async throws {
        let model = ApprovalMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [Self.toolCall("c1", "prospective_add", Self.prospectiveArgs(title: "周五交房租"))]
                )
            }
            return ModelResponse(text: "记下了。", usage: TokenUsage(prompt: 20, completion: 4))
        }
        let runtime = makeRuntime(model: model)
        let first = try await runtime.send("周五提醒我交房租")
        let approvalID = try XCTUnwrap(first.pendingApprovalID)
        let firstRequest = try XCTUnwrap(model.requests.first)
        XCTAssertTrue(firstRequest.tools.contains { $0.objectValue?["function"]?.objectValue?["name"]?.stringValue == "prospective_add" })
        let pending = try XCTUnwrap(try events().first { event in
            event.type == .approval && ApprovalPayload(json: event.payload).status == .requested
        })
        let requested = ApprovalPayload(json: pending.payload)
        let proposalID = "gp_\(requested.callSeq)"
        let proposal = try XCTUnwrap(try projector.growthProposal(id: proposalID))
        XCTAssertEqual(proposal.status, "proposed")
        XCTAssertEqual(proposal.tool, "prospective_add")
        XCTAssertEqual(proposal.evidence, [1])

        let approved = try await center.approve(approvalID)
        XCTAssertEqual(approved.status, "approved")
        let ran = try await runtime.runApproved(approvalID: approvalID)
        let result = try XCTUnwrap(ran)
        XCTAssertEqual(result.reply, "记下了。")

        let all = try events()
        let applies = all.filter {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "apply"
                && GrowthPayload(json: $0.payload).proposalID == proposalID
        }
        XCTAssertEqual(applies.count, 1)
        let apply = GrowthPayload(json: applies[0].payload)
        XCTAssertEqual(apply.tool, "prospective_add")
        XCTAssertEqual(apply.args, Self.prospectiveArgs(title: "周五交房租"))
        XCTAssertEqual(apply.evidence, [1])
        XCTAssertEqual(applies[0].source, .user)

        let ok = try XCTUnwrap(all.last {
            $0.type == .toolResult && ToolResultPayload(json: $0.payload).approval == approvalID
        })
        let okPayload = ToolResultPayload(json: ok.payload)
        XCTAssertEqual(okPayload.status, .ok)
        XCTAssertEqual(okPayload.receiptID, "rcpt_" + approvalID)
        XCTAssertEqual(okPayload.summary, "记住承诺：周五交房租")
        XCTAssertEqual(okPayload.content, "记住承诺：周五交房租（承诺 p_\(applies[0].seq)）")
        XCTAssertEqual(okPayload.meta?["prospect_id"]?.stringValue, "p_\(applies[0].seq)")
        XCTAssertEqual(try projector.growthProposal(id: proposalID)?.status, "accepted")
        let row = try XCTUnwrap(try projector.prospects().first)
        XCTAssertEqual(row.id, "p_\(applies[0].seq)")
        XCTAssertEqual(row.title, "周五交房租")
        let executed = try await center.hasExecuted(approvalID: approvalID)
        XCTAssertTrue(executed)

        // 再次 runApproved 不再执行、不再写 apply
        let replay = try await runtime.runApproved(approvalID: approvalID)
        XCTAssertNil(replay)
        XCTAssertEqual(try events().filter {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "apply"
        }.count, 1)
    }

    func testConfirmRevisionRejectWritesGrowthRejectOnceAndNotExecuted() async throws {
        let model = ApprovalMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [Self.toolCall("c1", "prospective_add", Self.prospectiveArgs(title: "周六交房租"))]
                )
            }
            return ModelResponse(text: "不该到这")
        }
        let runtime = makeRuntime(model: model)
        let first = try await runtime.send("周六提醒我交房租")
        let approvalID = try XCTUnwrap(first.pendingApprovalID)
        let requested = try XCTUnwrap(try events().first { event in
            event.type == .approval && ApprovalPayload(json: event.payload).status == .requested
        })
        let callSeq = ApprovalPayload(json: requested.payload).callSeq
        let proposalID = "gp_\(callSeq)"

        let rejected = try await center.reject(approvalID)
        XCTAssertEqual(rejected.status, "rejected")
        let rejects = try events().filter {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "reject"
                && GrowthPayload(json: $0.payload).proposalID == proposalID
        }
        XCTAssertEqual(rejects.count, 1)
        let rejectPayload = GrowthPayload(json: rejects[0].payload)
        XCTAssertEqual(rejectPayload.tool, "prospective_add")
        XCTAssertEqual(rejectPayload.reason, "user_rejected")
        XCTAssertEqual(rejectPayload.args, Self.prospectiveArgs(title: "周六交房租"))
        XCTAssertEqual(rejectPayload.evidence, [1])
        XCTAssertEqual(rejects[0].source, .user)
        XCTAssertEqual(try projector.growthProposal(id: proposalID)?.status, "rejected")
        XCTAssertTrue(try projector.prospects().isEmpty, "拒绝不落承诺")
        XCTAssertEqual(try events().filter { $0.type == .toolResult && ToolResultPayload(json: $0.payload).status == .ok }.count, 0)

        // 幂等：再拒绝不重复写 growth(reject)
        _ = try await center.reject(approvalID)
        XCTAssertEqual(try events().filter { $0.type == .growth && GrowthPayload(json: $0.payload).op == "reject" }.count, 1)
    }

    func testConfirmRevisionExpiredWritesGrowthRejectExpired() async throws {
        let model = ApprovalMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [Self.toolCall("c1", "relationship_propose", .object([
                        "name": .string("阿哲"), "rel": .string("朋友"),
                    ]))]
                )
            }
            return ModelResponse(text: "不该到这")
        }
        let runtime = makeRuntime(model: model)
        let first = try await runtime.send("记住我朋友阿哲")
        let approvalID = try XCTUnwrap(first.pendingApprovalID)
        let requested = try XCTUnwrap(try events().first { event in
            event.type == .approval && ApprovalPayload(json: event.payload).status == .requested
        })
        let callSeq = ApprovalPayload(json: requested.payload).callSeq
        let proposalID = "gp_\(callSeq)"

        clock.advance(31 * 60)
        let filled = try await center.reconcileExpired()
        XCTAssertEqual(filled.map(\.type), [.approval, .growth])
        let rejectEvent = try XCTUnwrap(filled.last)
        let rejectPayload = GrowthPayload(json: rejectEvent.payload)
        XCTAssertEqual(rejectPayload.op, "reject")
        XCTAssertEqual(rejectPayload.tool, "relationship_propose")
        XCTAssertEqual(rejectPayload.proposalID, proposalID)
        XCTAssertEqual(rejectPayload.reason, "expired")
        XCTAssertEqual(rejectEvent.source, .system)
        XCTAssertEqual(try projector.growthProposal(id: proposalID)?.status, "expired")
        XCTAssertTrue(try projector.people().isEmpty, "过期不落关系")
        XCTAssertEqual(try events().filter { $0.type == .growth }.count, 2, "propose + reject")
    }

    // MARK: - P7.4 stage / idem

    func testApprovalStageAndIdemJSONAndDecidedPreserved() async throws {
        let preview = ApprovalPreview(title: "改日历：删除日程", lines: ["日程：评审"], effect: "删掉就回不来了（要确认两次）", note: "30 分钟内有效")
        // 默认 stage = 1、idem 缺省：json 不写这两个键（旧行不变）
        let plain = ApprovalPayload(
            id: "appr_plain", callID: "c1", callSeq: 1, tool: "write",
            preview: preview, status: .requested, expiresAt: "2026-12-21T10:30:00.000+08:00"
        )
        XCTAssertEqual(plain.stage, 1)
        XCTAssertNil(plain.idem)
        let plainRaw = try XCTUnwrap(plain.json.objectValue)
        XCTAssertNil(plainRaw["stage"])
        XCTAssertNil(plainRaw["idem"])
        XCTAssertEqual(ApprovalPayload(json: plain.json), plain)

        // stage 2 + idem：写键、round-trip
        var paged = plain
        paged.id = "appr_stage2"
        paged.tool = "connector_call"
        paged.stage = 2
        paged.idem = "cc_7"
        let raw = try XCTUnwrap(paged.json.objectValue)
        XCTAssertEqual(raw["stage"]?.intValue, 2)
        XCTAssertEqual(raw["idem"]?.stringValue, "cc_7")
        XCTAssertEqual(ApprovalPayload(json: paged.json), paged)

        // 经由 ApprovalCenter 批准 / 拒绝：决定事件保留 stage 与 idem
        let requested = try await writer.appendApproval(paged, originSeq: nil)
        try projector.apply(requested)
        _ = try await center.approve("appr_stage2")
        let approvedEvent = try XCTUnwrap(try events().last { event in
            event.type == .approval && ApprovalPayload(json: event.payload).status == .approved
        })
        let approvedPayload = ApprovalPayload(json: approvedEvent.payload)
        XCTAssertEqual(approvedPayload.stage, 2)
        XCTAssertEqual(approvedPayload.idem, "cc_7")
        let storedPayload = try await center.payload(id: "appr_stage2")
        XCTAssertEqual(storedPayload?.stage, 2)
        XCTAssertEqual(storedPayload?.idem, "cc_7")

        var rejected = paged
        rejected.id = "appr_rej"
        rejected.status = .requested
        rejected.stage = 1
        rejected.idem = "cc_9"
        let rejectedRequest = try await writer.appendApproval(rejected)
        try projector.apply(rejectedRequest)
        _ = try await center.reject("appr_rej")
        let rejectedEvent = try XCTUnwrap(try events().last { event in
            event.type == .approval && ApprovalPayload(json: event.payload).status == .rejected
        })
        let rejectedPayload = ApprovalPayload(json: rejectedEvent.payload)
        XCTAssertEqual(rejectedPayload.stage, 1)
        XCTAssertEqual(rejectedPayload.idem, "cc_9")
    }
}
