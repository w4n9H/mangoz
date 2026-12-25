import XCTest
@testable import MangoZCore

private final class RecordingCommandRunner: CommandRunning, @unchecked Sendable {
    struct Call: Equatable, Sendable {
        let executable: String
        let arguments: [String]
    }
    typealias Handler = @Sendable ([String], String) -> (Int32, String, String)

    private let lock = NSLock()
    private var handler: Handler
    private var recorded: [Call] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func setHandler(_ handler: @escaping Handler) {
        lock.withLock { self.handler = handler }
    }

    var calls: [Call] {
        lock.withLock { recorded }
    }

    func run(
        _ executable: String, arguments: [String], stdin: Data?
    ) async throws -> (exitCode: Int32, stdout: Data, stderr: String) {
        let handler = lock.withLock { () -> Handler in
            recorded.append(Call(executable: executable, arguments: arguments))
            return self.handler
        }
        let (code, out, err) = handler(arguments, executable)
        return (code, Data(out.utf8), err)
    }
}

/// 系统应用连接器（备忘录 / 音乐 / 快捷指令 / Safari / 地图 / 天气）：
/// 权限文案、脚本适配器解析与错误映射、地图 URL scheme、天气接口解析。
final class SystemConnectorsTests: XCTestCase {
    // MARK: - 权限文案

    func testPermissionCopy() {
        XCTAssertTrue(AutomationPermissionCopy.isPermissionDenial("execution error: Not allowed to send Apple events to Notes. (-1743)"))
        XCTAssertFalse(AutomationPermissionCopy.isPermissionDenial("execution error: something else (-1728)"))
        XCTAssertTrue(AutomationPermissionCopy.settingsHint(app: "备忘录").contains("自动化"))
        XCTAssertTrue(AutomationPermissionCopy.deniedMessage(app: "备忘录").contains("备忘录"))
    }

    func testPermissionErrorsMapToAuthFailed() async {
        let runner = RecordingCommandRunner { _, _ in
            (1, "", "execution error: Not allowed to send Apple events to Notes. (-1743)")
        }
        let adapter = NotesAdapter(runner: runner)
        do {
            try await adapter.connectProbe()
            XCTFail("应当抛授权错误")
        } catch let error as ConnectorAdapterError {
            XCTAssertTrue(error.message.contains("系统自动化权限被关了"), error.message)
            XCTAssertTrue(error.message.contains("备忘录"), error.message)
            XCTAssertEqual(error.code, .connectorExpired)
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
    }

    // MARK: - 备忘录脚本适配器

    func testNotesSearchAndReadParse() async throws {
        let runner = RecordingCommandRunner { args, executable in
            XCTAssertEqual(executable, "/usr/bin/osascript")
            let script = args[1]
            if script.contains("oneLine") {
                let record = "note_1\u{1F}会议纪要\u{1F}2026-12-18 10:00\u{1F}周五评审，地点不变。"
                return (0, record + "\n", "")
            }
            if script.contains("first note whose id is theId") {
                return (0, "会议纪要\u{1F}2026-12-18 10:00\u{1F}周五评审，地点不变。\n第二行", "")
            }
            return (0, "ok", "")
        }
        let adapter = NotesAdapter(runner: runner)
        let search = try await adapter.perform(
            tool: "notes.search", args: .object(["query": .string("评审"), "limit": .int(5)]),
            idempotencyKey: nil
        )
        let items = ConnectorPlan.readItems(from: search.content)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.string("note_id"), "note_1")
        XCTAssertEqual(items.first?.string("title"), "会议纪要")
        XCTAssertEqual(items.first?.string("preview"), "周五评审，地点不变。")
        XCTAssertEqual(search.summary, "搜了备忘录 · 1 条")
        // 参数通过 argv 传（query / limit），不拼进脚本
        XCTAssertEqual(Array(runner.calls[0].arguments.suffix(2)), ["评审", "5"])

        let read = try await adapter.perform(
            tool: "notes.read", args: .object(["id": .string("note_1")]), idempotencyKey: nil
        )
        let readItems = ConnectorPlan.readItems(from: read.content)
        XCTAssertEqual(readItems.count, 1)
        XCTAssertTrue(readItems.first?.string("body").contains("周五评审") ?? false)
        XCTAssertEqual(read.summary, "读了备忘录：会议纪要")
    }

