import XCTest

@testable import SelfRead

/// 用假网站验证：新增来源只需实现 BookSource，缓存、编号与清洗由框架处理
struct FakeSource: BookSource {
    let id = "fake"
    var chapters: [ChapterRef]?
    var beforeChapter: (@Sendable (String) async throws -> Void)?
    let site = SiteProfile(name: "测试站", origin: URL(string: "https://fake.example/")!)
    let discover = DiscoverOptions(ranks: [.init(id: "hot", title: "热门")], categories: [], statuses: [])
    let usesTraditional = false
    let cleaner = TextCleaner(rules: CleaningRules(revision: 5, adPatterns: ["测试站首发"], domainMarks: []))

    func list(_ query: DiscoverQuery, page: Int, client: any PageClient) async throws -> ListPage {
        let title = try await client.text(site.url("/\(query.rank)/\(page)"))
        return ListPage(items: [summary(title)], hasNext: false)
    }

    func search(_ keyword: String, page: Int, client: any PageClient) async throws -> ListPage {
        ListPage(items: [summary(keyword)], hasNext: false)
    }

    func book(_ id: String, client: any PageClient) async throws -> BookDetail {
        BookDetail(
            id: id, title: "假书", author: "", cover: nil, category: "", status: "", intro: "",
            latestChapter: "", latestChapterId: nil, updateTime: "", rating: "", wordCount: "")
    }

    func catalog(_ bookId: String, client: any PageClient) async throws -> [ChapterRef] {
        chapters ?? [ChapterRef(id: "a/1", title: bookId)]
    }

    func chapter(bookId: String, chapterId: String, client: any PageClient) async throws -> RawChapter {
        try await beforeChapter?(chapterId)
        return RawChapter(title: "第一章", text: "正文。\n测试站首发\n台湾小说网", prevId: nil, nextId: nil)
    }

    private func summary(_ title: String) -> BookSummary {
        BookSummary(
            id: "42", title: title, author: "", cover: nil, intro: "", status: "", category: "", latestChapter: "")
    }
}

struct FakeClient: PageClient {
    func text(_ request: PageRequest) async throws -> String { request.url.absoluteString }
}

@MainActor
extension XCTestCase {
    func repository(_ sources: [any BookSource]) -> (BookRepository, DiskCache) {
        let cache = DiskCache(name: "BookSourceTests." + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: cache.directory) }
        let repository = BookRepository(
            registry: SourceRegistry(sources: sources), client: FakeClient(),
            cache: cache, shelfStore: cache
        ) { _ in false }
        return (repository, cache)
    }

    func reader(_ source: FakeSource) -> (ReaderModel, LibraryStore, DiskCache) {
        let (api, cache) = repository([source])
        let library = LibraryStore(fileURL: cache.directory.appending(path: "library.json"))
        let book = BookMeta(id: "fake.42", title: "测试", author: "甲")
        let model = ReaderModel(book: book, api: api, library: library, simplified: false)
        return (model, library, cache)
    }

    var refs: [ChapterRef] {
        (0..<15).map { ChapterRef(id: String($0), title: "第\($0)章") }
    }
}

/// 用两次独立的事件等待控制请求顺序，任一端未到达都会超时并报告失败。
actor ChapterGate {
    private let started = XCTestExpectation(description: "首个章节请求到达")
    private let released = XCTestExpectation(description: "允许章节请求返回")
    private(set) var requests = 0

    func pause() async {
        requests += 1
        guard requests == 1 else { return }
        started.fulfill()
        let result = await XCTWaiter.fulfillment(of: [released], timeout: 5)
        XCTAssertEqual(result, .completed, "测试未释放章节请求")
    }

    func waitForRequest(file: StaticString = #filePath, line: UInt = #line) async {
        let result = await XCTWaiter.fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(result, .completed, "章节请求未到达", file: file, line: line)
    }

    func release() {
        released.fulfill()
    }
}
