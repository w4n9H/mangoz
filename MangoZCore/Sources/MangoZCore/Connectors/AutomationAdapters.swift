import Foundation

/// 音乐连接器适配器（AppleScript，播放控制 / 查看正在播放 / 曲库搜歌与点歌）：
/// 读 `music.now_playing` / `music.search`；写 `music.play` / `music.playpause` / `music.next` /
/// `music.previous`（每次审批）。
public final class MusicAdapter: ConnectorAdapter, @unchecked Sendable {
    public let connectorID = "music"
    private let runner: any CommandRunning

    public init(runner: any CommandRunning = ProcessCommandRunner()) {
        self.runner = runner
    }

    public func connectProbe() async throws {
        _ = try await AppleScriptCommand.run(
            script: "tell application \"Music\" to return \"ok\"",
            app: "音乐", runner: runner
        )
    }

    public func perform(
        tool: String, args: JSONValue, idempotencyKey: String?
    ) async throws -> ConnectorAdapterOutput {
        switch tool {
        case "music.now_playing":
            return try await nowPlaying()
        case "music.search":
            return try await search(args)
        case "music.play":
            return try await playSong(args)
        case "music.playpause", "music.next", "music.previous":
            return try await control(tool)
        default:
            throw ConnectorAdapterError.unsupported("音乐没有这个动作：\(tool)")
        }
    }

    private func search(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let query = args.string("query").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("搜歌需要 query（歌名 / 歌手 / 专辑关键词）")
        }
        let limit = min(max(args.optionalInt("limit") ?? 5, 1), 10)
        let raw = try await AppleScriptCommand.run(
            script: Self.searchScript, args: [query, "\(limit)"], app: "音乐", runner: runner
        )
        var rows: [JSONValue] = []
        for row in raw.split(separator: "\u{1E}") {
            let parts = row.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard let title = parts.first, !title.isEmpty else { continue }
            rows.append(.object([
                "title": .string(title),
                "artist": .string(parts.count > 1 ? parts[1] : ""),
                "album": .string(parts.count > 2 ? parts[2] : ""),
            ]))
        }
        let summary = rows.isEmpty
            ? "曲库里没找到「\(query)」"
            : "曲库搜到 \(rows.count) 首「\(query)」"
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object(["songs": .array(rows)])),
            summary: summary
        )
    }

    private func playSong(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let query = args.string("query").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("点歌需要 query（歌名 / 关键词）")
        }
        let artist = args.string("artist").trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = try await AppleScriptCommand.run(
            script: Self.playScript,
            args: artist.isEmpty ? [query] : [query, artist],
            app: "音乐", runner: runner
        )
        if raw == "notfound" {
            throw ConnectorAdapterError.argsInvalid("曲库里找不到这首歌：\(query)")
        }
        let parts = raw.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        guard parts.first == "ok", parts.count >= 4 else {
            throw ConnectorAdapterError.failed("音乐返回格式不对")
        }
        let state = parts[1]
        let title = parts[2]
        let artistName = parts[3]
        let label = artistName.isEmpty ? title : "\(artistName) - \(title)"
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object([
                "action": .string("play"),
                "state": .string(state),
                "title": .string(title),
                "artist": .string(artistName),
                "verified": .string("applied"),
            ])),
            summary: "音乐：点歌播放（\(label)）",
            externalID: nil,
            etag: nil,
            verified: "applied",
            needsReadback: false
        )
    }

    private func nowPlaying() async throws -> ConnectorAdapterOutput {
        let raw = try await AppleScriptCommand.run(
            script: Self.nowPlayingScript, app: "音乐", runner: runner
        )
        let parts = raw.split(
            separator: "\u{1F}", maxSplits: 3, omittingEmptySubsequences: false
        )
        guard parts.count >= 4 else {
            throw ConnectorAdapterError.failed("音乐返回格式不对")
        }
        let state = String(parts[0])
        let title = String(parts[1])
        let artist = String(parts[2])
        let album = String(parts[3])
        let item: JSONValue = .object([
            "state": .string(state),
            "title": .string(title),
            "artist": .string(artist),
            "album": .string(album),
        ])
        let summary: String
        if state == "stopped" || title.isEmpty {
            summary = "音乐当前没在播放"
        } else {
            summary = "音乐\(Self.stateLabel(state))：\(artist.isEmpty ? title : "\(artist) - \(title)")"
        }
        return ConnectorAdapterOutput(content: ConnectorJSON.text(item), summary: summary)
    }

    private func control(_ tool: String) async throws -> ConnectorAdapterOutput {
        let script: String
        let action: String
        let titleText: String
        switch tool {
        case "music.playpause":
            script = Self.playPauseScript
            action = "playpause"
            titleText = "播放 / 暂停"
        case "music.next":
            script = Self.nextScript
            action = "next"
            titleText = "下一首"
        default:
            script = Self.previousScript
            action = "previous"
            titleText = "上一首"
        }
        let raw = try await AppleScriptCommand.run(
            script: script, app: "音乐", runner: runner
        )
        let parts = raw.split(separator: "\u{1F}", omittingEmptySubsequences: false)
        let state = parts.first.map(String.init) ?? ""
        let title = parts.count > 1 ? String(parts[1]) : ""
        let tick = title.isEmpty ? "" : "（\(title)）"
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object([
                "action": .string(action),
                "state": .string(state),
                "title": .string(title),
                "verified": .string("applied"),
            ])),
            summary: "音乐：\(titleText)\(tick)",
            externalID: nil,
            etag: nil,
            verified: "applied",
            needsReadback: false
        )
    }

    private static func stateLabel(_ state: String) -> String {
        switch state {
        case "playing": return "正在播放"
        case "paused": return "已暂停"
        default: return state
        }
    }

    static let nowPlayingScript = """
    on run argv
        set sep to ASCII character 31
        tell application "Music"
            set pstate to (player state as text)
            if pstate is "stopped" then return pstate & sep & "" & sep & "" & sep & ""
            set t to ""
            set a to ""
            set al to ""
            try
                set t to (name of current track) as text
                set a to (artist of current track) as text
                set al to (album of current track) as text
            end try
            return pstate & sep & t & sep & a & sep & al
        end tell
    end run
    """

    static let searchScript = """
    on run argv
        set sep to ASCII character 31
        set rowSep to ASCII character 30
        set q to item 1 of argv
        set lim to 5
        if (count of argv) >= 2 then set lim to (item 2 of argv) as integer
        set outText to ""
        tell application "Music"
            set hits to (tracks of library playlist 1 whose name contains q or artist contains q or album contains q)
            set n to 0
            repeat with t in hits
                if n >= lim then exit repeat
                set nm to ""
                set ar to ""
                set al to ""
                try
                    set nm to (name of t) as text
                    set ar to (artist of t) as text
                    set al to (album of t) as text
                end try
                set outText to outText & nm & sep & ar & sep & al & rowSep
                set n to n + 1
            end repeat
        end tell
        return outText
    end run
    """

    static let playScript = """
    on run argv
        set sep to ASCII character 31
        set q to item 1 of argv
        set ar to ""
        if (count of argv) >= 2 then set ar to item 2 of argv
        tell application "Music"
            if ar is not "" then
                set hits to (tracks of library playlist 1 whose (name contains q or artist contains q or album contains q) and artist contains ar)
            else
                set hits to (tracks of library playlist 1 whose name contains q or artist contains q or album contains q)
            end if
            if (count of hits) = 0 then return "notfound"
            set target to item 1 of hits
            play target
            delay 0.2
            set pstate to (player state as text)
            set nm to ""
            set a to ""
            try
                set nm to (name of current track) as text
                set a to (artist of current track) as text
            end try
            return "ok" & sep & pstate & sep & nm & sep & a
        end tell
    end run
    """

    static let playPauseScript = """
    on run argv
        set sep to ASCII character 31
        tell application "Music"
            playpause
            set pstate to (player state as text)
            set t to ""
            try
                set t to (name of current track) as text
            end try
            return pstate & sep & t
        end tell
    end run
    """

    static let nextScript = """
    on run argv
        set sep to ASCII character 31
        tell application "Music"
            next track
            set pstate to (player state as text)
            set t to ""
            try
                set t to (name of current track) as text
            end try
            return pstate & sep & t
        end tell
    end run
    """

    static let previousScript = """
    on run argv
        set sep to ASCII character 31
        tell application "Music"
            previous track
            set pstate to (player state as text)
            set t to ""
            try
                set t to (name of current track) as text
            end try
            return pstate & sep & t
        end tell
    end run
    """
}

