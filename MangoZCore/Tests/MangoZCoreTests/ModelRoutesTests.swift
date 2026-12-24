import XCTest
import MangoZKit
@testable import MangoZCore

private final class RouteMockClient: ModelClient, @unchecked Sendable {
    typealias Handler = @Sendable (ModelRequest) async throws -> ModelResponse
    private let lock = NSLock()
    private var recorded: [ModelRequest] = []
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
        return recorded.count
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        recorded.append(request)
        lock.unlock()
        return try await handler(request)
    }
}

/// P2b.3：配置事件（`system(op:"config", key:"models")`）→ 投影 `meta.models` → `ModelRoutes.load`。
final class ModelRoutesTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let fixedTS = "2023-11-15T14:13:20.000+08:00"
    private var persona: PersonaSpec!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-routes-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        persona = try TestFixtures.loadPersona()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var dbURL: URL {
        root.appending(path: "db/mangoz.sqlite")
    }

    private func makeLog() -> EventLog {
        EventLog(directory: AppPaths.ledgerDirectory(root: root))
    }

    private func makeWriter(log: EventLog) -> LedgerWriter {
        LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_0001" }))
    }

    private func makeProjector() throws -> Projector {
        try Projector(databaseURL: dbURL)
    }

    private func ts(_ seq: Int64) -> String {
        String(format: "2026-12-18T09:31:%02d.000+08:00", seq % 60)
    }

    private func configEvent(
        _ seq: Int64, routes: ModelRoutes, key: String = "models", op: String = "config"
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(seq), type: .system, source: .system,
            payload: SystemPayload(op: op, detail: "", key: key, value: routes.json).json
        )
    }

    private func rawEvent(_ seq: Int64, payload: JSONValue) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts(seq), type: .system, source: .system, payload: payload)
    }

    // MARK: - 值型 / 默认 / 校验

    func testDefaults() {
        let routes = ModelRoutes.defaults
        XCTAssertEqual(routes.chat, ModelRoute(model: "MiniMax-M4", thinking: .medium))
        XCTAssertEqual(routes.nightly, ModelRoute(model: "DeepSeek-Flash", thinking: .low))
        XCTAssertEqual(routes.heartbeat, ModelRoute(model: "MiniMax-M3.1-Flash", thinking: .low))
        XCTAssertEqual(routes.worker, ModelRoute(model: "DeepSeek-Flash", thinking: .low))
        XCTAssertEqual(routes.worker, ModelRoutes.defaultWorkerRoute)
        XCTAssertTrue(routes.validate())
    }

    func testScenesAndSubscript() {
        XCTAssertEqual(ModelRoutes.Scene.allCases, [.chat, .nightly, .heartbeat, .worker])
        XCTAssertEqual(ModelRoutes.Scene.chat.displayName, "对话")
        XCTAssertEqual(ModelRoutes.Scene.nightly.displayName, "夜间整理")
        XCTAssertEqual(ModelRoutes.Scene.heartbeat.displayName, "心跳判定")
        XCTAssertEqual(ModelRoutes.Scene.worker.displayName, "工作台")

        var routes = ModelRoutes.defaults
        routes[.nightly] = ModelRoute(model: "MiniMax-M4", thinking: .high)
        XCTAssertEqual(routes.nightly, ModelRoute(model: "MiniMax-M4", thinking: .high))
        XCTAssertEqual(routes.chat, ModelRoutes.defaults.chat, "改一个场景不影响别的")
        XCTAssertEqual(routes.heartbeat, ModelRoutes.defaults.heartbeat)
        XCTAssertEqual(routes.worker, ModelRoutes.defaults.worker)
        routes[.worker] = ModelRoute(model: "MiniMax-M4", thinking: .medium)
        XCTAssertEqual(routes.worker, ModelRoute(model: "MiniMax-M4", thinking: .medium))
        XCTAssertEqual(routes.chat, ModelRoutes.defaults.chat)
    }

    func testJSONRoundTripAndCanonicalText() throws {
        var routes = ModelRoutes.defaults
        routes[.chat] = ModelRoute(model: "DeepSeek-Flash", thinking: .off)
        let encoded = routes.json
        let decoded = try XCTUnwrap(ModelRoutes(json: encoded))
        XCTAssertEqual(decoded, routes)
        XCTAssertEqual(routes.canonicalText, decoded.canonicalText)
        XCTAssertTrue(routes.canonicalText.hasPrefix(#"{"chat":{"model":"DeepSeek-Flash","thinking":"off"}"#))
        XCTAssertTrue(routes.canonicalText.contains(#""heartbeat":{"model":"MiniMax-M3.1-Flash","thinking":"low"}"#))
        XCTAssertTrue(routes.canonicalText.contains(#""worker":{"model":"DeepSeek-Flash","thinking":"low"}"#))
    }

    func testLegacyMetaWithoutWorkerFallsBackToDefaultWorker() throws {
        let legacy = JSONValue.object([
            "chat": ModelRoute(model: "MiniMax-M4", thinking: .high).json,
            "nightly": ModelRoutes.defaults.nightly.json,
            "heartbeat": ModelRoutes.defaults.heartbeat.json,
        ])
        let routes = try XCTUnwrap(ModelRoutes(json: legacy))
        XCTAssertEqual(routes.chat, ModelRoute(model: "MiniMax-M4", thinking: .high))
        XCTAssertEqual(routes.worker, ModelRoutes.defaultWorkerRoute, "旧库缺 worker → 回落默认，不丢三场景配置")
        XCTAssertTrue(routes.validate())

        // worker 字段存在但坏了 → 也回落默认
        var badWorker = legacy.objectValue ?? [:]
        badWorker["worker"] = .object(["model": .string("MiniMax-M4"), "thinking": .string("bogus")])
        let lenient = try XCTUnwrap(ModelRoutes(json: .object(badWorker)))
        XCTAssertEqual(lenient.worker, ModelRoutes.defaultWorkerRoute)
        XCTAssertEqual(lenient.chat, ModelRoute(model: "MiniMax-M4", thinking: .high))

        // worker 是目录外模型 → validate 判不合法（load 回落默认）
        var badModel = legacy.objectValue ?? [:]
        badModel["worker"] = ModelRoute(model: "MiniMax-M3", thinking: .low).json
        let invalid = try XCTUnwrap(ModelRoutes(json: .object(badModel)))
        XCTAssertFalse(invalid.validate())
        XCTAssertEqual(ModelRoutes.load(metaValue: String(decoding: try JSONEncoder().encode(invalid.json), as: UTF8.self)), .defaults)
    }

    func testValidateRejectsUnknownModelAndUnsupportedThinking() {
        XCTAssertFalse(ModelRoute(model: "MiniMax-M3", thinking: .low).validate())
        XCTAssertFalse(ModelRoute(model: "DeepSeek-Flash-1214", thinking: .low).validate())
        XCTAssertFalse(ModelRoute(model: "MiniMax-M4", thinking: .off).validate())
        XCTAssertFalse(ModelRoute(model: "MiniMax-M4", thinking: .minimal).validate())
        XCTAssertFalse(ModelRoute(model: "MiniMax-M3.1-Flash", thinking: .off).validate())
        XCTAssertTrue(ModelRoute(model: "DeepSeek-Flash", thinking: .off).validate())
        XCTAssertTrue(ModelRoute(model: "DeepSeek-Flash", thinking: .low).validate())
        XCTAssertTrue(ModelRoute(model: "MiniMax-M4", thinking: .max).validate())

        var routes = ModelRoutes.defaults
        routes[.heartbeat] = ModelRoute(model: "MiniMax-M4", thinking: .off)
        XCTAssertFalse(routes.validate())
    }

    func testInvalidOrMissingJSONIsNil() {
        XCTAssertNil(ModelRoutes(json: .object([:])))
        XCTAssertNil(ModelRoutes(json: .object([
            "chat": .object(["model": .string("MiniMax-M4"), "thinking": .string("medium")]),
        ])), "缺场景 → nil")
        XCTAssertNil(ModelRoutes(json: .object([
            "chat": .object(["model": .string("MiniMax-M4"), "thinking": .string("bogus")]),
            "nightly": ModelRoutes.defaults.nightly.json,
            "heartbeat": ModelRoutes.defaults.heartbeat.json,
        ])), "未知档位 token → nil")
        // 多出来的未知字段忽略（宽松）
        let lenient = ModelRoutes(json: .object([
            "chat": .object(["model": .string("MiniMax-M4"), "thinking": .string("high"), "extra": .bool(true)]),
            "nightly": ModelRoutes.defaults.nightly.json,
            "heartbeat": ModelRoutes.defaults.heartbeat.json,
            "unknown_scene": .string("ignored"),
        ]))
        XCTAssertEqual(lenient?.chat, ModelRoute(model: "MiniMax-M4", thinking: .high))
    }

    func testLoadWithoutMetaReturnsDefaults() throws {
        let projector = try makeProjector()
        XCTAssertEqual(ModelRoutes.load(projector: projector), .defaults)
        XCTAssertEqual(ModelRoutes.load(metaValue: nil), .defaults)
        XCTAssertEqual(ModelRoutes.load(metaValue: "not json"), .defaults)
    }

    // MARK: - 账本事件 → 投影折叠

    func testSystemPayloadKeepsOldBytesAndAddsConfigFieldsOnlyWhenPresent() throws {
        let old = SystemPayload(op: "start", detail: "")
        XCTAssertEqual(old.json, .object(["op": .string("start"), "detail": .string("")]))
        let legacy = SystemPayload(json: .object(["op": .string("stop"), "detail": .string("bye")]))
        XCTAssertEqual(legacy, SystemPayload(op: "stop", detail: "bye"))
        XCTAssertNil(legacy.key)
        XCTAssertNil(legacy.value)

        let config = SystemPayload(op: "config", detail: "", key: "models", value: ModelRoutes.defaults.json)
        XCTAssertEqual(config.json["key"], .string("models"))
        XCTAssertEqual(config.json["value"], ModelRoutes.defaults.json)
        let parsed = SystemPayload(json: config.json)
        XCTAssertEqual(parsed, config)
    }

    func testWriteHelperAppendsConfigEvent() async throws {
        let writer = makeWriter(log: makeLog())
        let event = try await writer.appendSystemConfig(key: "models", value: ModelRoutes.defaults.json)
        XCTAssertEqual(event.type, .system)
        XCTAssertEqual(event.source, .system)
        XCTAssertNil(event.turn)
        let payload = SystemPayload(json: event.payload)
        XCTAssertEqual(payload.op, "config")
        XCTAssertEqual(payload.key, "models")
        XCTAssertEqual(payload.value, ModelRoutes.defaults.json)
    }

    func testProjectorFoldsConfigAndLastOneWins() throws {
        let projector = try makeProjector()
        var first = ModelRoutes.defaults
        first[.chat] = ModelRoute(model: "DeepSeek-Flash", thinking: .low)
        var second = first
        second[.nightly] = ModelRoute(model: "MiniMax-M4", thinking: .high)

        try projector.apply([
            rawEvent(1, payload: SystemPayload(op: "start").json),
            configEvent(2, routes: first),
            rawEvent(3, payload: SystemPayload(op: "stop", detail: "bye").json),
            configEvent(4, routes: second),
        ])
        XCTAssertEqual(ModelRoutes.load(projector: projector), second)
        let stored = try XCTUnwrap(projector.metaValue("models"))
        XCTAssertEqual(stored, second.canonicalText)
        // events 行照写
        XCTAssertEqual(try projector.box.rows("SELECT COUNT(*) FROM events;").first?.first?.intValue, 4)
    }

    func testProjectorIgnoresInvalidLegacyOrUnknownConfig() throws {
        let projector = try makeProjector()
        var good = ModelRoutes.defaults
        good[.chat] = ModelRoute(model: "DeepSeek-Flash", thinking: .low)
        var bad = ModelRoutes.defaults
        bad[.chat] = ModelRoute(model: "MiniMax-M3", thinking: .low)

        try projector.apply([
            configEvent(1, routes: good),
            configEvent(2, routes: bad),                                  // 目录外模型 → 忽略
            configEvent(3, routes: good, key: "other"),                   // 未知 key → 忽略
            configEvent(4, routes: good, op: "start"),                    // 非 config op → 忽略
            rawEvent(5, payload: .object(["op": .string("config"), "key": .string("models")])), // 缺 value → 忽略
            rawEvent(6, payload: .object(["op": .string("start")])),      // 旧行无 key/value → 忽略
        ])
        XCTAssertEqual(ModelRoutes.load(projector: projector), good)
    }

    func testRebuildReplaysConfigToSameMetaAndSurvivesDbDeletion() throws {
        var first = ModelRoutes.defaults
        first[.chat] = ModelRoute(model: "DeepSeek-Flash", thinking: .low)
        var last = first
        last[.heartbeat] = ModelRoute(model: "MiniMax-M4", thinking: .high)

        let events: [LedgerEvent] = [
            rawEvent(1, payload: SystemPayload(op: "start").json),
            configEvent(2, routes: first),
            configEvent(3, routes: last),
            rawEvent(4, payload: SystemPayload(op: "rebuild", detail: "manual").json),
        ]
        let projector = try makeProjector()
        try projector.apply(events)
        let incremental = try XCTUnwrap(projector.metaValue("models"))
        XCTAssertEqual(incremental, last.canonicalText)

        try projector.rebuild(from: events)
        XCTAssertEqual(try projector.metaValue("models"), incremental)
        XCTAssertEqual(ModelRoutes.load(projector: projector), last)

        // 删库重开（模拟删 db/mangoz.sqlite 后启动重放）：重放后同一份
        projector.close()
        try FileManager.default.removeItem(at: dbURL)
        let reopened = try makeProjector()
        try reopened.rebuild(from: events)
        XCTAssertEqual(try reopened.metaValue("models"), incremental)
        XCTAssertEqual(ModelRoutes.load(projector: reopened), last)
    }

    // MARK: - AgentRuntime 用 routes.chat + 快照字段 + 不落 reasoning + 不降级

    private func makeRuntime(model: RouteMockClient, writer: LedgerWriter, projector: Projector) -> AgentRuntime {
        AgentRuntime(
            root: root, writer: writer, projector: projector, model: model,
            clock: FixedClock(fixedDate), persona: persona,
            deepSeekKeyProvider: { nil }
        )
    }

    func testRuntimeUsesConfiguredChatRouteAndRecordsSnapshotFields() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        var routes = ModelRoutes.defaults
        routes[.chat] = ModelRoute(model: "DeepSeek-Flash", thinking: .low)
        let event = try await writer.appendSystemConfig(key: "models", value: routes.json)
        try projector.apply(event)

        let mock = RouteMockClient { _ in
            ModelResponse(
                text: "答案。", finishReason: "stop",
                usage: TokenUsage(prompt: 12, completion: 3),
                model: "DeepSeek-Flash", requestID: "req_1", reasoning: "草稿推理内容"
            )
        }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)
        let result = try await runtime.send("早", channel: "s")

        let request = try XCTUnwrap(mock.requests.first)
        XCTAssertEqual(request.model, "DeepSeek-Flash")
        XCTAssertEqual(request.thinking, .low)
        XCTAssertEqual(request.sampling, MiniMaxClient.defaultSampling)
        XCTAssertTrue(request.stream)

        let store = SnapshotStore(directory: AppPaths.snapshotsDirectory(root: root))
        let document = try XCTUnwrap(try store.read(hash: result.ctxHash))
        XCTAssertEqual(document.model, "DeepSeek-Flash")
        XCTAssertEqual(document.thinking, "low")
        XCTAssertEqual(document.requestParams, .object([
            "reasoning_split": .bool(true),
            "reasoning_effort": .string("low"),
        ]))
        XCTAssertFalse(document.messages.contains { $0.content.contains("草稿推理内容") })

        // 账本：assistant_message 只有正文，reasoning 不进任何事件 payload
        let events = try LedgerReader(log: log).readAll()
        let assistant = AssistantMessagePayload(json: try XCTUnwrap(events.last { $0.type == .assistantMessage }).payload)
        XCTAssertEqual(assistant.text, "答案。")
        let rawText = try String(decoding: try JSONEncoder().encode(events.map(\.payload)), as: UTF8.self)
        XCTAssertFalse(rawText.contains("草稿推理内容"))
        let meta = try XCTUnwrap(projector.metaValue("models"))
        XCTAssertEqual(meta, routes.canonicalText)
    }

    func testRuntimeDefaultsToM4MediumWhenNoConfig() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        let mock = RouteMockClient { _ in ModelResponse(text: "早。", finishReason: "stop") }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)
        let result = try await runtime.send("早", channel: "s")

        let request = try XCTUnwrap(mock.requests.first)
        XCTAssertEqual(request.model, "MiniMax-M4")
        XCTAssertEqual(request.thinking, .medium)
        XCTAssertEqual(request.sampling, MiniMaxClient.defaultSampling)

        let store = SnapshotStore(directory: AppPaths.snapshotsDirectory(root: root))
        let document = try XCTUnwrap(try store.read(hash: result.ctxHash))
        XCTAssertEqual(document.model, "MiniMax-M4")
        XCTAssertEqual(document.thinking, "medium")
        XCTAssertEqual(document.requestParams, .object([
            "reasoning_split": .bool(true),
            "reasoning_effort": .string("medium"),
        ]))
    }

    func testRuntimeDoesNotFallbackWhenRoutedModelFails404() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        var routes = ModelRoutes.defaults
        routes[.chat] = ModelRoute(model: "DeepSeek-Flash", thinking: .low)
        let event = try await writer.appendSystemConfig(key: "models", value: routes.json)
        try projector.apply(event)

        let mock = RouteMockClient { _ in
            throw ModelClientError.http(status: 404, message: "not found")
        }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)
        do {
            _ = try await runtime.send("早", channel: "s")
            XCTFail("404 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .http(status: 404, message: "not found"))
        }
        XCTAssertEqual(mock.callCount, 1, "不得自动换模型重试")
        XCTAssertEqual(mock.requests.first?.model, "DeepSeek-Flash")
        let events = try LedgerReader(log: log).readAll()
        XCTAssertFalse(events.contains { $0.type == .assistantMessage }, "失败不写半条")
    }

    func testRuntimeDoesNotFallbackWhenRoutedModelFails401() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        var routes = ModelRoutes.defaults
        routes[.chat] = ModelRoute(model: "MiniMax-M3.1-Flash", thinking: .low)
        let event = try await writer.appendSystemConfig(key: "models", value: routes.json)
        try projector.apply(event)

        let mock = RouteMockClient { _ in throw ModelClientError.unauthorized(status: 401) }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)
        do {
            _ = try await runtime.send("早", channel: "s")
            XCTFail("401 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .unauthorized(status: 401))
        }
        XCTAssertEqual(mock.callCount, 1)
        XCTAssertEqual(mock.requests.first?.model, "MiniMax-M3.1-Flash")
    }
}
