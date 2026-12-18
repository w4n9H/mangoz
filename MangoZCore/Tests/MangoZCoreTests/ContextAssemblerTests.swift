import XCTest
import CryptoKit
@testable import MangoZCore

final class ContextAssemblerTests: XCTestCase {
    private let timeZone = TimeZone(secondsFromGMT: 8 * 3600)!

    private func date(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return components.date!
    }

    private func emptyProfile() -> String {
        """
        # 当前画像
        ## 关于你
        （暂无）
        ## 挂着的承诺
        （暂无）
        ## 人物
        （暂无）
        ## 程序
        （暂无）
        """
    }

    private func message(_ seq: Int64, role: String, text: String, turn: String = "t_0001") -> ProjectedMessage {
        ProjectedMessage(
            seq: seq, turn: turn, role: role, kind: "chat", text: text,
            ts: "2026-12-18T09:00:00.000+08:00", ctxHash: nil
        )
    }

    private func sha256Hex(_ messages: [ChatMessage]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(messages)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testEmptyHistoryExactPromptAndFiveBlocks() throws {
        let persona = try TestFixtures.loadPersona()
        let assembler = ContextAssembler(persona: persona)
        let now = date(year: 2026, month: 12, day: 18, hour: 9, minute: 31)
        let profile = emptyProfile()
        let ctx = assembler.build(
            input: "早", channel: "s", history: [], profile: profile, recalled: [], now: now, timeZone: timeZone
        )

        XCTAssertEqual(ctx.system, persona.stableText + "\n\n" + profile)
        XCTAssertEqual(ctx.systemVersion, "persona@v0.2+seed@v0.2")
        XCTAssertEqual(ctx.profile, profile)
        XCTAssertEqual(ctx.recallBlock, "")
        XCTAssertEqual(ctx.dynamic, "【此刻】2026-12-18 09:31 · 渠道 S\n\n【用户说】早")
        XCTAssertEqual(ctx.messages, [
            ChatMessage(role: "system", content: ctx.system),
            ChatMessage(role: "user", content: ctx.dynamic),
        ])
        XCTAssertTrue(ctx.history.isEmpty)
        XCTAssertEqual(ctx.blocks.map(\.name), ["persona", "profile", "recall", "history", "current"])
        XCTAssertEqual(ctx.blocks[0].tokens, ContextAssembler.estimateTokens(persona.stableText))
        XCTAssertEqual(ctx.blocks[1].tokens, ContextAssembler.estimateTokens(profile))
        XCTAssertEqual(ctx.blocks[2].tokens, 0)
        XCTAssertEqual(ctx.blocks[3].tokens, 0)
        XCTAssertEqual(ctx.blocks[4].tokens, ContextAssembler.estimateTokens(ctx.dynamic))
        XCTAssertFalse(ctx.dynamic.contains("【想起的事】"), "0 命中不出现【想起的事】")
    }

    func testChannelRenderedUppercase() throws {
        let assembler = ContextAssembler(persona: try TestFixtures.loadPersona())
        let now = date(year: 2026, month: 12, day: 18, hour: 14, minute: 5)
        let ctx = assembler.build(
            input: "在吗", channel: "m", history: [], profile: emptyProfile(), now: now, timeZone: timeZone
        )
        XCTAssertEqual(ctx.dynamic, "【此刻】2026-12-18 14:05 · 渠道 M\n\n【用户说】在吗")
        XCTAssertEqual(ctx.input, "在吗")
        XCTAssertEqual(ctx.messages.last, ChatMessage(role: "user", content: ctx.dynamic))
    }

    func testHashIsSha256OfMessagesAndStable() throws {
        let assembler = ContextAssembler(persona: try TestFixtures.loadPersona())
        let now = date(year: 2026, month: 12, day: 18, hour: 9, minute: 31)
        let profile = emptyProfile()
        let a = assembler.build(input: "早", channel: "s", history: [], profile: profile, now: now, timeZone: timeZone)
        let b = assembler.build(input: "早", channel: "s", history: [], profile: profile, now: now, timeZone: timeZone)
        XCTAssertEqual(a.hash, b.hash)
        XCTAssertEqual(a.hash.count, 64)
        XCTAssertEqual(a.hash, try sha256Hex(a.messages))

        let differentInput = assembler.build(input: "晚", channel: "s", history: [], profile: profile, now: now, timeZone: timeZone)
        XCTAssertNotEqual(a.hash, differentInput.hash)

        let differentProfile = assembler.build(
            input: "早", channel: "s", history: [], profile: "# 当前画像\n（x）", now: now, timeZone: timeZone
        )
        XCTAssertNotEqual(a.hash, differentProfile.hash, "hash 覆盖画像")

        let called = assembler.build(
            input: "早", channel: "s", history: [], profile: profile,
            recalled: [TestFixtures.hit()], now: now, timeZone: timeZone
        )
        XCTAssertNotEqual(a.hash, called.hash, "hash 覆盖召回")

        let later = assembler.build(
            input: "早", channel: "s", history: [], profile: profile,
            now: date(year: 2026, month: 12, day: 18, hour: 9, minute: 32), timeZone: timeZone
        )
        XCTAssertNotEqual(a.hash, later.hash)

        let otherChannel = assembler.build(
            input: "早", channel: "m", history: [], profile: profile, now: now, timeZone: timeZone
        )
        XCTAssertNotEqual(a.hash, otherChannel.hash)
    }

    func testStablePrefixBytesIdenticalAcrossDifferentInputsAndRecalls() throws {
        let persona = try TestFixtures.loadPersona()
        let assembler = ContextAssembler(persona: persona)
        let now = date(year: 2026, month: 12, day: 18, hour: 15, minute: 31)
        let ctx1 = assembler.build(
            input: "我爱喝什么", channel: "s",
            history: [message(2, role: "user", text: "我爱拿铁")],
            profile: "# 当前画像\n## 关于你\n- 咖啡：爱拿铁（user_said · seq 2 · 2026-12-18）\n## 挂着的承诺\n（暂无）\n## 人物\n（暂无）\n## 程序\n（暂无）",
            recalled: [
                TestFixtures.hit(refID: "2", seq: 2, quote: "我爱拿铁"),
                TestFixtures.hit(kind: .fact, refID: "f_3", seq: 2, quote: "爱拿铁", evidence: true),
            ],
            now: now, timeZone: timeZone
        )
        let ctx2 = assembler.build(
            input: "帮我写个周报", channel: "m", history: [],
            profile: emptyProfile(),
            recalled: [],
            now: now, timeZone: timeZone
        )
        XCTAssertEqual(String(ctx1.system.prefix(persona.stableText.count)), persona.stableText)
        XCTAssertEqual(String(ctx2.system.prefix(persona.stableText.count)), persona.stableText)
        let bytes1 = Array(ctx1.system.utf8.prefix(persona.stableText.utf8.count))
        let bytes2 = Array(ctx2.system.utf8.prefix(persona.stableText.utf8.count))
        XCTAssertEqual(bytes1, bytes2, "同版本两个不同请求的稳定前缀逐字节相同")
    }

    func testBlocksExactlyFiveNamesInOrder() throws {
        let assembler = ContextAssembler(persona: try TestFixtures.loadPersona())
        let ctx = assembler.build(
            input: "早", channel: "s",
            history: [message(2, role: "user", text: "我爱拿铁")],
            profile: emptyProfile(),
            recalled: [TestFixtures.hit(refID: "2", seq: 2)],
            now: date(year: 2026, month: 12, day: 18, hour: 9, minute: 31), timeZone: timeZone
        )
        XCTAssertEqual(ctx.blocks.map(\.name), ["persona", "profile", "recall", "history", "current"])
        XCTAssertEqual(ctx.blocks.count, 5)
        XCTAssertEqual(ctx.blocks[2].tokens, ContextAssembler.estimateTokens(ctx.recallBlock))
        XCTAssertGreaterThan(ctx.blocks[2].tokens, 0)
    }

    func testRecallLinesFormatAndSixOriginLabels() {
        let ts = "2026-12-18T15:31:00.000+08:00"
        let hits = [
            TestFixtures.hit(kind: .message, refID: "12", seq: 12, ts: ts, quote: "我爱拿铁", origin: .userSaid, weight: 1, evidence: true),
            TestFixtures.hit(kind: .fact, refID: "f_1", seq: 13, ts: ts, quote: "天气晴", origin: .toolOutput, weight: 1, evidence: true),
            TestFixtures.hit(kind: .fact, refID: "f_2", seq: 14, ts: ts, quote: "爱喝燕麦拿铁", origin: .inference, weight: 0.4, evidence: false),
            TestFixtures.hit(kind: .message, refID: "15", seq: 15, ts: ts, quote: "我记住了", origin: .assistantSaid, weight: 0.6, evidence: false),
            TestFixtures.hit(kind: .episode, refID: "ep_1", seq: 16, ts: ts, quote: "聊拿铁", origin: .episode, weight: 1, evidence: false),
            TestFixtures.hit(kind: .procedure, refID: "pr_1", seq: 17, ts: ts, quote: "冲拿铁：先热奶", origin: .procedure, weight: 1, evidence: false),
        ]
        let block = ContextAssembler.recallBlock(hits)
        XCTAssertEqual(block, """
        【想起的事】
        - [seq 12 · 12-18 15:31 · 你说过] 我爱拿铁
        - [seq 13 · 12-18 15:31 · 查到] 天气晴
        - [seq 14 · 12-18 15:31 · 推断] 爱喝燕麦拿铁（推测，待核）
        - [seq 15 · 12-18 15:31 · 她之前说过 ⚠︎非证据] 我记住了
        - [seq 16 · 12-18 15:31 · 摘要] 聊拿铁
        - [seq 17 · 12-18 15:31 · 做法] 冲拿铁：先热奶
        """)
        XCTAssertEqual(ContextAssembler.recallBlock([]), "")
    }

    func testRecallSectionAppearsBetweenMomentAndUserSay() throws {
        let assembler = ContextAssembler(persona: try TestFixtures.loadPersona())
        let now = date(year: 2026, month: 12, day: 18, hour: 15, minute: 31)
        let hit = TestFixtures.hit(refID: "12", seq: 12, quote: "我爱拿铁")
        let ctx = assembler.build(
            input: "我爱喝什么", channel: "m", history: [], profile: emptyProfile(),
            recalled: [hit], now: now, timeZone: timeZone
        )
        XCTAssertEqual(ctx.dynamic, """
        【此刻】2026-12-18 15:31 · 渠道 M

        【想起的事】
        - [seq 12 · 12-18 15:31 · 你说过] 我爱拿铁

        【用户说】我爱喝什么
        """)
        XCTAssertTrue(ctx.recallBlock.hasPrefix("【想起的事】\n"))
    }

    func testHistoryKeepsLastTenTurns() throws {
        let assembler = ContextAssembler(persona: try TestFixtures.loadPersona())
        var history: [ProjectedMessage] = []
        for turn in 1...12 {
            history.append(message(Int64(turn * 2 - 1), role: "user", text: "u\(turn)"))
            history.append(message(Int64(turn * 2), role: "assistant", text: "a\(turn)"))
        }
        let now = date(year: 2026, month: 12, day: 18, hour: 9, minute: 31)
        let ctx = assembler.build(
            input: "新一句", channel: "s", history: history, profile: emptyProfile(), now: now, timeZone: timeZone
        )
        XCTAssertEqual(ctx.history.count, 20)
        XCTAssertEqual(ctx.history.first, ChatMessage(role: "user", content: "u3"))
        XCTAssertEqual(ctx.history.last, ChatMessage(role: "assistant", content: "a12"))
        XCTAssertEqual(ctx.messages.count, 22)
        XCTAssertEqual(ctx.messages.first?.role, "system")
        XCTAssertEqual(ctx.messages.last?.role, "user")

        let short = Array(history.prefix(6))
        let shortCtx = assembler.build(
            input: "新一句", channel: "s", history: short, profile: emptyProfile(), now: now, timeZone: timeZone
        )
        XCTAssertEqual(shortCtx.history.count, 6)
    }

    func testHistoryBlockTokensCoverAllHistory() throws {
        let history = [
            message(1, role: "user", text: "今天有点累"),
            message(2, role: "assistant", text: "那就早点睡。"),
        ]
        let ctx = ContextAssembler(persona: try TestFixtures.loadPersona()).build(
            input: "好", channel: "s", history: history, profile: emptyProfile(),
            now: date(year: 2026, month: 12, day: 18, hour: 21, minute: 0), timeZone: timeZone
        )
        let historyChars = "今天有点累".count + 1 + "那就早点睡。".count
        XCTAssertEqual(ctx.blocks[3].tokens, (historyChars + 3) / 4)
        XCTAssertEqual(ctx.history, [
            ChatMessage(role: "user", content: "今天有点累"),
            ChatMessage(role: "assistant", content: "那就早点睡。"),
        ])
    }
}
