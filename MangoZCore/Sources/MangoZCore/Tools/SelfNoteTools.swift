import Foundation

/// 自记工具 `self_note` 的执行体（P11.1 §4.4）：add / close / list。
/// 只写她自己的账本（`self_note` 事件 → `self_notes` 投影），不碰工作区、不出确认卡。
enum SelfNoteTools {
    static let listLimit = 20

    static func perform(
        args: JSONValue,
        projector: Projector,
        writer: LedgerWriter,
        clock: Clock,
        idGen: IDGen,
        turn: String?
    ) async throws -> ToolOutcome {
        switch args.string("action") {
        case "add":
            return try await add(
                args: args, projector: projector, writer: writer,
                clock: clock, idGen: idGen, turn: turn
            )
        case "close":
            return try await close(
                args: args, projector: projector, writer: writer, clock: clock, turn: turn
            )
        case "list":
            return try list(args: args, projector: projector, clock: clock)
        default:
            return invalidArgs("action 只能是 add、close 或 list")
        }
    }

    // MARK: - add

    private static func add(
        args: JSONValue,
        projector: Projector,
        writer: LedgerWriter,
        clock: Clock,
        idGen: IDGen,
        turn: String?
    ) async throws -> ToolOutcome {
        let kindRaw = args.string("kind")
        guard let kind = SelfNoteKind(rawValue: kindRaw) else {
            return invalidArgs("self_note_kind_invalid：kind 只能是 say / followup / look")
        }
        let text = args.string("text").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return invalidArgs("self_note_text_empty：text 不能为空")
        }
        guard text.count <= WakeLimits.selfNoteTextMaxLength else {
            return invalidArgs(
                "self_note_text_too_long：text 最多 \(WakeLimits.selfNoteTextMaxLength) 字（当前 \(text.count) 字）"
            )
        }
        let sourceSeqs: [Int64]
        if args["source_seqs"] != nil {
            let given = args.int64Array("source_seqs")
            guard !given.isEmpty else {
                return invalidArgs("self_note_source_invalid：source_seqs 不能是空数组（不给就自动用本轮锚点）")
            }
            sourceSeqs = given
        } else {
            guard let anchor = try anchorSeq(projector: projector, turn: turn) else {
                return invalidArgs("self_note_source_invalid：本轮找不到可用的由头 seq，请显式给 source_seqs")
            }
            sourceSeqs = [anchor]
        }
        let existing = try projector.events(seqs: sourceSeqs)
        for seq in sourceSeqs {
            guard seq > 0, existing[seq] != nil else {
                return invalidArgs("self_note_source_invalid：出处 seq \(seq) 不在账本里")
            }
        }

        let now = clock.now()
        let openCount = try projector.openSelfNotes(now: now).count
        guard openCount < WakeLimits.selfNoteMaxOpen else {
            return invalidArgs(
                "self_note_limit_exceeded：同时留着的自记最多 \(WakeLimits.selfNoteMaxOpen) 条，先收起几条"
            )
        }
        let createdToday = try createdTodayCount(projector: projector, now: now)
        guard createdToday < WakeLimits.selfNoteDailyCreateLimit else {
            return invalidArgs(
                "self_note_limit_exceeded：今天最多新记 \(WakeLimits.selfNoteDailyCreateLimit) 条自记"
            )
        }

