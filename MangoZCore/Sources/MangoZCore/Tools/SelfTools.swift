import Foundation
import MangoZKit
import CryptoKit

/// 读自己 4 项（`ledger.read` / `narrative.recall` / `narrative.project` / `pointer`）的执行体。
/// 只读账本 / 投影；`pointer pin` 是只追加（记出处 + 内容 hash，不存内容）。
enum SelfTools {
    // MARK: - ledger.read

    static func ledgerRead(args: JSONValue, reader: LedgerReader) throws -> ToolOutcome {
        let all = try reader.readAll()
        let from = args.optionalInt64("from_seq") ?? 1
        let to = args.optionalInt64("to_seq") ?? Int64.max
        let limit = min(max(args.optionalInt("limit") ?? 20, 1), 200)
        let filtered = all.filter { $0.seq >= from && $0.seq <= to }
        let shown = Array(filtered.prefix(limit))
        guard !shown.isEmpty else {
            return ToolOutcome(status: .ok, content: "这个区间没有事件", summary: "0 条事件")
        }
        let lines = shown.map { event -> String in
            let payloadText: String
            if let encoded = try? LedgerCodec.encodePayloadText(event.payload) {
                payloadText = String(encoded.prefix(800))
            } else {
                payloadText = "\(event.payload)"
            }
            let origin = event.originSeq.map { " origin=\($0)" } ?? ""
            return "#\(event.seq) [\(event.type.rawValue) · \(event.source.rawValue)] \(event.ts)\(origin) \(payloadText)"
        }
        let more = filtered.count > shown.count ? "（还有 \(filtered.count - shown.count) 条未显示）" : ""
        let first = shown.first?.seq ?? 0
        let last = shown.last?.seq ?? 0
        return ToolOutcome(
            status: .ok, content: lines.joined(separator: "\n"),
            summary: "读到 \(shown.count) 条事件（seq \(first)…\(last)）\(more)"
        )
    }

    // MARK: - narrative.recall

    static func narrativeRecall(
        args: JSONValue, projector: Projector, clock: Clock
    ) async throws -> ToolOutcome {
        let query = args.string("query")
        let limit = min(max(args.optionalInt("limit") ?? 8, 1), 20)
        let storage = SQLiteRecallIndex(projector: projector, clock: clock)
        let hits = try await RecallPlanner(storage: storage, clock: clock)
            .plan(query: query, limit: limit)
        guard !hits.isEmpty else {
            return ToolOutcome(status: .ok, content: "没有想起相关的事", summary: "0 条")
        }
        let lines = hits.map { hit -> String in
            let evidence = hit.evidence ? " · 证据" : ""
            return "- [seq \(hit.seq) · \(hit.kind.rawValue) · \(hit.origin.rawValue)\(evidence)] \(hit.quote)"
        }
        return ToolOutcome(
            status: .ok, content: lines.joined(separator: "\n"),
            summary: "想起 \(hits.count) 条"
        )
    }

    // MARK: - narrative.project

