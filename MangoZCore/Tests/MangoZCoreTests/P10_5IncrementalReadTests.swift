import XCTest
import MangoZKit
@testable import MangoZCore

/// P10.5：账本末卷尾读 / 增量读原语、投影直查查询（类型 / 时间窗 / 标量 / 审批单行）、
/// `Timestamp.parse` 手写快路径，以及 `RevisionBoard` / `NightlySchedule` 投影版与旧事件版等价。
final class P10_5IncrementalReadTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-p105-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private var dbURL: URL { root.appending(path: "db/mangoz.sqlite") }

    private func makeProjector(name: String = "db/mangoz.sqlite") throws -> Projector {
        try Projector(databaseURL: root.appending(path: name))
    }

    private func makeEvent(
        _ seq: Int64, _ ts: String, _ type: EventType,
        source: EventSource = .system, turn: String? = nil, originSeq: Int64? = nil,
        payload: JSONValue = .object([:])
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, turn: turn, type: type, source: source,
            originSeq: originSeq, payload: payload
        )
    }

    private func ts(_ text: String) throws -> Date {
        try XCTUnwrap(Timestamp.parse(text), "bad ts \(text)")
    }

    // MARK: - EventLog / LedgerReader 尾读与增量读

    private func systemLine(_ seq: Int64) throws -> Data {
        let event = makeEvent(seq, "2026-12-21T10:00:00.000+08:00", .system, payload: SystemPayload(op: "start").json)
        var data = try LedgerCodec.encodeLine(event)
        data.append(0x0A)
        return data
    }

    private func writeVolume(_ log: EventLog, _ index: Int, _ data: Data) throws {
        try FileManager.default.createDirectory(at: log.directory, withIntermediateDirectories: true)
        try data.write(to: log.volumeURL(index))
    }

    private func strings(_ lines: [Data]) -> [String] {
        lines.map { String(decoding: $0, as: UTF8.self) }
    }

    func testReadVolumeTailDropsPartialHeadAndKeepsCompleteLines() throws {
        let log = EventLog(directory: root.appending(path: "taillog"))
        try writeVolume(log, 1, Data("aaaa\nbbbb\ncccc\n".utf8))

        // 窗口大于文件：整卷
        XCTAssertEqual(strings(try log.readVolumeTail(1, maxBytes: 100)), ["aaaa", "bbbb", "cccc"])
        // 窗口从行中间开始：丢掉截断的半行
        XCTAssertEqual(strings(try log.readVolumeTail(1, maxBytes: 11)), ["bbbb", "cccc"])
        // 窗口起点恰在行首：保留整行（不多丢一行）
        XCTAssertEqual(strings(try log.readVolumeTail(1, maxBytes: 5)), ["cccc"])
        XCTAssertEqual(strings(try log.readVolumeTail(1, maxBytes: 10)), ["bbbb", "cccc"])
        try writeVolume(log, 5, Data("aaaa\nbbbb\n".utf8))
        XCTAssertEqual(strings(try log.readVolumeTail(5, maxBytes: 5)), ["bbbb"])
        XCTAssertEqual(strings(try log.readVolumeTail(5, maxBytes: 10)), ["aaaa", "bbbb"])
        // 窗口只落在一行内部：拿不到完整行
        XCTAssertEqual(try log.readVolumeTail(1, maxBytes: 2), [])
        XCTAssertEqual(try log.readVolumeTail(1, maxBytes: 1), [])

        // 窗口内没有换行
        try writeVolume(log, 2, Data("abcdefghij".utf8))
        XCTAssertEqual(try log.readVolumeTail(2, maxBytes: 4), [])

        // 末尾未收尾的行照常返回（交给上层判坏）
        try writeVolume(log, 3, Data("aaaa\nbbbb\npartial".utf8))
        XCTAssertEqual(strings(try log.readVolumeTail(3)), ["aaaa", "bbbb", "partial"])

        // 空卷 / 不存在的卷 / maxBytes <= 0 都不崩
        try writeVolume(log, 4, Data())
        XCTAssertEqual(try log.readVolumeTail(4), [])
        XCTAssertEqual(try log.readVolumeTail(99), [])
        XCTAssertEqual(try log.readVolumeTail(1, maxBytes: 0), [])
        XCTAssertEqual(try log.readVolumeTail(1, maxBytes: -5), [])
    }

    func testLastSeqFromTailHandlesEmptyMultiVolumeAndCorruptTail() throws {
        // 空账
        let emptyLog = EventLog(directory: root.appending(path: "empty"))
        let emptyReader = LedgerReader(log: emptyLog)
        XCTAssertNil(try emptyReader.lastSeqFromTail())
        XCTAssertNil(try emptyReader.lastSeq())

        // 多卷：末卷最后一条合法行即最大 seq
        let log = EventLog(directory: root.appending(path: "multi"))
        try writeVolume(log, 1, try systemLine(1) + systemLine(2) + systemLine(3))
        try writeVolume(log, 2, try systemLine(4) + systemLine(5))
        let reader = LedgerReader(log: log)
        XCTAssertEqual(try reader.lastSeqFromTail(), 5)
        XCTAssertEqual(try reader.lastSeq(), 5)
        XCTAssertEqual(try reader.lastSeq(), try reader.readAll().last?.seq)
        XCTAssertEqual(try reader.lastSeqFromTail(maxBytes: 1), 5, "尾窗口太小找不到合法行时回退整卷")

        // 末卷尾含中间坏行 + 末尾未收尾残行：跳过坏行取最后一条合法 seq
        let corruptLog = EventLog(directory: root.appending(path: "corrupt"))
        var vol1 = Data()
        vol1.append(try systemLine(1))
        vol1.append(try systemLine(2))
        vol1.append(Data("not a json line\n".utf8))
        try writeVolume(corruptLog, 1, vol1)
        try writeVolume(corruptLog, 2, Data(#"{"v":1,"seq":3"#.utf8))
        let corruptReader = LedgerReader(log: corruptLog)
        XCTAssertEqual(try corruptReader.lastSeqFromTail(), 2)
        XCTAssertEqual(try corruptReader.lastSeq(), 2)
        XCTAssertEqual(try corruptReader.readAll().map(\.seq), [1, 2])

        // 最后一卷整卷都是坏行：退回前一卷的合法 seq
        let badLastLog = EventLog(directory: root.appending(path: "badlast"))
        try writeVolume(badLastLog, 1, try systemLine(7) + systemLine(8))
        try writeVolume(badLastLog, 2, Data("garbage\nstill garbage\n".utf8))
        XCTAssertEqual(try LedgerReader(log: badLastLog).lastSeqFromTail(), 8)

        // 末卷是一条超大合法行（尾窗口落在行中间）：回退整卷读到
        let bigLog = EventLog(directory: root.appending(path: "big"))
        try writeVolume(bigLog, 1, try systemLine(1))
        let bigEvent = makeEvent(
            9, "2026-12-21T10:00:00.000+08:00", .system,
            payload: SystemPayload(op: "start", detail: String(repeating: "x", count: 80_000)).json
        )
        var bigData = try LedgerCodec.encodeLine(bigEvent)
        bigData.append(0x0A)
        try writeVolume(bigLog, 2, bigData)
        XCTAssertEqual(try LedgerReader(log: bigLog).lastSeqFromTail(maxBytes: 64 * 1024), 9)
    }

    func testReadAfterAcrossVolumesAndEmptyLedger() throws {
        let log = EventLog(directory: root.appending(path: "after"))
        try writeVolume(log, 1, try systemLine(1) + systemLine(2) + systemLine(3))
        try writeVolume(log, 2, try systemLine(4) + systemLine(5))
        try writeVolume(log, 3, try systemLine(6) + systemLine(7))
        let reader = LedgerReader(log: log)

        XCTAssertEqual(try reader.read(after: 0).map(\.seq), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual(try reader.read(after: 3).map(\.seq), [4, 5, 6, 7])
        XCTAssertEqual(try reader.read(after: 4).map(\.seq), [5, 6, 7])
        XCTAssertEqual(try reader.read(after: 5).map(\.seq), [6, 7])
        XCTAssertEqual(try reader.read(after: 7).map(\.seq), [])
        XCTAssertEqual(try reader.read(after: 100).map(\.seq), [])
        XCTAssertEqual(try reader.read(after: 0), try reader.readAll())

        let emptyReader = LedgerReader(log: EventLog(directory: root.appending(path: "after-empty")))
        XCTAssertEqual(try emptyReader.read(after: 0), [])
        XCTAssertEqual(try emptyReader.read(after: 42), [])
    }

    // MARK: - Timestamp.parse 快路径

    func testTimestampParseMatchesSystemFormatterAndRoundTrips() throws {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        func reference(_ text: String) -> Date? {
            fractional.date(from: text) ?? plain.date(from: text)
        }

        let samples = [
            "2026-12-21T06:00:00.000Z",
            "2026-12-21T14:00:00.000+08:00",
            "2026-12-20T23:30:00.250-05:00",
            "2026-12-21T05:45:00.999+05:45",
            "2024-02-29T12:00:00.001Z",
            "2026-01-01T00:00:00.000+08:00",
            "2026-12-31T23:59:59.999-08:00",
            "1970-01-01T00:00:00.000Z",
            "2000-02-29T00:00:00.000+00:00",
            "1900-02-29T00:00:00.000Z",
            "2026-12-21T14:00:00+08:00",
            "2026-12-21T06:00:00Z",
            "2026-12-21T14:00:00.1+08:00",
            "2026-12-21T14:00:00.1234+08:00",
            "2026-13-01T00:00:00.000Z",
            "2026-02-30T00:00:00.000Z",
            "not a timestamp",
            "",
        ]
        for sample in samples {
            let ours = Timestamp.parse(sample)
            let ref = reference(sample)
            if let ours, let ref {
                XCTAssertEqual(
                    ours.timeIntervalSince1970, ref.timeIntervalSince1970, accuracy: 0.0015,
                    "解析结果应与系统解析一致：\(sample)"
                )
            } else {
                XCTAssertNil(ours, "系统解析失败时也应为 nil：\(sample)")
                XCTAssertNil(ref, "样本应与系统解析同为 nil：\(sample)")
            }
        }

        // 同一时刻跨时区偏移
        let utc = try ts("2026-12-21T06:00:00.250Z")
        for text in [
            "2026-12-21T14:00:00.250+08:00",
            "2026-12-21T01:00:00.250-05:00",
            "2026-12-21T11:45:00.250+05:45",
        ] {
            XCTAssertEqual(try ts(text).timeIntervalSince1970, utc.timeIntervalSince1970, accuracy: 0.0005, text)
        }
        // 毫秒不丢
        let sevenMS = try ts("2026-12-21T06:00:00.007Z")
        XCTAssertEqual(sevenMS.timeIntervalSince1970 - utc.timeIntervalSince1970, -0.243, accuracy: 0.0005)

        // 生成 → 解析往返（多时区）
        for tz in [
            TimeZone(secondsFromGMT: 0)!,
            TimeZone(secondsFromGMT: 8 * 3600)!,
            TimeZone(secondsFromGMT: -5 * 3600 - 1800)!,
            TimeZone(secondsFromGMT: 5 * 3600 + 2700)!,
        ] {
            for delta in [0.0, 0.001, -0.001, 86_400.5] {
                let date = utc.addingTimeInterval(delta)
                let text = Timestamp.string(from: date, timeZone: tz)
                let back = try XCTUnwrap(Timestamp.parse(text), "\(tz.identifier) \(text)")
                XCTAssertEqual(back.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001, text)
            }
        }
    }

    // MARK: - Projector：按类型 / origin_seq / 条件查询

    func testProjectorEventTypeAndOriginQueries() throws {
        let projector = try makeProjector()
        defer { projector.close() }

        let preview = ApprovalPreview(title: "删除文件", lines: ["rm x"], effect: "write", note: "")
        let events: [LedgerEvent] = [
            makeEvent(1, "2026-12-20T10:00:00.000+08:00", .system, payload: SystemPayload(op: "start").json),
            makeEvent(2, "2026-12-20T10:00:01.000+08:00", .userMessage, source: .user, turn: "t_1",
                      payload: UserMessagePayload(text: "早", channel: "s").json),
            makeEvent(3, "2026-12-20T10:00:02.000+08:00", .assistantMessage, source: .assistant, turn: "t_1", originSeq: 2,
                      payload: AssistantMessagePayload(text: "早。", ctxHash: "h").json),
            makeEvent(4, "2026-12-20T10:00:03.000+08:00", .approval, source: .tool, turn: "t_1",
                      payload: ApprovalPayload(
                          id: "appr_1", callID: "c1", callSeq: 2, tool: "shell", preview: preview,
                          status: .requested, expiresAt: "2026-12-20T10:30:00.000+08:00"
                      ).json),
            makeEvent(5, "2026-12-20T10:00:04.000+08:00", .toolResult, source: .tool, turn: "t_1", originSeq: 4,
                      payload: ToolResultPayload(callID: "c1", tool: "shell", status: .ok, content: "ok").json),
            makeEvent(6, "2026-12-20T10:00:05.000+08:00", .growth, source: .assistant,
                      payload: GrowthPayload(
                          op: "propose", tool: "style_note", proposalID: "gp_1",
                          args: .object(["trait": .string("短")]), evidence: [2]
                      ).json),
            makeEvent(7, "2026-12-20T10:00:06.000+08:00", .growth, source: .assistant,
                      payload: GrowthPayload(
                          op: "apply", tool: "style_note", proposalID: "gp_1",
                          args: .object(["trait": .string("短")]), evidence: [2]
                      ).json),
            makeEvent(8, "2026-12-20T10:00:07.000+08:00", .approval, source: .tool, turn: "t_1",
                      payload: ApprovalPayload(
                          id: "appr_2", callID: "c2", callSeq: 4, tool: "shell", preview: preview,
                          status: .requested, expiresAt: "2026-12-20T10:30:00.000+08:00"
                      ).json),
        ]
        try projector.apply(events)

        // 按类型 / 多类型 / since / limit
        XCTAssertEqual(try projector.events(type: .approval).map(\.seq), [4, 8])
        XCTAssertEqual(try projector.events(type: .approval, since: 4).map(\.seq), [8])
        XCTAssertEqual(try projector.events(type: .approval, since: 8).map(\.seq), [])
        XCTAssertEqual(try projector.events(type: .approval, limit: 1).map(\.seq), [4])
        XCTAssertEqual(try projector.events(type: .approval, since: 4, limit: 1).map(\.seq), [8])
        XCTAssertEqual(try projector.events(type: .approval, limit: 0).map(\.seq), [])
        XCTAssertEqual(try projector.events(type: .approval, limit: -3).map(\.seq), [])
        XCTAssertEqual(try projector.events(types: [.approval, .growth]).map(\.seq), [4, 6, 7, 8])
        XCTAssertEqual(try projector.events(types: [.growth, .approval], since: 4).map(\.seq), [6, 7, 8])
        XCTAssertEqual(try projector.events(types: [.growth, .approval], since: 4, limit: 2).map(\.seq), [6, 7])
        XCTAssertEqual(try projector.events(types: []), [])
        XCTAssertEqual(try projector.events(type: .nightly), [])

        // 按 origin_seq
        XCTAssertEqual(try projector.events(type: .assistantMessage, originSeq: 2).map(\.seq), [3])
        XCTAssertEqual(try projector.events(type: .toolResult, originSeq: 4).map(\.seq), [5])
        XCTAssertEqual(try projector.events(type: .growth, originSeq: 4), [])
        XCTAssertEqual(try projector.events(type: .assistantMessage, originSeq: 4), [])

        // lastEvent
        XCTAssertEqual(try projector.lastEvent(type: .growth)?.seq, 7)
        XCTAssertEqual(try projector.lastEvent(type: .approval)?.seq, 8)
        XCTAssertEqual(try projector.lastEvent(type: .approval, turn: "t_1")?.seq, 8)
        XCTAssertNil(try projector.lastEvent(type: .growth, turn: "t_1"))
        XCTAssertEqual(try projector.lastEvent(type: .toolResult, originSeq: 4)?.seq, 5)
        XCTAssertNil(try projector.lastEvent(type: .toolResult, originSeq: 999))
        XCTAssertNil(try projector.lastEvent(type: .nightly))

        // events(seqs:)
        XCTAssertEqual(try projector.events(seqs: []).count, 0)
        XCTAssertEqual(try projector.events(seqs: [999]).count, 0)
        let picked = try projector.events(seqs: [2, 5, 2])
        XCTAssertEqual(Set(picked.keys), [2, 5])
        XCTAssertEqual(picked[2]?.type, "user_message")
        XCTAssertEqual(picked[2]?.source, "user")
        XCTAssertEqual(picked[2]?.turn, "t_1")
        XCTAssertNil(picked[2]?.originSeq)
        XCTAssertEqual(picked[5]?.originSeq, 4)

        // 投影行 → 账本事件回环（字段全保留）
        let projected = try projector.events(seqs: [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(projected.count, events.count)
        for original in events {
            XCTAssertEqual(projected[original.seq]?.ledgerEvent(), original, "seq \(original.seq)")
        }
    }

    func testLastEventWhereScansAcrossChunks() throws {
        let projector = try makeProjector()
        defer { projector.close() }
        let events = (1...300).map { seq in
            makeEvent(
                Int64(seq), "2026-12-20T10:00:00.000+08:00", .system,
                payload: SystemPayload(op: "start", detail: "e\(seq)").json
            )
        }
        try projector.apply(events)

        // 条件只命中第一块之后的旧事件：必须继续下一块扫
        XCTAssertEqual(try projector.lastEvent(type: .system) { $0.seq == 7 }?.seq, 7)
        XCTAssertEqual(try projector.lastEvent(type: .system) { $0.seq == 1 }?.seq, 1)
        // 最新一块命中即停
        XCTAssertEqual(try projector.lastEvent(type: .system) { $0.seq > 290 }?.seq, 300)
        // 扫完全部没有命中
        XCTAssertNil(try projector.lastEvent(type: .system) { $0.seq == 9999 })
        // 类型不匹配
        XCTAssertNil(try projector.lastEvent(type: .userMessage) { _ in true })
    }

    // MARK: - Projector：时间窗 / 窗口存在性 / 消息窗口

    /// 事件绝对时刻（UTC）：
    /// 1: 12-20 00:00  用户消息   2: 12-20 17:00  助手消息   5: 12-20 22:00 system
    /// 6: 12-20 22:00:05 nightly  3: 12-21 04:30  用户消息   4: 12-21 05:00  助手消息
    @discardableResult
    private func seedMixedTimeEvents(_ projector: Projector) throws -> [LedgerEvent] {
        let events: [LedgerEvent] = [
            makeEvent(1, "2026-12-20T08:00:00.000+08:00", .userMessage, source: .user, turn: "t_1",
                      payload: UserMessagePayload(text: "m1").json),
            makeEvent(2, "2026-12-21T01:00:00.000+08:00", .assistantMessage, source: .assistant, turn: "t_1",
                      payload: AssistantMessagePayload(text: "a1", ctxHash: "h").json),
            makeEvent(5, "2026-12-20T22:00:00.000Z", .system, payload: SystemPayload(op: "start").json),
            makeEvent(6, "2026-12-20T22:00:05.000Z", .nightly, source: .nightly,
                      payload: NightlyPayload(day: "2026-12-20", status: "ok").json),
            makeEvent(3, "2026-12-20T23:30:00.000-05:00", .userMessage, source: .user, turn: "t_2",
                      payload: UserMessagePayload(text: "m2").json),
            makeEvent(4, "2026-12-21T13:00:00.000+08:00", .assistantMessage, source: .assistant, turn: "t_2",
                      payload: AssistantMessagePayload(text: "a2", ctxHash: "h").json),
        ]
        try projector.apply(events)
        return events
    }

    func testProjectorTimeWindowEventsAndSeqsAcrossOffsets() throws {
        let projector = try makeProjector()
        defer { projector.close() }
        try seedMixedTimeEvents(projector)

        let start = try ts("2026-12-20T00:00:00.000Z")
        let end17 = try ts("2026-12-20T17:00:00.000Z")
        let start22 = try ts("2026-12-20T22:00:00.000Z")
        let end22 = try ts("2026-12-20T22:00:01.000Z")
        let start0430 = try ts("2026-12-21T04:30:00.000Z")
        let end22Day = try ts("2026-12-22T00:00:00.000Z")

        // 边界：[start, end)
        XCTAssertEqual(try projector.events(from: start, to: end17).map(\.seq), [1])
        XCTAssertEqual(try projector.events(from: start, to: end17, types: [.userMessage]).map(\.seq), [1])
        XCTAssertEqual(try projector.events(from: start, to: end17, excludingTypes: [.userMessage]), [])
        XCTAssertEqual(try projector.events(from: start, to: start0430).map(\.seq), [1, 2, 5, 6])
        XCTAssertEqual(try projector.events(from: start22, to: end22).map(\.seq), [5])
        XCTAssertEqual(try projector.events(from: start0430, to: end22Day).map(\.seq), [3, 4])
        XCTAssertEqual(try projector.events(from: start0430, to: nil).map(\.seq), [3, 4])
        XCTAssertEqual(try projector.events(from: start0430, to: nil, types: [.userMessage]).map(\.seq), [3])
        XCTAssertEqual(try projector.events(from: start0430, to: nil, excludingTypes: [.userMessage]).map(\.seq), [4])
        XCTAssertEqual(
            try projector.events(
                from: start0430, to: nil,
                types: [.userMessage, .assistantMessage], excludingTypes: [.assistantMessage]
            ).map(\.seq),
            [3]
        )
        // 早于 / 晚于所有数据
        XCTAssertEqual(
            try projector.events(from: try ts("2020-01-01T00:00:00Z"), to: try ts("2020-01-02T00:00:00Z")), []
        )
        XCTAssertEqual(try projector.events(from: try ts("2027-01-01T00:00:00Z")), [])

        // eventSeqs 与 events 一致（排除类型过滤后）
        XCTAssertEqual(try projector.eventSeqs(from: start, to: start0430).sorted(), [1, 2, 5, 6])
        XCTAssertEqual(
            try projector.eventSeqs(from: start0430, to: nil, excludingTypes: [.userMessage]),
            [4]
        )
        XCTAssertEqual(
            try projector.eventSeqs(from: start, to: start0430, excludingTypes: [.system, .nightly]),
            [1, 2]
        )
        XCTAssertEqual(try projector.eventSeqs(from: try ts("2027-01-01T00:00:00Z")), [])
        XCTAssertEqual(
            try projector.eventSeqs(from: start, to: end17).sorted(),
            try projector.events(from: start, to: end17).map(\.seq).sorted()
        )

        // messages(from:to:)
        XCTAssertEqual(try projector.messages().map(\.seq), [1, 2, 3, 4])
        XCTAssertEqual(try projector.messages(from: start, to: end17).map(\.seq), [1])
        XCTAssertEqual(try projector.messages(from: start0430, to: end22Day).map(\.seq), [3, 4])
        XCTAssertEqual(try projector.messages(from: start0430).map(\.seq), [3, 4])
        XCTAssertEqual(try projector.messages(from: try ts("2027-01-01T00:00:00Z")), [])
        XCTAssertEqual(try projector.messages(from: start, to: start0430).map(\.seq), [1, 2])
    }

    func testWindowsContainEventsBoundariesExcludingAndOrdering() throws {
        let projector = try makeProjector()
        defer { projector.close() }
        try seedMixedTimeEvents(projector)

        let wStart = DateInterval(
            start: try ts("2026-12-21T04:30:00.000Z"), end: try ts("2026-12-21T04:30:01.000Z")
        ) // seq 3 恰在起点（含）
        let wEndExclusive = DateInterval(
            start: try ts("2026-12-21T04:29:59.000Z"), end: try ts("2026-12-21T04:30:00.000Z")
        ) // seq 3 恰在终点（不含）→ 窗口内无事件
        let wAt17 = DateInterval(
            start: try ts("2026-12-20T17:00:00.000Z"), end: try ts("2026-12-20T17:00:01.000Z")
        ) // seq 2（+08:00 表示的绝对时刻）在窗口内
        let wSystemNightly = DateInterval(
            start: try ts("2026-12-20T22:00:00.000Z"), end: try ts("2026-12-20T22:00:10.000Z")
        ) // seq 5 (system) + seq 6 (nightly)
        let wSystemEnd = DateInterval(
            start: try ts("2026-12-20T21:59:59.000Z"), end: try ts("2026-12-20T22:00:00.000Z")
        ) // seq 5 恰在终点（不含）→ 无事件
        let wPast = DateInterval(
            start: try ts("2020-01-01T00:00:00Z"), end: try ts("2020-01-02T00:00:00Z")
        )

        XCTAssertEqual(
            try projector.windowsContainEvents([wStart, wEndExclusive, wAt17, wSystemNightly, wSystemEnd, wPast]),
            [true, false, true, true, false, false]
        )
        // 排除 system / nightly 后该窗口只剩两者 → false
        XCTAssertEqual(
            try projector.windowsContainEvents(
                [wStart, wEndExclusive, wAt17, wSystemNightly, wSystemEnd, wPast],
                excludingTypes: [.system, .nightly]
            ),
            [true, false, true, false, false, false]
        )
        // 只排除 system：nightly 仍在窗口内 → true
        XCTAssertEqual(
            try projector.windowsContainEvents([wSystemNightly], excludingTypes: [.system]),
            [true]
        )
        // 排除窗口里出现过的所有业务类型 → 全 false
        XCTAssertEqual(
            try projector.windowsContainEvents(
                [wStart, wAt17, wSystemNightly],
                excludingTypes: [.userMessage, .assistantMessage, .system, .nightly]
            ),
            [false, false, false]
        )
        XCTAssertEqual(try projector.windowsContainEvents([]), [])

        // 空库
        let empty = try makeProjector(name: "db/empty-windows.sqlite")
        defer { empty.close() }
        XCTAssertEqual(try empty.windowsContainEvents([wStart, wAt17]), [false, false])
    }

    // MARK: - Projector：轻量标量 / 单行审批 / ledgerEvent 兜底

    func testProjectorScalarApprovalQueries() throws {
        let projector = try makeProjector()
        defer { projector.close() }

        let preview = ApprovalPreview(title: "删除文件", lines: ["rm x"], effect: "write", note: "")
        func approvalPayload(_ id: String, callID: String, callSeq: Int64, status: ApprovalStatus) -> JSONValue {
            ApprovalPayload(
                id: id, callID: callID, callSeq: callSeq, tool: "shell", preview: preview,
                status: status, expiresAt: "2026-12-20T11:00:00.000+08:00"
            ).json
        }
        let events: [LedgerEvent] = [
            makeEvent(1, "2026-12-20T00:00:00.000Z", .system, payload: SystemPayload(op: "start").json),
            makeEvent(2, "2026-12-20T00:30:00.000Z", .userMessage, source: .user, turn: "t_1",
                      payload: UserMessagePayload(text: "早").json),
            makeEvent(3, "2026-12-20T01:00:00.000Z", .growth, source: .assistant,
                      payload: GrowthPayload(op: "freeze", tool: "growth_freeze").json),
            makeEvent(4, "2026-12-20T01:30:00.000Z", .growth, source: .assistant,
                      payload: GrowthPayload(op: "unfreeze", tool: "growth_freeze").json),
            makeEvent(5, "2026-12-20T02:00:00.000Z", .system,
                      payload: SystemPayload(
                          op: "work", key: "task",
                          value: .object(["task_id": .string("wt_a"), "status": .string("running")])
                      ).json),
            makeEvent(6, "2026-12-20T02:10:00.000Z", .system,
                      payload: SystemPayload(
                          op: "work", key: "task",
                          value: .object(["task_id": .string("wt_b"), "status": .string("running")])
                      ).json),
            makeEvent(7, "2026-12-20T02:20:00.000Z", .approval, source: .tool, turn: "t_1",
                      payload: approvalPayload("appr_1", callID: "c1", callSeq: 1, status: .requested)),
            makeEvent(8, "2026-12-20T02:30:00.000Z", .toolResult, source: .tool, turn: "t_1", originSeq: 7,
                      payload: ToolResultPayload(
                          callID: "c1", tool: "shell", status: .pendingApproval, content: "", approval: "appr_1"
                      ).json),
            makeEvent(9, "2026-12-20T02:40:00.000Z", .assistantMessage, source: .assistant, turn: "t_1",
                      payload: AssistantMessagePayload(text: "好", ctxHash: "h").json),
            makeEvent(10, "2026-12-20T03:00:00.000Z", .growth, source: .assistant,
                      payload: GrowthPayload(op: "freeze", tool: "growth_freeze").json),
            makeEvent(11, "2026-12-20T03:10:00.000Z", .approval, source: .tool,
                      payload: approvalPayload("appr_1", callID: "c1", callSeq: 1, status: .approved)),
            makeEvent(12, "2026-12-20T03:20:00.000Z", .toolResult, source: .tool, originSeq: 11,
                      payload: ToolResultPayload(
                          callID: "c1", tool: "shell", status: .ok, content: "done", approval: "appr_1"
                      ).json),
            makeEvent(13, "2026-12-20T03:30:00.000Z", .system,
                      payload: SystemPayload(
                          op: "work", key: "task",
                          value: .object(["task_id": .string("wt_a"), "status": .string("completed")])
                      ).json),
            makeEvent(14, "2026-12-20T03:40:00.000Z", .approval, source: .tool,
                      payload: approvalPayload("appr_2", callID: "c2", callSeq: 2, status: .requested)),
            makeEvent(15, "2026-12-20T03:50:00.000Z", .toolResult, source: .tool, originSeq: 14,
                      payload: ToolResultPayload(
                          callID: "c2", tool: "shell", status: .pendingAnswer, content: "", approval: "appr_2"
                      ).json),
            makeEvent(16, "2026-12-20T04:00:00.000Z", .toolResult, source: .tool, originSeq: 14,
                      payload: ToolResultPayload(
                          callID: "c2", tool: "shell", status: .cancelled, content: "", approval: "appr_2"
                      ).json),
            makeEvent(17, "2026-12-20T04:10:00.000Z", .approval, source: .tool,
                      payload: approvalPayload("appr_3", callID: "c3", callSeq: 3, status: .requested)),
            makeEvent(18, "2026-12-20T04:20:00.000Z", .toolResult, source: .tool, originSeq: 17,
                      payload: ToolResultPayload(
                          callID: "c3", tool: "shell", status: .pendingApproval, content: "", approval: "appr_3"
                      ).json),
        ]
        try projector.apply(events)

        // 最新事件 / 最新消息时间（混合时区偏移按绝对时刻）
        XCTAssertEqual(try projector.latestEventTimestamp(), try ts("2026-12-20T04:20:00.000Z"))
        XCTAssertEqual(try projector.latestMessageTimestamp(), try ts("2026-12-20T02:40:00.000Z"))

        // 冻结 op 取最后一条 freeze/unfreeze
        XCTAssertEqual(try projector.lastGrowthFreezeOp(), "freeze")
        XCTAssertEqual(try RevisionState.isFrozen(projector: projector), true)
        XCTAssertEqual(try RevisionState.isFrozen(projector: projector), RevisionState.isFrozen(events: events))

        // 任务事件最后一条
        XCTAssertEqual(try projector.lastWorkTaskEventSeq(taskID: "wt_a"), 13)
        XCTAssertEqual(try projector.lastWorkTaskEventSeq(taskID: "wt_b"), 6)
        XCTAssertNil(try projector.lastWorkTaskEventSeq(taskID: "wt_missing"))

        // 审批是否已出结果（忽略 pending_*）
        XCTAssertTrue(try projector.hasToolResult(approvalID: "appr_1", after: 7))
        XCTAssertTrue(try projector.hasToolResult(approvalID: "appr_1", after: 8))
        XCTAssertFalse(try projector.hasToolResult(approvalID: "appr_1", after: 12))
        XCTAssertTrue(try projector.hasToolResult(approvalID: "appr_2", after: 0))
        XCTAssertFalse(try projector.hasToolResult(approvalID: "appr_2", after: 16))
        XCTAssertFalse(try projector.hasToolResult(approvalID: "appr_3", after: 0), "只有 pending_approval 不算已执行")
        XCTAssertFalse(try projector.hasToolResult(approvalID: "appr_missing", after: 0))

        // 单行审批
        let appr1 = try XCTUnwrap(try projector.approval(id: "appr_1"))
        XCTAssertEqual(appr1.status, "approved")
        XCTAssertEqual(appr1.callSeq, 1)
        XCTAssertEqual(appr1.requestedSeq, 7)
        XCTAssertEqual(appr1.decidedSeq, 11)
        XCTAssertEqual(appr1.tool, ToolNames.canonical("shell"))
        XCTAssertEqual(appr1.expiresAt, "2026-12-20T11:00:00.000+08:00")
        XCTAssertEqual(appr1.preview.title, "删除文件")
        XCTAssertEqual(try projector.approvals().first(where: { $0.id == "appr_1" }), appr1)

        let appr3 = try XCTUnwrap(try projector.approval(id: "appr_3"))
        XCTAssertEqual(appr3.status, "requested")
        XCTAssertEqual(appr3.requestedSeq, 17)
        XCTAssertNil(appr3.decidedSeq)
        XCTAssertNil(try projector.approval(id: "appr_missing"))

        // 解冻后冻结 op 翻转
        let unfreeze = makeEvent(19, "2026-12-20T04:30:00.000Z", .growth, source: .assistant,
                                 payload: GrowthPayload(op: "unfreeze", tool: "growth_freeze").json)
        try projector.apply(unfreeze)
        XCTAssertEqual(try projector.lastGrowthFreezeOp(), "unfreeze")
        XCTAssertEqual(try RevisionState.isFrozen(projector: projector), false)

        // 空库标量
        let empty = try makeProjector(name: "db/empty-scalars.sqlite")
        defer { empty.close() }
        XCTAssertNil(try empty.latestEventTimestamp())
        XCTAssertNil(try empty.latestMessageTimestamp())
        XCTAssertNil(try empty.lastGrowthFreezeOp())
        XCTAssertNil(try empty.lastWorkTaskEventSeq(taskID: "wt_a"))
        XCTAssertFalse(try empty.hasToolResult(approvalID: "appr_1", after: 0))
        XCTAssertNil(try empty.approval(id: "appr_1"))

        // ProjectedEvent.ledgerEvent 兜底
        XCTAssertNil(
            ProjectedEvent(seq: 1, ts: "2026-12-20T00:00:00.000Z", type: "bogus", payload: .object([:]))
                .ledgerEvent()
        )
        XCTAssertNil(
            ProjectedEvent(
                seq: 1, ts: "2026-12-20T00:00:00.000Z", type: "system", source: "bogus", payload: .object([:])
            ).ledgerEvent()
        )
        let fallback = ProjectedEvent(
            seq: 1, ts: "2026-12-20T00:00:00.000Z", type: "system", payload: .object([:])
        ).ledgerEvent()
        XCTAssertEqual(fallback?.source, .system)
        XCTAssertEqual(fallback?.type, .system)
        XCTAssertNil(fallback?.turn)
        XCTAssertNil(fallback?.originSeq)
    }

    // MARK: - RevisionBoard / NightlySchedule 投影版等价

    func testRevisionBoardProjectorMatchesEventsVersion() throws {
        let projector = try makeProjector()
        defer { projector.close() }

        let styleArgs: JSONValue = .object(["trait": .string("回复简短")])
        let events: [LedgerEvent] = [
            makeEvent(1, "2026-12-14T10:00:00.000+08:00", .system, payload: SystemPayload(op: "start").json),
            makeEvent(2, "2026-12-15T10:00:00.000+08:00", .userMessage, source: .user, turn: "t_1",
                      payload: UserMessagePayload(text: "我喜欢简短回复").json),
            makeEvent(3, "2026-12-15T11:00:00.000+08:00", .growth, source: .assistant,
                      payload: GrowthPayload(
                          op: "propose", tool: "style_note", proposalID: "gp_1",
                          args: styleArgs, evidence: [2]
                      ).json),
            makeEvent(4, "2026-12-16T09:00:00.000+08:00", .growth, source: .assistant,
                      payload: GrowthPayload(
                          op: "apply", tool: "style_note", proposalID: "gp_1",
                          args: styleArgs, evidence: [2]
                      ).json),
            makeEvent(5, "2026-12-16T10:00:00.000+08:00", .growth, source: .assistant,
                      payload: GrowthPayload(
                          op: "propose", tool: "procedural_learn", proposalID: "gp_2",
                          args: .object(["name": .string("查日志三步")]), evidence: [2]
                      ).json),
            makeEvent(6, "2026-12-17T10:00:00.000+08:00", .growth, source: .assistant,
                      payload: GrowthPayload(
                          op: "reject", tool: "procedural_learn", proposalID: "gp_2",
                          reason: "user_rejected"
                      ).json),
            makeEvent(7, "2026-12-18T10:00:00.000+08:00", .growth, source: .assistant,
                      payload: GrowthPayload(
                          op: "propose", tool: "user_model_propose", proposalID: "gp_3",
                          args: .object([
                              "topic": .string("习惯"), "statement": .string("喜欢短回复"),
                          ]),
                          evidence: [2]
                      ).json),
            makeEvent(8, "2026-12-19T10:00:00.000+08:00", .growth, source: .user,
                      payload: GrowthPayload(op: "freeze", tool: "growth_freeze").json),
        ]
        try projector.apply(events)

        let approvals = [
            ProjectedApproval(
                id: "appr_1", tool: "user_model_propose", callSeq: 3, status: "requested",
                preview: ApprovalPreview(title: "标题", lines: [], effect: "write", note: ""),
                expiresAt: "2026-12-20T10:00:00.000+08:00", requestedSeq: 7
            ),
        ]
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = try ts("2026-12-21T12:00:00.000+08:00")

        let proposals = try projector.growthProposals()
        let legacy = RevisionBoard.build(
            proposals: proposals, approvals: approvals, events: events, now: now, timeZone: tz
        )
        let direct = RevisionBoard.build(
            proposals: proposals, approvals: approvals, projector: projector, now: now, timeZone: tz
        )
        XCTAssertEqual(direct, legacy)
        XCTAssertTrue(direct.isFrozen)
        XCTAssertEqual(try RevisionState.isFrozen(projector: projector), RevisionState.isFrozen(events: events))
        XCTAssertEqual(direct.pending.map(\.id), ["gp_3"])
        XCTAssertEqual(direct.history.map(\.id), ["gp_2", "gp_1"])
        XCTAssertEqual(direct.pending.first?.hasOpenCard, true)
        XCTAssertEqual(direct.history.first(where: { $0.id == "gp_2" })?.decidedReason, "user_rejected")
        XCTAssertEqual(direct.acceptanceRate, 0.5)

        // 解冻后两版仍等价
        let unfreeze = makeEvent(9, "2026-12-20T10:00:00.000+08:00", .growth, source: .user,
                                 payload: GrowthPayload(op: "unfreeze", tool: "growth_freeze").json)
        try projector.apply(unfreeze)
        let events2 = events + [unfreeze]
        let proposals2 = try projector.growthProposals()
        let legacy2 = RevisionBoard.build(
            proposals: proposals2, approvals: approvals, events: events2, now: now, timeZone: tz
        )
        let direct2 = RevisionBoard.build(
            proposals: proposals2, approvals: approvals, projector: projector, now: now, timeZone: tz
        )
        XCTAssertEqual(direct2, legacy2)
        XCTAssertFalse(direct2.isFrozen)
        XCTAssertEqual(try RevisionState.isFrozen(projector: projector), false)

        // 提案指向投影里不存在的事件 seq：两版同日回退为空
        let orphan = [
            ProjectedGrowthProposal(
                id: "gp_orphan", tool: "style_note", args: styleArgs, evidence: [2],
                status: "accepted", createdSeq: 999, decidedSeq: 998
            ),
        ]
        let legacyOrphan = RevisionBoard.build(
            proposals: orphan, approvals: [], events: events2, now: now, timeZone: tz
        )
        let directOrphan = RevisionBoard.build(
            proposals: orphan, approvals: [], projector: projector, now: now, timeZone: tz
        )
        XCTAssertEqual(directOrphan, legacyOrphan)
        XCTAssertNil(directOrphan.history.first?.createdAt)
        XCTAssertNil(directOrphan.history.first?.decidedReason)
    }

    func testDueDaysProjectorMatchesEventsVersion() throws {
        let projector = try makeProjector()
        defer { projector.close() }

        func biz(_ seq: Int64, _ tsText: String) -> LedgerEvent {
            makeEvent(
                seq, tsText, .userMessage, source: .user,
                payload: UserMessagePayload(text: "早").json
            )
        }
        let events: [LedgerEvent] = [
            makeEvent(1, "2026-12-15T09:00:00.000+08:00", .system, payload: SystemPayload(op: "start").json),
            biz(2, "2026-12-16T10:00:00.000+08:00"),
            makeEvent(10, "2026-12-16T23:40:00.000+08:00", .nightly, source: .nightly,
                      payload: NightlyPayload(day: "2026-12-16", status: "failed", error: "x").json),
            biz(3, "2026-12-17T10:00:00.000+08:00"),
            makeEvent(9, "2026-12-17T23:40:00.000+08:00", .nightly, source: .nightly,
                      payload: NightlyPayload(day: "2026-12-17", status: "ok").json),
            biz(4, "2026-12-18T10:00:00.000+08:00"),
        ]
        try projector.apply(events)

        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        func date(_ d: Int, _ hour: Int, _ minute: Int) -> Date {
            var c = DateComponents()
            c.calendar = Calendar(identifier: .gregorian)
            c.timeZone = tz
            c.year = 2026; c.month = 12; c.day = d; c.hour = hour; c.minute = minute
            return c.date!
        }

        // 12-20 10:00：12-16 failed、12-17 ok 都不补，只有 12-18 该补
        let nowA = date(20, 10, 0)
        let legacyA = NightlySchedule.dueDays(now: nowA, events: events, timeZone: tz)
        let directA = NightlySchedule.dueDays(now: nowA, projector: projector, timeZone: tz)
        XCTAssertEqual(legacyA, directA)
        XCTAssertEqual(directA, ["2026-12-18"])

        // 23:30 后候选含今天
        let nowB = date(18, 23, 30)
        let legacyB = NightlySchedule.dueDays(now: nowB, events: events, timeZone: tz)
        let directB = NightlySchedule.dueDays(now: nowB, projector: projector, timeZone: tz)
        XCTAssertEqual(legacyB, directB)
        XCTAssertEqual(directB, ["2026-12-18"])

        // maxDays 窗口
        for maxDays in [0, 1, 2, 7, 10] {
            XCTAssertEqual(
                NightlySchedule.dueDays(now: nowA, projector: projector, timeZone: tz, maxDays: maxDays),
                NightlySchedule.dueDays(now: nowA, events: events, timeZone: tz, maxDays: maxDays),
                "maxDays \(maxDays)"
            )
        }

        // 无业务事件（只有 system / nightly）：两版都为空
        let empty = try makeProjector(name: "db/empty-nightly.sqlite")
        defer { empty.close() }
        let systemOnly = [
            makeEvent(1, "2026-12-18T09:00:00.000+08:00", .system, payload: SystemPayload(op: "start").json),
            makeEvent(2, "2026-12-18T23:40:00.000+08:00", .nightly, source: .nightly,
                      payload: NightlyPayload(day: "2026-12-18", status: "ok").json),
        ]
        try empty.apply(systemOnly)
        XCTAssertEqual(
            NightlySchedule.dueDays(now: date(18, 23, 40), projector: empty, timeZone: tz),
            NightlySchedule.dueDays(now: date(18, 23, 40), events: systemOnly, timeZone: tz)
        )
        XCTAssertEqual(NightlySchedule.dueDays(now: date(18, 23, 40), projector: empty, timeZone: tz), [])
    }

    // MARK: - 2026-12-28 review：M2 / M3 定点查询（按 turn / 审批聚合）

    func testRecentTurnsAndToolResultsMatchFullScan() throws {
        let projector = try makeProjector(name: "db/turns.sqlite")
        defer { projector.close() }
        func toolResult(
            _ seq: Int64, _ ts: String, turn: String, tool: String, status: ToolResultStatus
        ) -> LedgerEvent {
            makeEvent(
                seq, ts, .toolResult, turn: turn,
                payload: ToolResultPayload(
                    callID: "c\(seq)", tool: tool, status: status, content: "ok", summary: "s\(seq)"
                ).json
            )
        }
        let events = [
            makeEvent(1, "2026-12-21T10:00:00.000+08:00", .userMessage, turn: "t1",
                      payload: UserMessagePayload(text: "一").json),
            toolResult(2, "2026-12-21T10:00:01.000+08:00", turn: "t1", tool: "read", status: .ok),
            toolResult(3, "2026-12-21T10:00:02.000+08:00", turn: "t1", tool: "grep", status: .error),
            makeEvent(4, "2026-12-21T10:01:00.000+08:00", .userMessage, turn: "t2",
                      payload: UserMessagePayload(text: "二").json),
            toolResult(5, "2026-12-21T10:01:01.000+08:00", turn: "t2", tool: "web_fetch", status: .ok),
            makeEvent(6, "2026-12-21T10:02:00.000+08:00", .userMessage, turn: "t3",
                      payload: UserMessagePayload(text: "三").json),
            toolResult(7, "2026-12-21T10:02:01.000+08:00", turn: "t3", tool: "read", status: .ok),
            makeEvent(8, "2026-12-21T10:03:00.000+08:00", .system, payload: SystemPayload(op: "start").json),
        ]
        try projector.apply(events)

        // 最近 turn（排除当前 turn）：与旧的全量倒扫逻辑逐项等价
        func legacyTurns(excluding turn: String, limit: Int = 10) -> [String] {
            var turns: [String] = []
            var seen = Set<String>()
            for event in events.reversed() {
                guard let candidate = event.turn, candidate != turn, !seen.contains(candidate) else { continue }
                seen.insert(candidate)
                turns.append(candidate)
                if turns.count >= limit { break }
            }
            return turns
        }
        for exclude in ["t1", "t2", "t3", "t9"] {
            for limit in [1, 2, 3, 10] {
                XCTAssertEqual(
                    try projector.recentTurns(excluding: exclude, limit: limit),
                    legacyTurns(excluding: exclude, limit: limit),
                    "exclude=\(exclude) limit=\(limit)"
                )
            }
        }
        XCTAssertEqual(try projector.recentTurns(excluding: "t3"), ["t2", "t1"])

        // toolResults：按 seq 升序 + 可选 beforeSeq
        let turns = ["t1", "t2"]
        let legacySeqs = events.filter { $0.type == .toolResult && turns.contains($0.turn ?? "") }.map(\.seq)
        XCTAssertEqual(try projector.toolResults(turns: turns).map(\.seq), legacySeqs)
        XCTAssertEqual(try projector.toolResults(turns: turns, beforeSeq: 5).map(\.seq), [2, 3])
        XCTAssertEqual(try projector.toolResults(turns: []).map(\.seq), [])
        XCTAssertEqual(
            try projector.toolResults(turns: ["t1"]).map { ToolResultPayload(json: $0.payload).summary },
            ["s2", "s3"]
        )
    }

    func testApprovalLatestTimestampsAndAskApprovalEvents() throws {
        let projector = try makeProjector(name: "db/approvals.sqlite")
        defer { projector.close() }
        func approval(
            _ seq: Int64, _ ts: String, id: String, tool: String, status: ApprovalStatus
        ) -> LedgerEvent {
            makeEvent(
                seq, ts, .approval, source: .assistant, turn: "t1",
                payload: ApprovalPayload(
                    id: id, callID: "c\(seq)", callSeq: 1, tool: tool,
                    preview: ApprovalPreview(title: "标题 \(id)", lines: [], effect: "write", note: ""),
                    status: status, expiresAt: "2026-12-21T11:00:00.000+08:00"
                ).json
            )
        }
        let events = [
            approval(1, "2026-12-21T10:00:00.000+08:00", id: "a1", tool: "write", status: .requested),
            approval(2, "2026-12-21T10:00:10.000+08:00", id: "a1", tool: "write", status: .approved),
            approval(3, "2026-12-21T10:01:00.000+08:00", id: "a2", tool: "ask", status: .requested),
            approval(4, "2026-12-21T10:02:00.000+08:00", id: "a3", tool: "ask", status: .requested),
            approval(5, "2026-12-21T10:03:00.000+08:00", id: "a3", tool: "ask", status: .expired),
            makeEvent(6, "2026-12-21T10:04:00.000+08:00", .system, payload: SystemPayload(op: "start").json),
        ]
        try projector.apply(events)

        let latest = try projector.approvalLatestTimestamps()
        XCTAssertEqual(latest["a1"], "2026-12-21T10:00:10.000+08:00")
        XCTAssertEqual(latest["a2"], "2026-12-21T10:01:00.000+08:00")
        XCTAssertEqual(latest["a3"], "2026-12-21T10:03:00.000+08:00")
        XCTAssertEqual(latest.count, 3)

        let asks = try projector.askApprovalEvents()
        XCTAssertEqual(asks.map(\.seq), [3, 4, 5], "只取 approval 且 tool == ask")
        XCTAssertEqual(asks.map { ApprovalPayload(json: $0.payload).id }, ["a2", "a3", "a3"])
    }

    /// P10.5 补（M4a）：App 用量刷新改走投影本周窗口 + 显式路由，结果应与全量账本扫描一致。
    func testWeekWindowProjectionWithRoutesMatchesFullUsageReport() throws {
        let projector = try makeProjector(name: "db/usage.sqlite")
        defer { projector.close() }
        let routes = ModelRoutes(
            chat: ModelRoute(model: ModelCatalog.deepSeekFlash.requestID, thinking: .low),
            nightly: ModelRoute(model: ModelCatalog.m31Flash.requestID, thinking: .low),
            heartbeat: ModelRoutes.defaults.heartbeat
        )
        let now = try ts("2026-12-18T10:00:00+08:00")  // 周五
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        let routeEvent = makeEvent(
            1, "2026-12-01T08:00:00.000+08:00", .system, source: .user,
            payload: SystemPayload(op: "config", key: "models", value: routes.json).json
        )
        let chat = makeEvent(
            2, "2026-12-18T09:00:00.000+08:00", .assistantMessage, source: .assistant, turn: "t1",
            payload: AssistantMessagePayload(
                text: "回复", kind: "chat", ctxHash: "h",
                usage: TokenUsage(prompt: 100_000, completion: 10_000)
            ).json
        )
        let nightly = makeEvent(
            3, "2026-12-18T07:00:00.000+08:00", .nightly, source: .system,
            payload: NightlyPayload(
                day: "2026-12-17", status: "ok",
                usage: NightlyUsage(prompt: 100_000, completion: 10_000, calls: 1)
            ).json
        )
        // 上周日 23:59（ISO 周窗口外）
        let lastWeek = makeEvent(
            4, "2026-12-13T23:59:00.000+08:00", .assistantMessage, source: .assistant, turn: "t2",
            payload: AssistantMessagePayload(
                text: "上周", kind: "chat", ctxHash: "h",
                usage: TokenUsage(prompt: 999_999, completion: 999_999)
            ).json
        )
        let events = [routeEvent, chat, nightly, lastWeek]
        try projector.apply(events)

        let window = ISOWeek.window(containing: now, timeZone: tz)
        let weekEvents = try projector.events(from: window.start, to: window.end).compactMap { $0.ledgerEvent() }
        XCTAssertEqual(weekEvents.map(\.seq), [2, 3], "窗口只留本周事件；路由配置与上周事件都在窗外")
        let windowed = UsageCost.report(events: weekEvents, now: now, timeZone: tz, routes: routes)
        let full = UsageCost.report(events: events, now: now, timeZone: tz)
        XCTAssertEqual(windowed, full)
        XCTAssertGreaterThan(windowed.week.totalTokens, 0)
    }
}
