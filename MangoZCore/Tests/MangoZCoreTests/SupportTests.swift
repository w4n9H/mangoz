import XCTest
@testable import MangoZCore

final class SupportTests: XCTestCase {
    func testTimestampIsISO8601WithMillisecondsAndOffset() {
        let utc = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(Timestamp.string(from: Date(timeIntervalSince1970: 0), timeZone: utc), "1970-01-01T00:00:00.000Z")
        let plus8 = TimeZone(secondsFromGMT: 8 * 3600)!
        XCTAssertEqual(Timestamp.string(from: Date(timeIntervalSince1970: 0), timeZone: plus8), "1970-01-01T08:00:00.000+08:00")
        XCTAssertEqual(Timestamp.fileStamp(from: Date(timeIntervalSince1970: 0), timeZone: plus8), "19700101-080000-000")
    }

    func testTimestampCachedFormattersAreConsistentAcrossZonesPatternsAndThreads() {
        let utc = TimeZone(secondsFromGMT: 0)!
        let plus8 = TimeZone(secondsFromGMT: 8 * 3600)!
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = Timestamp.string(from: date, timeZone: plus8)
        XCTAssertEqual(Timestamp.parse(iso), date)
        XCTAssertEqual(Timestamp.hhmm(from: date, timeZone: plus8), Timestamp.format(date, pattern: "HH:mm", timeZone: plus8))
        XCTAssertEqual(Timestamp.format(date, pattern: "MM-dd", timeZone: utc),
                       Timestamp.format(date, pattern: "MM-dd", timeZone: plus8))
        // 不同模式 / 时区交错调用不能串（缓存 key 含模式与时区）
        let utcDay = Timestamp.format(date, pattern: "MM-dd HH:mm", timeZone: utc)
        let cnClock = Timestamp.hhmm(from: date, timeZone: plus8)
        XCTAssertNotEqual(Timestamp.format(date, pattern: "MM-dd HH:mm", timeZone: plus8), utcDay)
        XCTAssertEqual(Timestamp.format(date, pattern: "MM-dd HH:mm", timeZone: utc), utcDay)
        XCTAssertEqual(Timestamp.hhmm(from: date, timeZone: plus8), cnClock)
        // 缓存共享后并发读写仍正确
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            let text = Timestamp.string(from: date, timeZone: plus8)
            if Timestamp.parse(text) != date { XCTFail("并发解析不一致") }
            if Timestamp.hhmm(from: date, timeZone: plus8) != cnClock { XCTFail("并发格式化不一致") }
        }
    }

    func testClocks() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(FixedClock(date).now(), date)
        XCTAssertEqual(SystemClock().now().timeIntervalSince1970, Date().timeIntervalSince1970, accuracy: 2)
    }

    func testIDGen() {
        let fixed = IDGen(turn: { "t_0001" })
        XCTAssertEqual(fixed.turnID(), "t_0001")
        let random = IDGen.randomTurnID()
        XCTAssertTrue(random.hasPrefix("t_"))
        XCTAssertEqual(random.count, 6)
        XCTAssertTrue(random.dropFirst(2).allSatisfy { "0123456789abcdef".contains($0) })
    }

    func testJSONValueRoundTrip() throws {
        let value = JSONValue.object([
            "s": .string("你好"),
            "i": .int(42),
            "d": .double(1.5),
            "b": .bool(true),
            "n": .null,
            "a": .array([.int(1), .string("x")]),
        ])
        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(decoded, value)
    }

    func testLenientAccessorsUseDefaults() {
        let json = JSONValue.object([
            "text": .string("hi"),
            "n": .int(3),
            "whole": .double(4.0),
            "flag": .bool(true),
            "ids": .array([.int(1), .int(2)]),
            "unknown": .object(["a": .int(9)]),
        ])
        XCTAssertEqual(json.string("text"), "hi")
        XCTAssertEqual(json.string("missing"), "")
        XCTAssertEqual(json.string("missing", default: "s"), "s")
        XCTAssertNil(json.optionalString("missing"))
        XCTAssertEqual(json.int("n"), 3)
        XCTAssertEqual(json.int("missing", default: 7), 7)
        XCTAssertEqual(json.optionalInt("whole"), 4)
        XCTAssertEqual(json.bool("flag"), true)
        XCTAssertEqual(json.bool("missing", default: true), true)
        XCTAssertEqual(json.int64Array("ids"), [1, 2])
        XCTAssertEqual(json.int64Array("missing"), [])
        XCTAssertEqual(json["text"]?.stringValue, "hi")
        XCTAssertNil(json["missing"]?["deep"])
    }
}