    static func narrativeProject(args: JSONValue, projector: Projector) throws -> ToolOutcome {
        let table = args.string("table")
        let query = args.string("query").trimmingCharacters(in: .whitespacesAndNewlines)
        let like = "%\(query)%"
        let lines: [String] = try projector.readLocked { box in
            var binds: [SQLValue] = []
            let filter: String
            if query.isEmpty {
                filter = ""
            } else {
                switch table {
                case "facts":
                    filter = " AND (statement LIKE ? OR COALESCE(topic, '') LIKE ?)"
                    binds = [.text(like), .text(like)]
                case "people":
                    filter = " AND (name LIKE ? OR COALESCE(rel, '') LIKE ?)"
                    binds = [.text(like), .text(like)]
                case "prospects":
                    filter = " AND title LIKE ?"
                    binds = [.text(like)]
                case "episodes":
                    filter = " AND (title LIKE ? OR body LIKE ?)"
                    binds = [.text(like), .text(like)]
                case "procedures":
                    filter = " AND (name LIKE ? OR COALESCE(when_to_use, '') LIKE ?)"
                    binds = [.text(like), .text(like)]
                default:
                    filter = ""
                }
            }
            switch table {
            case "facts":
                let sql = """
                    SELECT id, about, topic, statement, origin, weight, source_seq
                    FROM facts WHERE status = 'active'\(filter)
                    ORDER BY updated_seq DESC, id ASC LIMIT 100;
                    """
                return try box.rows(sql, binds).compactMap { row in
                    guard let id = row[0].stringValue, let statement = row[3].stringValue else { return nil }
                    let about = row[1].stringValue ?? "self"
                    let origin = row[4].stringValue ?? ""
                    let weight = row[5].doubleValue ?? 0
                    let sourceSeq = row[6].intValue ?? 0
                    var line = "[\(id) · about=\(about)"
                    if let topic = row[2].stringValue, !topic.isEmpty {
                        line += " · topic=\(topic)"
                    }
                    line += " · \(origin) · weight \(String(format: "%.2f", weight)) · seq \(sourceSeq)] \(statement)"
                    return line
                }
            case "people":
                let sql = """
                    SELECT id, name, rel, privacy FROM people WHERE 1 = 1\(filter)
                    ORDER BY created_seq ASC, id ASC LIMIT 100;
                    """
                return try box.rows(sql, binds).compactMap { row in
                    guard let id = row[0].stringValue, let name = row[1].stringValue else { return nil }
                    let rel = row[2].stringValue ?? ""
                    let privacy = row[3].stringValue ?? "normal"
                    return "[\(id)] \(name)\(rel.isEmpty ? "" : " · \(rel)") · privacy=\(privacy)"
                }
            case "prospects":
                let sql = """
                    SELECT id, kind, title, due_at, expire_at, status, source_seq
                    FROM prospects WHERE 1 = 1\(filter)
                    ORDER BY created_seq DESC, id ASC LIMIT 100;
                    """
                return try box.rows(sql, binds).compactMap { row in
                    guard let id = row[0].stringValue, let title = row[2].stringValue else { return nil }
                    let kind = row[1].stringValue ?? ""
                    let due = row[3].stringValue
                    let expire = row[4].stringValue
                    let status = row[5].stringValue ?? ""
                    let sourceSeq = row[6].intValue ?? 0
                    var line = "[\(id) · \(kind) · \(status) · seq \(sourceSeq)] \(title)"
                    if let due, !due.isEmpty { line += " · due \(due)" }
                    if let expire, !expire.isEmpty { line += " · expire \(expire)" }
                    return line
                }
            case "episodes":
                let sql = """
                    SELECT id, day, title, body, created_seq FROM episodes
                    WHERE status = 'active'\(filter)
                    ORDER BY created_seq DESC, id ASC LIMIT 100;
                    """
                return try box.rows(sql, binds).compactMap { row in
                    guard let id = row[0].stringValue, let day = row[1].stringValue,
                          let title = row[2].stringValue, let body = row[3].stringValue else { return nil }
                    let createdSeq = row[4].intValue ?? 0
                    let excerpt = ToolExecutor.snippet(body, limit: 200)
                    return "[\(id) · \(day) · seq \(createdSeq)] \(title)：\(excerpt)"
                }
            case "procedures":
                let sql = """
                    SELECT id, name, when_to_use, status FROM procedures
                    WHERE status = 'active'\(filter)
                    ORDER BY updated_seq DESC, id ASC LIMIT 100;
                    """
                return try box.rows(sql, binds).compactMap { row in
                    guard let id = row[0].stringValue, let name = row[1].stringValue else { return nil }
                    let when = row[2].stringValue ?? ""
                    let status = row[3].stringValue ?? ""
                    return "[\(id) · \(status)] \(name)\(when.isEmpty ? "" : "：\(when)")"
                }
            default:
                return []
            }
        }
        guard !lines.isEmpty else {
            return ToolOutcome(status: .ok, content: "没有记录", summary: "\(table)：0 条")
        }
        return ToolOutcome(
            status: .ok, content: lines.joined(separator: "\n"),
            summary: "\(table)：\(lines.count) 条"
        )
    }