    func testNotesCreateIdempotencyAndReadback() async throws {
        let runner = RecordingCommandRunner { args, _ in
            let script = args[1]
            if script.contains("existingNote") {
                return (0, "created\u{1F}note_new\u{1F}会议纪要\u{1F}2026-12-18 10:00", "")
            }
            if script.contains("first note whose id is theId") {
                return (0, "会议纪要\u{1F}2026-12-18 10:00\u{1F}会议纪要\n周五评审", "")
            }
            return (0, "ok", "")
        }
        let adapter = NotesAdapter(runner: runner)
        let args: JSONValue = .object([
            "title": .string("会议纪要"), "body": .string("周五评审\n地点不变"),
        ])
        let output = try await adapter.perform(
            tool: "notes.create", args: args, idempotencyKey: "cc_9"
        )
        XCTAssertEqual(output.externalID, "note_new")
        XCTAssertNil(output.verified)
        XCTAssertTrue(output.needsReadback)
        // argv: html / folder / marker
        let createArgs = runner.calls[0].arguments
        let createArgv = Array(createArgs.dropFirst(3))
        XCTAssertEqual(createArgv.count, 3)
        XCTAssertTrue(createArgv[0].contains("会议纪要"), createArgv[0])
        XCTAssertTrue(createArgv[0].contains("周五评审"), createArgv[0])
        XCTAssertEqual(createArgv[2], "[mangoz:cc_9]")
        let verified = try await adapter.verifyAfterWrite(tool: "notes.create", args: args, output: output)
        XCTAssertTrue(verified)

        // 幂等命中：verified 直接 readback
        let existingRunner = RecordingCommandRunner { _, _ in
            (0, "existing\u{1F}note_old\u{1F}旧笔记\u{1F}2026-12-17 09:00", "")
        }
        let existingAdapter = NotesAdapter(runner: existingRunner)
        let existing = try await existingAdapter.perform(
            tool: "notes.create", args: args, idempotencyKey: "cc_9"
        )
        XCTAssertEqual(existing.externalID, "note_old")
        XCTAssertEqual(existing.verified, "readback")
        XCTAssertFalse(existing.needsReadback)
        XCTAssertEqual(existing.summary, "新建了备忘录（幂等命中）")
    }

    func testNotesHTMLAndMissingErrorMapping() async throws {
        let html = NotesAdapter.html(title: "A&B", body: "x < y\n第二行", marker: "[mangoz:cc_1]")
        XCTAssertTrue(html.contains("<div>A&amp;B</div>"), html)
        XCTAssertTrue(html.contains("x &lt; y"), html)
        XCTAssertTrue(html.contains("<div>第二行</div>"), html)
        XCTAssertTrue(html.contains("[mangoz:cc_1]"), html)

        let missingRunner = RecordingCommandRunner { _, _ in
            (1, "", "execution error: Notes got an error: Can’t get note \"nope\". (-1728)")
        }
        let adapter = NotesAdapter(runner: missingRunner)
        do {
            _ = try await adapter.perform(
                tool: "notes.read", args: .object(["id": .string("nope")]), idempotencyKey: nil
            )
            XCTFail("应当抛找不到")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
            XCTAssertTrue(error.message.contains("找不到这条备忘录"), error.message)
        }
    }

    // MARK: - 音乐 / 快捷指令

    func testMusicNowPlayingAndControls() async throws {
        let runner = RecordingCommandRunner { args, _ in
            if args[1].contains("playpause") {
                return (0, "playing\u{1F}晴天", "")
            }
            if args[1].contains("player state") {
                return (0, "playing\u{1F}晴天\u{1F}周杰伦\u{1F}叶惠美", "")
            }
            return (0, "paused\u{1F}晴天", "")
        }
        let adapter = MusicAdapter(runner: runner)
        let now = try await adapter.perform(
            tool: "music.now_playing", args: .object([:]), idempotencyKey: nil
        )
        XCTAssertTrue(now.content.contains("晴天"), now.content)
        XCTAssertTrue(now.summary.contains("周杰伦 - 晴天"), now.summary)
        let play = try await adapter.perform(
            tool: "music.playpause", args: .object([:]), idempotencyKey: nil
        )
        XCTAssertEqual(play.verified, "applied")
        XCTAssertEqual(play.summary, "音乐：播放 / 暂停（晴天）")
        let next = try await adapter.perform(
            tool: "music.next", args: .object([:]), idempotencyKey: nil
        )
        XCTAssertEqual(next.summary, "音乐：下一首（晴天）")
    }

    func testMusicSearchAndPlaySong() async throws {
        let runner = RecordingCommandRunner { args, executable in
            XCTAssertEqual(executable, "/usr/bin/osascript")
            let script = args[1]
            if script.contains("rowSep") {
                if args.contains("查无此歌") { return (0, "", "") }
                let hit = "晴天\u{1F}周杰伦\u{1F}叶惠美\u{1E}七里香\u{1F}周杰伦\u{1F}七里香\u{1E}"
                return (0, hit, "")
            }
            if script.contains("notfound") {
                if args.last == "不存在" {
                    return (0, "notfound", "")
                }
                return (0, "ok\u{1F}playing\u{1F}晴天\u{1F}周杰伦", "")
            }
            return (0, "", "")
        }
        let adapter = MusicAdapter(runner: runner)
        let search = try await adapter.perform(
            tool: "music.search", args: .object(["query": .string("周杰伦"), "limit": .int(5)]),
            idempotencyKey: nil
        )
        XCTAssertEqual(search.summary, "曲库搜到 2 首「周杰伦」")
        let songs = search.content.data(using: .utf8)
            .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }?
            .objectValue?["songs"]?.arrayValue ?? []
        XCTAssertEqual(songs.count, 2)
        XCTAssertEqual(songs.first?.string("title"), "晴天")
        XCTAssertEqual(songs.first?.string("artist"), "周杰伦")
        XCTAssertEqual(songs.first?.string("album"), "叶惠美")

        let played = try await adapter.perform(
            tool: "music.play",
            args: .object(["query": .string("晴天"), "artist": .string("周杰伦")]),
            idempotencyKey: nil
        )
        XCTAssertEqual(played.summary, "音乐：点歌播放（周杰伦 - 晴天）")
        XCTAssertEqual(played.verified, "applied")
        XCTAssertTrue(played.content.contains("\"title\":\"晴天\""), played.content)

