import Foundation

/// 备忘录连接器适配器（AppleScript / osascript，系统自动化权限，无应用凭证）：
/// 读 `notes.search` / `notes.read`（只读 plaintext）；写 `notes.create`（幂等键埋 marker，写后读回校验）。
public final class NotesAdapter: ConnectorAdapter, @unchecked Sendable {
    public let connectorID = "notes"
    private let runner: any CommandRunning

    public init(runner: any CommandRunning = ProcessCommandRunner()) {
        self.runner = runner
    }

    public func connectProbe() async throws {
        _ = try await runScript(
            "tell application \"Notes\" to return (count of folders) as text"
        )
    }

    public func perform(
        tool: String, args: JSONValue, idempotencyKey: String?
    ) async throws -> ConnectorAdapterOutput {
        switch tool {
        case "notes.search":
            return try await search(args)
        case "notes.read":
            return try await read(args)
        case "notes.create":
            return try await create(args, idempotencyKey: idempotencyKey)
        default:
            throw ConnectorAdapterError.unsupported("备忘录没有这个动作：\(tool)")
        }
    }

    public func verifyAfterWrite(
        tool: String, args: JSONValue, output: ConnectorAdapterOutput
    ) async throws -> Bool {
        guard tool == "notes.create", let id = output.externalID, !id.isEmpty else { return true }
        let readOutput = try await read(.object(["id": .string(id)]))
        guard let first = ConnectorPlan.readItems(from: readOutput.content).first else { return false }
        let title = args.optionalString("title") ?? ""
        let body = first.string("body")
        return !title.isEmpty && body.contains(title)
    }

    // MARK: - 动作

