import XCTest

@testable import SelfRead

@MainActor
final class BookSourceTests: XCTestCase {
    func testBookIDKeepsLegacyAndRoundTrips() {
        XCTAssertEqual(BookID(source: "twkan", raw: "66813").value, "66813")
        XCTAssertEqual(BookID("66813"), BookID(source: "twkan", raw: "66813"))
        for raw in ["42", "a-b/c.html", "小说"] {
            let id = BookID(source: "fake", raw: raw)
            XCTAssertEqual(BookID(id.value), id)
            XCTAssertFalse(id.value.contains("/") || id.value.contains("-"), id.value)
        }
    }

    func testTwkanAddresses() async throws {
        let source = TwkanSource()
        XCTAssertEqual(source.discover.defaultQuery, DiscoverQuery(rank: "weekvisit", category: "0", status: "2"))
        XCTAssertEqual(source.discover.categories.last, FilterOption(id: "10", title: "其他类型"))
        XCTAssertEqual(try source.site.url("/txt/1/2").absoluteString, "https://twkan.com/txt/1/2")
        XCTAssertTrue(source.site.owns("www.twkan.com"))
        XCTAssertFalse(source.site.owns("nottwkan.com"))
        // 与封装前的缓存标记一致，升级后不会重新清洗
        XCTAssertEqual(source.cleaner.version, 3)
    }

    func testRepositoryIsolatesSources() async throws {
        let fake = FakeSource()
        let (repository, cache) = repository([TwkanSource(), fake])
        cache.save([ChapterRef(id: "9", title: "twkan 的 42")], as: "catalog-42")

        let page = try await repository.list(fake.discover.defaultQuery, page: 3, source: fake)
        XCTAssertEqual(page.items.first?.title, "https://fake.example/hot/3")
        let id = try XCTUnwrap(page.items.first?.id)
        XCTAssertEqual(id, "fake.42")

        let detail = try await repository.book(id)
        XCTAssertEqual(detail.id, id)
        let catalog = try await repository.catalog(id)
        XCTAssertEqual(catalog.first?.title, "42")
        XCTAssertEqual(repository.cachedCatalog(id), catalog)
        XCTAssertEqual(repository.cachedCatalog("42")?.first?.title, "twkan 的 42")
    }

    func testChapterUsesSourceRulesAndCache() async throws {
        let (repository, cache) = repository([TwkanSource(), FakeSource()])
        let chapter = try await repository.chapter(bookId: "fake.42", chapterId: "a/1")
        XCTAssertEqual(chapter.paragraphs, ["正文。", "台湾小说网"])
        XCTAssertEqual(chapter.cleanVersion, TextCleaner.baseVersion + 5)
        XCTAssertTrue(repository.isChapterCached(bookId: "fake.42", chapterId: "a/1"))

        // 移出书架等操作按全局编号移动文件，不影响同号的其他来源
        cache.save("x", as: "chapter-42-1")
        let other = DiskCache(name: "BookSourceTests." + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: other.directory) }
        cache.moveBook("fake.42", to: other)
        XCTAssertTrue(other.contains("chapter-fake.42-a/1"))
        XCTAssertTrue(cache.contains("chapter-42-1"))
    }

    func testRemovedSourceStillReadsCache() async throws {
        let (repository, cache) = repository([TwkanSource()])
        let saved = ChapterText(bookId: "gone.1", chapterId: "1", title: "t", paragraphs: ["甲"], prevId: nil, nextId: nil)
        cache.save(saved, as: "chapter-gone.1-1")
        let chapter = try await repository.chapter(bookId: "gone.1", chapterId: "1")
        XCTAssertEqual(chapter.paragraphs, ["甲"])
        do {
            _ = try await repository.catalog("gone.1")
            XCTFail("应提示来源不存在")
        } catch EngineError.unknownSource(let id) {
            XCTAssertEqual(id, "gone")
        }
    }

    func testUnreadSourceRequiresReadableFirstChapter() async throws {
        let source = FakeSource(chapters: refs, beforeChapter: { _ in throw EngineError.blocked })
        let (api, _) = repository([source])
        let catalog = try await api.catalog("fake.42")
        do {
            try await api.verifyFirstChapter("fake.42", catalog: catalog)
            XCTFail("首章不可读时应拒绝换源")
        } catch EngineError.blocked {}
    }
}
