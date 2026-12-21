import Foundation

/// 侧账一次醒来的去向（`ticks.jsonl` 的 `decision`）。
public enum TickDecision: String, Equatable, Sendable {
    case silent
    case open
    case deferred
    case acted
    case expired
    case nightly
}

/// 侧账一行（P4 §8.3）：只服务成本账与调试，不是事实来源；不含原文 / 隐私正文。
public struct TickRecord: Equatable, Sendable {
    /// ISO8601 本地时间戳（`Timestamp.string`）。
    public var ts: String
    /// 醒来的路径（七路里除 `user_message` 外的调度触发）。
    public var kind: WakePath
    /// 本地格点 `HH:mm`；到期 / 自定用应到时刻，开 / 关为 `"-"`。
    public var slot: String
    public var decision: TickDecision
    /// 门 / 原因短码（`gate.no_thing` / `gate.quiet` / `nightly.ok` …）。
    public var why: String
    /// 该次醒来耗时（毫秒）。
    public var ms: Int
    public var wakeID: String?
    /// 一旦该次醒来在主账落了后果，带主账 `seq` 便于两边对上；纯沉默为 nil。
    public var ledgerSeq: Int64?
    /// P7.3：影子模式（W2）醒来只记候选不写 assistant_message，侧账标 `shadow: true`。
    public var shadow: Bool?
    /// P7.3：影子候选的去向 `"open"` / `"silent"`（非影子为 nil）。
    public var would: String?

    public init(
        ts: String,
        kind: WakePath,
        slot: String,
        decision: TickDecision,
        why: String,
        ms: Int = 0,
        wakeID: String? = nil,
        ledgerSeq: Int64? = nil,
        shadow: Bool? = nil,
        would: String? = nil
    ) {
        self.ts = ts
        self.kind = kind
        self.slot = slot
        self.decision = decision
        self.why = why
        self.ms = ms
        self.wakeID = wakeID
        self.ledgerSeq = ledgerSeq
        self.shadow = shadow
        self.would = would
    }

    /// 宽松解码；`user_message` / 未知 kind / 未知 decision / 缺 ts 视为坏行（nil）。
    public init?(json: JSONValue) {
        let ts = json.string("ts")
        guard !ts.isEmpty,
              let kindRaw = json.optionalString("kind"),
              let kind = WakePath(rawValue: kindRaw),
              kind != .userMessage,
              let decisionRaw = json.optionalString("decision"),
              let decision = TickDecision(rawValue: decisionRaw)
        else { return nil }
        self.ts = ts
        self.kind = kind
        self.slot = json.string("slot", default: "-")
        self.decision = decision
        self.why = json.string("why")
        self.ms = json.int("ms")
        self.wakeID = json.optionalString("wake_id")
        self.ledgerSeq = json.optionalInt64("ledger_seq")
        self.shadow = json["shadow"]?.boolValue
        self.would = json.optionalString("would")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "ts": .string(ts),
            "kind": .string(kind.rawValue),
            "slot": .string(slot),
            "decision": .string(decision.rawValue),
            "why": .string(why),
            "ms": .int(Int64(ms)),
        ]
        if let wakeID {
            object["wake_id"] = .string(wakeID)
        }
        if let ledgerSeq {
            object["ledger_seq"] = .int(ledgerSeq)
        }
        if let shadow {
            object["shadow"] = .bool(shadow)
        }
        if let would {
            object["would"] = .string(would)
        }
        return .object(object)
    }

    public static func encodeLine(_ record: TickRecord) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record.json)
        return String(decoding: data, as: UTF8.self)
    }

    public static func decodeLine(_ line: String) -> TickRecord? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return TickRecord(json: json)
    }
}

/// 侧账 `ledger/ticks.jsonl`（P4 §8.3）：不 fsync、不重建、可丢；
/// 追加失败 / 磁盘错绝不抛给调用方；保留最近 7 个本地日，单文件 > 2 MB 裁最旧行。
public final class TickLedger: @unchecked Sendable {
    public static let retentionDays = 9
    public static let maxBytes = 2 * 1024 * 1024

    public let file: URL
    private let clock: Clock
    private let timeZone: TimeZone
    private let lock = NSLock()

    public init(root: URL, clock: Clock = SystemClock(), timeZone: TimeZone = .current) {
        self.file = AppPaths.ticksFile(root: root)
        self.clock = clock
        self.timeZone = timeZone
    }

    public init(file: URL, clock: Clock = SystemClock(), timeZone: TimeZone = .current) {
        self.file = file
        self.clock = clock
        self.timeZone = timeZone
    }

    /// 追加一次醒来记录（自动补 `ts` / `kind` 等），返回写入的记录；永不抛错。
    @discardableResult
    public func append(
        kind: WakePath,
        slot: String,
        decision: TickDecision,
        why: String,
        ms: Int = 0,
        wakeID: String? = nil,
        ledgerSeq: Int64? = nil,
        shadow: Bool? = nil,
        would: String? = nil
    ) -> TickRecord {
        let record = TickRecord(
            ts: Timestamp.string(from: clock.now(), timeZone: timeZone),
            kind: kind,
            slot: slot,
            decision: decision,
            why: why,
            ms: ms,
            wakeID: wakeID,
            ledgerSeq: ledgerSeq,
            shadow: shadow,
            would: would
        )
        append(record)
        return record
    }

    /// 追加一条已有记录（可指定 ts，测试 / 回放用）；永不抛错。
    public func append(_ record: TickRecord) {
        lock.lock()
        defer { lock.unlock() }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let line = try TickRecord.encodeLine(record) + "\n"
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: file.path) {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: file)
            }
        } catch {
            return
        }
        pruneLocked(now: clock.now())
    }

    /// 读回全部合法行（坏行跳过不崩；文件不存在返回空）。
    public func read() -> [TickRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: file), !data.isEmpty else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: "\n").compactMap { TickRecord.decodeLine(String($0)) }
    }

    /// 裁旧：丢弃超出 7 个本地日的行；单文件 > 2 MB 从最旧行开始丢到 <= 2 MB；坏行顺手清掉。
    public func prune(now: Date? = nil) {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(now: now ?? clock.now())
    }

    private func pruneLocked(now: Date) {
        guard let data = try? Data(contentsOf: file), !data.isEmpty else { return }
        let text = String(decoding: data, as: UTF8.self)
        let rawLines = text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let todayStart = calendar.startOfDay(for: now)

        var kept: [(line: String, bytes: Int)] = []
        for line in rawLines {
            guard let record = TickRecord.decodeLine(line),
                  let ts = Timestamp.parse(record.ts) else { continue }
            let dayStart = calendar.startOfDay(for: ts)
            let days = calendar.dateComponents([.day], from: dayStart, to: todayStart).day ?? 0
            if days > TickLedger.retentionDays - 1 { continue }
            kept.append((line, line.utf8.count + 1))
        }

        var total = kept.reduce(0) { $0 + $1.bytes }
        var start = 0
        while total > TickLedger.maxBytes, start < kept.count {
            total -= kept[start].bytes
            start += 1
        }
        let surviving = kept[start...]
        let out = surviving.isEmpty ? "" : surviving.map(\.line).joined(separator: "\n") + "\n"
        guard out != text else { return }
        try? out.data(using: .utf8)?.write(to: file, options: .atomic)
    }
}
