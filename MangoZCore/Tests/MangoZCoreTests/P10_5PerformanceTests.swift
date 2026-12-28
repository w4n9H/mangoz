import XCTest
import MangoZKit
@testable import MangoZCore

/// P10.5 性能验收：10 万事件账本夹具（测试内生成，不落仓库、不碰 `~/.mangoz`），
/// 量 `WakeScheduler.tick` 与 `refreshFromProjection` 的 Core 读段（含 `RevisionBoard.build(projector:)`）。
/// 目标 P50 < 50 ms；门禁用例用宽松阈值（防 CI / 调试构建环境抖动假红）。
final class P10_5PerformanceTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let totalEvents = 100_000
    private var root: URL!
    private var log: EventLog!
    private var projector: Projector!
    private var reader: LedgerReader!
    private var writer: LedgerWriter!
    private var clock: FixedClock!
    private var now: Date!
    private var seeded = false

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-p105-perf-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        now = try XCTUnwrap(Timestamp.parse("2026-12-28T07:59:00.000+08:00"))
        clock = FixedClock(now)
        log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        reader = LedgerReader(log: log)
        projector = try Projector(databaseURL: root.appending(path: "db/mangoz.sqlite"))
    }

    override func tearDownWithError() throws {
        projector?.close()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 夹具

    private func seedIfNeeded() throws {
        guard !seeded else { return }
        seeded = true
        try seed()
        writer = LedgerWriter(log: log, clock: clock, idGen: IDGen(turn: { "t_perf" }))
    }

    private func seed() throws {
        let mainCount = 99_900
        let start = try XCTUnwrap(Timestamp.parse("2026-01-01T00:00:00.000+08:00"))
        let end = try XCTUnwrap(Timestamp.parse("2026-12-28T07:30:00.000+08:00"))
        let span = end.timeIntervalSince(start)
        let tailBase = end

        var events: [LedgerEvent] = []
        events.reserveCapacity(totalEvents)
        for i in 0..<mainCount {
            let seq = Int64(i + 1)
            let date = start.addingTimeInterval(span * Double(i) / Double(mainCount - 1))
            let ts = Timestamp.string(from: date, timeZone: tz)
            let turn = "t_\(i % 500)"
            let kind = i % 20
            switch kind {
            case 0:
                events.append(LedgerEvent(
                    seq: seq, ts: ts, turn: turn, type: .userMessage, source: .user,
                    payload: UserMessagePayload(text: "消息 \(i)", channel: "s").json
                ))
            case 10:
                events.append(LedgerEvent(
                    seq: seq, ts: ts, turn: turn, type: .assistantMessage, source: .assistant,
                    payload: AssistantMessagePayload(text: "回复 \(i)", ctxHash: "h\(i % 97)").json
                ))
            case 5, 15:
                events.append(LedgerEvent(
                    seq: seq, ts: ts, turn: turn, type: .toolCall, source: .tool,
                    payload: ToolCallPayload(
                        callID: "c\(i)", tool: "read_file", args: .object(["path": .string("/tmp/f\(i)")]),
                        effect: .read, gate: .auto
                    ).json
                ))
            case 6, 16:
                events.append(LedgerEvent(
                    seq: seq, ts: ts, turn: turn, type: .toolResult, source: .tool, originSeq: seq - 1,
                    payload: ToolResultPayload(
                        callID: "c\(i - 1)", tool: "read_file", status: .ok, content: "ok", summary: "ok"
                    ).json
                ))
            default:
                events.append(LedgerEvent(
                    seq: seq, ts: ts, turn: turn, type: .contextSnapshot, source: .system,
                    payload: .object([
                        "hash": .string("h\(i % 97)"),
                        "system_version": .string("p1"),
                        "blocks": .array([]),
                    ])
                ))
            }
        }

        // 60 条增长的提案 / 决议 / 审批，供 `RevisionBoard.build(projector:)` 与 `refreshFromProjection` 读段
        let proposalCount = 50
        let decidedCount = 40
        let approvalCount = 10
        for i in 0..<proposalCount {
            let seq = Int64(mainCount + 1 + i)
            let ts = Timestamp.string(from: tailBase.addingTimeInterval(Double(i) * 0.1), timeZone: tz)
            events.append(LedgerEvent(
                seq: seq, ts: ts, type: .growth, source: .assistant,
                payload: GrowthPayload(
                    op: "propose", tool: "style_note", proposalID: "gp_\(i)",
                    args: .object(["trait": .string("trait \(i)")]), evidence: [Int64(10 + i)]
                ).json
            ))
        }
        for i in 0..<decidedCount {
            let seq = Int64(mainCount + proposalCount + 1 + i)
            let ts = Timestamp.string(
                from: tailBase.addingTimeInterval(5 + Double(i) * 0.1), timeZone: tz
            )
            let accepted = i < 25
            events.append(LedgerEvent(
                seq: seq, ts: ts, type: .growth, source: .assistant,
                payload: GrowthPayload(
                    op: accepted ? "apply" : "reject",
                    tool: "style_note", proposalID: "gp_\(i)",
                    args: .object(["trait": .string("trait \(i)")]), evidence: [Int64(10 + i)],
                    reason: accepted ? nil : "user_rejected"
                ).json
            ))
        }
        let preview = ApprovalPreview(title: "读取文件", lines: ["/tmp/f"], effect: "read", note: "")
        for i in 0..<approvalCount {
            let seq = Int64(mainCount + proposalCount + decidedCount + 1 + i)
            let ts = Timestamp.string(
                from: tailBase.addingTimeInterval(10 + Double(i) * 0.1), timeZone: tz
            )
            events.append(LedgerEvent(
                seq: seq, ts: ts, turn: "t_approval", type: .approval, source: .tool,
                payload: ApprovalPayload(
                    id: "appr_perf_\(i)", callID: "cappr_\(i)", callSeq: Int64(100 + i),
                    tool: "read_file", preview: preview, status: .requested,
                    expiresAt: "2026-12-28T08:30:00.000+08:00"
                ).json
            ))
        }
        XCTAssertEqual(events.count, totalEvents, "夹具应恰好 10 万事件")

        // 账本分卷（每卷 ~4000 事件；直接拼卷文件，避免逐行 fsync 拖慢夹具生成）
        let volumeSize = 4_000
        try FileManager.default.createDirectory(at: log.directory, withIntermediateDirectories: true)
        var volumeIndex = 1
        var buffer = Data()
        var inVolume = 0
        for event in events {
            buffer.append(try LedgerCodec.encodeLine(event))
            buffer.append(0x0A)
            inVolume += 1
            if inVolume == volumeSize {
                try buffer.write(to: log.volumeURL(volumeIndex))
                volumeIndex += 1
                buffer = Data()
                inVolume = 0
            }
        }
        if !buffer.isEmpty {
            try buffer.write(to: log.volumeURL(volumeIndex))
        }

        // 投影一次折入（一个事务）
        try projector.apply(events)
        XCTAssertEqual(try projector.lastSeq(), Int64(totalEvents))
        XCTAssertEqual(try reader.lastSeqFromTail(), Int64(totalEvents))
    }

    private func p50(_ samples: [Double]) -> Double {
        let sorted = samples.sorted()
        return sorted[sorted.count / 2]
    }

    private func report(_ label: String, _ samples: [Double], threshold: Double) {
        let sorted = samples.sorted()
        let p50ms = p50(samples)
        let maxms = sorted.last ?? 0
        print(String(
            format: "P10.5 perf %@: n=%d p50=%.2f ms max=%.2f ms (gate threshold %.0f ms)",
            label, samples.count, p50ms, maxms, threshold
        ))
    }

    // MARK: - 验收

    /// 目标（本机 M 系列，连续 20 次）：tick 与 refresh 读段 P50 < 50 ms。
    /// 门禁阈值放宽到 250 ms（5× 余量），防调试构建 / CI 抖动假红；实测值打印在 gate 日志里。
    func testP50UnderThresholdOn100kEvents() async throws {
        try seedIfNeeded()
        let threshold = 250.0

        // 1) WakeScheduler.tick（每次新建调度器 → 首 tick 走完整要路径，含 nightly 补账判定 → windowsContainEvents）
        var tickSamples: [Double] = []
        for _ in 0..<20 {
            let scheduler = WakeScheduler(
                root: root, writer: writer, reader: reader, projector: projector,
                clock: clock, timeZone: tz
            )
            let start = DispatchTime.now().uptimeNanoseconds
            await scheduler.tick(now: now)
            tickSamples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        report("tick", tickSamples, threshold: threshold)

        // 2) refreshFromProjection 的 Core 读段（含 revision）
        // 游标定位到账本末尾（steady-state：只读新追加的完整行）
        let lastVolume = try XCTUnwrap(log.volumeIndexes().last)
        let attributes = try FileManager.default.attributesOfItem(atPath: log.volumeURL(lastVolume).path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        var cursor = LedgerReader.Cursor(
            position: EventLog.ReadCursor(volume: lastVolume, offset: size),
            lastSeq: Int64(totalEvents)
        )
        let pageSize = 100
        // 已读到最新一页：增量 messages(after:) 无新消息
        let messageHighWater = try XCTUnwrap(try projector.messagesTail(limit: 1).last?.seq)

        var refreshSamples: [Double] = []
        for _ in 0..<20 {
            let start = DispatchTime.now().uptimeNanoseconds
            // 对应 AppModel.refreshFromProjection 的 Core 读段（App 层 UI 状态不在此量）
            _ = try reader.readIncremental(from: &cursor)
            _ = try projector.messagesTail(limit: pageSize)
            _ = try projector.messages(after: messageHighWater)
            _ = try projector.workState()
            _ = ModelRoutes.load(projector: projector)
            let approvals = try projector.approvals()
            let proposals = try projector.growthProposals()
            _ = RevisionBoard.build(
                proposals: proposals, approvals: approvals,
                projector: projector, now: now, timeZone: tz
            )
            _ = ImageQualityConfig.load(projector: projector)
            _ = WorkspaceConfig.load(projector: projector)
            _ = LockScreenRunConfig.load(projector: projector)
            _ = AccessConfig.load(projector: projector, now: now)
            _ = QuotaConfig.load(projector: projector)
            _ = SelfProfileConfig.load(projector: projector)
            refreshSamples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        report("refresh-revision", refreshSamples, threshold: threshold)

        XCTAssertLessThan(p50(tickSamples), threshold, "10 万事件下 WakeScheduler.tick P50 超宽松阈值")
        XCTAssertLessThan(p50(refreshSamples), threshold, "10 万事件下 refreshFromProjection 读段 P50 超宽松阈值")
        XCTAssertLessThan(tickSamples.sorted().last ?? .infinity, threshold * 3, "单次 tick 最坏值过大")
        XCTAssertLessThan(refreshSamples.sorted().last ?? .infinity, threshold * 3, "单次 refresh 最坏值过大")

        // 夹具与 revision 读出的真实规模
        let approvals = try projector.approvals()
        let proposals = try projector.growthProposals()
        let board = RevisionBoard.build(
            proposals: proposals, approvals: approvals,
            projector: projector, now: now, timeZone: tz
        )
        XCTAssertEqual(proposals.count, 50)
        XCTAssertEqual(approvals.count, 10)
        XCTAssertEqual(board.pending.count, 10)
        XCTAssertEqual(board.history.count, RevisionBoard.historyLimit)
        XCTAssertEqual(board.acceptanceRate, 25.0 / 40.0)
    }
}
