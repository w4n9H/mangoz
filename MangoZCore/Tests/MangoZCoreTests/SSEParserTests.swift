import XCTest
@testable import MangoZCore

final class SSEParserTests: XCTestCase {
    private func feed(_ parser: inout SSEParser, _ string: String) -> [SSEEvent] {
        parser.feed(Data(string.utf8))
    }

    func testSingleEventAndDone() {
        var parser = SSEParser()
        XCTAssertEqual(feed(&parser, "data: {\"a\":1}\n\n"), [.data("{\"a\":1}")])
        XCTAssertEqual(feed(&parser, "data: [DONE]\n\n"), [.done])
    }

    func testMultipleEventsInOneChunk() {
        var parser = SSEParser()
        let text = "data: one\n\ndata: two\n\ndata: [DONE]\n\n"
        XCTAssertEqual(feed(&parser, text), [.data("one"), .data("two"), .done])
    }

    func testByteByByteSplitKeepsUTF8AndCRLF() {
        var parser = SSEParser()
        let bytes = Array("data: {\"t\":\"你好\"}\r\n\r\n".utf8)
        var events: [SSEEvent] = []
        // 每个 UTF-8 字节单独喂：多字节字符被劈开也不能坏
        for index in bytes.indices {
            events += parser.feed(Data([bytes[index]]))
        }
        XCTAssertEqual(events, [.data("{\"t\":\"你好\"}")])
    }

    func testCommentsBlankLinesAndOtherFieldsIgnored() {
        var parser = SSEParser()
        let text = ": keep-alive\n\nevent: message\nid: 7\nretry: 1000\ndata: payload\n\n\n"
        XCTAssertEqual(feed(&parser, text), [.data("payload")])
    }

    func testMultiLineDataJoinedWithNewline() {
        var parser = SSEParser()
        XCTAssertEqual(feed(&parser, "data: line1\ndata: line2\n\n"), [.data("line1\nline2")])
    }

    func testFinishFlushesPendingDataWithoutTrailingBlankLine() {
        var parser = SSEParser()
        XCTAssertEqual(feed(&parser, "data: last"), [])
        XCTAssertEqual(parser.finish(), [.data("last")])
        XCTAssertEqual(parser.finish(), [])
    }

    func testDataFieldWithoutSpaceAndBlankPayload() {
        var parser = SSEParser()
        XCTAssertEqual(feed(&parser, "data:abc\n\n"), [.data("abc")])
        XCTAssertEqual(feed(&parser, "data:\n\n"), [.data("")])
    }

    func testDoneWithoutTrailingBlankLine() {
        var parser = SSEParser()
        XCTAssertEqual(feed(&parser, "data: [DONE]\n"), [.done])
    }
}