        let id = idGen.entityID(prefix: "sn_")
        let expire = now.addingTimeInterval(kind.defaultTTL)
        let expireAt = Timestamp.string(from: expire)
        let event = try await writer.appendSelfNote(
            op: "add", id: id, kind: kind.rawValue, text: text,
            sourceSeqs: sourceSeqs, expireAt: expireAt,
            source: .assistant, turn: turn
        )
        try projector.apply(event)
        let content = "self_note_ok · \(id) · \(kind.rawValue) · 过期 \(Timestamp.hhmm(from: expire))"
        return ToolOutcome(status: .ok, content: content, summary: "记下自记 \(id)（\(kind.rawValue)）")
    }

    // MARK: - close

    private static func close(
        args: JSONValue,
        projector: Projector,
        writer: LedgerWriter,
        clock: Clock,
        turn: String?
    ) async throws -> ToolOutcome {
        let id = args.string("id").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else {
            return invalidArgs("self_note_id_required：close 需要 id（sn_…）")
        }
        let rawReason = args.string("reason").trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = rawReason.isEmpty ? "dropped" : rawReason
        guard reason == "spoken" || reason == "dropped" else {
            return invalidArgs("self_note_reason_invalid：reason 只能是 spoken 或 dropped")
        }
        guard let existing = try projector.selfNote(id: id) else {
            return invalidArgs("self_note_not_found：没有这条自记 \(id)")
        }
        guard existing.status == "open" else {
            return ToolOutcome(
                status: .ok,
                content: "self_note_ok · \(id) · 已经收起（\(existing.closeReason ?? "closed")）",
                summary: "自记已收起"
            )
        }
        let event = try await writer.appendSelfNote(
            op: "close", id: id, reason: reason, source: .assistant, turn: turn
        )
        try projector.apply(event)
        return ToolOutcome(
            status: .ok,
            content: "self_note_ok · \(id) · 收起（\(reason)）",
            summary: "收起自记 \(id)"
        )
    }

    // MARK: - list

    private static func list(
        args: JSONValue,
        projector: Projector,
        clock: Clock
    ) throws -> ToolOutcome {
        let rawStatus = args.string("status").trimmingCharacters(in: .whitespacesAndNewlines)
        let status = rawStatus.isEmpty ? "open" : rawStatus
        let now = clock.now()
        let notes: [ProjectedSelfNote]
        switch status {
        case "open":
            notes = try projector.openSelfNotes(now: now)
        case "closed":
            notes = Array(try projector.selfNotes().filter { $0.status == "closed" }.reversed())
        case "all":
            let open = try projector.openSelfNotes(now: now)
            let closed = Array(try projector.selfNotes().filter { $0.status == "closed" }.reversed())
            notes = open + closed
        default:
            return invalidArgs("status 只能是 open、closed 或 all")
        }
        let shown = Array(notes.prefix(listLimit))
        guard !shown.isEmpty else {
            return ToolOutcome(status: .ok, content: "没有自记", summary: "自记：0 条")
        }
        let lines = shown.map { note -> String in
            let sources = note.sourceSeqs.map(String.init).joined(separator: ",")
            var tail = "出处 \(sources)"
            if note.status == "open" {
                if let expire = note.expireAt, let date = Timestamp.parse(expire) {
                    tail += " · 过期 \(Timestamp.hhmm(from: date))"
                }
            } else {
                tail += " · 已收起（\(note.closeReason ?? "closed")）"
            }
            return "- \(note.id) [\(note.kind)] \(note.text)（\(tail)）"
        }
        return ToolOutcome(
            status: .ok, content: lines.joined(separator: "\n"),
            summary: "自记：\(shown.count) 条"
        )
    }

    // MARK: - 内部

    /// 缺省由头：本轮最新 `user_message.seq`；醒来回合取本轮 `wake(fire).seq`；再退到最近一条用户消息。
    private static func anchorSeq(projector: Projector, turn: String?) throws -> Int64? {
        if let turn, !turn.isEmpty {
            if let event = try projector.lastEvent(type: .userMessage, turn: turn) {
                return event.seq
            }
            if let event = try projector.lastEvent(type: .wake, turn: turn) {
                return event.seq
            }
        }
        if let event = try projector.lastEvent(type: .userMessage) {
            return event.seq
        }
        return nil
    }

    /// 当日（本地日历日）`self_note(add)` 已新建条数。
    private static func createdTodayCount(projector: Projector, now: Date) throws -> Int {
        let calendar = Calendar.current
        let dayStart = calendar.startOfDay(for: now)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? now
        let today = try projector.events(from: dayStart, to: dayEnd, types: [.selfNote])
        return today.filter { SelfNotePayload(json: $0.payload).op == "add" }.count
    }

    private static func invalidArgs(_ message: String) -> ToolOutcome {
        ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: message)
    }
}
