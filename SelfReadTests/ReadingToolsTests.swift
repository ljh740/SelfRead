import XCTest
@testable import SelfRead

/// 屏蔽词、书内搜索、书架分组排序
@MainActor
final class ReadingToolsTests: XCTestCase {
    func testFoldIgnoresScriptAndKeepsLength() {
        XCTAssertEqual(TextFolder.fold("臺灣發頭髮ABC😀"), TextFolder.fold("台湾发头发abc😀"))
        for s in ["臺灣發頭髮ABC😀", "𠮷野家……「好」"] { XCTAssertEqual(TextFolder.fold(s).count, s.utf16.count) }
    }

    func testFilterRemovesTextOrWholeParagraphWithoutShiftingIndex() {
        let filter = ParagraphFilter(rules: [
            BlockRule(text: "超实用", wholeParagraph: false),
            BlockRule(text: "追小说就上", wholeParagraph: true),
            BlockRule(text: "的", wholeParagraph: true),
        ])
        let source = ["他的刀。", "這個超實用，真的。", "追小說就上某某網", "超實用！"]
        XCTAssertEqual(source.map(filter.apply), ["他的刀。", "這個，真的。", "", ""])
    }

    func testBlockedParagraphKeepsPageRoundTrip() {
        let style = PageStyle(fontSize: 20, lineSpacing: 6, paragraphSpacing: 0.4, font: .system, fontVersion: 0,
                              simplified: true, theme: .paper, mode: .slide)
        var paragraphs = (0..<60).map { "第\($0)段" + String(repeating: "正文内容", count: 12) }
        for i in [0, 7, 8, 20, 59] { paragraphs[i] = "" }
        let layout = Paginator.layout(title: "标题", paragraphs: paragraphs, size: CGSize(width: 320, height: 560), style: style)
        XCTAssertEqual(layout.paragraphStarts.count, 60)
        XCTAssertFalse(layout.text.string.hasSuffix("\n"))
        for page in layout.pages.indices.dropFirst() {
            let paragraph = layout.paragraph(forPage: page)
            XCTAssertFalse(paragraphs[paragraph].isEmpty)
            XCTAssertEqual(layout.page(forParagraph: paragraph), page)
        }
        XCTAssertEqual(layout.page(forParagraph: 59), layout.pages.count - 1)
    }

    func testContentSearchOnlyCoversCachedChapters() async {
        let cache = DiskCache(name: "ContentSearchTests." + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: cache.directory) }
        let chapters = (0..<120).map { ChapterRef(id: "c\($0)", title: "第\($0)章") }
        for i in 0..<100 {
            let text = i % 10 == 3 ? "很久以前，喬桑發現了一隻漠尾狐，牠正在睡覺。" : "平平無奇的一天。"
            cache.save(ChapterText(bookId: "b", chapterId: "c\(i)", title: "", paragraphs: ["開頭。", text]), as: "chapter-b-c\(i)")
        }
        let local = LocalChapters(bookId: "b", stores: [cache], cleaner: nil)
        let search = ContentSearch()
        await search.run("乔桑发现", chapters: chapters, in: local, filter: ParagraphFilter(rules: []), simplified: true)
        XCTAssertEqual(search.available, 100)
        XCTAssertEqual(search.searched, 100)
        XCTAssertEqual(search.hits.map(\.chapter), Array(stride(from: 3, to: 100, by: 10)))
        XCTAssertEqual(search.hits.first.map { [$0.before, $0.match] }, ["很久以前，", "乔桑发现"])
        XCTAssertEqual(search.hits.first?.paragraph, 1)
        XCTAssertFalse(search.isSearching)

        await search.run("", chapters: chapters, in: local, filter: ParagraphFilter(rules: []), simplified: true)
        XCTAssertTrue(search.hits.isEmpty)
        XCTAssertEqual(search.available, 100)
    }

    func testShelfGroupAndSort() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let library = LibraryStore(fileURL: url)
        for (id, title) in [("1", "張三"), ("2", "阿甲"), ("3", "李四")] {
            library.addToShelf(BookMeta(id: id, title: title, author: "", cover: nil), latestChapter: "旧")
        }
        XCTAssertEqual(library.shelf(group: nil, sort: .title).map(\.id), ["2", "3", "1"])
        library.updateLatest("3", latestChapter: "新")
        XCTAssertEqual(library.shelf(group: nil, sort: .updated).first?.id, "3")
        library.move("1", to: .finished)
        XCTAssertEqual(library.shelf(group: .finished, sort: .lastRead).map(\.id), ["1"])
        XCTAssertEqual(Set(library.shelf(group: .reading, sort: .added).map(\.id)), ["2", "3"])
        // 换源后分组保留，重新读取文件后仍在
        library.replace("1", with: BookMeta(id: "shuba.1", title: "张三", author: "", cover: nil), progress: nil, latestChapter: nil)
        library.saveNow()
        XCTAssertEqual(LibraryStore(fileURL: url).records["shuba.1"]?.shelfGroup, .finished)
    }

    func testBlockRulesPersist() throws {
        let suite = "ReadingToolsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ReaderSettings(defaults: defaults)
        settings.saveBlockRule(BlockRule(text: "广告", wholeParagraph: false))
        settings.saveBlockRule(BlockRule(text: "广告", wholeParagraph: true))
        XCTAssertEqual(settings.blockRules.count, 1)
        XCTAssertEqual(ReaderSettings(defaults: defaults).blockRules, settings.blockRules)
    }
}
