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

    func testEmptyHistoryExactPromptAndBlocks() {
        let assembler = ContextAssembler()
        let now = date(year: 2026, month: 12, day: 18, hour: 9, minute: 31)
        let ctx = assembler.build(input: "早", channel: "s", history: [], now: now, timeZone: timeZone)

        XCTAssertEqual(ctx.system, ContextAssembler.placeholderSystem)
        XCTAssertEqual(ctx.systemVersion, "p1-draft")
        XCTAssertEqual(ctx.dynamic, "【此刻】2026-12-18 09:31 · 渠道 S\n\n【用户说】早")
        XCTAssertEqual(ctx.messages, [
            ChatMessage(role: "system", content: ContextAssembler.placeholderSystem),
            ChatMessage(role: "user", content: ctx.dynamic),
        ])
        XCTAssertTrue(ctx.history.isEmpty)
        XCTAssertEqual(ctx.blocks.map(\.name), ["system", "history", "current"])
        XCTAssertEqual(ctx.blocks[0].tokens, (ctx.system.count + 3) / 4)
        XCTAssertEqual(ctx.blocks[1].tokens, 0)
        XCTAssertEqual(ctx.blocks[2].tokens, (ctx.dynamic.count + 3) / 4)
    }

    func testChannelRenderedUppercase() {
        let ctx = ContextAssembler().build(
            input: "在吗", channel: "m", history: [],
            now: date(year: 2026, month: 12, day: 18, hour: 14, minute: 5), timeZone: timeZone
        )
        XCTAssertEqual(ctx.dynamic, "【此刻】2026-12-18 14:05 · 渠道 M\n\n【用户说】在吗")
        XCTAssertEqual(ctx.input, "在吗")
        XCTAssertEqual(ctx.messages.last, ChatMessage(role: "user", content: ctx.dynamic))
    }

    func testHashIsSha256OfMessagesAndStable() throws {
        let assembler = ContextAssembler()
        let now = date(year: 2026, month: 12, day: 18, hour: 9, minute: 31)
        let a = assembler.build(input: "早", channel: "s", history: [], now: now, timeZone: timeZone)
        let b = assembler.build(input: "早", channel: "s", history: [], now: now, timeZone: timeZone)
        XCTAssertEqual(a.hash, b.hash)
        XCTAssertEqual(a.hash.count, 64)
        XCTAssertEqual(a.hash, try sha256Hex(a.messages))

        let differentInput = assembler.build(input: "晚", channel: "s", history: [], now: now, timeZone: timeZone)
        XCTAssertNotEqual(a.hash, differentInput.hash)

        let later = assembler.build(
            input: "早", channel: "s", history: [],
            now: date(year: 2026, month: 12, day: 18, hour: 9, minute: 32), timeZone: timeZone
        )
        XCTAssertNotEqual(a.hash, later.hash)

        let otherChannel = assembler.build(input: "早", channel: "m", history: [], now: now, timeZone: timeZone)
        XCTAssertNotEqual(a.hash, otherChannel.hash)
    }

    func testHistoryKeepsLastTenTurns() {
        var history: [ProjectedMessage] = []
        for turn in 1...12 {
            history.append(message(Int64(turn * 2 - 1), role: "user", text: "u\(turn)"))
            history.append(message(Int64(turn * 2), role: "assistant", text: "a\(turn)"))
        }
        let ctx = ContextAssembler().build(
            input: "新一句", channel: "s", history: history,
            now: date(year: 2026, month: 12, day: 18, hour: 9, minute: 31), timeZone: timeZone
        )
        XCTAssertEqual(ctx.history.count, 20)
        XCTAssertEqual(ctx.history.first, ChatMessage(role: "user", content: "u3"))
        XCTAssertEqual(ctx.history.last, ChatMessage(role: "assistant", content: "a12"))
        XCTAssertEqual(ctx.messages.count, 22)
        XCTAssertEqual(ctx.messages.first?.role, "system")
        XCTAssertEqual(ctx.messages.last?.role, "user")

        let short = Array(history.prefix(6))
        let shortCtx = ContextAssembler().build(
            input: "新一句", channel: "s", history: short,
            now: date(year: 2026, month: 12, day: 18, hour: 9, minute: 31), timeZone: timeZone
        )
        XCTAssertEqual(shortCtx.history.count, 6)
    }

    func testHistoryBlockTokensCoverAllHistory() {
        let history = [
            message(1, role: "user", text: "今天有点累"),
            message(2, role: "assistant", text: "那就早点睡。"),
        ]
        let ctx = ContextAssembler().build(
            input: "好", channel: "s", history: history,
            now: date(year: 2026, month: 12, day: 18, hour: 21, minute: 0), timeZone: timeZone
        )
        let historyChars = "今天有点累".count + 1 + "那就早点睡。".count
        XCTAssertEqual(ctx.blocks[1].tokens, (historyChars + 3) / 4)
        XCTAssertEqual(ctx.history, [
            ChatMessage(role: "user", content: "今天有点累"),
            ChatMessage(role: "assistant", content: "那就早点睡。"),
        ])
    }
}
