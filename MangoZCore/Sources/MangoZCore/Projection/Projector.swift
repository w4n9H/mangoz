import Foundation
import MangoZKit

/// 投影里的消息读模型（`messages` 表一行）。
public struct ProjectedMessage: Equatable, Sendable {
    public let seq: Int64
    public let turn: String?
    public let role: String
    public let kind: String
    public let text: String
    public let ts: String
    public let ctxHash: String?
    /// P2a：用户消息的图片引用（`messages.blob` 列；旧行 / assistant 为 nil）。
    public var blob: BlobRef? = nil

    public init(
        seq: Int64, turn: String?, role: String, kind: String, text: String,
        ts: String, ctxHash: String?, blob: BlobRef? = nil
    ) {
        self.seq = seq
        self.turn = turn
        self.role = role
        self.kind = kind
        self.text = text
        self.ts = ts
        self.ctxHash = ctxHash
        self.blob = blob
    }
}

/// 审批 / 问询卡读模型（`approvals` 表一行，P3 §7.3）。
public struct ProjectedApproval: Equatable, Sendable {
    public let id: String
    public let tool: String
    public let callSeq: Int64
    public let status: String
    public let preview: ApprovalPreview
    public let expiresAt: String
    public let requestedSeq: Int64
    public let decidedSeq: Int64?
    public let receiptID: String?

    public init(
        id: String, tool: String, callSeq: Int64, status: String, preview: ApprovalPreview,
        expiresAt: String, requestedSeq: Int64, decidedSeq: Int64? = nil, receiptID: String? = nil
    ) {
        self.id = id
        self.tool = tool
        self.callSeq = callSeq
        self.status = status
        self.preview = preview
        self.expiresAt = expiresAt
        self.requestedSeq = requestedSeq
        self.decidedSeq = decidedSeq
        self.receiptID = receiptID
    }
}

/// 指针读模型（`pointers` 表一行，P3 §7.3）：出处 + 内容 hash。
public struct ProjectedPointer: Equatable, Sendable {
    public let id: String
    public let ref: String
    public let hash: String
    public let at: String
    public let createdSeq: Int64
    public let updatedSeq: Int64

    public init(id: String, ref: String, hash: String, at: String, createdSeq: Int64, updatedSeq: Int64) {
        self.id = id
        self.ref = ref
        self.hash = hash
        self.at = at
        self.createdSeq = createdSeq
        self.updatedSeq = updatedSeq
    }
}

/// 自定唤醒读模型（`wakes` 表一行，P4 §8.2）。
public struct ProjectedWake: Equatable, Sendable {
    public let id: String
    public let prospectiveID: String
    public let because: String
    public let check: String
    public let dueAt: String
    public let expireAt: String?
    public let onReady: String
    public let maxFires: Int
    public let fires: Int
    public let baseInterval: Int
    /// `armed | fired | done | expired | cancelled`
    public let status: String
    public let createdSeq: Int64
    public let firedSeq: Int64?
    public let result: String?
    public let updatedSeq: Int64
    /// P11：归属（`prospect` 缺省 / `self_note`；旧行自动 `prospect`）
    public let ownerKind: String
    public let selfNoteID: String?

    public init(
        id: String, prospectiveID: String, because: String, check: String,
        dueAt: String, expireAt: String? = nil, onReady: String = "speak",
        maxFires: Int = 3, fires: Int = 0, baseInterval: Int = 1800,
        status: String = "armed", createdSeq: Int64, firedSeq: Int64? = nil,
        result: String? = nil, updatedSeq: Int64,
        ownerKind: String = "prospect", selfNoteID: String? = nil
    ) {
        self.id = id
        self.prospectiveID = prospectiveID
        self.because = because
        self.check = check
        self.dueAt = dueAt
        self.expireAt = expireAt
        self.onReady = onReady
        self.maxFires = maxFires
        self.fires = fires
        self.baseInterval = baseInterval
        self.status = status
        self.createdSeq = createdSeq
        self.firedSeq = firedSeq
        self.result = result
        self.updatedSeq = updatedSeq
        self.ownerKind = ownerKind
        self.selfNoteID = selfNoteID
    }
}

/// 自记读模型（`self_notes` 表一行，P11 §4.3 / §10）。
public struct ProjectedSelfNote: Equatable, Sendable {
    public let id: String
    /// `say | followup | look`
    public let kind: String
    public let text: String
    public let sourceSeqs: [Int64]
    /// `open | closed`
    public let status: String
    public let closeReason: String?
    public let expireAt: String?
    public let createdSeq: Int64
    public let updatedSeq: Int64

    public init(
        id: String, kind: String, text: String, sourceSeqs: [Int64],
        status: String = "open", closeReason: String? = nil, expireAt: String? = nil,
        createdSeq: Int64, updatedSeq: Int64
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.sourceSeqs = sourceSeqs
        self.status = status
        self.closeReason = closeReason
        self.expireAt = expireAt
        self.createdSeq = createdSeq
        self.updatedSeq = updatedSeq
    }

    /// 是否仍然有效（open 且未过 `expire_at`；过期按读模型判失效，不靠后台改状态）。
    public func isActive(now: Date) -> Bool {
        guard status == "open" else { return false }
        guard let expireAt, let expiry = Timestamp.parse(expireAt) else { return true }
        return expiry > now
    }
}

/// 承诺 / 前瞻读模型（`prospects` 表一行，P5 §5.1 / §8.2）。
public struct ProjectedProspect: Equatable, Sendable {
    public let id: String
    public let kind: String
    public let title: String
    public let dueAt: String?
    public let expireAt: String?
    /// `open | done | dropped | expired`
    public let status: String
    public let remindCount: Int
    public let sourceSeq: Int64
    public let createdSeq: Int64
    public let closedSeq: Int64?
    public let updatedSeq: Int64

    public init(
        id: String, kind: String, title: String, dueAt: String? = nil, expireAt: String? = nil,
        status: String, remindCount: Int = 0, sourceSeq: Int64, createdSeq: Int64,
        closedSeq: Int64? = nil, updatedSeq: Int64
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.dueAt = dueAt
        self.expireAt = expireAt
        self.status = status
        self.remindCount = remindCount
        self.sourceSeq = sourceSeq
        self.createdSeq = createdSeq
        self.closedSeq = closedSeq
        self.updatedSeq = updatedSeq
    }
}

/// 事实读模型（`facts` 表一行，P5 §5.2）。
public struct ProjectedFact: Equatable, Sendable {
    public let id: String
    public let about: String
    public let topic: String?
    public let statement: String
    /// `user_said | inference | tool_output`
    public let origin: String
    public let status: String
    public let weight: Double
    public let sourceSeq: Int64
    public let observedAt: String
    public let supersededBy: Int64?
    public let updatedSeq: Int64

    public init(
        id: String, about: String, topic: String? = nil, statement: String, origin: String,
        status: String, weight: Double, sourceSeq: Int64, observedAt: String,
        supersededBy: Int64? = nil, updatedSeq: Int64
    ) {
        self.id = id
        self.about = about
        self.topic = topic
        self.statement = statement
        self.origin = origin
        self.status = status
        self.weight = weight
        self.sourceSeq = sourceSeq
        self.observedAt = observedAt
        self.supersededBy = supersededBy
        self.updatedSeq = updatedSeq
    }
}

/// 人物读模型（`people` 表一行，P5 §5.2）。
public struct ProjectedPerson: Equatable, Sendable {
    public let id: String
    public let name: String
    public let rel: String?
    /// `normal | private`
    public let privacy: String
    public let createdSeq: Int64
    public let updatedSeq: Int64

    public init(
        id: String, name: String, rel: String? = nil, privacy: String = "normal",
        createdSeq: Int64, updatedSeq: Int64
    ) {
        self.id = id
        self.name = name
        self.rel = rel
        self.privacy = privacy
        self.createdSeq = createdSeq
        self.updatedSeq = updatedSeq
    }
}

/// 情景读模型（`episodes` 表一行，P5.8）。
public struct ProjectedEpisode: Equatable, Sendable {
    public let id: String
    /// `yyyy-MM-dd`（本地日历日）
    public let day: String
    public let title: String
    public let body: String
    public let fromSeq: Int64
    public let toSeq: Int64
    public let createdSeq: Int64
    /// `active | expired | deleted`
    public let status: String

    public init(
        id: String, day: String, title: String, body: String,
        fromSeq: Int64, toSeq: Int64, createdSeq: Int64, status: String = "active"
    ) {
        self.id = id
        self.day = day
        self.title = title
        self.body = body
        self.fromSeq = fromSeq
        self.toSeq = toSeq
        self.createdSeq = createdSeq
        self.status = status
    }
}

/// 程序读模型（`procedures` 表一行，P5.8；`stepsText` 为 JSON 数组原文，由上层解码）。
public struct ProjectedProcedure: Equatable, Sendable {
    public let id: String
    public let name: String
    public let whenToUse: String
    public let stepsText: String
    public let sourceSeq: Int64?
    public let status: String
    public let updatedSeq: Int64

    public init(
        id: String, name: String, whenToUse: String, stepsText: String,
        sourceSeq: Int64?, status: String = "active", updatedSeq: Int64
    ) {
        self.id = id
        self.name = name
        self.whenToUse = whenToUse
        self.stepsText = stepsText
        self.sourceSeq = sourceSeq
        self.status = status
        self.updatedSeq = updatedSeq
    }
}

/// 事件表只读行（P5 读模型用：卡片回执用时 / 放弃备注从投影取，不重读账本）。
public struct ProjectedEvent: Equatable, Sendable {
    public let seq: Int64
    public let ts: String
    public let type: String
    public let turn: String?
    public let originSeq: Int64?
    public let source: String?
    public let payload: JSONValue

    public init(
        seq: Int64, ts: String, type: String,
        turn: String? = nil, originSeq: Int64? = nil, source: String? = nil,
        payload: JSONValue
    ) {
        self.seq = seq
        self.ts = ts
        self.type = type
        self.turn = turn
        self.originSeq = originSeq
        self.source = source
        self.payload = payload
    }

    /// 转回账本事件（复用按 `[LedgerEvent]` 写的纯函数）；类型 / 来源不可识别返回 nil。
    public func ledgerEvent() -> LedgerEvent? {
        guard let type = EventType(rawValue: type),
              let source = EventSource(rawValue: source ?? EventSource.system.rawValue)
        else { return nil }
        return LedgerEvent(
            seq: seq, ts: ts, turn: turn, type: type, source: source,
            originSeq: originSeq, payload: payload
        )
    }
}

