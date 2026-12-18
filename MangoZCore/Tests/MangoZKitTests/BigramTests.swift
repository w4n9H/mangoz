import XCTest
import MangoZKit

final class BigramTests: XCTestCase {
    func testTwoCharWordIsSingleToken() {
        XCTAssertEqual(Bigram.index("拿铁"), "拿铁")
        XCTAssertEqual(Bigram.tokens("拿铁"), ["拿铁"])
    }

    func testChineseRunBecomesAdjacentBigrams() {
        XCTAssertEqual(Bigram.index("今天天气不错"), "今天 天天 天气 气不 不错")
    }

    func testSingleCharRunIsPreserved() {
        XCTAssertEqual(Bigram.tokens("我 爱 茶"), ["我", "爱", "茶"])
        XCTAssertEqual(Bigram.index("好"), "好")
    }

    func testLatinWordsLowercasedAndSplit() {
        XCTAssertEqual(Bigram.index("Hello World 123"), "hello world 123")
    }

    func testMixedChineseLatinPunctuation() {
        XCTAssertEqual(Bigram.index("我爱拿铁！Latte, OK"), "我爱 爱拿 拿铁 latte ok")
    }

    func testWhitespaceAndEmpty() {
        XCTAssertEqual(Bigram.index(""), "")
        XCTAssertEqual(Bigram.index("   "), "")
        XCTAssertEqual(Bigram.index("  拿铁   咖啡 "), "拿铁 咖啡")
    }

    func testQueryExpressionQuotesAndDedupes() {
        XCTAssertEqual(Bigram.queryExpression("拿铁"), "\"拿铁\"")
        XCTAssertEqual(
            Bigram.queryExpression("今天天气不错"),
            "\"今天\" OR \"天天\" OR \"天气\" OR \"气不\" OR \"不错\""
        )
        XCTAssertEqual(Bigram.queryExpression("拿铁拿铁"), "\"拿铁\" OR \"铁拿\"")
        XCTAssertEqual(Bigram.queryExpression("  "), "")
    }
}
