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
        ## 习惯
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

    func testEmptyHistoryExactPromptAndSevenBlocks() throws {
        let persona = try TestFixtures.loadPersona()
        let assembler = ContextAssembler(persona: persona)
        let now = date(year: 2026, month: 12, day: 18, hour: 9, minute: 31)
        let profile = emptyProfile()
        let ctx = assembler.build(
            input: "早", channel: "s", history: [], profile: profile, recalled: [], now: now, timeZone: timeZone
        )

        XCTAssertEqual(ctx.system, persona.stableText + "\n\n" + profile)
        XCTAssertEqual(ctx.systemVersion, "persona@v0.3+seed@v0.3")
        XCTAssertEqual(ctx.profile, profile)
        XCTAssertEqual(ctx.recallBlock, "")
        XCTAssertEqual(ctx.toolsBlock, "")
        XCTAssertNil(ctx.toolsDigest)
        XCTAssertEqual(ctx.recentBlock, "")
        XCTAssertEqual(ctx.cardsBlock, "")
        XCTAssertEqual(ctx.dynamic, "【此刻】2026-12-18 09:31 · 渠道 S\n\n【用户说】早")
        XCTAssertEqual(ctx.messages, [
            ChatMessage(role: "system", content: ctx.system),
            ChatMessage(role: "user", content: ctx.dynamic),
        ])
        XCTAssertTrue(ctx.history.isEmpty)
        XCTAssertEqual(ctx.blocks.map(\.name), ["persona", "tools", "profile", "recall", "history", "recent", "current"])
        XCTAssertEqual(ctx.blocks[0].tokens, ContextAssembler.estimateTokens(persona.stableText))
        XCTAssertEqual(ctx.blocks[1].tokens, 0)
        XCTAssertEqual(ctx.blocks[2].tokens, ContextAssembler.estimateTokens(profile))
        XCTAssertEqual(ctx.blocks[3].tokens, 0)
        XCTAssertEqual(ctx.blocks[4].tokens, 0)
        XCTAssertEqual(ctx.blocks[5].tokens, 0)
        XCTAssertEqual(ctx.blocks[6].tokens, ContextAssembler.estimateTokens(ctx.dynamic))
        XCTAssertFalse(ctx.dynamic.contains("【想起的事】"), "0 命中不出现【想起的事】")
    }

    func testToolsContextJoinsStableLayerAndDrivesSystemVersion() throws {
        let persona = try TestFixtures.loadPersona()
        let assembler = ContextAssembler(persona: persona)
        let now = date(year: 2026, month: 12, day: 18, hour: 9, minute: 31)
        let profile = emptyProfile()
        let tools = ToolsContext(
            conventions: ToolRegistry.conventions(webEnabled: false),
            digest: ToolRegistry.digest(webEnabled: false)
        )
        let ctx = assembler.build(
            input: "早", channel: "s", history: [], profile: profile, now: now,
            timeZone: timeZone, tools: tools
        )
        XCTAssertEqual(ctx.toolsBlock, tools.conventions)
        XCTAssertEqual(ctx.toolsDigest, tools.digest)
        XCTAssertEqual(ctx.systemVersion, "persona@v0.3+seed@v0.3+tools@\(tools.digest.prefix(8))")
        XCTAssertEqual(ctx.system, persona.stableText + "\n\n" + tools.conventions + "\n\n" + profile)
        XCTAssertEqual(ctx.blocks.map(\.name), ["persona", "tools", "profile", "recall", "history", "recent", "current"])
        XCTAssertEqual(ctx.blocks[1].tokens, ContextAssembler.estimateTokens(tools.conventions))
        XCTAssertGreaterThan(ctx.blocks[1].tokens, 0)
        // 稳定前缀（persona.stableText）逐字节不变；同 digest 的 systemVersion 不变
        XCTAssertEqual(String(ctx.system.prefix(persona.stableText.count)), persona.stableText)

        let otherTools = ToolsContext(
            conventions: ToolRegistry.conventions(webEnabled: true),
            digest: ToolRegistry.digest(webEnabled: true)
        )
        let other = assembler.build(
            input: "早", channel: "s", history: [], profile: profile, now: now,
            timeZone: timeZone, tools: otherTools
        )
        XCTAssertNotEqual(other.systemVersion, ctx.systemVersion, "digest 变了才换 system_version")
        XCTAssertEqual(String(other.system.prefix(persona.stableText.count)), persona.stableText)
        XCTAssertNotEqual(other.hash, ctx.hash)
    }

    func testRecentToolResultsAndOpenCardsRenderInOrder() throws {
        let assembler = ContextAssembler(persona: try TestFixtures.loadPersona())
        let now = date(year: 2026, month: 12, day: 18, hour: 9, minute: 31)
        let recent = [
            RecentToolResult(seq: 12, tool: "read", status: .ok, summary: "读了 3 行"),
            RecentToolResult(seq: 14, tool: "web_fetch", status: .error, summary: "多行\n摘要  带空格"),
        ]
        let cards = [
            OpenCardSummary(
                id: "appr_1", tool: "write", status: .requested,
                title: "写文件 · 工作区外", expiresAt: "2026-12-18T10:03:10.000+08:00"
            ),
            OpenCardSummary(
                id: "appr_2", tool: "trash", status: .expired,
                title: "移到回收站", expiresAt: "2026-12-18T09:00:00.000+08:00"
            ),
            OpenCardSummary(
                id: "appr_3", tool: "shell_run", status: .rejected,
                title: "跑命令 · 确认", expiresAt: "2026-12-18T08:00:00.000+08:00"
            ),
        ]
        let hit = TestFixtures.hit(refID: "12", seq: 12, quote: "我爱拿铁")
        let ctx = assembler.build(
            input: "继续", channel: "s", history: [], profile: emptyProfile(),
            recalled: [hit], now: now, timeZone: timeZone, recent: recent, cards: cards
        )
        XCTAssertEqual(ctx.recentBlock, """
        【最近的工具结果】
        - [seq 12 · read · ok] 读了 3 行
        - [seq 14 · web_fetch · error] 多行 摘要  带空格
        """)
        XCTAssertEqual(ctx.cardsBlock, """
        【挂着的卡】
        - [挂起 · write · appr_1] 写文件 · 工作区外（等你确认，过期 2026-12-18 10:03）
        - [刚过期 · trash · appr_2] 移到回收站（没做成，别重复提）
        - [被拒 · shell_run · appr_3] 跑命令 · 确认（24 小时内被拒，别换个说法再问）
        """)
        XCTAssertEqual(ctx.dynamic, """
        【此刻】2026-12-18 09:31 · 渠道 S

        【最近的工具结果】
        - [seq 12 · read · ok] 读了 3 行
        - [seq 14 · web_fetch · error] 多行 摘要  带空格

        【挂着的卡】
        - [挂起 · write · appr_1] 写文件 · 工作区外（等你确认，过期 2026-12-18 10:03）
        - [刚过期 · trash · appr_2] 移到回收站（没做成，别重复提）
        - [被拒 · shell_run · appr_3] 跑命令 · 确认（24 小时内被拒，别换个说法再问）

        【想起的事】
        - [seq 12 · 12-18 15:31 · 你说过] 我爱拿铁

        【用户说】继续
        """)
        let recentText = ctx.recentBlock + "\n\n" + ctx.cardsBlock
        XCTAssertEqual(ctx.blocks[5].tokens, ContextAssembler.estimateTokens(recentText))
        XCTAssertGreaterThan(ctx.blocks[5].tokens, 0)

        // 空列表不出现标题
        let plain = assembler.build(
            input: "早", channel: "s", history: [], profile: emptyProfile(), now: now, timeZone: timeZone
        )
        XCTAssertFalse(plain.dynamic.contains("【最近的工具结果】"))
        XCTAssertFalse(plain.dynamic.contains("【挂着的卡】"))
        XCTAssertEqual(ContextAssembler.recentBlock([]), "")
        XCTAssertEqual(ContextAssembler.cardsBlock([]), "")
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
            profile: "# 当前画像\n## 关于你\n- 咖啡：爱拿铁（user_said · seq 2 · 2026-12-18）\n## 挂着的承诺\n（暂无）\n## 人物\n（暂无）\n## 习惯\n（暂无）",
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

    func testBlocksExactlySevenNamesInOrder() throws {
        let assembler = ContextAssembler(persona: try TestFixtures.loadPersona())
        let ctx = assembler.build(
            input: "早", channel: "s",
            history: [message(2, role: "user", text: "我爱拿铁")],
            profile: emptyProfile(),
            recalled: [TestFixtures.hit(refID: "2", seq: 2)],
            now: date(year: 2026, month: 12, day: 18, hour: 9, minute: 31), timeZone: timeZone
        )
        XCTAssertEqual(ctx.blocks.map(\.name), ["persona", "tools", "profile", "recall", "history", "recent", "current"])
        XCTAssertEqual(ctx.blocks.count, 7)
        XCTAssertEqual(ctx.blocks[3].tokens, ContextAssembler.estimateTokens(ctx.recallBlock))
        XCTAssertGreaterThan(ctx.blocks[3].tokens, 0)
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
        XCTAssertEqual(ctx.blocks[4].tokens, (historyChars + 3) / 4)
        XCTAssertEqual(ctx.history, [
            ChatMessage(role: "user", content: "今天有点累"),
            ChatMessage(role: "assistant", content: "那就早点睡。"),
        ])
    }

    // MARK: - P4.5 醒来回合注入（并入 current 块；稳定层 / 七块名 / 用户路径字节不变）

    func testWakeInjectionMergesIntoCurrentWithoutTouchingStableLayer() throws {
        let persona = try TestFixtures.loadPersona()
        let assembler = ContextAssembler(persona: persona)
        let now = date(year: 2026, month: 12, day: 21, hour: 14, minute: 30)
        let profile = emptyProfile()
        let tools = ToolsContext(
            conventions: ToolRegistry.conventions(webEnabled: false),
            digest: ToolRegistry.digest(webEnabled: false)
        )
        let wake = WakeInjection(
            path: .selfScheduled, wakeID: "wk_1", originSeq: 12, fireSeq: 20,
            because: "看 CI", check: "CI 跑完没有", evidenceSeqs: [3], quietOnly: false,
            prospectiveID: "p_ci"
        )
        let ctx = assembler.build(
            input: "", channel: "wake", history: [], profile: profile,
            now: now, timeZone: timeZone, tools: tools, wake: wake
        )
        let baseline = assembler.build(
            input: "", channel: "s", history: [], profile: profile,
            now: now, timeZone: timeZone, tools: tools
        )

        XCTAssertEqual(ctx.system, baseline.system, "稳定层字节不变（prefix cache 命中）")
        XCTAssertEqual(ctx.systemVersion, baseline.systemVersion)
        XCTAssertEqual(ctx.blocks.map(\.name), ContextAssembler.blockNames)
        XCTAssertEqual(
            ctx.dynamic,
            "【此刻】2026-12-21 14:30 · 渠道 WAKE\n\n"
                + "【你为什么醒】self_scheduled · 承诺 p_ci · 账本 seq 12：看 CI\n"
                + "【这次要做的】check: CI 跑完没有\n"
                + "【约束】只读检查；有结果才说；没结果且还要追，就再次调用 wake_schedule 沿用本次承诺（prospective_id=p_ci，省略也默认沿用）\n"
                + "【门禁】可开口；有结果且说得出处才说\n"
                + "【今日额度】自唤醒 0 / 10 · 随口说 0 / 4 · 自记新记 0 / 12"
        )
        XCTAssertFalse(ctx.dynamic.contains("【用户说】"), "醒来回合不拼用户消息段")
        XCTAssertEqual(ctx.input, "")
        XCTAssertEqual(ctx.messages.last?.role, "user")
        XCTAssertEqual(ctx.messages.last?.content, ctx.dynamic)
        XCTAssertNotEqual(ctx.hash, baseline.hash)

        let implicit = assembler.build(
            input: "", channel: "s", history: [], profile: profile,
            now: now, timeZone: timeZone, tools: tools, wake: nil
        )
        XCTAssertEqual(implicit.hash, baseline.hash, "wake == nil 与 P3 字节一致")
        XCTAssertEqual(implicit.dynamic, baseline.dynamic)

        let quiet = WakeInjection(
            path: .selfScheduled, wakeID: "wk_2", originSeq: 12,
            because: "看 CI", check: "CI 跑完没有", quietOnly: true
        )
        let quietCtx = assembler.build(
            input: "", channel: "wake", history: [], profile: profile,
            now: now, timeZone: timeZone, wake: quiet
        )
        XCTAssertTrue(quietCtx.dynamic.contains("【门禁】静默时段只读检查，不写消息"))
    }

    func testWakeInjectionRendersSelfNoteAndUpcomingWakes() throws {
        let injection = WakeInjection(
            path: .selfScheduled, wakeID: "wk_1", originSeq: 128, fireSeq: 140,
            because: "想问他方案", check: "", evidenceSeqs: [127],
            ownerKind: .selfNote, selfNoteID: "sn_abc", selfNoteKind: "say",
            selfNoteText: "想问他昨晚说的方案后来咋样了",
            upcoming: [
                UpcomingWake(
                    id: "wk_2", timeLabel: "11:00", ownerKind: .selfNote, ownerRef: "sn_abc",
                    ownerText: "想问他昨晚说的方案后来咋样了", because: "想问他方案", dueAt: Date()
                ),
                UpcomingWake(
                    id: "wk_3", timeLabel: "12:00", ownerKind: .selfNote, ownerRef: "sn_abc",
                    ownerText: "想问他昨晚说的方案后来咋样了", because: "想问他方案", dueAt: Date()
                ),
            ],
            selfWakeUsedToday: 3
        )
        XCTAssertEqual(injection.rendered, """
        【你为什么醒】self_scheduled · 自记 sn_abc [say] · 账本 seq 128：想问他方案
        【这次要做的】按自记的内容看要不要说；说出处；不想说就 silent
        【来自你的自记】想问他昨晚说的方案后来咋样了（由头 seq 127）
        【约束】只读检查；有由头才说（用自记的出处）；像随口说一句，不写汇报、不列点、不编；不想说/没意思就 silent；觉得后面约得太频繁可用 wake_manage 取消；自记是你自己的，不用向用户提起
        【门禁】可开口；有结果且说得出处才说
        【今日额度】自唤醒 3 / 10 · 随口说 0 / 4 · 自记新记 0 / 12
        【接下来已约的自唤醒】（用 wake_manage 可改/可取消）
        - wk_2  11:00 自记 sn_abc「想问他昨晚说的方案后来咋样了」· 因为想问他方案
        - wk_3  12:00 自记 sn_abc「想问他昨晚说的方案后来咋样了」· 因为想问他方案
        """)

        let look = WakeInjection(
            path: .selfScheduled, wakeID: "wk_9", originSeq: 128, fireSeq: 141,
            because: "", check: "", evidenceSeqs: [127],
            ownerKind: .selfNote, selfNoteID: "sn_look", selfNoteKind: "look",
            selfNoteText: "查一下他周三要讲的 topic"
        )
        XCTAssertTrue(look.rendered.contains("【这次要做的】按自记内容去查（只读）；查到有结论才说，说不出就 silent 或再约"))
        XCTAssertTrue(look.rendered.contains(
            "【约束】只读检查（read / web_search / web_fetch）；真查到值得说的才说，带链接或出处；查不到就 silent 或再约；不写工作区；自记是你自己的，不用向用户提起"
        ))
        XCTAssertFalse(look.rendered.contains("【接下来已约的自唤醒】"), "没有已约的不输出空段")
        XCTAssertTrue(look.rendered.contains("【今日额度】自唤醒 0 / 10 · 随口说 0 / 4 · 自记新记 0 / 12"),
                      "没有已约自唤醒也照常输出今日额度")

        let prospectUpcoming = WakeInjection(
            path: .prospectiveDue, wakeID: "wk_p", originSeq: 10, because: "看 CI",
            evidenceSeqs: [3],
            upcoming: [
                UpcomingWake(
                    id: "wk_p2", timeLabel: "明天 09:00", ownerKind: .prospect, ownerRef: "p_ci",
                    ownerText: "看 CI", because: "盯着 CI", dueAt: Date()
                )
            ],
            selfWakeUsedToday: 1
        )
        XCTAssertTrue(prospectUpcoming.rendered.contains(
            "- wk_p2  明天 09:00 承诺 p_ci「看 CI」· 因为盯着 CI"
        ))

        let quota = WakeInjection(
            path: .heartbeat, wakeID: "wk_q", because: "心跳巡查",
            shareUsedToday: 2, shareLimitToday: 8, selfNoteCreatedToday: 5, selfNoteDailyLimit: 12
        )
        XCTAssertTrue(quota.rendered.contains("【今日额度】自唤醒 0 / 10 · 随口说 2 / 8 · 自记新记 5 / 12"))
    }
}
