import SwiftSoup
import XCTest

@testable import SelfRead

final class ParsingBoundaryTests: XCTestCase {
    func testUnicodeWhitespaceAndLaterTitle() {
        let raw = "\u{FEFF}第 一 章\r\n\u{200B}甲\u{3000}\r\n乙\n第一章\n（本章完）"
        XCTAssertEqual(TwkanSource.cleaner.paragraphs(from: raw, title: "第一章"), ["甲", "乙", "第一章"])
        XCTAssertNil(TwkanSource.cleaner.clean(line: " TwKaN 。 CoM "))
    }

    func testJunkTailThreshold() {
        // 干扰符号后还有真正的汉字时保留，避免截断“湯姆•索亞”一类人名
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "正文•甲乙"), "正文•甲乙")
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "正文•甲乙丙"), "正文•甲乙丙")
    }

    func testCatalogPreservesFirstOccurrenceAndSkipsInvalidLinks() throws {
        let url = try XCTUnwrap(URL(string: "https://twkan.com/book/42.html"))
        let doc = try SwiftSoup.parse(
            """
            <a href="/txt/42/9">先</a><a href="/txt/42/x">错</a>
            <a href="/txt/42/9?ref=1">重复</a><a href="/txt/42/2">后</a>
            """)
        let chapters = try TwkanSource.template.catalog(doc, url: url)
        XCTAssertEqual(chapters.map(\.id), ["9", "2"])
        XCTAssertEqual(chapters.map(\.title), ["先", "后"])
    }

    func testMissingContentFailsParsing() throws {
        let url = try XCTUnwrap(URL(string: "https://twkan.com/book/42.html"))
        let empty = try SwiftSoup.parse("<p>暂无内容</p>")
        XCTAssertThrowsError(try TwkanSource.template.catalog(empty, url: url))
        XCTAssertThrowsError(try TwkanSource.template.chapter(empty, url: url))
        XCTAssertThrowsError(try TwkanSource.template.book(empty, url: url))
    }

    func testBookFallbacksAndRelativeCover() throws {
        let url = try XCTUnwrap(URL(string: "https://twkan.com/book/42.html"))
        let doc = try SwiftSoup.parse(
            """
            <meta property="og:title" content="春日"><meta property="og:image" content="/42.jpg">
            """)
        let book = try TwkanSource.template.book(doc, url: url)
        XCTAssertEqual(book.id, "42")
        XCTAssertEqual(book.title, "春日")
        XCTAssertEqual(book.cover, "https://twkan.com/42.jpg")
    }
}