    // MARK: - pointer（pin / verify）

    private enum PointerRefError: Error {
        case missing(String)
        case denied(String)
        case failed(String)
    }

    static func pointer(
        args: JSONValue,
        projector: Projector,
        gate: PathGate,
        clock: Clock,
        idGen: IDGen,
        key: String?,
        retry: RetryPolicy
    ) async throws -> ToolOutcome {
        let action = args.string("action")
        switch action {
        case "pin":
            guard let rawRef = args.optionalString("ref")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawRef.isEmpty else {
                return ToolOutcome(
                    status: .error, errorKind: .toolInvalidArgs,
                    message: "pin 需要 ref（文件路径或 http(s) URL）"
                )
            }
            do {
                let resolved = try await hashRef(rawRef, gate: gate, key: key, retry: retry)
                let id = idGen.entityID(prefix: "p_")
                let at = Timestamp.string(from: clock.now())
                let pointerJSON: JSONValue = .object([
                    "id": .string(id),
                    "ref": .string(resolved.ref),
                    "hash": .string(resolved.hash),
                    "at": .string(at),
                ])
                let content = "已记下指针 \(id) · \(resolved.ref) · sha256 \(resolved.hash.prefix(16))…\(resolved.note)"
                return ToolOutcome(
                    status: .ok, content: content, summary: "记下指针 \(id)",
                    pointer: pointerJSON
                )
            } catch let error as PointerRefError {
                switch error {
                case .missing(let message), .failed(let message):
                    return ToolOutcome(status: .error, errorKind: .toolFailed, message: message)
                case .denied(let message):
                    return ToolOutcome(status: .denied, message: message)
                }
            }

        case "verify":
            guard let id = args.optionalString("id")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty else {
                return ToolOutcome(
                    status: .error, errorKind: .toolInvalidArgs,
                    message: "verify 需要 id（p_…）"
                )
            }
            guard let stored = try projector.pointer(id: id) else {
                return ToolOutcome(
                    status: .ok,
                    content: Self.encode(.object([
                        "id": .string(id), "ok": .bool(false), "changed": .bool(true),
                        "reason": .string("missing"),
                    ])),
                    summary: "指针不在了"
                )
            }
            // P7.4：连接器指针（`ref = connector:<id>:<epoch>:<pointerID>`）按连接器状态与 epoch 校验
            if let cp = ConnectorPlan.storedConnectorPointer(
                id: stored.id, ref: stored.ref, hash: stored.hash
            ) {
                let state = try projector.connectorStates()[cp.connector]
                switch cp.verify(state: state, currentEtag: cp.etag) {
                case .ok:
                    let json: JSONValue = .object([
                        "id": .string(id),
                        "ok": .bool(true),
                        "changed": .bool(false),
                        "connector": .string(cp.connector),
                        "etag": .string(cp.etag),
                        "epoch": .int(Int64(cp.epoch)),
                        "at": .string(Timestamp.string(from: clock.now())),
                    ])
                    return ToolOutcome(
                        status: .ok, content: Self.encode(json), summary: "指针没变"
                    )
                case .stale:
                    let json: JSONValue = .object([
                        "id": .string(id),
                        "ok": .bool(false),
                        "changed": .bool(true),
                        "reason": .string("stale"),
                        "connector": .string(cp.connector),
                        "pinned_etag": .string(cp.etag),
                        "at": .string(Timestamp.string(from: clock.now())),
                    ])
                    return ToolOutcome(
                        status: .ok, content: Self.encode(json), summary: "内容变了，重读"
                    )
                case .revoked:
                    let json: JSONValue = .object([
                        "id": .string(id),
                        "ok": .bool(false),
                        "changed": .bool(true),
                        "reason": .string("revoked"),
                        "connector": .string(cp.connector),
                    ])
                    return ToolOutcome(
                        status: .ok, content: Self.encode(json), summary: "指针已作废"
                    )
                }
            }
            do {
                let current = try await hashRef(stored.ref, gate: gate, key: key, retry: retry)
                let unchanged = current.hash == stored.hash
                let json: JSONValue = .object([
                    "id": .string(id),
                    "ref": .string(stored.ref),
                    "ok": .bool(unchanged),
                    "changed": .bool(!unchanged),
                    "hash": .string(current.hash),
                    "pinned_hash": .string(stored.hash),
                    "at": .string(Timestamp.string(from: clock.now())),
                ])
                return ToolOutcome(
                    status: .ok, content: Self.encode(json),
                    summary: unchanged ? "指针没变" : "内容变了，重读"
                )
            } catch let error as PointerRefError {
                switch error {
                case .missing:
                    return ToolOutcome(
                        status: .ok,
                        content: Self.encode(.object([
                            "id": .string(id), "ok": .bool(false), "changed": .bool(true),
                            "reason": .string("missing"),
                        ])),
                        summary: "指针不在了"
                    )
                case .denied(let message), .failed(let message):
                    return ToolOutcome(status: .error, errorKind: .toolFailed, message: message)
                }
            }

        default:
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "action 只能是 pin 或 verify"
            )
        }
    }

    /// 算一个出处的内容 hash：文件走 PathGate（根内可读）读字节；http(s) 走 DeepSeek Fetch 读正文。
    private static func hashRef(
        _ rawRef: String,
        gate: PathGate,
        key: String?,
        retry: RetryPolicy
    ) async throws -> (ref: String, hash: String, note: String) {
        if rawRef.lowercased().hasPrefix("http://") || rawRef.lowercased().hasPrefix("https://") {
            let url: URL
            do {
                url = try UrlGuard.validate(rawRef)
            } catch let error as UrlGuardError {
                throw PointerRefError.denied(error.message)
            }
            guard let key else {
                throw PointerRefError.failed("没配 DeepSeek key，不能给网页记指针 / 核指针")
            }
            do {
                let page = try await FetchClient(key: key, policy: retry).fetch(rawRef)
                return (
                    url.absoluteString,
                    sha256Hex(Data(page.markdown.utf8)),
                    "（网页正文 \(page.markdown.count) 字）"
                )
            } catch let error as WebToolError {
                throw PointerRefError.failed(error.message)
            } catch {
                throw PointerRefError.failed("读网页失败：\(error.localizedDescription)")
            }
        }
        let lexical = gate.expand(rawRef)
        switch gate.check(rawRef, mode: .read) {
        case .denied(let denial):
            if case .notFound = denial {
                throw PointerRefError.missing(denial.message)
            }
            throw PointerRefError.denied(denial.message)
        case .needsApproval:
            throw PointerRefError.denied("`\(lexical.path)` 不在工作区里")
        case .inRoot(let real):
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: real.path, isDirectory: &isDir) else {
                throw PointerRefError.missing("找不到：\(lexical.path)")
            }
            if isDir.boolValue {
                throw PointerRefError.failed("`\(lexical.path)` 是目录，不能记指针")
            }
            let size = (try? real.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > gate.maxFileBytes {
                throw PointerRefError.failed("文件太大（\(size) 字节），记不了指针")
            }
            guard let data = try? Data(contentsOf: real) else {
                throw PointerRefError.failed("读不了：\(lexical.path)")
            }
            return (rawRef, sha256Hex(data), "")
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func encode(_ json: JSONValue) -> String {
        (try? LedgerCodec.encodePayloadText(json)) ?? "\(json)"
    }
}
