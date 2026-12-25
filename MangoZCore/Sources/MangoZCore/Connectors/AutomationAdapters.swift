import Foundation

/// 音乐连接器适配器（AppleScript，播放控制 / 查看正在播放 / 曲库搜歌与点歌 / 歌单管理）：
/// 读 `music.now_playing` / `music.search` / `music.playlists` / `music.playlist_tracks`；
/// 写 `music.play` / `music.playpause` / `music.next` / `music.previous` /
/// `music.create_playlist` / `music.add_to_playlist` / `music.remove_from_playlist` /
/// `music.delete_playlist`（每次审批，删歌单两次确认）。搜索 / 点歌 / 加歌先查资料库，
/// 未命中再回退扫描用户歌单里的曲目（覆盖仅在歌单、未加入资料库的 Apple Music 曲目）。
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
        case "music.playlists":
            return try await listPlaylists(args)
        case "music.playlist_tracks":
            return try await playlistTracks(args)
        case "music.play":
            return try await playSong(args)
        case "music.playpause", "music.next", "music.previous":
            return try await control(tool)
        case "music.create_playlist":
            return try await createPlaylist(args)
        case "music.add_to_playlist":
            return try await addToPlaylist(args)
        case "music.remove_from_playlist":
            return try await removeFromPlaylist(args)
        case "music.delete_playlist":
            return try await deletePlaylist(args)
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

    // MARK: - 歌单（只操作「音乐」App 本地资料库）

    private struct SongSpec {
        let query: String
        let artist: String
    }

    private struct PlaylistAddOutcome {
        let added: [JSONValue]
        let already: [JSONValue]
        let missing: [JSONValue]
        let trackCount: Int
    }

    private func songSpecs(from args: JSONValue, required: Bool) throws -> [SongSpec] {
        guard let raw = args["songs"], raw != .null else {
            if required {
                throw ConnectorAdapterError.argsInvalid(
                    "需要 songs（歌曲数组：每项写歌名，或 {\"query\":\"歌名\",\"artist\":\"歌手\"}）"
                )
            }
            return []
        }
        guard let items = raw.arrayValue else {
            throw ConnectorAdapterError.argsInvalid(
                "songs 需要是数组：每项写歌名，或 {\"query\":\"歌名\",\"artist\":\"歌手\"}"
            )
        }
        if items.isEmpty {
            if required {
                throw ConnectorAdapterError.argsInvalid("songs 不能为空")
            }
            return []
        }
        var specs: [SongSpec] = []
        for item in items {
            if let string = item.stringValue {
                let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else {
                    throw ConnectorAdapterError.argsInvalid("songs 里有空的歌名")
                }
                specs.append(SongSpec(query: query, artist: ""))
            } else if let object = item.objectValue {
                let queryRaw = object["query"]?.stringValue
                    ?? object["title"]?.stringValue
                    ?? object["name"]?.stringValue
                    ?? ""
                let query = queryRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else {
                    throw ConnectorAdapterError.argsInvalid("songs 里有一项缺少 query（歌名）")
                }
                let artistRaw = object["artist"]?.stringValue ?? ""
                let artist = artistRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                specs.append(SongSpec(query: query, artist: artist))
            } else {
                throw ConnectorAdapterError.argsInvalid(
                    "songs 每项需要是歌名或 {\"query\":\"歌名\",\"artist\":\"歌手\"}"
                )
            }
        }
        guard specs.count <= 30 else {
            throw ConnectorAdapterError.argsInvalid("一次最多处理 30 首歌")
        }
        return specs
    }

    private func parseSongRows(_ block: String) -> [JSONValue] {
        var rows: [JSONValue] = []
        for row in block.split(separator: "\u{1E}") {
            let parts = row.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard let title = parts.first, !title.isEmpty else { continue }
            rows.append(.object([
                "title": .string(title),
                "artist": .string(parts.count > 1 ? parts[1] : ""),
            ]))
        }
        return rows
    }

    private func listPlaylists(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let limit = min(max(args.optionalInt("limit") ?? 50, 1), 100)
        let raw = try await AppleScriptCommand.run(
            script: Self.playlistsScript, args: ["\(limit)"], app: "音乐", runner: runner
        )
        var rows: [JSONValue] = []
        for row in raw.split(separator: "\u{1E}") {
            let parts = row.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard let name = parts.first, !name.isEmpty else { continue }
            let count = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
            let smart = parts.count > 2 && parts[2] == "true"
            rows.append(.object([
                "name": .string(name),
                "track_count": .int(Int64(count)),
                "smart": .bool(smart),
            ]))
        }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object(["playlists": .array(rows)])),
            summary: rows.isEmpty ? "曲库还没有歌单" : "曲库有 \(rows.count) 个歌单"
        )
    }

    private func playlistTracks(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let playlist = args.string("playlist").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !playlist.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("看歌单曲目需要 playlist（歌单名）")
        }
        let limit = min(max(args.optionalInt("limit") ?? 20, 1), 50)
        let raw = try await AppleScriptCommand.run(
            script: Self.playlistTracksScript, args: [playlist, "\(limit)"], app: "音乐", runner: runner
        )
        if raw == "notfound" {
            throw ConnectorAdapterError.argsInvalid("找不到歌单：\(playlist)")
        }
        let sections = raw.split(
            separator: "\u{1F}", maxSplits: 2, omittingEmptySubsequences: false
        ).map(String.init)
        guard sections.count == 3, sections[0] == "ok", let total = Int(sections[1]) else {
            throw ConnectorAdapterError.failed("音乐返回格式不对")
        }
        var songs: [JSONValue] = []
        for row in sections[2].split(separator: "\u{1E}") {
            let parts = row.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard let title = parts.first, !title.isEmpty else { continue }
            songs.append(.object([
                "title": .string(title),
                "artist": .string(parts.count > 1 ? parts[1] : ""),
                "album": .string(parts.count > 2 ? parts[2] : ""),
            ]))
        }
        let summary: String
        if total == 0 {
            summary = "歌单「\(playlist)」是空的"
        } else if songs.count < total {
            summary = "歌单「\(playlist)」共 \(total) 首（列出 \(songs.count) 首）"
        } else {
            summary = "歌单「\(playlist)」共 \(total) 首"
        }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object([
                "playlist": .string(playlist),
                "total": .int(Int64(total)),
                "songs": .array(songs),
            ])),
            summary: summary
        )
    }

    private func performAdd(
        playlist: String, specs: [SongSpec]
    ) async throws -> PlaylistAddOutcome {
        var argv = [playlist]
        for spec in specs {
            argv.append(spec.query)
            argv.append(spec.artist)
        }
        let raw = try await AppleScriptCommand.run(
            script: Self.addToPlaylistScript, args: argv, app: "音乐", runner: runner
        )
        if raw == "noplaylist" {
            throw ConnectorAdapterError.argsInvalid("找不到歌单：\(playlist)")
        }
        if raw == "smart" {
            throw ConnectorAdapterError.argsInvalid("智能歌单不能手动加歌：\(playlist)")
        }
        let blocks = raw.split(
            separator: "\u{1D}", maxSplits: 3, omittingEmptySubsequences: false
        ).map(String.init)
        guard blocks.count == 4 else {
            throw ConnectorAdapterError.failed("音乐返回格式不对")
        }
        let head = blocks[0].split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        guard head.count >= 5, head[0] == "ok" else {
            throw ConnectorAdapterError.failed("音乐返回格式不对")
        }
        return PlaylistAddOutcome(
            added: parseSongRows(blocks[1]),
            already: parseSongRows(blocks[2]),
            missing: parseSongRows(blocks[3]),
            trackCount: Int(head[4]) ?? 0
        )
    }

    private func createPlaylist(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let name = args.string("name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("新建歌单需要 name（歌单名）")
        }
        let specs = try songSpecs(from: args, required: false)
        let raw = try await AppleScriptCommand.run(
            script: Self.createPlaylistScript, args: [name], app: "音乐", runner: runner
        )
        if raw == "exists" {
            throw ConnectorAdapterError.argsInvalid("已经有同名歌单：\(name)")
        }
        let parts = raw.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts[0] == "ok" else {
            throw ConnectorAdapterError.failed("音乐返回格式不对")
        }
        let createdName = parts[1].isEmpty ? name : parts[1]
        var added: [JSONValue] = []
        var already: [JSONValue] = []
        var missing: [JSONValue] = []
        var trackCount = parts.count > 2 ? (Int(parts[2]) ?? 0) : 0
        if !specs.isEmpty {
            let outcome = try await performAdd(playlist: createdName, specs: specs)
            added = outcome.added
            already = outcome.already
            missing = outcome.missing
            trackCount = outcome.trackCount
        }
        var summary = specs.isEmpty
            ? "音乐：新建了歌单「\(createdName)」"
            : "音乐：新建歌单「\(createdName)」，加了 \(added.count) 首"
        if !already.isEmpty { summary += "，\(already.count) 首已在歌单" }
        if !missing.isEmpty { summary += "，\(missing.count) 首没找到" }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object([
                "action": .string("create_playlist"),
                "playlist": .string(createdName),
                "added": .array(added),
                "already": .array(already),
                "missing": .array(missing),
                "track_count": .int(Int64(trackCount)),
                "verified": .string("applied"),
            ])),
            summary: summary,
            verified: "applied",
            needsReadback: false
        )
    }

    private func addToPlaylist(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let playlist = args.string("playlist").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !playlist.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("往歌单加歌需要 playlist（歌单名）")
        }
        let specs = try songSpecs(from: args, required: true)
        let outcome = try await performAdd(playlist: playlist, specs: specs)
        var summary = "音乐：歌单「\(playlist)」加了 \(outcome.added.count) 首"
        if !outcome.already.isEmpty { summary += "，\(outcome.already.count) 首已在歌单" }
        if !outcome.missing.isEmpty { summary += "，\(outcome.missing.count) 首没找到" }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object([
                "action": .string("add_to_playlist"),
                "playlist": .string(playlist),
                "added": .array(outcome.added),
                "already": .array(outcome.already),
                "missing": .array(outcome.missing),
                "track_count": .int(Int64(outcome.trackCount)),
                "verified": .string("applied"),
            ])),
            summary: summary,
            verified: "applied",
            needsReadback: false
        )
    }

    private func removeFromPlaylist(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let playlist = args.string("playlist").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !playlist.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("从歌单移除歌曲需要 playlist（歌单名）")
        }
        let specs = try songSpecs(from: args, required: true)
        var argv = [playlist]
        for spec in specs {
            argv.append(spec.query)
            argv.append(spec.artist)
        }
        let raw = try await AppleScriptCommand.run(
            script: Self.removeFromPlaylistScript, args: argv, app: "音乐", runner: runner
        )
        if raw == "noplaylist" {
            throw ConnectorAdapterError.argsInvalid("找不到歌单：\(playlist)")
        }
        if raw == "smart" {
            throw ConnectorAdapterError.argsInvalid("智能歌单不能手动改：\(playlist)")
        }
        let blocks = raw.split(
            separator: "\u{1D}", maxSplits: 2, omittingEmptySubsequences: false
        ).map(String.init)
        guard blocks.count == 3 else {
            throw ConnectorAdapterError.failed("音乐返回格式不对")
        }
        let head = blocks[0].split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        guard head.count >= 4, head[0] == "ok" else {
            throw ConnectorAdapterError.failed("音乐返回格式不对")
        }
        let removed = parseSongRows(blocks[1])
        let missing = parseSongRows(blocks[2])
        let trackCount = Int(head[3]) ?? 0
        var summary = "音乐：从歌单「\(playlist)」移出了 \(removed.count) 首"
        if !missing.isEmpty { summary += "，\(missing.count) 首没找到" }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object([
                "action": .string("remove_from_playlist"),
                "playlist": .string(playlist),
                "removed": .array(removed),
                "missing": .array(missing),
                "track_count": .int(Int64(trackCount)),
                "verified": .string("applied"),
            ])),
            summary: summary,
            verified: "applied",
            needsReadback: false
        )
    }

    private func deletePlaylist(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let playlist = args.string("playlist").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !playlist.isEmpty else {
            throw ConnectorAdapterError.argsInvalid("删歌单需要 playlist（歌单名）")
        }
        let raw = try await AppleScriptCommand.run(
            script: Self.deletePlaylistScript, args: [playlist], app: "音乐", runner: runner
        )
        if raw == "noplaylist" {
            throw ConnectorAdapterError.argsInvalid("找不到歌单：\(playlist)")
        }
        if raw == "smart" {
            throw ConnectorAdapterError.argsInvalid("智能歌单不能通过这里删除：\(playlist)")
        }
        guard raw == "ok" else {
            throw ConnectorAdapterError.failed("音乐返回格式不对")
        }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object([
                "action": .string("delete_playlist"),
                "playlist": .string(playlist),
                "verified": .string("gone"),
            ])),
            summary: "音乐：删了歌单「\(playlist)」",
            verified: "gone",
            needsReadback: false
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
        set n to 0
        set seenText to ""
        tell application "Music"
            set hits to {}
            try
                set hits to (tracks of library playlist 1 whose name contains q or artist contains q or album contains q)
            end try
            repeat with t in hits
                if n >= lim then exit repeat
                set tID to ""
                set nm to ""
                set tArtist to ""
                set al to ""
                try
                    set tID to ((persistent ID of t) as text)
                    set nm to ((name of t) as text)
                    set tArtist to ((artist of t) as text)
                    set al to ((album of t) as text)
                end try
                if nm is not "" then
                    set tKey to tID
                    if tKey is "" then set tKey to nm & sep & tArtist
                    if not (seenText contains (sep & tKey & sep)) then
                        set seenText to seenText & sep & tKey & sep
                        set outText to outText & nm & sep & tArtist & sep & al & rowSep
                        set n to n + 1
                    end if
                end if
            end repeat
            if n < lim then
                repeat with i from 1 to (count of user playlists)
                    if n >= lim then exit repeat
                    set plItem to item i of user playlists
                    set pKind to "none"
                    try
                        set pKind to ((special kind of plItem) as text)
                    end try
                    if pKind is "none" then
                        set hits to {}
                        try
                            set hits to (tracks of plItem whose name contains q or artist contains q or album contains q)
                        end try
                        repeat with t in hits
                            if n >= lim then exit repeat
                            set tID to ""
                            set nm to ""
                            set tArtist to ""
                            set al to ""
                            try
                                set tID to ((persistent ID of t) as text)
                                set nm to ((name of t) as text)
                                set tArtist to ((artist of t) as text)
                                set al to ((album of t) as text)
                            end try
                            if nm is not "" then
                                set tKey to tID
                                if tKey is "" then set tKey to nm & sep & tArtist
                                if not (seenText contains (sep & tKey & sep)) then
                                    set seenText to seenText & sep & tKey & sep
                                    set outText to outText & nm & sep & tArtist & sep & al & rowSep
                                    set n to n + 1
                                end if
                            end if
                        end repeat
                    end if
                end repeat
            end if
        end tell
        return outText
    end run
    """

    static let playScript = """
    on findFirstTrack(q, ar)
        tell application "Music"
            set hits to {}
            try
                if ar is not "" then
                    set hits to (tracks of library playlist 1 whose (name contains q or artist contains q or album contains q) and artist contains ar)
                else
                    set hits to (tracks of library playlist 1 whose name contains q or artist contains q or album contains q)
                end if
            end try
            if (count of hits) > 0 then return item 1 of hits
            repeat with i from 1 to (count of user playlists)
                set plItem to item i of user playlists
                set pKind to "none"
                try
                    set pKind to ((special kind of plItem) as text)
                end try
                if pKind is "none" then
                    set hits to {}
                    try
                        if ar is not "" then
                            set hits to (tracks of plItem whose (name contains q or artist contains q or album contains q) and artist contains ar)
                        else
                            set hits to (tracks of plItem whose name contains q or artist contains q or album contains q)
                        end if
                    end try
                    if (count of hits) > 0 then return item 1 of hits
                end if
            end repeat
            return missing value
        end tell
    end findFirstTrack

    on run argv
        set sep to ASCII character 31
        set q to item 1 of argv
        set ar to ""
        if (count of argv) >= 2 then set ar to item 2 of argv
        set target to my findFirstTrack(q, ar)
        if target is missing value then return "notfound"
        tell application "Music"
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

    static let playlistsScript = """
    on run argv
        set sep to ASCII character 31
        set rowSep to ASCII character 30
        set lim to 50
        if (count of argv) >= 1 then set lim to (item 1 of argv) as integer
        set outText to ""
        set n to 0
        tell application "Music"
            set total to (count of user playlists)
            repeat with i from 1 to total
                if n >= lim then exit repeat
                set plItem to item i of user playlists
                set pKind to "none"
                try
                    set pKind to ((special kind of plItem) as text)
                end try
                if pKind is "none" then
                    set pName to ""
                    set smartFlag to "false"
                    set cnt to 0
                    try
                        set pName to ((name of plItem) as text)
                        if (smart of plItem) then set smartFlag to "true"
                        set cnt to (count of tracks of plItem)
                    end try
                    if pName is not "" then
                        set outText to outText & pName & sep & (cnt as text) & sep & smartFlag & rowSep
                        set n to n + 1
                    end if
                end if
            end repeat
        end tell
        return outText
    end run
    """

    static let playlistTracksScript = """
    on run argv
        set sep to ASCII character 31
        set rowSep to ASCII character 30
        set plName to item 1 of argv
        set lim to 20
        if (count of argv) >= 2 then set lim to (item 2 of argv) as integer
        tell application "Music"
            set idx to 0
            repeat with i from 1 to (count of user playlists)
                set plItem to item i of user playlists
                set pKind to "none"
                try
                    set pKind to ((special kind of plItem) as text)
                end try
                if pKind is "none" then
                    try
                        if ((name of plItem) as text) is plName then
                            set idx to i
                            exit repeat
                        end if
                    end try
                end if
            end repeat
            if idx is 0 then return "notfound"
            set pl to item idx of user playlists
            set total to (count of tracks of pl)
            set outText to ""
            set n to 0
            repeat with i from 1 to total
                if n >= lim then exit repeat
                set tTitle to ""
                set tArtist to ""
                set tAlbum to ""
                try
                    set tItem to item i of (tracks of pl)
                    set tTitle to ((name of tItem) as text)
                    try
                        set tArtist to ((artist of tItem) as text)
                    end try
                    try
                        set tAlbum to ((album of tItem) as text)
                    end try
                end try
                set outText to outText & tTitle & sep & tArtist & sep & tAlbum & rowSep
                set n to n + 1
            end repeat
            return "ok" & sep & (total as text) & sep & outText
        end tell
    end run
    """

    static let createPlaylistScript = """
    on run argv
        set sep to ASCII character 31
        set plName to item 1 of argv
        tell application "Music"
            repeat with i from 1 to (count of user playlists)
                set plItem to item i of user playlists
                try
                    if ((name of plItem) as text) is plName then return "exists"
                end try
            end repeat
            set newPl to make new user playlist with properties {name:plName}
            set cnt to 0
            try
                set cnt to (count of tracks of newPl)
            end try
            return "ok" & sep & ((name of newPl) as text) & sep & (cnt as text)
        end tell
    end run
    """

    static let addToPlaylistScript = """
    on findFirstTrack(q, ar)
        tell application "Music"
            set hits to {}
            try
                if ar is not "" then
                    set hits to (tracks of library playlist 1 whose (name contains q or artist contains q or album contains q) and artist contains ar)
                else
                    set hits to (tracks of library playlist 1 whose name contains q or artist contains q or album contains q)
                end if
            end try
            if (count of hits) > 0 then return item 1 of hits
            repeat with i from 1 to (count of user playlists)
                set plItem to item i of user playlists
                set pKind to "none"
                try
                    set pKind to ((special kind of plItem) as text)
                end try
                if pKind is "none" then
                    set hits to {}
                    try
                        if ar is not "" then
                            set hits to (tracks of plItem whose (name contains q or artist contains q or album contains q) and artist contains ar)
                        else
                            set hits to (tracks of plItem whose name contains q or artist contains q or album contains q)
                        end if
                    end try
                    if (count of hits) > 0 then return item 1 of hits
                end if
            end repeat
            return missing value
        end tell
    end findFirstTrack

    on run argv
        set sep to ASCII character 31
        set rowSep to ASCII character 30
        set gs to ASCII character 29
        set plName to item 1 of argv
        tell application "Music"
            set idx to 0
            set smartHit to false
            repeat with i from 1 to (count of user playlists)
                set plItem to item i of user playlists
                set pKind to "none"
                try
                    set pKind to ((special kind of plItem) as text)
                end try
                if pKind is "none" then
                    try
                        if ((name of plItem) as text) is plName then
                            if (smart of plItem) then
                                set smartHit to true
                            else
                                set idx to i
                                exit repeat
                            end if
                        end if
                    end try
                end if
            end repeat
            if smartHit and idx is 0 then return "smart"
            if idx is 0 then return "noplaylist"
            set pl to item idx of user playlists
            set addedText to ""
            set existedText to ""
            set missingText to ""
            set nAdded to 0
            set nExisted to 0
            set nMissing to 0
            set k to 2
            repeat while k <= (count of argv)
                set q to item k of argv
                set ar to item (k + 1) of argv
                set tgt to my findFirstTrack(q, ar)
                if tgt is missing value then
                    set nMissing to nMissing + 1
                    set missingText to missingText & q & sep & ar & rowSep
                else
                    set tTitle to ""
                    set tArtistName to ""
                    set tgtID to ""
                    try
                        set tTitle to ((name of tgt) as text)
                        set tArtistName to ((artist of tgt) as text)
                        set tgtID to ((persistent ID of tgt) as text)
                    end try
                    set isDup to false
                    if tgtID is not "" then
                        set plCount to (count of tracks of pl)
                        repeat with j from 1 to plCount
                            try
                                if (((persistent ID of item j of (tracks of pl)) as text) is tgtID) then
                                    set isDup to true
                                    exit repeat
                                end if
                            end try
                        end repeat
                    end if
                    if isDup then
                        set nExisted to nExisted + 1
                        set existedText to existedText & tTitle & sep & tArtistName & rowSep
                    else
                        try
                            duplicate tgt to pl
                            set nAdded to nAdded + 1
                            set addedText to addedText & tTitle & sep & tArtistName & rowSep
                        on error
                            set nMissing to nMissing + 1
                            set missingText to missingText & tTitle & sep & tArtistName & rowSep
                        end try
                    end if
                end if
                set k to k + 2
            end repeat
            set cnt to 0
            try
                set cnt to (count of tracks of pl)
            end try
            return "ok" & sep & (nAdded as text) & sep & (nExisted as text) & sep & (nMissing as text) & sep & (cnt as text) & gs & addedText & gs & existedText & gs & missingText
        end tell
    end run
    """

    static let removeFromPlaylistScript = """
    on run argv
        set sep to ASCII character 31
        set rowSep to ASCII character 30
        set gs to ASCII character 29
        set plName to item 1 of argv
        tell application "Music"
            set idx to 0
            set smartHit to false
            repeat with i from 1 to (count of user playlists)
                set plItem to item i of user playlists
                set pKind to "none"
                try
                    set pKind to ((special kind of plItem) as text)
                end try
                if pKind is "none" then
                    try
                        if ((name of plItem) as text) is plName then
                            if (smart of plItem) then
                                set smartHit to true
                            else
                                set idx to i
                                exit repeat
                            end if
                        end if
                    end try
                end if
            end repeat
            if smartHit and idx is 0 then return "smart"
            if idx is 0 then return "noplaylist"
            set pl to item idx of user playlists
            set removedText to ""
            set missingText to ""
            set nRemoved to 0
            set nMissing to 0
            set k to 2
            repeat while k <= (count of argv)
                set q to item k of argv
                set ar to item (k + 1) of argv
                set hits to {}
                try
                    if ar is not "" then
                        set hits to (tracks of pl whose (name contains q or artist contains q or album contains q) and artist contains ar)
                    else
                        set hits to (tracks of pl whose name contains q or artist contains q or album contains q)
                    end if
                end try
                if (count of hits) = 0 then
                    set nMissing to nMissing + 1
                    set missingText to missingText & q & sep & ar & rowSep
                else
                    set tgt to item 1 of hits
                    set tTitle to ""
                    set tArtistName to ""
                    try
                        set tTitle to ((name of tgt) as text)
                        set tArtistName to ((artist of tgt) as text)
                    end try
                    try
                        delete tgt
                        set nRemoved to nRemoved + 1
                        set removedText to removedText & tTitle & sep & tArtistName & rowSep
                    on error
                        set nMissing to nMissing + 1
                        set missingText to missingText & tTitle & sep & tArtistName & rowSep
                    end try
                end if
                set k to k + 2
            end repeat
            set cnt to 0
            try
                set cnt to (count of tracks of pl)
            end try
            return "ok" & sep & (nRemoved as text) & sep & (nMissing as text) & sep & (cnt as text) & gs & removedText & gs & missingText
        end tell
    end run
    """

    static let deletePlaylistScript = """
    on run argv
        set plName to item 1 of argv
        tell application "Music"
            set idx to 0
            set smartHit to false
            repeat with i from 1 to (count of user playlists)
                set plItem to item i of user playlists
                set pKind to "none"
                try
                    set pKind to ((special kind of plItem) as text)
                end try
                if pKind is "none" then
                    try
                        if ((name of plItem) as text) is plName then
                            if (smart of plItem) then
                                set smartHit to true
                            else
                                set idx to i
                                exit repeat
                            end if
                        end if
                    end try
                end if
            end repeat
            if smartHit and idx is 0 then return "smart"
            if idx is 0 then return "noplaylist"
            set pl to item idx of user playlists
            delete pl
            return "ok"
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