/// 快捷指令连接器适配器（`/usr/bin/shortcuts` CLI）：
/// 读 `shortcuts.list`；写 `shortcuts.run`（每次审批；只运行用户已装好的快捷指令）。
public final class ShortcutsAdapter: ConnectorAdapter, @unchecked Sendable {
    public let connectorID = "shortcuts"
    public static let binary = "/usr/bin/shortcuts"
    private let runner: any CommandRunning

    public init(runner: any CommandRunning = ProcessCommandRunner()) {
        self.runner = runner
    }

    public func connectProbe() async throws {
        _ = try await run(["list"])
    }

    public func perform(
        tool: String, args: JSONValue, idempotencyKey: String?
    ) async throws -> ConnectorAdapterOutput {
        switch tool {
        case "shortcuts.list":
            return try await list()
        case "shortcuts.run":
            return try await runShortcut(args)
        default:
            throw ConnectorAdapterError.unsupported("快捷指令没有这个动作：\(tool)")
        }
    }

    private func list() async throws -> ConnectorAdapterOutput {
        let output = try await run(["list"])
        var rows: [JSONValue] = []
        for line in output.split(separator: "\n") {
            let name = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            rows.append(.object([
                "shortcut_id": .string(name),
                "name": .string(name),
                "etag": .string(name),
            ]))
            if rows.count >= 200 { break }
        }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.array(rows),
            summary: "看了快捷指令 · \(rows.count) 个"
        )
    }

    private func runShortcut(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        guard let name = args.optionalString("name")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("运行快捷指令需要 name")
        }
        do {
            _ = try await run(["run", name])
        } catch let error as ConnectorAdapterError {
            let message = error.message
            if message.contains("Couldn’t find") || message.contains("Couldn't find")
                || message.contains("not found") || message.contains("No shortcut") {
                throw ConnectorAdapterError.argsInvalid("找不到快捷指令：\(name)")
            }
            throw error
        }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object([
                "name": .string(name),
                "verified": .string("ran"),
            ])),
            summary: "运行了快捷指令 \(name)",
            externalID: nil,
            etag: nil,
            verified: "ran",
            needsReadback: false
        )
    }

    private func run(_ args: [String]) async throws -> String {
        let result = try await runner.run(Self.binary, arguments: args, stdin: nil)
        let out = String(decoding: result.stdout, as: UTF8.self)
        let err = result.stderr
        guard result.exitCode == 0 else {
            if AutomationPermissionCopy.isPermissionDenial(err) {
                throw ConnectorAdapterError.authFailed(
                    AutomationPermissionCopy.deniedMessage(app: "快捷指令")
                )
            }
            let firstLine = err.split(separator: "\n").first
                .map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = firstLine.isEmpty ? "exit \(result.exitCode)" : String(firstLine.prefix(160))
            throw ConnectorAdapterError.failed("快捷指令出错：\(detail)")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
