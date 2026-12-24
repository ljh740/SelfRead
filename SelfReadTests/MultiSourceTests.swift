import XCTest

@testable import SelfRead

/// 多来源聚合搜索与换源
@MainActor
final class MultiSourceTests: XCTestCase {
    private func item(_ id: String, _ title: String, _ author: String = "") -> (summary: BookSummary, key: BookKey) {
        (BookSummary(id: id, title: title, author: author, cover: nil, intro: "", status: "", category: "", latestChapter: ""),
         BookKey(title: title, author: author))
    }

    private func refs(_ titles: [String]) -> [ChapterRef] {
        titles.enumerated().map { ChapterRef(id: "c\($0.offset)", title: $0.element) }
    }

    func testBookKeyIgnoresScriptAndPunctuation() {
        XCTAssertTrue(BookKey(title: "御獸從零分開始", author: "給我加蔥").matches(BookKey(title: "御兽从零分开始（精校版）", author: "给我加葱")))
        XCTAssertFalse(BookKey(title: "天命之上", author: "风月").matches(BookKey(title: "天命之上", author: "别人")))
        XCTAssertTrue(BookKey(title: "1984：从川菜馆开始", author: "轻语江湖").matches(BookKey(title: "1984,從川菜館開始", author: "")))
    }

    func testAggregatorMergesAndRanks() {
        var aggregator = SearchAggregator(keyword: "御兽", sourceOrder: ["twkan", "shuba"])
        aggregator.merge([item("shuba.1", "御兽从零分开始", "葱"), item("shuba.2", "御兽", "甲")], page: 1)
        aggregator.merge([item("9", "無關的書", "乙"), item("7", "御獸從零分開始", "蔥")], page: 1)
        XCTAssertEqual(aggregator.groups.map { $0.items.map(\.id) }, [["shuba.2"], ["7", "shuba.1"], ["9"]])
        XCTAssertEqual(aggregator.groups[1].primary { _ in false }.id, "7")
        XCTAssertEqual(aggregator.groups[1].primary { $0 == "shuba.1" }.id, "shuba.1")
        // 第二页即使更匹配也排在后面，已显示的顺序不变
        aggregator.merge([item("20", "御獸", "丙"), item("9", "無關的書", "乙")], page: 2)
        XCTAssertEqual(aggregator.groups.map { $0.items[0].id }, ["shuba.2", "7", "9", "20"])
    }

    func testChapterMatching() {
        let catalog = refs(["第1章 1：伦敦孤儿", "请假条", "第2章 2：奖学金制度", "1600.第3章 这是什么？（二合一）", "第四章"])
        XCTAssertEqual(ChapterMatcher.index(of: "第2章 獎學金制度", near: 1, in: catalog), 2)
        XCTAssertEqual(ChapterMatcher.index(of: "第3章 這是什麼？", near: 2, in: catalog), 3)
        XCTAssertEqual(ChapterMatcher.index(of: "第4章 别的名字", near: 3, in: catalog), 4)
        XCTAssertEqual(ChapterMatcher.index(of: "番外", near: 99, in: catalog), 4)
        XCTAssertEqual(ChapterMatcher.Title("第一百零五章 上").number, 105)
        XCTAssertEqual(ChapterMatcher.Title("第十二回").number, 12)
        XCTAssertNil(ChapterMatcher.Title("第" + String(repeating: "九", count: 32) + "章").number)
    }

    func testParagraphMatching() {
        let old = ["甲乙丙丁戊己庚辛", "……", "喬桑走進了學校的大門。", "「嗯。」", "火牙狗跟在她的身後跑著。"]
        let new = ["多出来的一段文字内容", "甲乙丙丁戊己庚辛", "……", "乔桑走进了学校的大门。", "“嗯。”", "火牙狗跟在她的身后跑着。"]
        XCTAssertEqual(ChapterMatcher.paragraph(2, of: old, in: new), 3)
        XCTAssertEqual(ChapterMatcher.paragraph(3, of: old, in: new), 4)
        XCTAssertEqual(ChapterMatcher.paragraph(0, of: old, in: new), 0)
        XCTAssertEqual(ChapterMatcher.paragraph(4, of: [], in: new), 0)
    }

    func testLibraryReplaceKeepsShelfState() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let library = LibraryStore(fileURL: file)
        var changes: [String] = []
        library.addToShelf(BookMeta(id: "7", title: "書", author: "甲", cover: nil))
        let added = library.records["7"]?.addedAt
        library.onShelfChange = { changes.append("\($0)-\($1)") }
        let progress = ReadingProgress(chapterIndex: 3, chapterId: "x", chapterTitle: "第4章", paragraph: 5, totalChapters: 9)
        let latest = ChapterRef(id: "9", title: "第九章")
        library.replace("7", with: BookMeta(id: "shuba.1", title: "书", author: "甲", cover: nil), progress: progress, latestChapter: latest)
        XCTAssertEqual(library.shelf.first?.latestChapterId, latest.id)
        XCTAssertEqual(library.shelf.first?.latestChapter, latest.title)
        XCTAssertEqual(library.shelf.map(\.id), ["shuba.1"])
        XCTAssertEqual(library.records["shuba.1"]?.addedAt, added)
        XCTAssertEqual(library.progress(for: "shuba.1"), progress)
        XCTAssertEqual(changes, ["7-false", "shuba.1-true"])
    }

    func testSearchShowsResultsWhenOneSourceFails() async throws {
        let cache = DiskCache(name: "MultiSourceTests." + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: cache.directory) }
        let api = BookRepository(registry: SourceRegistry(sources: [StubSource(id: "good"), StubSource(id: "bad", fails: true)]),
                                 client: StubClient(), cache: cache, shelfStore: cache) { _ in false }
        let search = SearchModel(api: api, finder: SourceFinder(api: api))
        search.start("書名", simplified: false)
        await search.waitUntilIdle()
        XCTAssertEqual(search.groups.map(\.id), ["good.1"])
        XCTAssertEqual(search.statuses.map(\.state), [.loaded, .failed("网站繁忙")])
        XCTAssertFalse(search.isLoading)
    }

    func testRateGateSpacesCalls() async throws {
        let gate = RateGate(interval: 0.2)
        let start = Date()
        try await gate.wait()
        try await gate.wait()
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.19)
    }
}

private struct StubClient: PageClient {
    func text(_ request: PageRequest) async throws -> String { "" }
}

private struct StubSource: BookSource {
    var id: String
    var fails = false
    let site = SiteProfile(name: "桩", origin: URL(string: "https://stub.example/")!)
    let discover = DiscoverOptions(ranks: [], categories: [], statuses: [])
    let usesTraditional = false
    let cleaner = TextCleaner(rules: CleaningRules(revision: 0, adPatterns: [], domainMarks: []))

    func list(_ query: DiscoverQuery, page: Int, client: any PageClient) async throws -> ListPage { ListPage(items: [], hasNext: false) }
    func search(_ keyword: String, page: Int, client: any PageClient) async throws -> ListPage {
        if fails { throw EngineError.site("网站繁忙") }
        // 关键词已按来源转为简体
        return ListPage(items: [BookSummary(id: "1", title: keyword, author: "", cover: nil, intro: "", status: "",
                                            category: "", latestChapter: "")], hasNext: false)
    }
    func book(_ id: String, client: any PageClient) async throws -> BookDetail { throw EngineError.blocked }
    func catalog(_ bookId: String, client: any PageClient) async throws -> [ChapterRef] { [] }
    func chapter(bookId: String, chapterId: String, client: any PageClient) async throws -> RawChapter { throw EngineError.blocked }
}
