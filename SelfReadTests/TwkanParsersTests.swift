import SwiftSoup
import XCTest
@testable import SelfRead

/// 用真实抓取的页面验证解析器（页面保存于 Fixtures，正文与简介已换成自编文字）
final class TwkanParsersTests: XCTestCase {
    private func doc(_ name: String) throws -> Document {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "html"))
        return try SwiftSoup.parse(String(contentsOf: url, encoding: .utf8), "https://twkan.com/")
    }

    private let dummy = URL(string: "https://twkan.com/")!

    func testRankList() throws {
        let list = try TwkanSource.template.list(doc("list"), url: dummy)
        XCTAssertEqual(list.items.count, 30)
        XCTAssertTrue(list.hasNext)
        let first = try XCTUnwrap(list.items.first)
        XCTAssertEqual(first.id, "128788")
        XCTAssertFalse(first.title.isEmpty)
        XCTAssertEqual(first.cover, "https://twkan.com/files/article/image/128/128788/128788s.jpg")
        XCTAssertEqual(first.labels.count, 2)
        XCTAssertFalse(first.latestChapter.isEmpty)
    }

    func testSearchList() throws {
        let list = try TwkanSource.template.list(doc("search"), url: dummy)
        XCTAssertEqual(list.items.count, 20)
        let first = try XCTUnwrap(list.items.first)
        XCTAssertEqual(first.id, "80827")
        XCTAssertEqual(first.title, "從兩界開始御獸修仙")
        // 搜索结果封面用 data-src 懒加载，不能取到占位图
        XCTAssertEqual(first.cover, "https://twkan.com/files/article/image/80/80827/80827s.jpg")
        XCTAssertEqual(first.labels, ["乘龍快續", "其他類型", "連載"])
    }

    /// 搜索只有一个结果时网站直接跳到详情页，应当作一条搜索结果
    func testSearchRedirectedToBook() throws {
        let raw = try TwkanSource.template.list(doc("book"), url: URL(string: "https://twkan.com/search/x/1.html")!)
        let page = JieqiTemplate.makePage(raw, hasCategoryLabel: true)
        XCTAssertEqual(page.items.map(\.id), ["9486"])
        XCTAssertEqual(page.items.first?.title, "御獸從零分開始")
        XCTAssertEqual(page.items.first?.author, "給我加蔥")
        XCTAssertFalse(page.items.first?.status.isEmpty ?? true)
        XCTAssertFalse(page.hasNext)
    }

    func testBook() throws {
        let book = try TwkanSource.template.book(doc("book"), url: URL(string: "https://twkan.com/book/9486.html")!)
        XCTAssertEqual(book.id, "9486")
        XCTAssertEqual(book.title, "御獸從零分開始")
        XCTAssertEqual(book.author, "給我加蔥")
        XCTAssertEqual(book.status, "連載")
        XCTAssertEqual(book.rating, "9.2")
        XCTAssertEqual(book.wordCount, "701.86萬字")
        XCTAssertEqual(book.latestChapterId, "62632485")
        XCTAssertTrue(book.intro.contains("面放了什麼對岸的"))
        XCTAssertFalse(book.intro.contains("<br"))
    }

    func testCatalog() throws {
        let chapters = try TwkanSource.template.catalog(doc("catalog"), url: dummy)
        XCTAssertEqual(chapters.count, 1755)
        XCTAssertEqual(chapters.first, ChapterRef(id: "7631746", title: "第1章 不怪她"))
        XCTAssertEqual(chapters.last?.id, "62632485")
    }

    func testChapter() throws {
        let chapter = try TwkanSource.template.chapter(doc("chapter"), url: dummy)
        XCTAssertEqual(chapter.title, "第2章 揍一頓")
        XCTAssertEqual(chapter.prevId, "7631746")
        XCTAssertEqual(chapter.nextId, "7631761")
        let paragraphs = TwkanSource.cleaner.paragraphs(from: chapter.text, title: chapter.title)
        XCTAssertGreaterThan(paragraphs.count, 100)
        XCTAssertEqual(paragraphs.first, "清晨的渡。")
        XCTAssertFalse(paragraphs.contains { $0.contains("首發") || $0.contains("&emsp;") })
    }
}