    private func search(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let query = args.optionalString("query")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let limit = min(max(args.optionalInt("limit") ?? 20, 1), 50)
        let raw = try await runScript(
            Self.searchScript, args: [query, String(limit)]
        )
        var items: [JSONValue] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(
                separator: "\u{1F}", maxSplits: 3, omittingEmptySubsequences: false
            )
            guard parts.count == 4 else { continue }
            let id = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            let title = String(parts[1])
            let modified = String(parts[2])
            let preview = String(parts[3])
            var object: [String: JSONValue] = [
                "note_id": .string(id),
                "title": .string(title),
                "modified": .string(modified),
                "etag": .string(modified.isEmpty ? id : modified),
            ]
            if !preview.isEmpty { object["preview"] = .string(preview) }
            items.append(.object(object))
            if items.count >= limit { break }
        }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.array(items),
            summary: "搜了备忘录 · \(items.count) 条"
        )
    }

    private func read(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        guard let id = args.optionalString("id")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("读备忘录需要 id")
        }
        let raw: String
        do {
            raw = try await runScript(Self.readScript, args: [id])
        } catch let error as ConnectorAdapterError {
            let message = error.message
            if message.contains("-1728") || message.contains("Can’t get") || message.contains("Can't get") {
                throw ConnectorAdapterError.notFound("找不到这条备忘录：\(id)")
            }
            throw error
        }
        let parts = raw.split(
            separator: "\u{1F}", maxSplits: 2, omittingEmptySubsequences: false
        )
        guard parts.count == 3 else {
            throw ConnectorAdapterError.failed("备忘录返回格式不对")
        }
        let title = String(parts[0])
        let modified = String(parts[1])
        let body = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
        let item: JSONValue = .object([
            "note_id": .string(id),
            "title": .string(title),
            "modified": .string(modified),
            "body": .string(body),
            "etag": .string(modified.isEmpty ? id : modified),
        ])
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(item),
            summary: "读了备忘录：\(title)"
        )
    }

    private func create(
        _ args: JSONValue, idempotencyKey: String?
    ) async throws -> ConnectorAdapterOutput {
        guard let title = args.optionalString("title")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("新建备忘录需要 title")
        }
        let body = args.optionalString("body") ?? ""
        let folder = args.optionalString("folder")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let marker = idempotencyKey.map { "[mangoz:\($0)]" } ?? ""
        let html = Self.html(title: title, body: body, marker: marker)
        let raw: String
        do {
            raw = try await runScript(Self.createScript, args: [html, folder, marker])
        } catch let error as ConnectorAdapterError {
            let message = error.message
            if !folder.isEmpty, message.contains("-1728") || message.contains("Can’t get") || message.contains("Can't get") {
                throw ConnectorAdapterError.argsInvalid("找不到这个备忘录文件夹：\(folder)")
            }
            throw error
        }
        let parts = raw.split(
            separator: "\u{1F}", maxSplits: 3, omittingEmptySubsequences: false
        )
        guard parts.count >= 3 else {
            throw ConnectorAdapterError.failed("备忘录返回格式不对")
        }
        let status = String(parts[0])
        let id = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = String(parts[2])
        guard !id.isEmpty else {
            throw ConnectorAdapterError.failed("备忘录没返回 id")
        }
        let modified = parts.count >= 4 ? String(parts[3]) : ""
        if status == "existing" {
            return ConnectorAdapterOutput(
                content: ConnectorJSON.result(
                    externalID: id, etag: modified.isEmpty ? id : modified, verified: "readback"
                ),
                summary: "新建了备忘录（幂等命中）",
                externalID: id,
                etag: modified.isEmpty ? id : modified,
                verified: "readback",
                needsReadback: false
            )
        }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.result(
                externalID: id, etag: modified.isEmpty ? nil : modified, verified: "readback"
            ),
            summary: "新建了备忘录：\(name.isEmpty ? title : name)",
            externalID: id,
            etag: modified.isEmpty ? nil : modified,
            verified: nil,
            needsReadback: true
        )
    }

    private func runScript(_ script: String, args: [String] = []) async throws -> String {
        do {
            return try await AppleScriptCommand.run(
                script: script, args: args, app: "备忘录", runner: runner
            )
        } catch let error as ConnectorAdapterError {
            throw error
        } catch {
            throw ConnectorAdapterError.failed("备忘录脚本出错：\(error.localizedDescription)")
        }
    }

    // MARK: - 脚本与 HTML

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func html(title: String, body: String, marker: String) -> String {
        var parts = ["<div>\(escapeHTML(title))</div>"]
        let lines = body.components(separatedBy: "\n")
        for line in lines {
            parts.append(line.isEmpty ? "<div><br></div>" : "<div>\(escapeHTML(line))</div>")
        }
        if !marker.isEmpty {
            parts.append("<div>\(escapeHTML(marker))</div>")
        }
        return parts.joined()
    }

    static let searchScript = """
    on run argv
        set theQuery to ""
        set maxCount to 20
        if (count of argv) ≥ 1 then set theQuery to item 1 of argv
        if (count of argv) ≥ 2 then set maxCount to (item 2 of argv) as integer
        set sep to ASCII character 31
        tell application "Notes"
            set out to ""
            set seen to 0
            set scanned to 0
            repeat with n in notes
                if seen ≥ maxCount then exit repeat
                if scanned ≥ 500 then exit repeat
                set scanned to scanned + 1
                set nId to (id of n) as text
                set nName to (name of n) as text
                set nPlain to ""
                try
                    set nPlain to (plaintext of n) as text
                end try
                if theQuery is "" or nName contains theQuery or nPlain contains theQuery then
                    set nMod to (modification date of n) as text
                    set preview to my oneLine(nPlain, 160)
                    set out to out & nId & sep & my oneLine(nName, 120) & sep & nMod & sep & preview & linefeed
                    set seen to seen + 1
                end if
            end repeat
            return out
        end tell
    end run

    on oneLine(theText, maxLen)
        set t to theText
        set AppleScript's text item delimiters to {linefeed, return, tab}
        set parts to text items of t
        set AppleScript's text item delimiters to " "
        set t to parts as text
        set AppleScript's text item delimiters to ""
        if (length of t) > maxLen then set t to (text 1 thru maxLen of t) & "…"
        return t
    end oneLine
    """

    static let readScript = """
    on run argv
        set theId to item 1 of argv
        set sep to ASCII character 31
        tell application "Notes"
            set n to first note whose id is theId
            set nName to (name of n) as text
            set nMod to (modification date of n) as text
            set nPlain to ""
            try
                set nPlain to (plaintext of n) as text
            on error
                set nPlain to (body of n) as text
            end try
            return nName & sep & nMod & sep & nPlain
        end tell
    end run
    """

    static let createScript = """
    on run argv
        set theHTML to item 1 of argv
        set theFolder to item 2 of argv
        set marker to item 3 of argv
        set sep to ASCII character 31
        tell application "Notes"
            if marker is not "" then
                try
                    set existingNote to first note whose plaintext contains marker
                    return "existing" & sep & ((id of existingNote) as text) & sep & ((name of existingNote) as text) & sep & ((modification date of existingNote) as text)
                end try
            end if
            if theFolder is not "" then
                set targetFolder to first folder whose name is theFolder
            else
                set targetFolder to default folder of default account
            end if
            set newNote to make new note at targetFolder with properties {body: theHTML}
            return "created" & sep & ((id of newNote) as text) & sep & ((name of newNote) as text) & sep & ((modification date of newNote) as text)
        end tell
    end run
    """
}