/// SQLite 投影：**可以随时丢掉重建的派生数据**（真相在 JSONL 账本）。
///
/// P1 只折 `events`（账本镜像）、`messages`（对话读模型）、`meta`（schema_version / last_seq / rebuilt_at）；
/// 其余七张表建空。P3 折 `approvals` / `pointers` / `meta.image` / `meta.workspace`。
/// 所有写操作在一个事务里：`apply` 只吃事件、不读别的状态（技术方案① §04/§05）。
public final class Projector: @unchecked Sendable {
    let box: SQLiteBox
    public let databaseURL: URL
    /// 打开时库里是否已经有 `meta.last_seq`（区分「库坏了缺 meta」与「全新库」）。
    public let hadLastSeqAtOpen: Bool
    private let lock = NSRecursiveLock()

    public init(databaseURL: URL) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        self.databaseURL = databaseURL
        let box = try SQLiteBox(path: databaseURL.path)
        self.box = box
        let previous = try? box.scalar("SELECT value FROM meta WHERE key = 'last_seq';").stringValue
        self.hadLastSeqAtOpen = previous != nil
        try Schema.migrate(box)
        lock.lock()
        defer { lock.unlock() }
        try box.execute(Schema.jdIndexDDL)
        try box.run("INSERT OR IGNORE INTO meta(key, value) VALUES('schema_version', ?);",
                    [.text(String(Schema.currentVersion))])
        try box.run("INSERT OR IGNORE INTO meta(key, value) VALUES('last_seq', '0');")
    }

    deinit {
        box.close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        box.close()
    }

    // MARK: - 写

    /// 增量折一条事件：一个事务里写 events（+ messages）并推进 `meta.last_seq`。
    public func apply(_ event: LedgerEvent) throws {
        try apply([event])
    }

    /// 增量折一批事件（同一批 = 一个事务）。
    public func apply(_ events: [LedgerEvent]) throws {
        guard !events.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        try box.transaction {
            var last = try lastSeqLocked() ?? 0
            for event in events {
                try upsert(event)
                if event.seq > last { last = event.seq }
            }
            try setMetaLocked("last_seq", String(last))
        }
    }

    /// 整库重放：清空九张表 + FTS，按 seq 顺序逐条折叠，写 `last_seq` 与 `rebuilt_at`。
    public func rebuild(from events: [LedgerEvent], clock: Clock = SystemClock()) throws {
        lock.lock()
        defer { lock.unlock() }
        let sorted = events.sorted { $0.seq < $1.seq }
        try box.transaction {
            for table in Schema.baseTables {
                try box.run("DELETE FROM \(table);")
            }
            try box.run("DELETE FROM recall_fts;")
            // 先落 schema_version / last_seq 占位，保证 meta 行序与增量 apply 一致
            try setMetaLocked("schema_version", String(Schema.currentVersion))
            try setMetaLocked("last_seq", "0")
            for event in sorted {
                try upsert(event)
            }
            try setMetaLocked("last_seq", String(sorted.last?.seq ?? 0))
            try setMetaLocked("rebuilt_at", Timestamp.string(from: clock.now()))
        }
    }

    // MARK: - 读

    public func lastSeq() throws -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return try lastSeqLocked()
    }

    public func metaValue(_ key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return try box.scalar("SELECT value FROM meta WHERE key = ?;", [.text(key)]).stringValue
    }

    /// 关系初始答案（读 `meta.onboarding`；缺失 / 损坏 → nil）。
    public func onboardingAnswers() throws -> OnboardingAnswers? {
        lock.lock()
        defer { lock.unlock() }
        guard let text = try box.scalar(
            "SELECT value FROM meta WHERE key = 'onboarding';"
        ).stringValue else { return nil }
        return OnboardingAnswers.decode(canonicalJSON: text)
    }

    /// 最近一次漂移探针报告（读 `meta.drift`；缺失 / 损坏 → nil）。
    public func driftReport() throws -> DriftProbeReport? {
        lock.lock()
        defer { lock.unlock() }
        guard let text = try box.scalar(
            "SELECT value FROM meta WHERE key = 'drift';"
        ).stringValue else { return nil }
        return DriftProbeReport.decode(canonicalJSON: text)
    }

    // MARK: - P7.3 连接器 / 评估（meta.connectors / meta.eval）

    /// 连接器状态（读 `meta.connectors`；无则空字典）。
    public func connectorStates() throws -> [String: ConnectorState] {
        lock.lock()
        defer { lock.unlock() }
        return try connectorStatesLocked()
    }

    /// 最近一份记分卡（读 `meta.eval.scorecard`）。
    public func scorecard() throws -> Scorecard? {
        lock.lock()
        defer { lock.unlock() }
        guard let raw = try evalMetaLocked()["scorecard"],
              let text = try? LedgerCodec.encodePayloadText(raw)
        else { return nil }
        return Scorecard.decode(canonicalJSON: text)
    }

    /// 评估反馈（读 `meta.eval.feedback`，最近 200 条；`week` 非 nil 只取该周）。
    public func evalFeedback(week: String? = nil) throws -> [EvalFeedback] {
        lock.lock()
        defer { lock.unlock() }
        let list = (try evalMetaLocked()["feedback"]?.arrayValue ?? []).map { EvalFeedback(json: $0) }
        guard let week else { return list }
        return list.filter { $0.week == week }
    }

    /// 狗粮档位（读 `meta.eval.profile.stage`；缺失 / 非法 → `.steady`）。
    /// DEBUG `MANGOZ_DOGFOOD=w1|w2|w3|w4|steady`：启动覆盖（不写账，仅本次运行；手测 §9.7）。
    public func evalProfile() throws -> DogfoodProfile {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["MANGOZ_DOGFOOD"],
           let stage = DogfoodProfile(rawValue: raw) {
            return stage
        }
        #endif
        lock.lock()
        defer { lock.unlock() }
        let raw = try evalMetaLocked()["profile"]?.string("stage") ?? ""
        return DogfoodProfile(rawValue: raw) ?? .steady
    }

    /// 评估策略（读 `meta.eval.policy`；缺失 → `.empty`）。
    public func evalPolicy() throws -> EvalPolicy {
        lock.lock()
        defer { lock.unlock() }
        guard let raw = try evalMetaLocked()["policy"], let policy = EvalPolicy(json: raw) else {
            return .empty
        }
        return policy
    }

    /// 红线落账记录（读 `meta.eval.redlines`，最近 20 条，按写入顺序）。
    public func evalRedlines() throws -> [RedlineRecord] {
        lock.lock()
        defer { lock.unlock() }
        return (try evalMetaLocked()["redlines"]?.arrayValue ?? []).map { RedlineRecord(json: $0) }
    }

    /// 最近一条影子候选（读 `meta.eval.shadow`；仅展示用）。
    public func evalShadow() throws -> JSONValue? {
        lock.lock()
        defer { lock.unlock() }
        return try evalMetaLocked()["shadow"]
    }

    /// `meta.eval` 原始对象（只读、给 P7.5/7.7 读 profile 的 reason / changed_at 等附加字段）。
    public func evalMeta() throws -> JSONValue {
        lock.lock()
        defer { lock.unlock() }
        return .object(try evalMetaLocked())
    }

    // MARK: - P8 工作台（meta.work）

    /// 工作台状态（读 `meta.work`；缺失 / 损坏 → 空任务 + 默认配置）。
    public func workState() throws -> WorkState {
        lock.lock()
        defer { lock.unlock() }
        return try workStateLocked()
    }

    /// 单条任务（读 `meta.work.tasks`；找不到 nil）。
    public func workTask(id: String) throws -> WorkTask? {
        lock.lock()
        defer { lock.unlock() }
        return try workStateLocked().task(id: id)
    }

    private func workFoldLocked() throws -> WorkMetaFold {
        guard let text = try box.scalar(
            "SELECT value FROM meta WHERE key = 'work';"
        ).stringValue,
              let data = text.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return WorkMetaFold() }
        return WorkMetaFold(json: value)
    }

    private func workStateLocked() throws -> WorkState {
        try workFoldLocked().state
    }

    private func applyWorkMetaLocked(_ payload: SystemPayload, ts: String) throws {
        guard let key = payload.key, let value = payload.value else { return }
        var fold = try workFoldLocked()
        fold.apply(key: key, value: value, ts: ts)
        try setMetaLocked("work", try LedgerCodec.encodePayloadText(fold.meta))
    }

    private func connectorStatesLocked() throws -> [String: ConnectorState] {
        guard let text = try box.scalar(
            "SELECT value FROM meta WHERE key = 'connectors';"
        ).stringValue else { return [:] }
        return ConnectorStates.decodeStates(canonicalJSON: text)
    }

    private func evalMetaLocked() throws -> [String: JSONValue] {
        guard let text = try box.scalar(
            "SELECT value FROM meta WHERE key = 'eval';"
        ).stringValue,
              let data = text.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              let object = value.objectValue
        else { return [:] }
        return object
    }

    private func setEvalMetaLocked(_ meta: [String: JSONValue]) throws {
        let text = try LedgerCodec.encodePayloadText(.object(meta))
        try setMetaLocked("eval", text)
    }

    private func applyConnectorMetaLocked(_ payload: SystemPayload, ts: String) throws {
        guard let action = payload.key, let value = payload.value else { return }
        let connector = value.string("connector")
        guard !connector.isEmpty else { return }
        var states = try connectorStatesLocked()
        ConnectorStates.apply(action: action, connector: connector, value: value, ts: ts, to: &states)
        guard let text = ConnectorStates.encodeStates(states) else { return }
        try setMetaLocked("connectors", text)
    }

    private func applyEvalMetaLocked(_ payload: SystemPayload) throws {
        guard let key = payload.key, let value = payload.value else { return }
        var meta = try evalMetaLocked()
        switch key {
        case "scorecard":
            guard let text = try? LedgerCodec.encodePayloadText(value),
                  Scorecard.decode(canonicalJSON: text) != nil else { return }
            meta["scorecard"] = value
        case "profile":
            guard DogfoodProfile(rawValue: value.string("stage")) != nil else { return }
            meta["profile"] = value
        case "policy":
            guard case .object = value else { return }
            if value["reset"]?.boolValue == true {
                // P7.7：设置层「恢复默认」→ 整个 policy 清空
                meta["policy"] = EvalPolicy.empty.json
                break
            }
            guard let patch = EvalPolicy(json: value) else { return }
            let current = meta["policy"].flatMap { EvalPolicy(json: $0) } ?? .empty
            meta["policy"] = current.merged(with: patch).json
        case "feedback":
            let feedback = EvalFeedback(json: value)
            guard !feedback.week.isEmpty else { return }
            var list = meta["feedback"]?.arrayValue ?? []
            list.append(feedback.json)
            if list.count > 200 { list = Array(list.suffix(200)) }
            meta["feedback"] = .array(list)
        case "redline":
            let record = RedlineRecord(json: value)
            guard !record.id.isEmpty, !record.week.isEmpty else { return }
            var list = (meta["redlines"]?.arrayValue ?? []).map { RedlineRecord(json: $0) }
            list.removeAll { $0.week == record.week && $0.id == record.id }
            list.append(record)
            if list.count > 20 { list = Array(list.suffix(20)) }
            meta["redlines"] = .array(list.map(\.json))
        case "shadow":
            guard case .object = value else { return }
            meta["shadow"] = value
        default:
            break
        }
        try setEvalMetaLocked(meta)
    }

    /// 审批 / 问询卡（按 `requested_seq` 升序；UI / 测试只读它）。
    public func approvals() throws -> [ProjectedApproval] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, tool, call_seq, status, preview, expires_at, requested_seq, decided_seq, receipt_id
            FROM approvals ORDER BY requested_seq ASC, id ASC;
            """).compactMap(Self.parseApprovalRow)
    }

    /// 单张审批 / 问询卡（按 id；找不到 nil）。
    public func approval(id: String) throws -> ProjectedApproval? {
        lock.lock()
        defer { lock.unlock() }
        guard let row = try box.rows("""
            SELECT id, tool, call_seq, status, preview, expires_at, requested_seq, decided_seq, receipt_id
            FROM approvals WHERE id = ?;
            """, [.text(id)]).first else { return nil }
        return Self.parseApprovalRow(row)
    }

    private static func parseApprovalRow(_ row: [SQLValue]) -> ProjectedApproval? {
        guard let id = row[0].stringValue, let rawTool = row[1].stringValue,
              let callSeq = row[2].intValue, let status = row[3].stringValue,
              let previewText = row[4].stringValue, let expiresAt = row[5].stringValue,
              let requestedSeq = row[6].intValue else { return nil }
        let preview = Self.decodePreview(previewText)
        return ProjectedApproval(
            id: id, tool: ToolNames.canonical(rawTool), callSeq: callSeq, status: status, preview: preview,
            expiresAt: expiresAt, requestedSeq: requestedSeq,
            decidedSeq: row[7].intValue, receiptID: row[8].stringValue
        )
    }

    /// 指针表（按创建顺序）。
    public func pointers() throws -> [ProjectedPointer] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, ref, hash, at, created_seq, updated_seq
            FROM pointers ORDER BY created_seq ASC, id ASC;
            """).compactMap { row in
            guard let id = row[0].stringValue, let ref = row[1].stringValue,
                  let hash = row[2].stringValue, let at = row[3].stringValue,
                  let createdSeq = row[4].intValue, let updatedSeq = row[5].intValue else { return nil }
            return ProjectedPointer(
                id: id, ref: ref, hash: hash, at: at,
                createdSeq: createdSeq, updatedSeq: updatedSeq
            )
        }
    }

    public func pointer(id: String) throws -> ProjectedPointer? {
        lock.lock()
        defer { lock.unlock() }
        guard let row = try box.rows("""
            SELECT id, ref, hash, at, created_seq, updated_seq FROM pointers WHERE id = ?;
            """, [.text(id)]).first else { return nil }
        guard let id = row[0].stringValue, let ref = row[1].stringValue,
              let hash = row[2].stringValue, let at = row[3].stringValue,
              let createdSeq = row[4].intValue, let updatedSeq = row[5].intValue else { return nil }
        return ProjectedPointer(
            id: id, ref: ref, hash: hash, at: at, createdSeq: createdSeq, updatedSeq: updatedSeq
        )
    }

    private static func decodePreview(_ text: String) -> ApprovalPreview {
        guard let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return ApprovalPreview(title: "", lines: [], effect: "", note: "") }
        return ApprovalPreview(json: json)
    }

    /// 自定唤醒表全量（按 `due_at` 升序、同刻按 id）。
    public func wakes() throws -> [ProjectedWake] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, prospective_id, because, check_text, due_at, expire_at, on_ready,
                   max_fires, fires, base_interval, status, created_seq, fired_seq, result, updated_seq,
                   owner_kind, self_note_id
            FROM wakes ORDER BY due_at ASC, id ASC;
            """).compactMap(Self.parseWakeRow)
    }

    private static func parseWakeRow(_ row: [SQLValue]) -> ProjectedWake? {
        guard let id = row[0].stringValue, let prospectiveID = row[1].stringValue,
              let dueAt = row[4].stringValue, let onReady = row[6].stringValue,
              let status = row[10].stringValue, let createdSeq = row[11].intValue,
              let updatedSeq = row[14].intValue
        else { return nil }
        return ProjectedWake(
            id: id, prospectiveID: prospectiveID,
            because: row[2].stringValue ?? "", check: row[3].stringValue ?? "",
            dueAt: dueAt, expireAt: row[5].stringValue,
            onReady: onReady,
            maxFires: Int(row[7].intValue ?? Int64(WakeLimits.targetMaxFires)),
            fires: Int(row[8].intValue ?? 0),
            baseInterval: Int(row[9].intValue ?? Int64(WakeLimits.defaultWakeInterval)),
            status: status, createdSeq: createdSeq,
            firedSeq: row[12].intValue, result: row[13].stringValue,
            updatedSeq: updatedSeq,
            ownerKind: row[15].stringValue ?? "prospect", selfNoteID: row[16].stringValue
        )
    }

    /// 仍 `armed` 的自定唤醒（按 `due_at` 升序），供调度使用。
    public func armedWakes() throws -> [ProjectedWake] {
        try wakes().filter { $0.status == "armed" }
    }

    /// 某前瞻仍 `armed` 的自定唤醒（按 `due_at` 升序、同刻按 id；P5 §8.2：改期 / 收口取消与承诺卡「下次自醒」）。
    public func armedWakes(prospectiveID: String) throws -> [ProjectedWake] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, prospective_id, because, check_text, due_at, expire_at, on_ready,
                   max_fires, fires, base_interval, status, created_seq, fired_seq, result, updated_seq,
                   owner_kind, self_note_id
            FROM wakes WHERE prospective_id = ? AND status = 'armed'
            ORDER BY due_at ASC, id ASC;
            """, [.text(prospectiveID)]).compactMap(Self.parseWakeRow)
    }

    // MARK: - P11 自记读模型

    /// 自记表全量（按 `created_seq` 升序、id 升序）。
    public func selfNotes() throws -> [ProjectedSelfNote] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, kind, text, source_seqs, status, close_reason, expire_at,
                   created_seq, updated_seq
            FROM self_notes ORDER BY created_seq ASC, id ASC;
            """).compactMap(Self.parseSelfNoteRow)
    }

    /// 单条自记（任意状态；找不到 nil）。
    public func selfNote(id: String) throws -> ProjectedSelfNote? {
        lock.lock()
        defer { lock.unlock() }
        guard let row = try box.rows("""
            SELECT id, kind, text, source_seqs, status, close_reason, expire_at,
                   created_seq, updated_seq
            FROM self_notes WHERE id = ?;
            """, [.text(id)]).first else { return nil }
        return Self.parseSelfNoteRow(row)
    }

    /// open 且未过期（过期按 `expire_at` 判失效）；按过期时间近的优先（无 `expire_at` 排最后，同刻按 id）。
    public func openSelfNotes(now: Date) throws -> [ProjectedSelfNote] {
        try selfNotes()
            .filter { $0.isActive(now: now) }
            .sorted { lhs, rhs in
                let left = lhs.expireAt.flatMap(Timestamp.parse) ?? .distantFuture
                let right = rhs.expireAt.flatMap(Timestamp.parse) ?? .distantFuture
                if left != right { return left < right }
                return lhs.id < rhs.id
            }
    }

    private static func parseSelfNoteRow(_ row: [SQLValue]) -> ProjectedSelfNote? {
        guard let id = row[0].stringValue, let kind = row[1].stringValue,
              let text = row[2].stringValue, let sourceText = row[3].stringValue,
              let status = row[4].stringValue, let createdSeq = row[7].intValue,
              let updatedSeq = row[8].intValue
        else { return nil }
        let sourceSeqs = (try? JSONDecoder().decode([Int64].self, from: Data(sourceText.utf8))) ?? []
        return ProjectedSelfNote(
            id: id, kind: kind, text: text, sourceSeqs: sourceSeqs,
            status: status, closeReason: row[5].stringValue, expireAt: row[6].stringValue,
            createdSeq: createdSeq, updatedSeq: updatedSeq
        )
    }

    /// 承诺 / 前瞻表全量（按 `created_seq` 升序、id 升序；P5 §5.1 上层按状态分组排序）。
    public func prospects() throws -> [ProjectedProspect] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, kind, title, due_at, expire_at, status, remind_count,
                   source_seq, created_seq, closed_seq, updated_seq
            FROM prospects ORDER BY created_seq ASC, id ASC;
            """).compactMap { row in
            guard let id = row[0].stringValue, let kind = row[1].stringValue,
                  let title = row[2].stringValue, let status = row[5].stringValue,
                  let remindCount = row[6].intValue, let sourceSeq = row[7].intValue,
                  let createdSeq = row[8].intValue, let updatedSeq = row[10].intValue
            else { return nil }
            return ProjectedProspect(
                id: id, kind: kind, title: title,
                dueAt: row[3].stringValue, expireAt: row[4].stringValue,
                status: status, remindCount: Int(remindCount),
                sourceSeq: sourceSeq, createdSeq: createdSeq,
                closedSeq: row[9].intValue, updatedSeq: updatedSeq
            )
        }
    }

    /// 某人物（或 self）的 active 事实，按 `source_seq` 降序、`observed_at` 降序、`id` 升序（P5 §5.2）。
    public func facts(about: String) throws -> [ProjectedFact] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, about, topic, statement, origin, status, weight, source_seq,
                   observed_at, superseded_by, updated_seq
            FROM facts
            WHERE about = ? AND status = 'active'
            ORDER BY source_seq DESC, observed_at DESC, id ASC;
            """, [.text(about)]).compactMap(Self.parseFactRow)
    }

    /// 单条事实（任意状态）；找不到 nil（P5.3 纠正 / 降权前校验）。
    public func fact(id: String) throws -> ProjectedFact? {
        lock.lock()
        defer { lock.unlock() }
        guard let row = try box.rows("""
            SELECT id, about, topic, statement, origin, status, weight, source_seq,
                   observed_at, superseded_by, updated_seq
            FROM facts WHERE id = ?;
            """, [.text(id)]).first else { return nil }
        return Self.parseFactRow(row)
    }

    private static func parseFactRow(_ row: [SQLValue]) -> ProjectedFact? {
        guard let id = row[0].stringValue, let about = row[1].stringValue,
              let statement = row[3].stringValue, let origin = row[4].stringValue,
              let status = row[5].stringValue, let weight = row[6].doubleValue,
              let sourceSeq = row[7].intValue, let observedAt = row[8].stringValue,
              let updatedSeq = row[10].intValue
        else { return nil }
        return ProjectedFact(
            id: id, about: about, topic: row[2].stringValue,
            statement: statement, origin: origin, status: status, weight: weight,
            sourceSeq: sourceSeq, observedAt: observedAt,
            supersededBy: row[9].intValue, updatedSeq: updatedSeq
        )
    }

    /// 记忆目标是否存在（fact / episode / procedure 任一表；P5.3 失效 / 软删前校验）。
    public func memoryTargetExists(id: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        for table in ["facts", "episodes", "procedures"] {
            let count = try box.scalar("SELECT COUNT(*) FROM \(table) WHERE id = ?;", [.text(id)]).intValue ?? 0
            if count > 0 { return true }
        }
        return false
    }

    /// 人物表全量（按 `created_seq` 升序、id 升序；P5 §5.2）。
    public func people() throws -> [ProjectedPerson] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, name, rel, privacy, created_seq, updated_seq
            FROM people ORDER BY created_seq ASC, id ASC;
            """).compactMap { row in
            guard let id = row[0].stringValue, let name = row[1].stringValue,
                  let privacy = row[3].stringValue, let createdSeq = row[4].intValue,
                  let updatedSeq = row[5].intValue
            else { return nil }
            return ProjectedPerson(
                id: id, name: name, rel: row[2].stringValue, privacy: privacy,
                createdSeq: createdSeq, updatedSeq: updatedSeq
            )
        }
    }

    /// 情景表 active 行（按 `created_seq` 降序、`id` 升序；P5.8 §9.1）。
    public func episodes() throws -> [ProjectedEpisode] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, day, title, body, from_seq, to_seq, created_seq, status
            FROM episodes WHERE status = 'active'
            ORDER BY created_seq DESC, id ASC;
            """).compactMap { row in
            guard let id = row[0].stringValue, let day = row[1].stringValue,
                  let title = row[2].stringValue, let body = row[3].stringValue,
                  let fromSeq = row[4].intValue, let toSeq = row[5].intValue,
                  let createdSeq = row[6].intValue, let status = row[7].stringValue
            else { return nil }
            return ProjectedEpisode(
                id: id, day: day, title: title, body: body,
                fromSeq: fromSeq, toSeq: toSeq, createdSeq: createdSeq, status: status
            )
        }
    }

    /// 程序表 active 行（按 `updated_seq` 降序、`id` 升序；P5.8 §9.1）。
    public func procedures() throws -> [ProjectedProcedure] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, name, when_to_use, steps, source_seq, status, updated_seq
            FROM procedures WHERE status = 'active'
            ORDER BY updated_seq DESC, id ASC;
            """).compactMap { row in
            guard let id = row[0].stringValue, let name = row[1].stringValue,
                  let whenToUse = row[2].stringValue, let stepsText = row[3].stringValue,
                  let status = row[5].stringValue, let updatedSeq = row[6].intValue
            else { return nil }
            return ProjectedProcedure(
                id: id, name: name, whenToUse: whenToUse, stepsText: stepsText,
                sourceSeq: row[4].intValue, status: status, updatedSeq: updatedSeq
            )
        }
    }

    /// 成长提案表全量（按 `created_seq ASC`、`id ASC`；P6.2 读模型输入）。
    public func growthProposals() throws -> [ProjectedGrowthProposal] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows("""
            SELECT id, tool, args, evidence, status, created_seq, decided_seq
            FROM growth_proposals ORDER BY created_seq ASC, id ASC;
            """).compactMap(Self.parseGrowthProposalRow)
    }

    /// 单条成长提案（按 id；找不到 nil）。
    public func growthProposal(id: String) throws -> ProjectedGrowthProposal? {
        lock.lock()
        defer { lock.unlock() }
        guard let row = try box.rows("""
            SELECT id, tool, args, evidence, status, created_seq, decided_seq
            FROM growth_proposals WHERE id = ?;
            """, [.text(id)]).first else { return nil }
        return Self.parseGrowthProposalRow(row)
    }

    private static func parseGrowthProposalRow(_ row: [SQLValue]) -> ProjectedGrowthProposal? {
        guard let id = row[0].stringValue, let rawTool = row[1].stringValue,
              let argsText = row[2].stringValue, let evidenceText = row[3].stringValue,
              let status = row[4].stringValue, let createdSeq = row[5].intValue
        else { return nil }
        let decoder = JSONDecoder()
        let args = (try? decoder.decode(JSONValue.self, from: Data(argsText.utf8))) ?? .object([:])
        let evidence = (try? decoder.decode([Int64].self, from: Data(evidenceText.utf8))) ?? []
        return ProjectedGrowthProposal(
            id: id, tool: ToolNames.canonical(rawTool), args: args, evidence: evidence, status: status,
            createdSeq: createdSeq, decidedSeq: row[6].intValue
        )
    }

    private static let eventColumns = "seq, ts, type, turn, origin_seq, source, payload"

    private static func parseEventRow(_ row: [SQLValue], decoder: JSONDecoder) -> ProjectedEvent? {
        guard let seq = row[0].intValue, let ts = row[1].stringValue,
              let type = row[2].stringValue
        else { return nil }
        let payloadText = row[6].stringValue ?? ""
        let payload = (try? decoder.decode(JSONValue.self, from: Data(payloadText.utf8))) ?? .null
        return ProjectedEvent(
            seq: seq, ts: ts, type: type, turn: row[3].stringValue,
            originSeq: row[4].intValue, source: row[5].stringValue, payload: payload
        )
    }

    /// 事件表只读行（按 seq 升序；P5 卡片拿回执时间 / 放弃备注，不重读账本）。
    public func events() throws -> [ProjectedEvent] {
        lock.lock()
        defer { lock.unlock() }
        let decoder = JSONDecoder()
        return try box.rows(
            "SELECT \(Self.eventColumns) FROM events ORDER BY seq ASC;"
        ).compactMap { Self.parseEventRow($0, decoder: decoder) }
    }

    /// 按 seq 集合取投影事件（只读所需行，避免整表 JSON 解码）。
    public func events(seqs: [Int64]) throws -> [Int64: ProjectedEvent] {
        let unique = Array(Set(seqs))
        guard !unique.isEmpty else { return [:] }
        lock.lock()
        defer { lock.unlock() }
        let placeholders = Array(repeating: "?", count: unique.count).joined(separator: ",")
        let bindings: [SQLValue] = unique.map { .int($0) }
        var out: [Int64: ProjectedEvent] = [:]
        let decoder = JSONDecoder()
        let rows = try box.rows(
            "SELECT \(Self.eventColumns) FROM events WHERE seq IN (\(placeholders));",
            bindings
        )
        for row in rows {
            if let event = Self.parseEventRow(row, decoder: decoder) {
                out[event.seq] = event
            }
        }
        return out
    }

    // MARK: - 事件表按类型 / 时间窗查询（P10.5 增量读）

    /// 按类型取事件（`seq > since`，可选 `limit`，按 seq 升序）；不扫整表解码。
    public func events(type: EventType, since seq: Int64 = 0, limit: Int? = nil) throws -> [ProjectedEvent] {
        try events(types: [type], since: seq, limit: limit)
    }

    /// 多类型版本（`type IN (...)`；`seq > since`，按 seq 升序）。
    public func events(
        types: [EventType], since seq: Int64 = 0, limit: Int? = nil
    ) throws -> [ProjectedEvent] {
        guard !types.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        var sql = "SELECT \(Self.eventColumns) FROM events WHERE seq > ?"
        var binds: [SQLValue] = [.int(seq)]
        if types.count == 1 {
            sql += " AND type = ?"
            binds.append(.text(types[0].rawValue))
        } else {
            sql += " AND type IN (\(Array(repeating: "?", count: types.count).joined(separator: ",")))"
            binds.append(contentsOf: types.map { .text($0.rawValue) })
        }
        sql += " ORDER BY seq ASC"
        if let limit {
            sql += " LIMIT ?"
            binds.append(.int(Int64(max(0, limit))))
        }
        sql += ";"
        let decoder = JSONDecoder()
        return try box.rows(sql, binds).compactMap { Self.parseEventRow($0, decoder: decoder) }
    }

    /// 某类型里 `origin_seq` 匹配的事件（按 seq 升序；审批回放的唤醒 schedule 等）。
    public func events(type: EventType, originSeq: Int64) throws -> [ProjectedEvent] {
        lock.lock()
        defer { lock.unlock() }
        let decoder = JSONDecoder()
        return try box.rows(
            "SELECT \(Self.eventColumns) FROM events WHERE type = ? AND origin_seq = ? ORDER BY seq ASC;",
            [.text(type.rawValue), .int(originSeq)]
        ).compactMap { Self.parseEventRow($0, decoder: decoder) }
    }

    /// 某类型最新一条（seq 倒序 LIMIT 1；可加 `turn` / `originSeq` 等值过滤）。
    public func lastEvent(
        type: EventType, turn: String? = nil, originSeq: Int64? = nil
    ) throws -> ProjectedEvent? {
        lock.lock()
        defer { lock.unlock() }
        var sql = "SELECT \(Self.eventColumns) FROM events WHERE type = ?"
        var binds: [SQLValue] = [.text(type.rawValue)]
        if let turn {
            sql += " AND turn = ?"
            binds.append(.text(turn))
        }
        if let originSeq {
            sql += " AND origin_seq = ?"
            binds.append(.int(originSeq))
        }
        sql += " ORDER BY seq DESC LIMIT 1;"
        guard let row = try box.rows(sql, binds).first else { return nil }
        return Self.parseEventRow(row, decoder: JSONDecoder())
    }

    /// 某类型里最新一条满足 `predicate` 的事件（按 seq 倒序分块扫，命中即停）。
    public func lastEvent(
        type: EventType, where predicate: (ProjectedEvent) -> Bool
    ) throws -> ProjectedEvent? {
        lock.lock()
        defer { lock.unlock() }
        let decoder = JSONDecoder()
        var before = Int64.max
        let chunk = 256
        while true {
            let rows = try box.rows(
                "SELECT \(Self.eventColumns) FROM events WHERE type = ? AND seq < ? ORDER BY seq DESC LIMIT ?;",
                [.text(type.rawValue), .int(before), .int(Int64(chunk))]
            )
            guard !rows.isEmpty else { return nil }
            for row in rows {
                guard let event = Self.parseEventRow(row, decoder: decoder) else { continue }
                if predicate(event) { return event }
            }
            guard let lastSeq = rows.last?[0].intValue else { return nil }
            before = lastSeq
            if rows.count < chunk { return nil }
        }
    }

    // MARK: - 按 turn / 审批聚合的定点查询（2026-12-28 review：M2 / M3）

    /// 最近若干个不同 turn（按各自最大 seq 倒序，排除指定 turn；`idx_events_turn` 索引）。
    /// 等价于原 `historyContext` 全量倒扫取「最近 10 个 turn」。
    public func recentTurns(excluding turn: String, limit: Int = 10) throws -> [String] {
        guard limit > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return try box.rows(
            "SELECT turn FROM events WHERE turn IS NOT NULL AND turn <> ? GROUP BY turn ORDER BY MAX(seq) DESC LIMIT ?;",
            [.text(turn), .int(Int64(limit))]
        ).compactMap { $0[0].stringValue }
    }

    /// 指定 turn 集合的 `tool_result` 事件（按 seq 升序；可限定 `seq < beforeSeq`）。
    public func toolResults(turns: [String], beforeSeq: Int64? = nil) throws -> [ProjectedEvent] {
        let unique = Array(Set(turns))
        guard !unique.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let placeholders = Array(repeating: "?", count: unique.count).joined(separator: ",")
        var sql = "SELECT \(Self.eventColumns) FROM events WHERE type = ? AND turn IN (\(placeholders))"
        var binds: [SQLValue] = [.text(EventType.toolResult.rawValue)]
        binds.append(contentsOf: unique.map { .text($0) })
        if let beforeSeq {
            sql += " AND seq < ?"
            binds.append(.int(beforeSeq))
        }
        sql += " ORDER BY seq ASC;"
        let decoder = JSONDecoder()
        return try box.rows(sql, binds).compactMap { Self.parseEventRow($0, decoder: decoder) }
    }

    /// 每张审批卡最新一条 `approval` 事件的 ts（`id → ts`；等价于原「扫全部 approval 事件、后写覆盖」）。
    public func approvalLatestTimestamps() throws -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        let rows = try box.rows(
            """
            SELECT json_extract(payload, '$.id') AS id, ts FROM events
            WHERE type = ? AND seq IN (
                SELECT MAX(seq) FROM events WHERE type = ? GROUP BY json_extract(payload, '$.id')
            );
            """,
            [.text(EventType.approval.rawValue), .text(EventType.approval.rawValue)]
        )
        var out: [String: String] = [:]
        for row in rows {
            if let id = row[0].stringValue, let ts = row[1].stringValue { out[id] = ts }
        }
        return out
    }

    /// 提问卡事件（`approval` 且 `payload.tool == "ask"`，按 seq 升序；`question_ask` 去重只查这些）。
    public func askApprovalEvents() throws -> [ProjectedEvent] {
        lock.lock()
        defer { lock.unlock() }
        let decoder = JSONDecoder()
        return try box.rows(
            "SELECT \(Self.eventColumns) FROM events WHERE type = ? AND json_extract(payload, '$.tool') = ? ORDER BY seq ASC;",
            [.text(EventType.approval.rawValue), .text("ask")]
        ).compactMap { Self.parseEventRow($0, decoder: decoder) }
    }

    /// 时间窗 `[start, end)` 的 SQL 范围预筛边界（前后各放宽 1 秒，防解析舍入；精确语义仍用 `Timestamp.parse` 过滤）。
    private func windowPrefilter(lower: Date, upper: Date?) -> (low: String, high: String?) {
        let utc = TimeZone(secondsFromGMT: 0)!
        let low = Timestamp.string(from: lower.addingTimeInterval(-1), timeZone: utc)
        let high = upper.map { Timestamp.string(from: $0.addingTimeInterval(1), timeZone: utc) }
        return (low, high)
    }

    /// 时间窗口 `[start, end)` 内的投影事件（按 seq 升序，精确按 `Timestamp.parse` 过滤）。
    /// SQL 走 `julianday(ts)` 表达式索引范围预筛，与 seq 顺序 / 时钟回拨无关。
    public func events(
        from start: Date, to end: Date? = nil,
        types: [EventType]? = nil, excludingTypes: Set<EventType> = []
    ) throws -> [ProjectedEvent] {
        lock.lock()
        defer { lock.unlock() }
        let bounds = windowPrefilter(lower: start, upper: end)
        var sql = "SELECT \(Self.eventColumns) FROM events WHERE julianday(ts) >= julianday(?)"
        var binds: [SQLValue] = [.text(bounds.low)]
        if let high = bounds.high {
            sql += " AND julianday(ts) < julianday(?)"
            binds.append(.text(high))
        }
        if let types {
            guard !types.isEmpty else { return [] }
            if types.count == 1 {
                sql += " AND type = ?"
                binds.append(.text(types[0].rawValue))
            } else {
                sql += " AND type IN (\(Array(repeating: "?", count: types.count).joined(separator: ",")))"
                binds.append(contentsOf: types.map { .text($0.rawValue) })
            }
        }
        if !excludingTypes.isEmpty {
            let excluded = excludingTypes.map(\.rawValue).sorted()
            sql += " AND type NOT IN (\(Array(repeating: "?", count: excluded.count).joined(separator: ",")))"
            binds.append(contentsOf: excluded.map { .text($0) })
        }
        sql += " ORDER BY seq ASC;"
        let rows = try box.rows(sql, binds)
        let decoder = JSONDecoder()
        var out: [ProjectedEvent] = []
        for row in rows {
            guard let ts = row[1].stringValue, let date = Timestamp.parse(ts), date >= start,
                  end.map({ date < $0 }) ?? true
            else { continue }
            if let event = Self.parseEventRow(row, decoder: decoder) {
                out.append(event)
            }
        }
        return out
    }

    /// 时间窗口 `[start, end)` 内的事件 seq（只读 seq / ts / type，不解 payload）。
    public func eventSeqs(
        from start: Date, to end: Date? = nil, excludingTypes: Set<EventType> = []
    ) throws -> [Int64] {
        lock.lock()
        defer { lock.unlock() }
        let bounds = windowPrefilter(lower: start, upper: end)
        var sql = "SELECT seq, ts, type FROM events WHERE julianday(ts) >= julianday(?)"
        var binds: [SQLValue] = [.text(bounds.low)]
        if let high = bounds.high {
            sql += " AND julianday(ts) < julianday(?)"
            binds.append(.text(high))
        }
        if !excludingTypes.isEmpty {
            let excluded = excludingTypes.map(\.rawValue).sorted()
            sql += " AND type NOT IN (\(Array(repeating: "?", count: excluded.count).joined(separator: ",")))"
            binds.append(contentsOf: excluded.map { .text($0) })
        }
        sql += " ORDER BY seq ASC;"
        let rows = try box.rows(sql, binds)
        var out: [Int64] = []
        for row in rows {
            guard let seq = row[0].intValue, let ts = row[1].stringValue,
                  let date = Timestamp.parse(ts), date >= start,
                  end.map({ date < $0 }) ?? true
            else { continue }
            out.append(seq)
        }
        return out
    }

    /// 逐时间窗判断「是否存在（排除给定类型的）事件」；一次 SQL 扫描，C 层 `julianday` 按绝对时刻比较。
    /// 先按所有窗口的并集范围走 `julianday(ts)` 索引预筛，再逐窗算存在性（与 seq 顺序 / 时钟回拨无关）。
    public func windowsContainEvents(
        _ windows: [DateInterval], excludingTypes: Set<EventType> = []
    ) throws -> [Bool] {
        guard !windows.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let earliest = windows.map(\.start).min() ?? Date.distantPast
        let latest = windows.map(\.end).max() ?? earliest
        let bounds = windowPrefilter(lower: earliest, upper: latest)
        let utc = TimeZone(secondsFromGMT: 0)!
        var binds: [SQLValue] = []
        var boundColumns: [String] = []
        for (index, window) in windows.enumerated() {
            binds.append(.text(Timestamp.string(from: window.start, timeZone: utc)))
            binds.append(.text(Timestamp.string(from: window.end, timeZone: utc)))
            boundColumns.append("julianday(?) AS b\(index)")
            boundColumns.append("julianday(?) AS e\(index)")
        }
        let boundsCTE = "b AS MATERIALIZED (SELECT \(boundColumns.joined(separator: ", ")))"
        var eventsFilter = "WHERE julianday(ts) >= julianday(?) AND julianday(ts) < julianday(?)"
        binds.append(.text(bounds.low))
        binds.append(.text(bounds.high ?? bounds.low))
        if !excludingTypes.isEmpty {
            let types = excludingTypes.map(\.rawValue).sorted()
            eventsFilter += " AND type NOT IN (\(Array(repeating: "?", count: types.count).joined(separator: ",")))"
            binds.append(contentsOf: types.map { .text($0) })
        }
        let eventsCTE = "x AS MATERIALIZED (SELECT julianday(ts) AS j FROM events \(eventsFilter))"
        let selects = windows.indices.map { index in
            "MAX(CASE WHEN j >= b\(index) AND j < e\(index) THEN 1 ELSE 0 END)"
        }
        let sql = """
            WITH \(boundsCTE), \(eventsCTE)
            SELECT \(selects.joined(separator: ", ")) FROM x, b;
            """
        guard let row = try box.rows(sql, binds).first else { return Array(repeating: false, count: windows.count) }
        return windows.indices.map { index in
            index < row.count && (row[index].intValue ?? 0) != 0
        }
    }

    /// `messages` 全量，按 seq 升序（界面 / 上下文组装只读它，不读账本原文）。
    public func messages() throws -> [ProjectedMessage] {
        try queryMessages(
            "SELECT seq, turn, role, kind, text, ts, ctx_hash, blob FROM messages ORDER BY seq;", []
        )
    }

    /// 时间窗口 `[start, end)` 内的消息（按 seq 升序；走 messages(julianday(ts)) 索引预筛，不扫全表）。
    public func messages(from start: Date, to end: Date? = nil) throws -> [ProjectedMessage] {
        lock.lock()
        defer { lock.unlock() }
        let bounds = windowPrefilter(lower: start, upper: end)
        var sql = "SELECT seq, turn, role, kind, text, ts, ctx_hash, blob FROM messages WHERE julianday(ts) >= julianday(?)"
        var binds: [SQLValue] = [.text(bounds.low)]
        if let high = bounds.high {
            sql += " AND julianday(ts) < julianday(?)"
            binds.append(.text(high))
        }
        sql += " ORDER BY seq;"
        let rows = try box.rows(sql, binds)
        var out: [ProjectedMessage] = []
        for row in rows {
            guard let message = Self.parseMessageRow(row) else { continue }
            guard let date = Timestamp.parse(message.ts), date >= start,
                  end.map({ date < $0 }) ?? true
            else { continue }
            out.append(message)
        }
        return out
    }

    /// 增量取消息：`seq > 给定值`（按 seq 升序）。界面刷新只拉新落的消息，不重读全表。
    public func messages(after seq: Int64) throws -> [ProjectedMessage] {
        try queryMessages(
            "SELECT seq, turn, role, kind, text, ts, ctx_hash, blob FROM messages WHERE seq > ? ORDER BY seq;",
            [.int(seq)]
        )
    }

    /// 最近 `limit` 条消息（按 seq 升序）。长对话首屏 / 窗口化只取尾部。
    public func messagesTail(limit: Int) throws -> [ProjectedMessage] {
        let n = max(1, limit)
        return try queryMessages("""
            SELECT seq, turn, role, kind, text, ts, ctx_hash, blob FROM (
                SELECT seq, turn, role, kind, text, ts, ctx_hash, blob FROM messages
                ORDER BY seq DESC LIMIT ?
            ) ORDER BY seq ASC;
            """, [.int(Int64(n))])
    }

    /// 比 `seq` 更早的最近 `limit` 条消息（按 seq 升序）。「加载更早」分页用。
    public func messagesBefore(seq: Int64, limit: Int) throws -> [ProjectedMessage] {
        let n = max(1, limit)
        return try queryMessages("""
            SELECT seq, turn, role, kind, text, ts, ctx_hash, blob FROM (
                SELECT seq, turn, role, kind, text, ts, ctx_hash, blob FROM messages
                WHERE seq < ? ORDER BY seq DESC LIMIT ?
            ) ORDER BY seq ASC;
            """, [.int(seq), .int(Int64(n))])
    }

    /// 是否还有比 `seq` 更早的消息（判断「加载更早」按钮是否还在）。
    public func hasMessages(before seq: Int64) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return try box.scalar("SELECT 1 FROM messages WHERE seq < ? LIMIT 1;", [.int(seq)]).intValue != nil
    }

    private func queryMessages(_ sql: String, _ binds: [SQLValue]) throws -> [ProjectedMessage] {
        lock.lock()
        defer { lock.unlock() }
        return try box.rows(sql, binds).compactMap(Self.parseMessageRow)
    }

    private static func parseMessageRow(_ row: [SQLValue]) -> ProjectedMessage? {
        guard let seq = row[0].intValue, let role = row[2].stringValue else { return nil }
        return ProjectedMessage(
            seq: seq,
            turn: row[1].stringValue,
            role: role,
            kind: row[3].stringValue ?? "chat",
            text: row[4].stringValue ?? "",
            ts: row[5].stringValue ?? "",
            ctxHash: row[6].stringValue,
            blob: Self.parseBlob(row[7].stringValue)
        )
    }

    private static func parseBlob(_ text: String?) -> BlobRef? {
        guard let text, let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return BlobRef(json: json)
    }

    // MARK: - 内部

    private func lastSeqLocked() throws -> Int64? {
        try box.scalar("SELECT value FROM meta WHERE key = 'last_seq';").intValue
    }

    private func setMetaLocked(_ key: String, _ value: String) throws {
        // ON CONFLICT DO UPDATE 保留原 rowid 顺序（Golden 逐表比对依赖行序）
        try box.run(
            "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
            [.text(key), .text(value)]
        )
    }

    private func upsert(_ event: LedgerEvent) throws {
        let payloadText = try LedgerCodec.encodePayloadText(event.payload)
        try box.run("""
            INSERT OR REPLACE INTO events(seq, ts, type, turn, source, origin_seq, payload)
            VALUES(?, ?, ?, ?, ?, ?, ?);
            """, [
            .int(event.seq),
            .text(event.ts),
            .text(event.type.rawValue),
            event.turn.map { .text($0) } ?? .null,
            .text(event.source.rawValue),
            event.originSeq.map { .int($0) } ?? .null,
            .text(payloadText),
        ])

        switch event.type {
        case .userMessage:
            let payload = UserMessagePayload(json: event.payload)
            try upsertMessage(
                seq: event.seq, turn: event.turn, role: "user", kind: "chat",
                text: payload.text, ts: event.ts, ctxHash: nil, blob: payload.blob
            )
            try replaceFTS(
                kind: "message", refID: String(event.seq), seq: event.seq, ts: event.ts,
                toks: Bigram.index(payload.text)
            )
        case .assistantMessage:
            let payload = AssistantMessagePayload(json: event.payload)
            try upsertMessage(
                seq: event.seq, turn: event.turn, role: "assistant", kind: payload.kind,
                text: payload.text, ts: event.ts,
                ctxHash: payload.ctxHash.isEmpty ? nil : payload.ctxHash
            )
            try replaceFTS(
                kind: "message", refID: String(event.seq), seq: event.seq, ts: event.ts,
                toks: Bigram.index(payload.text)
            )
        case .episode:
            let payload = EpisodePayload(json: event.payload)
            try box.run("""
                INSERT OR REPLACE INTO episodes(id, day, title, body, from_seq, to_seq, created_seq, status)
                VALUES(?, ?, ?, ?, ?, ?, ?, 'active');
                """, [
                .text(payload.id), .text(payload.day), .text(payload.title), .text(payload.body),
                .int(payload.fromSeq), .int(payload.toSeq), .int(event.seq),
            ])
            try replaceFTS(
                kind: "episode", refID: payload.id, seq: event.seq, ts: event.ts,
                toks: Bigram.index(payload.title + "\n" + payload.body)
            )
        case .correction:
            try applyCorrection(event)
        case .growth:
            try applyGrowth(event)
        case .prospect:
            try applyProspect(event)
        case .wake:
            try applyWake(event)
        case .selfNote:
            try applySelfNote(event)
        case .forget:
            try applyForget(event)
        case .system:
            // P2b/P3：配置事件折到 meta（models / image / power / workspace；非法值忽略）
            let payload = SystemPayload(json: event.payload)
            if payload.op == "config", let key = payload.key, let value = payload.value {
                switch key {
                case "models":
                    if let routes = ModelRoutes(json: value), routes.isValid {
                        try setMetaLocked("models", routes.canonicalText)
                    }
                case "image":
                    if let config = ImageQualityConfig(json: value) {
                        try setMetaLocked("image", config.canonicalText)
                    }
                case "power":
                    // 设置层「允许锁屏运行」三档（非法值忽略、保留旧 meta）
                    if let config = LockScreenRunConfig(json: value) {
                        try setMetaLocked("power", config.canonicalText)
                    }
                case "access":
                    // M 输入条「访问模式」（普通 / 允许完全访问；非法值忽略、保留旧 meta）
                    if let config = AccessConfig(json: value) {
                        try setMetaLocked("access", config.canonicalText)
                    }
                case "quota":
                    // 订阅额度查询套餐（Token Plan / M Plan；非法值忽略、保留旧 meta）
                    if let config = QuotaConfig(json: value) {
                        try setMetaLocked("quota", config.canonicalText)
                    }
                case "self":
                    // 设置层「自我设定」（性别 / 性格标签；非法值忽略、保留旧 meta）
                    if let config = SelfProfileConfig(json: value) {
                        try setMetaLocked("self", config.canonicalText)
                    }
                case "workspace":
                    if let config = WorkspaceConfig(json: value) {
                        try setMetaLocked("workspace", config.canonicalText)
                    }
                case "lookback":
                    // P5.3：叙事层偏好（非法值忽略、读回默认）
                    if let config = LookbackConfig(json: value) {
                        try setMetaLocked("lookback", config.canonicalText)
                    }
                case "usage":
                    // P10.1：每日 token 预算 / 当日降级标记（非法值忽略、保留旧 meta）
                    if let config = UsageConfig(json: value) {
                        try setMetaLocked("usage", config.canonicalText)
                    }
                default:
                    break
                }
            } else if payload.op == "onboarding", payload.key == "answers",
                      let value = payload.value, let answers = OnboardingAnswers(json: value) {
                // P6：关系初始答案（非法值忽略、保留旧 meta；最新一条覆盖）
                try setMetaLocked("onboarding", answers.canonicalJSON)
            } else if payload.op == "drift", payload.key == "probe",
                      let value = payload.value, let report = DriftProbeReport(json: value) {
                // P6：漂移探针周报（非法值忽略、保留旧 meta）
                try setMetaLocked("drift", report.canonicalJSON)
            } else if payload.op == "connector" {
                // P7.3：连接器状态（meta.connectors 按事件折叠）
                try applyConnectorMetaLocked(payload, ts: event.ts)
            } else if payload.op == "eval" {
                // P7.3：评估（meta.eval：scorecard / profile / policy / feedback / redline / shadow）
                try applyEvalMetaLocked(payload)
            } else if payload.op == "work" {
                // P8：工作台（meta.work：tasks / config / seen）
                try applyWorkMetaLocked(payload, ts: event.ts)
            }
        case .approval:
            try applyApproval(event)
        case .toolResult:
            try applyToolResult(event)
        default:
            break
        }
    }

    private func applyApproval(_ event: LedgerEvent) throws {
        let payload = ApprovalPayload(json: event.payload)
        guard !payload.id.isEmpty else { return }
        let previewText = try LedgerCodec.encodePayloadText(payload.preview.json)
        let existing = try box.scalar(
            "SELECT COUNT(*) FROM approvals WHERE id = ?;", [.text(payload.id)]
        ).intValue ?? 0
        if payload.status == .requested || existing == 0 {
            let decided: SQLValue = payload.status == .requested ? .null : .int(event.seq)
            try box.run("""
                INSERT OR REPLACE INTO approvals(id, tool, call_seq, status, preview, expires_at, requested_seq, decided_seq, receipt_id)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?);
                """, [
                .text(payload.id), .text(payload.tool), .int(payload.callSeq),
                .text(payload.status.rawValue), .text(previewText), .text(payload.expiresAt),
                .int(event.seq), decided, payload.receiptID.map { .text($0) } ?? .null,
            ])
        } else {
            try box.run("""
                UPDATE approvals
                SET status = ?, decided_seq = ?, receipt_id = COALESCE(?, receipt_id),
                    preview = ?, expires_at = ?
                WHERE id = ?;
                """, [
                .text(payload.status.rawValue), .int(event.seq),
                payload.receiptID.map { .text($0) } ?? .null,
                .text(previewText), .text(payload.expiresAt), .text(payload.id),
            ])
        }
    }

    private func applyToolResult(_ event: LedgerEvent) throws {
        let payload = ToolResultPayload(json: event.payload)
        if let approvalID = payload.approval, !approvalID.isEmpty,
           let receiptID = payload.receiptID, !receiptID.isEmpty {
            try box.run(
                "UPDATE approvals SET receipt_id = ? WHERE id = ?;",
                [.text(receiptID), .text(approvalID)]
            )
        }
        guard payload.status == .ok else { return }
        if let pointer = payload.pointer {
            try upsertPointer(pointer, seq: event.seq)
        }
        // P7.4：连接器读的 `meta.pointers`（每条带 id/ref/hash/at）也入 `pointers` 表
        if let pointers = payload.meta?["pointers"]?.arrayValue {
            for pointer in pointers {
                try upsertPointer(pointer, seq: event.seq)
            }
        }
    }

    private func upsertPointer(_ pointer: JSONValue, seq: Int64) throws {
        guard let object = pointer.objectValue,
              let id = object["id"]?.stringValue, !id.isEmpty,
              let ref = object["ref"]?.stringValue,
              let hash = object["hash"]?.stringValue,
              let at = object["at"]?.stringValue
        else { return }
        let existing = try box.scalar(
            "SELECT created_seq FROM pointers WHERE id = ?;", [.text(id)]
        ).intValue
        try box.run("""
            INSERT INTO pointers(id, ref, hash, at, created_seq, updated_seq)
            VALUES(?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                ref = excluded.ref, hash = excluded.hash, at = excluded.at,
                updated_seq = excluded.updated_seq;
            """, [
            .text(id), .text(ref), .text(hash), .text(at),
            .int(existing ?? seq), .int(seq),
        ])
    }

    private func applyCorrection(_ event: LedgerEvent) throws {
        let payload = CorrectionPayload(json: event.payload)
        let newID = "f_\(event.seq)"
        let about = payload.about?.isEmpty == false ? payload.about! : "self"
        let origin = payload.origin?.isEmpty == false ? payload.origin! : "user_said"
        let weight = origin == "inference" ? 0.4 : 1.0
        if let target = payload.targetID, !target.isEmpty {
            try box.run(
                "UPDATE facts SET status='superseded', superseded_by=?, updated_seq=? WHERE id=?;",
                [.int(event.seq), .int(event.seq), .text(target)]
            )
        } else if let topic = payload.topic {
            try box.run(
                "UPDATE facts SET status='superseded', superseded_by=?, updated_seq=? WHERE about=? AND topic=? AND status='active';",
                [.int(event.seq), .int(event.seq), .text(about), .text(topic)]
            )
        } else {
            try box.run(
                "UPDATE facts SET status='superseded', superseded_by=?, updated_seq=? WHERE about=? AND topic IS NULL AND status='active';",
                [.int(event.seq), .int(event.seq), .text(about)]
            )
        }
        try insertFact(
            id: newID, about: about, topic: payload.topic, statement: payload.statement,
            origin: origin, weight: weight, sourceSeq: payload.sourceSeq,
            observedAt: event.ts, updatedSeq: event.seq
        )
        try replaceFTS(
            kind: about == "self" ? "fact" : "person_fact", refID: newID,
            seq: payload.sourceSeq, ts: event.ts, toks: Bigram.index(payload.statement)
        )
    }

    private func insertFact(
        id: String, about: String, topic: String?, statement: String,
        origin: String, weight: Double, sourceSeq: Int64,
        observedAt: String, updatedSeq: Int64
    ) throws {
        try box.run("""
            INSERT OR REPLACE INTO facts(id, about, topic, statement, origin, status, weight, source_seq, observed_at, superseded_by, updated_seq)
            VALUES(?, ?, ?, ?, ?, 'active', ?, ?, ?, NULL, ?);
            """, [
            .text(id), .text(about), topic.map { .text($0) } ?? .null, .text(statement),
            .text(origin), .real(weight), .int(sourceSeq), .text(observedAt), .int(updatedSeq),
        ])
    }

    private func applyGrowth(_ event: LedgerEvent) throws {
        let payload = GrowthPayload(json: event.payload)
        switch payload.op {
        case "propose":
            guard !payload.proposalID.isEmpty else { return }
            let argsText = try LedgerCodec.encodePayloadText(payload.args)
            let evidenceText = try LedgerCodec.encodePayloadText(.array(payload.evidence.map { .int($0) }))
            try box.run("""
                INSERT OR REPLACE INTO growth_proposals(id, tool, args, evidence, status, created_seq, decided_seq)
                VALUES(?, ?, ?, ?, 'proposed', ?, NULL);
                """, [
                .text(payload.proposalID), .text(payload.tool), .text(argsText),
                .text(evidenceText), .int(event.seq),
            ])
        case "apply":
            try box.run(
                "UPDATE growth_proposals SET status='accepted', decided_seq=? WHERE id=?;",
                [.int(event.seq), .text(payload.proposalID)]
            )
            try applyGrowthEffect(payload, event: event)
        case "reject":
            let status = payload.reason == "expired" ? "expired" : "rejected"
            try box.run(
                "UPDATE growth_proposals SET status=?, decided_seq=? WHERE id=?;",
                [.text(status), .int(event.seq), .text(payload.proposalID)]
            )
        default:
            break
        }
    }

    private func applyGrowthEffect(_ payload: GrowthPayload, event: LedgerEvent) throws {
        let args = payload.args
        let sourceSeq = payload.evidence.first
        switch payload.tool {
        case "user_model_propose", "style_note":
            let topic: String
            let statement: String
            if payload.tool == "user_model_propose" {
                topic = args.string("topic")
                statement = args.string("statement")
            } else {
                topic = args.string("trait")
                let note = args.string("note")
                statement = note.isEmpty ? topic : note
            }
            let id = "f_\(event.seq)"
            // P6：`user_model_propose` 的 args.origin == "inference" → 低权重推断事实；
            // 其余（style_note / user_said / 缺省 / 非法）沿用 P2 user_said 1.0。
            let isInference = payload.tool == "user_model_propose"
                && args["origin"]?.stringValue == "inference"
            try insertFact(
                id: id, about: "self", topic: topic.isEmpty ? nil : topic,
                statement: statement,
                origin: isInference ? "inference" : "user_said",
                weight: isInference ? 0.4 : 1.0,
                sourceSeq: sourceSeq ?? event.seq, observedAt: event.ts, updatedSeq: event.seq
            )
            try replaceFTS(
                kind: "fact", refID: id, seq: sourceSeq ?? event.seq, ts: event.ts,
                toks: Bigram.index(statement)
            )
        case "memory_merge":
            // 2026-12-30：合并 / 改写关于你的模型事实（ids 1–20）。旧事实 superseded + 摘旧 FTS；新事实 id = f_<apply seq>。
            let ids = (args["ids"]?.arrayValue ?? []).compactMap(\.stringValue)
            guard !ids.isEmpty else { return }
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let rows = try box.rows("""
                SELECT id, origin, weight FROM facts
                WHERE status = 'active' AND about = 'self' AND id IN (\(placeholders));
                """, ids.map { .text($0) })
            let active = rows.compactMap { row -> (id: String, origin: String, weight: Double)? in
                guard let id = row[0].stringValue, let origin = row[1].stringValue,
                      let weight = row[2].doubleValue else { return nil }
                return (id, origin, weight)
            }
            guard !active.isEmpty else { return }
            let anyUserSaid = active.contains { $0.origin == "user_said" }
            let maxWeight = active.map(\.weight).max() ?? 0.4
            let newID = "f_\(event.seq)"
            let topic = args.string("topic")
            let statement = args.string("statement")
            for old in active {
                try box.run(
                    "UPDATE facts SET status='superseded', superseded_by=?, updated_seq=? WHERE id=? AND status='active';",
                    [.int(event.seq), .int(event.seq), .text(old.id)]
                )
                try SQLiteRecallIndex.unindex(box: box, kind: "fact", refID: old.id)
            }
            try insertFact(
                id: newID, about: "self", topic: topic.isEmpty ? nil : topic, statement: statement,
                origin: anyUserSaid ? "user_said" : "inference",
                weight: anyUserSaid ? 1.0 : maxWeight,
                sourceSeq: sourceSeq ?? event.seq, observedAt: event.ts, updatedSeq: event.seq
            )
            try replaceFTS(
                kind: "fact", refID: newID, seq: sourceSeq ?? event.seq, ts: event.ts,
                toks: Bigram.index(statement)
            )
        case "procedural_learn":
            let id = "pr_\(event.seq)"
            let name = args.string("name")
            let when = args.string("when_to_use")
            let stepsText = try LedgerCodec.encodePayloadText(args["steps"] ?? .array([]))
            try box.run("""
                INSERT OR REPLACE INTO procedures(id, name, when_to_use, steps, source_seq, status, updated_seq)
                VALUES(?, ?, ?, ?, ?, 'active', ?);
                """, [
                .text(id), .text(name), .text(when), .text(stepsText),
                sourceSeq.map { .int($0) } ?? .null, .int(event.seq),
            ])
            try replaceFTS(
                kind: "procedure", refID: id, seq: sourceSeq ?? event.seq, ts: event.ts,
                toks: Bigram.index(name + "\n" + when)
            )
        case "procedural_edit":
            // 2026-12-29：用户改一条习惯（名称 / 何时用 / 步骤），只动 active 行；无 active 行忽略（不建孤儿 FTS）。
            let id = args.string("procedure_id")
            guard !id.isEmpty else { return }
            let activeCount = try box.scalar(
                "SELECT COUNT(*) FROM procedures WHERE id = ? AND status = 'active';",
                [.text(id)]
            ).intValue ?? 0
            guard activeCount > 0 else { return }
            let name = args.string("name")
            let when = args.string("when_to_use")
            let stepsText = try LedgerCodec.encodePayloadText(args["steps"] ?? .array([]))
            try box.run("""
                UPDATE procedures
                SET name = ?, when_to_use = ?, steps = ?, updated_seq = ?
                WHERE id = ? AND status = 'active';
                """, [
                .text(name), .text(when), .text(stepsText), .int(event.seq), .text(id),
            ])
            try replaceFTS(
                kind: "procedure", refID: id, seq: sourceSeq ?? event.seq, ts: event.ts,
                toks: Bigram.index(name + "\n" + when)
            )
        case "prospective_add":
            let id = "p_\(event.seq)"
            let rawKind = args.string("kind")
            let kind = rawKind.isEmpty ? "promise" : rawKind
            try box.run("""
                INSERT OR REPLACE INTO prospects(id, kind, title, due_at, expire_at, status, remind_count, source_seq, created_seq, closed_seq, updated_seq)
                VALUES(?, ?, ?, ?, ?, 'open', 0, ?, ?, NULL, ?);
                """, [
                .text(id), .text(kind), .text(args.string("title")),
                nonEmptyText(args.optionalString("due_at")),
                nonEmptyText(args.optionalString("expire_at")),
                .int(sourceSeq ?? event.seq), .int(event.seq), .int(event.seq),
            ])
        case "relationship_propose":
            let id = "p_\(event.seq)"
            let rawPrivacy = args.string("privacy")
            let privacy = rawPrivacy.isEmpty ? "normal" : rawPrivacy
            try box.run("""
                INSERT OR REPLACE INTO people(id, name, rel, privacy, created_seq, updated_seq)
                VALUES(?, ?, ?, ?, ?, ?);
                """, [
                .text(id), .text(args.string("name")), .text(args.string("rel")),
                .text(privacy), .int(event.seq), .int(event.seq),
            ])
        default:
            break
        }
    }

    private func applyProspect(_ event: LedgerEvent) throws {
        let payload = ProspectPayload(json: event.payload)
        switch payload.op {
        case "add":
            guard !payload.id.isEmpty else { return }
            let rawKind = payload.kind ?? ""
            let kind = rawKind.isEmpty ? "promise" : rawKind
            try box.run("""
                INSERT OR REPLACE INTO prospects(id, kind, title, due_at, expire_at, status, remind_count, source_seq, created_seq, closed_seq, updated_seq)
                VALUES(?, ?, ?, ?, ?, 'open', 0, ?, ?, NULL, ?);
                """, [
                .text(payload.id), .text(kind), .text(payload.title ?? ""),
                nonEmptyText(payload.dueAt), nonEmptyText(payload.expireAt),
                // P4：`wake_schedule` 新建前瞻用 `origin_seq` 绑 user_message.seq；旧行 nil 回落 event.seq
                .int(event.originSeq ?? event.seq), .int(event.seq), .int(event.seq),
            ])
        case "done", "dropped", "expire":
            guard !payload.id.isEmpty else { return }
            let status = payload.op == "expire" ? "expired" : payload.op
            try box.run(
                "UPDATE prospects SET status=?, closed_seq=?, updated_seq=? WHERE id=?;",
                [.text(status), .int(event.seq), .int(event.seq), .text(payload.id)]
            )
        case "remind":
            guard !payload.id.isEmpty else { return }
            try box.run(
                "UPDATE prospects SET remind_count = remind_count + 1, updated_seq=? WHERE id=?;",
                [.int(event.seq), .text(payload.id)]
            )
        case "reschedule":
            // P5.3：仅 open 行改 due_at（expire_at 给了才改），已关闭行 / 无行忽略（不出孤儿）
            guard !payload.id.isEmpty, let dueAt = payload.dueAt, !dueAt.isEmpty else { return }
            try box.run("""
                UPDATE prospects
                SET due_at = ?, expire_at = COALESCE(?, expire_at), updated_seq = ?
                WHERE id = ? AND status = 'open';
                """, [
                .text(dueAt), nonEmptyText(payload.expireAt), .int(event.seq), .text(payload.id),
            ])
        default:
            break
        }
    }

    private func applyWake(_ event: LedgerEvent) throws {
        let payload = WakePayload(json: event.payload)
        guard !payload.id.isEmpty else { return }
        switch payload.op {
        case "schedule":
            let onReady = (payload.onReady?.isEmpty == false) ? payload.onReady! : "speak"
            let ownerKind = (payload.ownerKind?.isEmpty == false) ? payload.ownerKind! : "prospect"
            try box.run("""
                INSERT OR REPLACE INTO wakes(
                    id, prospective_id, because, check_text, due_at, expire_at, on_ready,
                    max_fires, fires, base_interval, status, created_seq, fired_seq, result, updated_seq,
                    owner_kind, self_note_id
                ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, 0, ?, 'armed', ?, NULL, NULL, ?, ?, ?);
                """, [
                .text(payload.id), .text(payload.prospectiveID ?? ""),
                .text(payload.because ?? ""), .text(payload.check ?? ""),
                .text(payload.dueAt ?? ""), nonEmptyText(payload.expireAt),
                .text(onReady), .int(Int64(payload.maxFires ?? WakeLimits.targetMaxFires)),
                .int(Int64(payload.baseInterval ?? Int(WakeLimits.defaultWakeInterval))),
                .int(event.seq), .int(event.seq),
                .text(ownerKind), nonEmptyText(payload.selfNoteID),
            ])
        case "fire":
            try box.run("""
                UPDATE wakes SET fires = fires + 1, status = 'fired',
                    fired_seq = ?, updated_seq = ? WHERE id = ?;
                """, [.int(event.seq), .int(event.seq), .text(payload.id)])
        case "done", "expired", "cancel":
            let status = payload.op == "cancel" ? "cancelled" : payload.op
            try box.run("""
                UPDATE wakes SET status = ?, result = COALESCE(?, result), updated_seq = ?
                WHERE id = ?;
                """, [
                .text(status), payload.result.map { .text($0) } ?? .null,
                .int(event.seq), .text(payload.id),
            ])
        case "result":
            // 只对已 fired 行回填 result 并收口为 done；armed / expired / cancelled 行不动
            try box.run("""
                UPDATE wakes SET result = ?, status = 'done', updated_seq = ?
                WHERE id = ? AND status = 'fired';
                """, [
                payload.result.map { .text($0) } ?? .text(""),
                .int(event.seq), .text(payload.id),
            ])
        default:
            break
        }
    }

    /// P11：折 `self_note`（add 插入 / close 只改 open 行；已关闭行重复 close 幂等忽略）。
    private func applySelfNote(_ event: LedgerEvent) throws {
        let payload = SelfNotePayload(json: event.payload)
        guard !payload.id.isEmpty else { return }
        switch payload.op {
        case "add":
            let kind = payload.kind ?? ""
            guard SelfNoteKind(rawValue: kind) != nil else { return }
            let seqsText = try LedgerCodec.encodePayloadText(
                .array(payload.sourceSeqs.map { .int($0) })
            )
            try box.run("""
                INSERT OR REPLACE INTO self_notes(
                    id, kind, text, source_seqs, status, close_reason, expire_at,
                    created_seq, closed_seq, updated_seq
                ) VALUES(?, ?, ?, ?, 'open', NULL, ?, ?, NULL, ?);
                """, [
                .text(payload.id), .text(kind), .text(payload.text ?? ""),
                .text(seqsText), nonEmptyText(payload.expireAt),
                .int(event.seq), .int(event.seq),
            ])
        case "close":
            let reason = (payload.reason?.isEmpty == false) ? payload.reason! : "dropped"
            try box.run("""
                UPDATE self_notes
                SET status = 'closed', close_reason = ?, closed_seq = ?, updated_seq = ?
                WHERE id = ? AND status = 'open';
                """, [
                .text(reason), .int(event.seq), .int(event.seq), .text(payload.id),
            ])
        default:
            break
        }
    }

    private func applyForget(_ event: LedgerEvent) throws {
        let payload = ForgetPayload(json: event.payload)
        switch payload.op {
        case "demote":
            for id in payload.ids {
                try box.run(
                    "UPDATE facts SET weight=0.3, updated_seq=? WHERE id=?;",
                    [.int(event.seq), .text(id)]
                )
            }
        case "expire":
            for id in payload.ids {
                try box.run(
                    "UPDATE facts SET status='expired', updated_seq=? WHERE id=?;",
                    [.int(event.seq), .text(id)]
                )
                try box.run("UPDATE episodes SET status='expired' WHERE id=?;", [.text(id)])
                try box.run(
                    "UPDATE procedures SET status='expired', updated_seq=? WHERE id=?;",
                    [.int(event.seq), .text(id)]
                )
            }
        case "delete":
            for id in payload.ids {
                try box.run(
                    "UPDATE facts SET status='deleted', updated_seq=? WHERE id=?;",
                    [.int(event.seq), .text(id)]
                )
                try box.run("UPDATE episodes SET status='deleted' WHERE id=?;", [.text(id)])
                try box.run(
                    "UPDATE procedures SET status='deleted', updated_seq=? WHERE id=?;",
                    [.int(event.seq), .text(id)]
                )
                try box.run(
                    "DELETE FROM recall_fts WHERE ref_id = ? AND kind IN ('fact', 'person_fact', 'episode', 'procedure');",
                    [.text(id)]
                )
            }
        default:
            break
        }
    }

    private func nonEmptyText(_ value: String?) -> SQLValue {
        guard let value, !value.isEmpty else { return .null }
        return .text(value)
    }

    private func replaceFTS(kind: String, refID: String, seq: Int64, ts: String, toks: String) throws {
        try SQLiteRecallIndex.unindex(box: box, kind: kind, refID: refID)
        try box.run(
            "INSERT INTO recall_fts(toks, kind, ref_id, seq, ts) VALUES(?, ?, ?, ?, ?);",
            [.text(toks), .text(kind), .text(refID), .int(seq), .text(ts)]
        )
    }

    private func upsertMessage(
        seq: Int64, turn: String?, role: String, kind: String,
        text: String, ts: String, ctxHash: String?, blob: BlobRef? = nil
    ) throws {
        let blobText: SQLValue
        if let blob {
            blobText = .text(try LedgerCodec.encodePayloadText(blob.json))
        } else {
            blobText = .null
        }
        try box.run("""
            INSERT OR REPLACE INTO messages(seq, turn, role, kind, text, ts, ctx_hash, blob)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?);
            """, [
            .int(seq),
            turn.map { .text($0) } ?? .null,
            .text(role),
            .text(kind),
            .text(text),
            .text(ts),
            ctxHash.map { .text($0) } ?? .null,
            blobText,
        ])
    }

    // MARK: - 轻量标量查询（P10.5 热路径）

    /// 最新一条事件的时间（取最大解析时刻；只读 ts 列，不解 payload）。
    public func latestEventTimestamp() throws -> Date? {
        lock.lock()
        defer { lock.unlock() }
        guard let ts = try box.scalar(
            "SELECT ts FROM events WHERE julianday(ts) IS NOT NULL ORDER BY julianday(ts) DESC LIMIT 1;"
        ).stringValue else { return nil }
        return Timestamp.parse(ts)
    }

    /// 最新一条消息的时间（同上；只读 ts 列）。
    public func latestMessageTimestamp() throws -> Date? {
        lock.lock()
        defer { lock.unlock() }
        guard let ts = try box.scalar(
            "SELECT ts FROM messages WHERE julianday(ts) IS NOT NULL ORDER BY julianday(ts) DESC LIMIT 1;"
        ).stringValue else { return nil }
        return Timestamp.parse(ts)
    }

    /// 最近一条 `growth(freeze|unfreeze)` 的 op（没有返回 nil）。
    public func lastGrowthFreezeOp() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return try box.scalar("""
            SELECT json_extract(payload, '$.op') FROM events
            WHERE type = 'growth' AND json_extract(payload, '$.op') IN ('freeze', 'unfreeze')
            ORDER BY seq DESC LIMIT 1;
            """).stringValue
    }

    /// 某任务的最后一条 `system(op:"work", key:"task")` 事件 seq（找不到 nil）。
    public func lastWorkTaskEventSeq(taskID: String) throws -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return try box.scalar("""
            SELECT seq FROM events
            WHERE type = 'system'
              AND json_extract(payload, '$.op') = 'work'
              AND json_extract(payload, '$.key') = 'task'
              AND json_extract(payload, '$.value.task_id') = ?
            ORDER BY seq DESC LIMIT 1;
            """, [.text(taskID)]).intValue
    }

    /// 某张审批卡是否已有「非 pending」的 `tool_result`（`seq > since` 之后找；有 = 已执行 / 已取消）。
    public func hasToolResult(approvalID: String, after seq: Int64) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return try box.scalar("""
            SELECT 1 FROM events
            WHERE type = 'tool_result' AND seq > ?
              AND json_extract(payload, '$.approval') = ?
              AND json_extract(payload, '$.status') NOT IN ('pending_approval', 'pending_answer')
            LIMIT 1;
            """, [.int(seq), .text(approvalID)]).intValue != nil
    }

    // MARK: - 锁内访问（召回读 / 写共用同一连接与锁）

    func readLocked<T>(_ body: (SQLiteBox) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(box)
    }

    func writeLocked<T>(_ body: (SQLiteBox) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(box)
    }

    // MARK: - 测试支撑（@testable）

    /// 逐表整行快照（按 rowid 序），GoldenTests 用它逐表逐行比对。
    func tableDump() throws -> [String: [[SQLValue]]] {
        lock.lock()
        defer { lock.unlock() }
        var dump: [String: [[SQLValue]]] = [:]
        for table in Schema.allTables {
            dump[table] = try box.rows("SELECT * FROM \(table) ORDER BY rowid;")
        }
        return dump
    }
}
