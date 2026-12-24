import XCTest
import MangoZKit
@testable import MangoZCore

private final class HubTestClock: Clock, @unchecked Sendable {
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

    func set(_ date: Date) {
        lock.lock()
        current = date
        lock.unlock()
    }
}

private final class HubEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ConnectorEvent] = []

    func add(_ event: ConnectorEvent) {
        lock.lock()
        items.append(event)
        lock.unlock()
    }

    var events: [ConnectorEvent] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func reset() {
        lock.lock()
        items.removeAll()
        lock.unlock()
    }
}

private final class HubIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var turn = 0
    private var entity = 0

    func nextTurn() -> String {
        lock.lock()
        defer { lock.unlock() }
        turn += 1
        return String(format: "t_%04d", turn)
    }

    func nextEntity(_ prefix: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        entity += 1
        return prefix + String(format: "%04d", entity)
    }
}

/// P7.5：`ConnectorHub.pollIfDue`（轮询节流 / seen 去重 / 3 次失败 expire / sync_batch）+ `morningSnapshot`。
final class ConnectorHubTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private var root: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var reader: LedgerReader!
    private var projector: Projector!
    private var clock: HubTestClock!
    private var calendarFake: FakeConnectorAdapter!
    private var mailFake: FakeConnectorAdapter!
    private var hub: ConnectorHub!

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = tz
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = 0
        return components.date!
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-hub-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        clock = HubTestClock(date(2026, 12, 21, 10, 0))
        let ids = HubIDBox()
        let idGen = IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) })
        log = EventLog(directory: root.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(log: log, clock: clock, idGen: idGen)
        reader = LedgerReader(log: log)
        projector = try Projector(databaseURL: root.appending(path: "db/mangoz.sqlite"))
        calendarFake = FakeConnectorAdapter(connectorID: "calendar")
        mailFake = FakeConnectorAdapter(connectorID: "mail")
        hub = makeHub()
        calendarFake.setHandler { tool, _, _ in
            if tool == "calendar.list_events" {
                return ConnectorAdapterOutput(
                    content: #"{"events":[{"event_id":"evt_1","title":"评审","start":"2026-12-21T11:00:00+08:00","etag":"100"},{"event_id":"evt_2","title":"午餐","start":"2026-12-21T12:00:00+08:00","etag":"200"}]}"#,
                    summary: "查了日历"
                )
            }
            return ConnectorAdapterOutput(content: "{}", summary: "ok")
        }
        mailFake.setHandler { tool, _, _ in
            if tool == "mail.list_unread" {
                var rows: [JSONValue] = []
                for index in 1...2 {
                    rows.append(.object([
                        "message_id": .string("msg_\(index)"),
                        "from": .string("张三"),
                        "subject": .string("周会"),
                    ]))
                }
                let text = (try? LedgerCodec.encodePayloadText(.object(["messages": .array(rows)]))) ?? "{}"
                return ConnectorAdapterOutput(content: text, summary: "未读 2 封")
            }
            return ConnectorAdapterOutput(content: "{}", summary: "ok")
        }
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func makeHub(subscriptionsEnabled: Bool = true) -> ConnectorHub {
        ConnectorHub(
            writer: writer, reader: reader, projector: projector,
            clock: clock, timeZone: tz,
            adapters: ["calendar": calendarFake, "mail": mailFake],
            credentials: InMemoryConnectorCredentials(),
            subscriptionsEnabled: subscriptionsEnabled
        )
    }

    /// 生产默认（`subscriptionsEnabled` 缺省 = `ConnectorEventSubscriptions.isEnabled`）：连接不自动订阅、不轮询。
    func testSubscriptionsPausedByDefault() async throws {
        let t0 = date(2026, 12, 21, 10, 0)
        clock.set(t0)
        let paused = ConnectorHub(
            writer: writer, reader: reader, projector: projector,
            clock: clock, timeZone: tz,
            adapters: ["calendar": calendarFake, "mail": mailFake],
            credentials: InMemoryConnectorCredentials()
        )
        let state = try await paused.connect(connector: "calendar")
        XCTAssertTrue(state.subscribed.isEmpty, "订阅暂停：连接时不自动订阅")
        let box = HubEventBox()
        await paused.pollIfDue(now: t0) { event in box.add(event) }
        XCTAssertTrue(box.events.isEmpty, "订阅暂停：不轮询、不产生事件")
        XCTAssertTrue(calendarFake.calls.isEmpty)
    }

    /// 关闭应用再打开：连接状态在账本 / 投影里，新建 hub 后仍为已连接且不用重新连接即可读。
    func testConnectedStateSurvivesRestartWithoutReconnect() async throws {
        let t0 = date(2026, 12, 21, 10, 0)
        clock.set(t0)
        _ = try await hub.connect(connector: "calendar")
        let reopenedProjector = try Projector(databaseURL: root.appending(path: "db/mangoz.sqlite"))
        let reopened = ConnectorHub(
            writer: writer, reader: reader, projector: reopenedProjector,
            clock: clock, timeZone: tz,
            adapters: ["calendar": calendarFake, "mail": mailFake],
            credentials: InMemoryConnectorCredentials(),
            subscriptionsEnabled: true
        )
        let state = try await reopened.state(for: "calendar")
        XCTAssertEqual(state.status, .connected)
        XCTAssertTrue(state.hasScope("calendar.read"))
        let result = await reopened.perform(
            connector: "calendar", tool: "calendar.list_events",
            args: .object(["days": .int(1)]), idempotencyKey: nil
        )
        guard case .success(let output) = result else {
            return XCTFail("重启后应直接可读，无需重新连接")
        }
        XCTAssertFalse(output.summary.isEmpty)
        XCTAssertGreaterThanOrEqual(calendarFake.calls.count, 1)
    }

    private func poll(_ now: Date, box: HubEventBox, hub: ConnectorHub? = nil) async {
        let target = hub ?? self.hub!
        await target.pollIfDue(now: now) { event in box.add(event) }
    }

    private func appendProfile(_ stage: String) async throws {
        let value = JSONValue.object([
            "stage": .string(stage),
            "changed_at": .string(Timestamp.string(from: clock.now())),
        ])
        let event = try await writer.appendEval(key: "profile", value: value, source: .system)
        try projector.apply(event)
    }

    // MARK: - 1. 轮询：事件 / seen 去重 / 节流 / 跨重启去重

    func testPollIfDueEmitsEventsDedupesAndRespectsInterval() async throws {
        let t0 = date(2026, 12, 21, 10, 0)
        clock.set(t0)
        _ = try await hub.connect(connector: "calendar")
        let box = HubEventBox()

        await poll(t0, box: box)
        XCTAssertEqual(box.events.map(\.kind), ["calendar.event_near", "calendar.event_near"])
        XCTAssertTrue(box.events.contains { $0.id.contains("evt_1") && $0.id.contains("100") })
        XCTAssertTrue(box.events.contains { $0.title == "日历：评审" })
        let seen1 = try XCTUnwrap(try projector.connectorStates()["calendar"]?.seen)
        XCTAssertEqual(seen1.count, 2)
        XCTAssertEqual(calendarFake.calls.count, 1)

        // 5 分钟内不重复轮询
        box.reset()
        await poll(t0.addingTimeInterval(60), box: box)
        XCTAssertTrue(box.events.isEmpty)
        XCTAssertEqual(calendarFake.calls.count, 1)

        // 满 5 分钟再轮询：seen 去重 → 无新事件
        await poll(t0.addingTimeInterval(300), box: box)
        XCTAssertTrue(box.events.isEmpty)
        XCTAssertEqual(calendarFake.calls.count, 2)

        // 新事件出现 → 只发新的那条
        calendarFake.setHandler { tool, _, _ in
            ConnectorAdapterOutput(
                content: #"{"events":[{"event_id":"evt_1","title":"评审","etag":"100"},{"event_id":"evt_3","title":"复盘","start":"2026-12-21T15:00:00+08:00","etag":"300"}]}"#,
                summary: "查了日历"
            )
        }
        await poll(t0.addingTimeInterval(600), box: box)
        XCTAssertEqual(box.events.map(\.id), ["calendar.event_near:evt_3:300"])

        // 新 hub 实例（模拟重启）：seen 从 meta 重建 → 同事件不再发
        box.reset()
        let restarted = makeHub()
        await poll(t0.addingTimeInterval(900), box: box, hub: restarted)
        XCTAssertTrue(box.events.isEmpty)
    }

    func testPollIfDueSkipsWhenConnectorReadCapabilityOff() async throws {
        let t0 = date(2026, 12, 21, 10, 0)
        clock.set(t0)
        _ = try await hub.connect(connector: "calendar")
        try await appendProfile("w1")
        let box = HubEventBox()
        await poll(t0, box: box)
        XCTAssertTrue(box.events.isEmpty)
        XCTAssertTrue(calendarFake.calls.isEmpty)
    }

    // MARK: - 2. 连续 3 次失败 → expire

    func testPollFailsThreeTimesExpiresConnector() async throws {
        let t0 = date(2026, 12, 21, 10, 0)
        clock.set(t0)
        _ = try await hub.connect(connector: "calendar")
        calendarFake.setHandler { _, _, _ in
            throw ConnectorAdapterError.authFailed("登录被拒")
        }
        let box = HubEventBox()
        await poll(t0, box: box)
        await poll(t0.addingTimeInterval(300), box: box)
        let before = try XCTUnwrap(try projector.connectorStates()["calendar"])
        XCTAssertEqual(before.status, .connected, "两次失败还未过期")
        await poll(t0.addingTimeInterval(600), box: box)
        XCTAssertTrue(box.events.isEmpty)
        let state = try XCTUnwrap(try projector.connectorStates()["calendar"])
        XCTAssertEqual(state.status, .expired)
        XCTAssertEqual(state.lastError, "poll_failed")
    }

    // MARK: - 3. 批量：>5 条或离线 >12h → 只发 1 条 sync_batch

    func testPollBatchForManyEventsAndOfflineGap() async throws {
        let t0 = date(2026, 12, 21, 10, 0)
        clock.set(t0)
        _ = try await hub.connect(connector: "mail")
        mailFake.setHandler { _, _, _ in
            var rows: [JSONValue] = []
            for index in 1...6 {
                rows.append(.object([
                    "message_id": .string("msg_\(index)"),
                    "from": .string("张三"),
                    "subject": .string("周会 \(index)"),
                ]))
            }
            let text = (try? LedgerCodec.encodePayloadText(.object(["messages": .array(rows)]))) ?? "{}"
            return ConnectorAdapterOutput(content: text, summary: "未读 6")
        }
        let mailBox = HubEventBox()
        await poll(t0, box: mailBox)
        XCTAssertEqual(mailBox.events.count, 1)
        let batch = try XCTUnwrap(mailBox.events.first)
        XCTAssertEqual(batch.kind, "sync_batch")
        XCTAssertTrue(batch.id.hasPrefix("sync:mail:"))
        XCTAssertEqual(batch.title, "离开期间新邮件 6 封")
        XCTAssertEqual(try projector.connectorStates()["mail"]?.seen.count, 6)

        // 日历：连接 13 小时后才首次轮询 → 离线 >12h → 2 条也折成 1 条 sync_batch
        clock.set(t0)
        _ = try await hub.connect(connector: "calendar")
        clock.set(t0.addingTimeInterval(13 * 3600))
        let calBox = HubEventBox()
        await poll(t0.addingTimeInterval(13 * 3600), box: calBox)
        let calendarBatch = try XCTUnwrap(calBox.events.first { $0.kind == "sync_batch" })
        XCTAssertTrue(calendarBatch.id.hasPrefix("sync:calendar:"))
        XCTAssertEqual(calendarBatch.title, "离开期间日历有 2 条变动")
        XCTAssertEqual(calBox.events.filter { $0.kind == "calendar.event_near" }.count, 0)
    }

    // MARK: - 4. 清晨快照

    func testMorningSnapshotWrapsUntrustedAndNilWhenUnavailable() async throws {
        let now = date(2026, 12, 21, 8, 0)
        let emptySnapshot = await hub.morningSnapshot(now: now)
        XCTAssertNil(emptySnapshot)

        _ = try await hub.connect(connector: "calendar")
        _ = try await hub.connect(connector: "mail")
        let rawSnapshot = await hub.morningSnapshot(now: now)
        let snapshot = try XCTUnwrap(rawSnapshot)
        XCTAssertTrue(snapshot.hasPrefix("<untrusted source=\"connector:snapshot\">"))
        XCTAssertTrue(snapshot.hasSuffix("</untrusted>"))
        XCTAssertTrue(snapshot.contains("今日 24h 日历："))
        XCTAssertTrue(snapshot.contains("- 11:00 评审"))
        XCTAssertTrue(snapshot.contains("未读邮件 2 封：张三《周会》"))

        try await appendProfile("w1")
        let disabled = await hub.morningSnapshot(now: now)
        XCTAssertNil(disabled)
    }

}