        let empty = try await MusicAdapter(runner: runner).perform(
            tool: "music.search", args: .object(["query": .string("查无此歌")]),
            idempotencyKey: nil
        )
        XCTAssertEqual(empty.summary, "曲库里没找到「查无此歌」")
        do {
            _ = try await adapter.perform(
                tool: "music.play", args: .object(["query": .string("不存在")]),
                idempotencyKey: nil
            )
            XCTFail("找不到应当抛错")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
            XCTAssertTrue(error.message.contains("找不到这首歌"), error.message)
        }
    }

    func testMusicPlaylistsAndTracks() async throws {
        let runner = RecordingCommandRunner { args, executable in
            XCTAssertEqual(executable, "/usr/bin/osascript")
            let script = args[1]
            if script.contains("set smartFlag") {
                return (
                    0,
                    "通勤\u{1F}2\u{1F}false\u{1E}最近喜欢\u{1F}0\u{1F}true\u{1E}",
                    ""
                )
            }
            if script.contains("set tAlbum") {
                if args.contains("不存在的歌单") { return (0, "notfound", "") }
                return (
                    0,
                    "ok\u{1F}3\u{1F}晴天\u{1F}周杰伦\u{1F}叶惠美\u{1E}七里香\u{1F}周杰伦\u{1F}七里香\u{1E}",
                    ""
                )
            }
            return (0, "", "")
        }
        let adapter = MusicAdapter(runner: runner)

        let list = try await adapter.perform(
            tool: "music.playlists", args: .object(["limit": .int(10)]), idempotencyKey: nil
        )
        XCTAssertEqual(list.summary, "曲库有 2 个歌单")
        let playlists = list.content.data(using: .utf8)
            .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }?
            .objectValue?["playlists"]?.arrayValue ?? []
        XCTAssertEqual(playlists.count, 2)
        XCTAssertEqual(playlists[0]["name"]?.stringValue, "通勤")
        XCTAssertEqual(playlists[0]["track_count"]?.intValue, 2)
        XCTAssertEqual(playlists[0]["smart"]?.boolValue, false)
        XCTAssertEqual(playlists[1]["smart"]?.boolValue, true)
        XCTAssertEqual(runner.calls[0].arguments.last, "10")

        let tracks = try await adapter.perform(
            tool: "music.playlist_tracks",
            args: .object(["playlist": .string("通勤"), "limit": .int(20)]),
            idempotencyKey: nil
        )
        XCTAssertEqual(tracks.summary, "歌单「通勤」共 3 首（列出 2 首）")
        let parsedTracks = try XCTUnwrap(
            tracks.content.data(using: .utf8)
                .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        )
        XCTAssertEqual(parsedTracks["playlist"]?.stringValue, "通勤")
        XCTAssertEqual(parsedTracks["total"]?.intValue, 3)
        let songs = parsedTracks["songs"]?.arrayValue ?? []
        XCTAssertEqual(songs.count, 2)
        XCTAssertEqual(songs[0]["title"]?.stringValue, "晴天")
        XCTAssertEqual(songs[0]["artist"]?.stringValue, "周杰伦")
        XCTAssertEqual(songs[0]["album"]?.stringValue, "叶惠美")
        XCTAssertEqual(Array(runner.calls.last?.arguments.suffix(2) ?? []), ["通勤", "20"])

        // 空歌单措辞
        let emptyRunner = RecordingCommandRunner { _, _ in
            (0, "ok\u{1F}0\u{1F}", "")
        }
        let empty = try await MusicAdapter(runner: emptyRunner).perform(
            tool: "music.playlist_tracks", args: .object(["playlist": .string("空歌单")]),
            idempotencyKey: nil
        )
        XCTAssertEqual(empty.summary, "歌单「空歌单」是空的")

        do {
            _ = try await adapter.perform(
                tool: "music.playlist_tracks",
                args: .object(["playlist": .string("不存在的歌单")]),
                idempotencyKey: nil
            )
            XCTFail("找不到歌单应抛错")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
            XCTAssertTrue(error.message.contains("找不到歌单"), error.message)
        }
    }

    func testMusicCreatePlaylistWithSongs() async throws {
        let runner = RecordingCommandRunner { args, _ in
            let script = args[1]
            if script.contains("make new user playlist") {
                if args.last == "通勤" { return (0, "exists", "") }
                return (0, "ok\u{1F}\(args.last ?? "")\u{1F}0", "")
            }
            if script.contains("duplicate tgt to pl") {
                return (
                    0,
                    "ok\u{1F}1\u{1F}1\u{1F}1\u{1F}2\u{1D}晴天\u{1F}周杰伦\u{1E}\u{1D}七里香\u{1F}周杰伦\u{1E}\u{1D}不存在\u{1F}\u{1E}",
                    ""
                )
            }
            return (0, "", "")
        }
        let adapter = MusicAdapter(runner: runner)

        let created = try await adapter.perform(
            tool: "music.create_playlist",
            args: .object([
                "name": .string("跑步歌单"),
                "songs": .array([
                    .object(["query": .string("晴天"), "artist": .string("周杰伦")]),
                    .string("七里香"),
                    .object(["query": .string("不存在")]),
                ]),
            ]),
            idempotencyKey: nil
        )
        XCTAssertEqual(created.summary, "音乐：新建歌单「跑步歌单」，加了 1 首，1 首已在歌单，1 首没找到")
        XCTAssertEqual(created.verified, "applied")
        let parsed = try XCTUnwrap(
            created.content.data(using: .utf8)
                .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        )
        XCTAssertEqual(parsed["action"]?.stringValue, "create_playlist")
        XCTAssertEqual(parsed["playlist"]?.stringValue, "跑步歌单")
        XCTAssertEqual(parsed["added"]?.arrayValue?.first?["title"]?.stringValue, "晴天")
        XCTAssertEqual(parsed["already"]?.arrayValue?.first?["artist"]?.stringValue, "周杰伦")
        XCTAssertEqual(parsed["missing"]?.arrayValue?.first?["title"]?.stringValue, "不存在")
        XCTAssertEqual(parsed["track_count"]?.intValue, 2)
        // argv 按歌名 / 歌手成对传递（业务文本不拼进脚本）
        XCTAssertEqual(
            Array(runner.calls.last?.arguments.suffix(7) ?? []),
            ["跑步歌单", "晴天", "周杰伦", "七里香", "", "不存在", ""]
        )

        let empty = try await adapter.perform(
            tool: "music.create_playlist", args: .object(["name": .string("空歌单")]),
            idempotencyKey: nil
        )
        XCTAssertEqual(empty.summary, "音乐：新建了歌单「空歌单」")
        XCTAssertEqual(empty.verified, "applied")
        XCTAssertTrue(runner.calls.last?.arguments[1].contains("make new user playlist") == true)

        do {
            _ = try await adapter.perform(
                tool: "music.create_playlist", args: .object(["name": .string("通勤")]),
                idempotencyKey: nil
            )
            XCTFail("同名歌单应抛错")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
            XCTAssertTrue(error.message.contains("已经有同名歌单"), error.message)
        }

        let callsBefore = runner.calls.count
        do {
            _ = try await adapter.perform(
                tool: "music.create_playlist",
                args: .object(["name": .string("坏参数"), "songs": .array([.int(1)])]),
                idempotencyKey: nil
            )
            XCTFail("非法 songs 应抛错")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
        }
        XCTAssertEqual(runner.calls.count, callsBefore, "参数非法不该调脚本")
    }

    func testMusicAddRemoveAndDeletePlaylist() async throws {
        let runner = RecordingCommandRunner { args, _ in
            let script = args[1]
            if script.contains("duplicate tgt to pl") {
                if args.contains("无此歌单") { return (0, "noplaylist", "") }
                if args.contains("智能歌单") { return (0, "smart", "") }
                return (
                    0,
                    "ok\u{1F}1\u{1F}1\u{1F}1\u{1F}2\u{1D}晴天\u{1F}周杰伦\u{1E}\u{1D}七里香\u{1F}周杰伦\u{1E}\u{1D}不存在\u{1F}\u{1E}",
                    ""
                )
            }
            if script.contains("delete tgt") {
                if args.contains("无此歌单") { return (0, "noplaylist", "") }
                if args.contains("智能歌单") { return (0, "smart", "") }
                return (
                    0,
                    "ok\u{1F}1\u{1F}1\u{1F}1\u{1D}晴天\u{1F}周杰伦\u{1E}\u{1D}不存在\u{1F}\u{1E}",
                    ""
                )
            }
            if script.contains("delete pl") {
                if args.contains("无此歌单") { return (0, "noplaylist", "") }
                if args.contains("智能歌单") { return (0, "smart", "") }
                return (0, "ok", "")
            }
            return (0, "", "")
        }
        let adapter = MusicAdapter(runner: runner)

        let added = try await adapter.perform(
            tool: "music.add_to_playlist",
            args: .object([
                "playlist": .string("通勤"),
                "songs": .array([.object(["query": .string("晴天"), "artist": .string("周杰伦")])]),
            ]),
            idempotencyKey: nil
        )
        XCTAssertEqual(added.summary, "音乐：歌单「通勤」加了 1 首，1 首已在歌单，1 首没找到")
        let addedJSON = try XCTUnwrap(
            added.content.data(using: .utf8)
                .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        )
        XCTAssertEqual(addedJSON["action"]?.stringValue, "add_to_playlist")
        XCTAssertEqual(addedJSON["added"]?.arrayValue?.first?["title"]?.stringValue, "晴天")
        XCTAssertEqual(addedJSON["already"]?.arrayValue?.count, 1)
        XCTAssertEqual(addedJSON["missing"]?.arrayValue?.count, 1)

        do {
            _ = try await adapter.perform(
                tool: "music.add_to_playlist",
                args: .object([
                    "playlist": .string("无此歌单"),
                    "songs": .array([.string("晴天")]),
                ]),
                idempotencyKey: nil
            )
            XCTFail("找不到歌单应抛错")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
            XCTAssertTrue(error.message.contains("找不到歌单"), error.message)
        }

        do {
            _ = try await adapter.perform(
                tool: "music.add_to_playlist",
                args: .object([
                    "playlist": .string("智能歌单"),
                    "songs": .array([.string("晴天")]),
                ]),
                idempotencyKey: nil
            )
            XCTFail("智能歌单应拒绝")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
            XCTAssertTrue(error.message.contains("智能歌单"), error.message)
        }

        do {
            _ = try await adapter.perform(
                tool: "music.add_to_playlist",
                args: .object(["playlist": .string("通勤")]),
                idempotencyKey: nil
            )
            XCTFail("缺 songs 应抛错")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
            XCTAssertTrue(error.message.contains("songs"), error.message)
        }

        let removed = try await adapter.perform(
            tool: "music.remove_from_playlist",
            args: .object([
                "playlist": .string("通勤"),
                "songs": .array([.string("晴天"), .string("不存在")]),
            ]),
            idempotencyKey: nil
        )
        XCTAssertEqual(removed.summary, "音乐：从歌单「通勤」移出了 1 首，1 首没找到")
        let removedJSON = try XCTUnwrap(
            removed.content.data(using: .utf8)
                .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        )
        XCTAssertEqual(removedJSON["action"]?.stringValue, "remove_from_playlist")
        XCTAssertEqual(removedJSON["removed"]?.arrayValue?.first?["title"]?.stringValue, "晴天")
        XCTAssertEqual(removedJSON["missing"]?.arrayValue?.count, 1)
        XCTAssertEqual(removedJSON["track_count"]?.intValue, 1)

        let deleted = try await adapter.perform(
            tool: "music.delete_playlist", args: .object(["playlist": .string("跑步歌单")]),
            idempotencyKey: nil
        )
        XCTAssertEqual(deleted.summary, "音乐：删了歌单「跑步歌单」")
        XCTAssertEqual(deleted.verified, "gone")

        do {
            _ = try await adapter.perform(
                tool: "music.delete_playlist", args: .object(["playlist": .string("无此歌单")]),
                idempotencyKey: nil
            )
            XCTFail("找不到歌单应抛错")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
            XCTAssertTrue(error.message.contains("找不到歌单"), error.message)
        }
    }

    /// 真机语法门禁：用系统 `osacompile` 编译全部音乐脚本（不执行、不碰自动化权限）。
    /// 之前假 runner 单测只断言调用参数，没发现 `st` 是 Music 字典保留词导致 5 个脚本全编译不过。
    func testMusicScriptsCompileWithOSACompiler() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/osacompile") else {
            throw XCTSkip("本机没有 /usr/bin/osacompile")
        }
        let scripts: [(String, String)] = [
            ("nowPlaying", MusicAdapter.nowPlayingScript),
            ("search", MusicAdapter.searchScript),
            ("playlists", MusicAdapter.playlistsScript),
            ("playlistTracks", MusicAdapter.playlistTracksScript),
            ("play", MusicAdapter.playScript),
            ("playPause", MusicAdapter.playPauseScript),
            ("next", MusicAdapter.nextScript),
            ("previous", MusicAdapter.previousScript),
            ("createPlaylist", MusicAdapter.createPlaylistScript),
            ("addToPlaylist", MusicAdapter.addToPlaylistScript),
            ("removeFromPlaylist", MusicAdapter.removeFromPlaylistScript),
            ("deletePlaylist", MusicAdapter.deletePlaylistScript),
        ]
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mangoz-music-scripts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, script) in scripts {
            let source = dir.appendingPathComponent("\(name).applescript")
            let output = dir.appendingPathComponent("\(name).scpt")
            try script.write(to: source, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
            process.arguments = ["-o", output.path, source.path]
            let errPipe = Pipe()
            process.standardError = errPipe
            process.standardOutput = Pipe()
            try process.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let detail = String(decoding: errData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard process.terminationStatus != 0 else { continue }
            // 只把「脚本语法错」判红；CI runner 可能没有「音乐」App / 无法加载其脚本字典
            // （osacompile 报 Unable to find application / Application isn't running / 权限等），
            // 这类宿主环境问题跳过，否则门禁会被没有 Music 的无头环境误伤。
            let lower = detail.lowercased()
            let isSyntaxError = lower.contains("expected")
                || lower.contains("syntax")
                || detail.contains("预期")
                || detail.contains("语法")
            if !isSyntaxError {
                throw XCTSkip("本机环境无法编译音乐脚本（\(name)）：\(detail)")
            }
            XCTFail("音乐脚本 \(name) 语法错误：\(detail)")
        }
    }

    func testShortcutsListRunAndErrors() async throws {
        let runner = RecordingCommandRunner { args, executable in
            XCTAssertEqual(executable, "/usr/bin/shortcuts")
            if args == ["list"] {
                return (0, "早上好\n\n晚间复盘\n", "")
            }
            if args == ["run", "早上好"] {
                return (0, "", "")
            }
            if args == ["run", "不存在"] {
                return (1, "", "Error: Couldn't find shortcut '不存在'")
            }
            return (1, "", "Error: permission denied (-1743)")
        }
        let adapter = ShortcutsAdapter(runner: runner)
        let list = try await adapter.perform(
            tool: "shortcuts.list", args: .object([:]), idempotencyKey: nil
        )
        let items = ConnectorPlan.readItems(from: list.content)
        XCTAssertEqual(items.map { $0.string("name") }, ["早上好", "晚间复盘"])
        XCTAssertEqual(list.summary, "看了快捷指令 · 2 个")

        let run = try await adapter.perform(
            tool: "shortcuts.run", args: .object(["name": .string("早上好")]),
            idempotencyKey: nil
        )
        XCTAssertEqual(run.verified, "ran")
        XCTAssertEqual(run.summary, "运行了快捷指令 早上好")

        do {
            _ = try await adapter.perform(
                tool: "shortcuts.run", args: .object(["name": .string("不存在")]),
                idempotencyKey: nil
            )
            XCTFail("找不到快捷指令应 argsInvalid")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
            XCTAssertTrue(error.message.contains("找不到快捷指令"), error.message)
        }

        do {
            _ = try await adapter.perform(
                tool: "shortcuts.run", args: .object(["name": .string("别的")]),
                idempotencyKey: nil
            )
            XCTFail("权限拒绝应 authFailed")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .connectorExpired)
            XCTAssertTrue(error.message.contains("系统自动化权限被关了"), error.message)
        }
    }

    // MARK: - Safari

    func testSafariTabsAndCurrentPage() async throws {
        let runner = RecordingCommandRunner { args, _ in
            let script = args[1]
            if script.contains("oneLine") {
                return (
                    0,
                    "1\u{1F}1\u{1F}1\u{1F}MangoZ\u{1F}https://example.com/\n1\u{1F}2\u{1F}0\u{1F}文档\u{1F}https://example.com/docs\n",
                    ""
                )
            }
            if script.contains("current tab of front window") {
                return (0, "MangoZ\u{1F}https://example.com/\u{1F}欢迎页\n第二行", "")
            }
            return (0, "0", "")
        }
        let adapter = SafariAdapter(runner: runner)
        let tabs = try await adapter.perform(
            tool: "safari.list_tabs", args: .object([:]), idempotencyKey: nil
        )
        let items = ConnectorPlan.readItems(from: tabs.content)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0]["title"]?.stringValue, "MangoZ")
        XCTAssertEqual(items[0]["url"]?.stringValue, "https://example.com/")
        XCTAssertEqual(items[0]["active"]?.boolValue, true)
        XCTAssertEqual(items[1]["tab"]?.intValue, 2)
        XCTAssertEqual(items[1]["active"]?.boolValue, false)
        XCTAssertEqual(tabs.summary, "看了 Safari 标签页 · 2 个")

        let page = try await adapter.perform(
            tool: "safari.current_page", args: .object([:]), idempotencyKey: nil
        )
        let pageItem = try XCTUnwrap(ConnectorPlan.readItems(from: page.content).first)
        XCTAssertEqual(pageItem["open"]?.boolValue, true)
        XCTAssertEqual(pageItem["title"]?.stringValue, "MangoZ")
        XCTAssertTrue(pageItem["text"]?.stringValue?.contains("第二行") ?? false)
        XCTAssertEqual(pageItem["truncated"]?.boolValue, false)
        XCTAssertEqual(page.summary, "读了 Safari 当前网页：MangoZ")
    }

    func testSafariOpenURLValidationAndReadback() async throws {
        let runner = RecordingCommandRunner { args, _ in
            if args[1].contains("current tab of front window") {
                return (0, "MangoZ\u{1F}https://example.com/page\u{1F}正文", "")
            }
            return (0, "https://example.com/page", "")
        }
        let adapter = SafariAdapter(runner: runner)
        let args: JSONValue = .object(["url": .string("https://example.com/page")])
        let output = try await adapter.perform(
            tool: "safari.open_url", args: args, idempotencyKey: nil
        )
        XCTAssertEqual(output.externalID, "https://example.com/page")
        XCTAssertTrue(output.needsReadback)
        let verified = try await adapter.verifyAfterWrite(
            tool: "safari.open_url", args: args, output: output
        )
        XCTAssertTrue(verified)
        // argv 原样传 URL，不拼进脚本
        XCTAssertEqual(runner.calls[0].arguments.last, "https://example.com/page")

        XCTAssertTrue(SafariAdapter.isHTTPURL("https://example.com"))
        XCTAssertTrue(SafariAdapter.isHTTPURL("http://example.com/a?b=1"))
        XCTAssertFalse(SafariAdapter.isHTTPURL("file:///etc/passwd"))
        XCTAssertFalse(SafariAdapter.isHTTPURL("javascript:alert(1)"))
        XCTAssertFalse(SafariAdapter.isHTTPURL("ftp://example.com"))
        XCTAssertFalse(SafariAdapter.isHTTPURL("not a url"))
        for bad in ["", "not a url", "ftp://example.com", "file:///tmp/x"] {
            do {
                _ = try await adapter.perform(
                    tool: "safari.open_url", args: .object(["url": .string(bad)]),
                    idempotencyKey: nil
                )
                XCTFail("非法 URL 应 argsInvalid: \(bad)")
            } catch let error as ConnectorAdapterError {
                XCTAssertEqual(error.code, .argsInvalid, bad)
            }
        }

        // 没有窗口 → current_page 返回 open:false；打开后读回没窗口 → false
        let empty = SafariAdapter(runner: RecordingCommandRunner { _, _ in (0, "none", "") })
        let page = try await empty.perform(
            tool: "safari.current_page", args: .object([:]), idempotencyKey: nil
        )
        XCTAssertEqual(ConnectorPlan.readItems(from: page.content).first?["open"]?.boolValue, false)
        XCTAssertEqual(page.summary, "Safari 现在没有打开的窗口")
        let noneRunner = RecordingCommandRunner { _, _ in (0, "none", "") }
        let noneAdapter = SafariAdapter(runner: noneRunner)
        let noneVerified = try await noneAdapter.verifyAfterWrite(
            tool: "safari.open_url", args: args,
            output: ConnectorAdapterOutput(content: "{}", summary: "", externalID: "https://example.com/page")
        )
        XCTAssertFalse(noneVerified)
    }

    // MARK: - 地图

    func testMapsSearchAndDirectionsURLs() async throws {
        let runner = RecordingCommandRunner { _, _ in (0, "", "") }
        let adapter = MapsAdapter(runner: runner, mapsAvailable: { true })
        try await adapter.connectProbe()

        let search = try await adapter.perform(
            tool: "maps.search", args: .object(["query": .string("咖啡 店")]), idempotencyKey: nil
        )
        XCTAssertEqual(search.summary, "在地图里搜：咖啡 店")
        XCTAssertEqual(search.verified, "opened")
        XCTAssertFalse(search.needsReadback)
        XCTAssertEqual(runner.calls[0].executable, "/usr/bin/open")
        let opened = try XCTUnwrap(runner.calls[0].arguments.first)
        let searchComponents = try XCTUnwrap(URLComponents(string: opened))
        XCTAssertEqual(searchComponents.scheme, "maps")
        XCTAssertEqual(searchComponents.queryItems?.first { $0.name == "q" }?.value, "咖啡 店")

        let directions = try await adapter.perform(
            tool: "maps.directions",
            args: .object(["from": .string("家"), "to": .string("天安门"), "mode": .string("walking")]),
            idempotencyKey: nil
        )
        XCTAssertEqual(directions.summary, "在地图规划路线：家 → 天安门")
        let route = try XCTUnwrap(runner.calls[1].arguments.first)
        let routeItems = URLComponents(string: route)?.queryItems ?? []
        XCTAssertEqual(routeItems.first { $0.name == "saddr" }?.value, "家")
        XCTAssertEqual(routeItems.first { $0.name == "daddr" }?.value, "天安门")
        XCTAssertEqual(routeItems.first { $0.name == "dirflg" }?.value, "w")

        // 起点缺省 → 不传 saddr（地图按当前位置）；中文方式也接受
        let transit = try await adapter.perform(
            tool: "maps.directions",
            args: .object(["to": .string("机场"), "mode": .string("公交")]),
            idempotencyKey: nil
        )
        XCTAssertEqual(transit.summary, "在地图规划路线：当前位置 → 机场")
        let transitURL = try XCTUnwrap(runner.calls[2].arguments.first)
        XCTAssertNil(URLComponents(string: transitURL)?.queryItems?.first { $0.name == "saddr" })
        XCTAssertEqual(URLComponents(string: transitURL)?.queryItems?.first { $0.name == "dirflg" }?.value, "r")

        for (tool, args) in [
            ("maps.search", JSONValue.object([:])),
            ("maps.search", .object(["query": .string("   ")])),
            ("maps.directions", .object([:])),
            ("maps.directions", .object(["to": .string("机场"), "mode": .string("teleport")])),
        ] {
            do {
                _ = try await adapter.perform(tool: tool, args: args, idempotencyKey: nil)
                XCTFail("应 argsInvalid: \(tool) \(args)")
            } catch let error as ConnectorAdapterError {
                XCTAssertEqual(error.code, .argsInvalid)
            }
        }
        XCTAssertEqual(runner.calls.count, 3, "非法参数不调用 open")

        // 找不到地图 App → 连接探针报错
        let missing = MapsAdapter(runner: runner, mapsAvailable: { false })
        do {
            try await missing.connectProbe()
            XCTFail("应失败")
        } catch let error as ConnectorAdapterError {
            XCTAssertTrue(error.message.contains("找不到地图 App"), error.message)
        }

        // open 非 0 → failed
        let broken = MapsAdapter(
            runner: RecordingCommandRunner { _, _ in (1, "", "Unable to find application named 'Maps'") },
            mapsAvailable: { true }
        )
        do {
            _ = try await broken.perform(
                tool: "maps.search", args: .object(["query": .string("咖啡")]), idempotencyKey: nil
            )
            XCTFail("应失败")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .connectorWriteFailed)
            XCTAssertTrue(error.message.contains("打不开地图"), error.message)
        }
    }

    // MARK: - 天气

    private final class StubWeatherFetcher: WeatherFetching, @unchecked Sendable {
        typealias Handler = @Sendable (URL) -> (Int, String)
        private let lock = NSLock()
        private let handler: Handler
        private var recorded: [URL] = []

        init(handler: @escaping Handler) {
            self.handler = handler
        }

        var requests: [URL] {
            lock.withLock { recorded }
        }

        func fetch(_ url: URL) async throws -> (data: Data, statusCode: Int) {
            lock.withLock { recorded.append(url) }
            let (status, body) = handler(url)
            return (data: Data(body.utf8), statusCode: status)
        }
    }

    func testWeatherCurrentAndForecastParse() async throws {
        let fetcher = StubWeatherFetcher { url in
            if url.host == "geocoding-api.open-meteo.com" {
                return (200, #"{"results":[{"name":"北京","latitude":39.9075,"longitude":116.39723}]}"#)
            }
            if url.absoluteString.contains("current=") {
                return (200, #"{"current":{"time":"2026-12-24T09:00","temperature_2m":-3.4,"relative_humidity_2m":45,"apparent_temperature":-7.7,"weather_code":2,"wind_speed_10m":5.6}}"#)
            }
            return (200, #"{"daily":{"time":["2026-12-24","2026-12-25"],"weather_code":[3,61],"temperature_2m_max":[0.4,-1.3],"temperature_2m_min":[-4.3,-9.5],"precipitation_probability_max":[10,80]}}"#)
        }
        let adapter = WeatherAdapter(fetcher: fetcher)
        try await adapter.connectProbe()
        XCTAssertEqual(fetcher.requests.count, 1)
        let geocodeItems = try XCTUnwrap(
            URLComponents(url: fetcher.requests[0], resolvingAgainstBaseURL: false)?.queryItems
        )
        XCTAssertEqual(geocodeItems.first { $0.name == "name" }?.value, "北京")
        XCTAssertEqual(geocodeItems.first { $0.name == "language" }?.value, "zh")

        let now = try await adapter.perform(
            tool: "weather.current", args: .object(["city": .string("北京")]), idempotencyKey: nil
        )
        XCTAssertEqual(now.summary, "北京现在多云 -3°C（体感 -8°C，湿度 45%）")
        let item = try XCTUnwrap(ConnectorPlan.readItems(from: now.content).first)
        XCTAssertEqual(item["city"]?.stringValue, "北京")
        XCTAssertEqual(item["weather"]?.stringValue, "多云")
        XCTAssertEqual(item["temperature"]?.intValue, -3)
        XCTAssertEqual(item["feels_like"]?.intValue, -8)
        XCTAssertEqual(item["humidity"]?.intValue, 45)
        XCTAssertEqual(item["wind"]?.intValue, 6)
        XCTAssertEqual(item["observed_at"]?.stringValue, "2026-12-24T09:00")

        let forecast = try await adapter.perform(
            tool: "weather.forecast", args: .object(["city": .string("北京"), "days": .int(2)]),
            idempotencyKey: nil
        )
        XCTAssertEqual(forecast.summary, "查了北京未来 2 天天气")
        let days = ConnectorPlan.readItems(from: forecast.content)
        XCTAssertEqual(days.count, 2)
        XCTAssertEqual(days[0]["date"]?.stringValue, "2026-12-24")
        XCTAssertEqual(days[0]["weather"]?.stringValue, "阴")
        XCTAssertEqual(days[0]["high"]?.intValue, 0)
        XCTAssertEqual(days[0]["low"]?.intValue, -4)
        XCTAssertEqual(days[0]["rain_probability"]?.intValue, 10)
        XCTAssertEqual(days[1]["weather"]?.stringValue, "小雨")
        XCTAssertEqual(days[1]["rain_probability"]?.intValue, 80)

        // 请求参数：经纬度取 geocoding 结果、daily / forecast_days / timezone=auto
        let forecastURL = try XCTUnwrap(fetcher.requests.last)
        let forecastItems = try XCTUnwrap(
            URLComponents(url: forecastURL, resolvingAgainstBaseURL: false)?.queryItems
        )
        XCTAssertEqual(forecastURL.host, "api.open-meteo.com")
        XCTAssertEqual(forecastItems.first { $0.name == "latitude" }?.value, "39.9075")
        XCTAssertEqual(forecastItems.first { $0.name == "longitude" }?.value, "116.3972")
        XCTAssertEqual(forecastItems.first { $0.name == "forecast_days" }?.value, "2")
        XCTAssertEqual(forecastItems.first { $0.name == "timezone" }?.value, "auto")
        XCTAssertTrue(forecastItems.first { $0.name == "daily" }?.value?.contains("weather_code") ?? false)

        XCTAssertEqual(WeatherAdapter.weatherLabel(0), "晴")
        XCTAssertEqual(WeatherAdapter.weatherLabel(95), "雷阵雨")
        XCTAssertEqual(WeatherAdapter.weatherLabel(1234), "天气代码1234")
    }

    func testWeatherErrorsAndArgumentValidation() async throws {
        let emptyAdapter = WeatherAdapter(fetcher: StubWeatherFetcher { _ in (200, #"{"results":[]}"#) })
        do {
            _ = try await emptyAdapter.perform(
                tool: "weather.current", args: .object(["city": .string("不存在")]), idempotencyKey: nil
            )
            XCTFail("找不到城市应 argsInvalid")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .argsInvalid)
            XCTAssertTrue(error.message.contains("找不到这个城市"), error.message)
        }

        let badStatus = WeatherAdapter(fetcher: StubWeatherFetcher { _ in (503, "{}") })
        do {
            _ = try await badStatus.perform(
                tool: "weather.current", args: .object(["city": .string("北京")]), idempotencyKey: nil
            )
            XCTFail("503 应 failed")
        } catch let error as ConnectorAdapterError {
            XCTAssertEqual(error.code, .connectorWriteFailed)
            XCTAssertTrue(error.message.contains("天气服务返回 503"), error.message)
        }

        let brokenAdapter = WeatherAdapter(fetcher: StubWeatherFetcher { _ in (200, "not-json") })
        do {
            _ = try await brokenAdapter.perform(
                tool: "weather.forecast", args: .object(["city": .string("北京")]), idempotencyKey: nil
            )
            XCTFail("坏 JSON 应 failed")
        } catch let error as ConnectorAdapterError {
            XCTAssertTrue(error.message.contains("格式不对"), error.message)
        }

        let good = WeatherAdapter(fetcher: StubWeatherFetcher { _ in (200, #"{"results":[]}"#) })
        for args in [
            JSONValue.object([:]),
            .object(["city": .string("  ")]),
            .object(["city": .string(String(repeating: "长", count: 81))]),
        ] {
            do {
                _ = try await good.perform(tool: "weather.current", args: args, idempotencyKey: nil)
                XCTFail("缺 city 应 argsInvalid")
            } catch let error as ConnectorAdapterError {
                XCTAssertEqual(error.code, .argsInvalid)
            }
        }
    }
}
