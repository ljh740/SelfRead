import SwiftSoup
import XCTest

@testable import SelfRead

/// 用真实抓取的页面验证 69书吧（页面保存于 Fixtures/shuba-*）
final class ShubaSourceTests: XCTestCase {
    private let source = ShubaSource()

    private func doc(_ name: String) throws -> Document {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "shuba-" + name, withExtension: "html"))
        return try SwiftSoup.parse(String(contentsOf: url, encoding: .utf8), source.site.origin.absoluteString)
    }

    func testList() throws {
        let list = try ShubaSource.template.list(doc("list"), url: source.site.origin)
        XCTAssertEqual(list.items.count, 50)
        XCTAssertTrue(list.hasNext)
        let first = try XCTUnwrap(JieqiTemplate.makePage(list, hasCategoryLabel: false).items.first)
        XCTAssertEqual(first.id, "48273")
        XCTAssertEqual(first.title, "阵问长生")
        XCTAssertEqual(first.author, "观虚")
        XCTAssertEqual(first.status, "连载")
        XCTAssertEqual(first.cover, "https://cdn.cdnshu.com/files/article/image/48/48273/48273s.jpg")
        XCTAssertEqual(first.latestChapter, "请假条")
    }

    func testSearch() throws {
        let raw = try ShubaSource.template.list(doc("search"), url: source.site.origin)
        let page = JieqiTemplate.makePage(raw, hasCategoryLabel: true)
        XCTAssertEqual(page.items.count, 50)
        let first = try XCTUnwrap(page.items.first)
        XCTAssertEqual(first.id, "43484")
        XCTAssertEqual(first.title, "御兽从零分开始")
        XCTAssertEqual([first.author, first.category, first.status], ["给我加葱", "言情小说", "连载"])
        XCTAssertEqual(first.latestChapter, "1600.第1594章 这是什么？（二合一）")
        XCTAssertEqual(Set(page.items.map(\.id)).count, 50)
    }

    func testSiteErrorIsReported() throws {
        XCTAssertThrowsError(try ShubaSource.template.list(doc("error"), url: source.site.origin)) {
            XCTAssertEqual($0.localizedDescription, "对不起，两次搜索的间隔时间不得少于 5 秒")
        }
    }

    func testBook() throws {
        let book = try ShubaSource.template.book(doc("book"), url: source.site.url("/book/90442.htm"))
        XCTAssertEqual(book.id, "90442")
        XCTAssertEqual(book.title, "霍格沃茨的学习面板")
        XCTAssertEqual(book.author, "林曦遇鹿")
        XCTAssertEqual(book.wordCount, "131.24万字")
        XCTAssertEqual(book.latestChapter, "第568章 566：任意门")
        XCTAssertTrue(book.intro.contains("样船夫笑着说不用着急明天的河"), "应使用完整简介")
        XCTAssertFalse(book.intro.contains("<br"))
    }

    func testCatalogIsOldestFirst() throws {
        let chapters = try ShubaSource.template.catalog(doc("catalog"), url: source.site.origin)
        XCTAssertEqual(chapters.first, ChapterRef(id: "40755363", title: "第1章 1：伦敦孤儿"))
        XCTAssertEqual(chapters.last?.id, "41051913")
        XCTAssertEqual(chapters.count, 569)
    }

    func testChapter() throws {
        let chapter = try ShubaSource.template.chapter(doc("chapter"), url: source.site.origin)
        XCTAssertEqual(chapter.title, "第1章 1：伦敦孤儿")
        XCTAssertNil(chapter.prevId)
        XCTAssertEqual(chapter.nextId, "40755364")
        let paragraphs = ShubaSource.cleaner.paragraphs(from: chapter.text, title: chapter.title)
        XCTAssertTrue(paragraphs.first?.hasPrefix("“清晨的渡口飘着薄雾老船") == true, paragraphs.first ?? "空")
        XCTAssertEqual(paragraphs.last, "子第二筐是刚晒干，的茶，叶第三筐！")
        XCTAssertTrue(paragraphs.contains("……"))
        XCTAssertFalse(paragraphs.contains { $0.contains("loadAdv") || $0.contains("本章完") || $0.contains("作者：") })
    }

    /// 两段之间只隔着广告块时不能粘成一段
    func testAdBlockSeparatesParagraphs() throws {
        let html = "<div class=\"txtnav\"><h1>第1章</h1>\u{2003}\u{2003}第一段。<div class=\"contentadv\">广告</div>\n\u{2003}\u{2003}第二段。<br><br></div>"
        let raw = try ShubaSource.template.chapter(SwiftSoup.parse(html), url: source.site.origin)
        XCTAssertEqual(source.cleaner.paragraphs(from: raw.text, title: raw.title), ["第一段。", "第二段。"])
    }

    func testVerificationPageIsDetected() throws {
        XCTAssertTrue(SiteClient.isChallenge(try doc("verify").outerHtml()))
        XCTAssertFalse(SiteClient.isChallenge(try doc("chapter").outerHtml()))
        XCTAssertFalse(SiteClient.isChallenge(try doc("list").outerHtml()))
    }

    func testGBKEncoding() throws {
        let request = PageRequest(source.site.origin, form: [("searchkey", "御兽"), ("searchtype", "all")], encoding: .gbk)
        XCTAssertEqual(request.form, "searchkey=%D3%F9%CA%DE&searchtype=all")
        let page = Data(#"<meta charset="gbk"><p>"#.utf8) + "御兽".data(using: .gbk)!
        XCTAssertTrue(PageDecoder.decode(page, charset: nil).hasSuffix("御兽"))
        XCTAssertEqual(PageDecoder.decode(Data("御兽".utf8), charset: nil), "御兽")
    }
}
