import XCTest

@testable import SelfRead

/// 用假网站验证：新增来源只需实现 BookSource，缓存、编号与清洗由框架处理
private struct FakeSource: BookSource {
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
        BookDetail(id: id, title: "假书", author: "", cover: nil, category: "", status: "", intro: "",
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
        BookSummary(id: "42", title: title, author: "", cover: nil, intro: "", status: "", category: "", latestChapter: "")
    }
}

private struct FakeClient: PageClient {
    func text(_ request: PageRequest) async throws -> String { request.url.absoluteString }
}

@MainActor
final class BookSourceTests: XCTestCase {
    private func repository(_ sources: [any BookSource]) -> (BookRepository, DiskCache) {
        let cache = DiskCache(name: "BookSourceTests." + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: cache.directory) }
        let repository = BookRepository(registry: SourceRegistry(sources: sources), client: FakeClient(),
                                        cache: cache, shelfStore: cache) { _ in false }
        return (repository, cache)
    }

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
}

/// 控制章节返回顺序，避免竞态测试依赖网络和固定延时。
private actor ChapterGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var ready: CheckedContinuation<Void, Never>?
    private(set) var requests = 0

    func pause() async {
        requests += 1
        guard requests == 1 else { return }
        await withCheckedContinuation { continuation in
            waiter = continuation
            ready?.resume()
        }
    }

    func waitForRequest() async {
        if requests == 0 { await withCheckedContinuation { ready = $0 } }
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }
}

extension BookSourceTests {
    private func reader(_ source: FakeSource) -> (ReaderModel, LibraryStore, DiskCache) {
        let (api, cache) = repository([source])
        let library = LibraryStore(fileURL: cache.directory.appending(path: "library.json"))
        let book = BookMeta(id: "fake.42", title: "测试", author: "甲")
        let model = ReaderModel(book: book, api: api, library: library, simplified: false)
        return (model, library, cache)
    }

    private var refs: [ChapterRef] {
        (0..<15).map { ChapterRef(id: String($0), title: "第\($0)章") }
    }

    func testLateJumpAndCloseCannotOverwriteReopenedReader() async {
        let gate = ChapterGate()
        let source = FakeSource(
            chapters: refs,
            beforeChapter: { id in
                if id == "4" { await gate.pause() }
            })
        let (old, library, cache) = reader(source)
        await old.start(chapterIndex: 0)
        let jump = Task { await old.openChapter(4) }
        await gate.waitForRequest()
        let api = BookRepository(
            registry: SourceRegistry(sources: [source]), client: FakeClient(),
            cache: cache, shelfStore: cache, isShelved: library.isInShelf)
        let current = ReaderModel(book: old.book, api: api, library: library, simplified: false)
        await current.start(chapterIndex: 10)
        await gate.release()
        await jump.value
        old.close()
        XCTAssertEqual(library.progress(for: current.book.id)?.chapterId, "10")
        await current.openChapter(11)
        current.close()
        XCTAssertEqual(library.progress(for: current.book.id)?.chapterId, "11")
    }

    func testShortenedChapterClampsOldPosition() async {
        let (model, library, _) = reader(FakeSource(chapters: refs))
        await model.start(chapterIndex: 0, paragraph: 999)
        XCTAssertEqual(model.position.paragraph, 1)
        XCTAssertEqual(library.progress(for: model.book.id)?.paragraph, 1)
        model.close()
    }

    func testPartialLibraryRecoveryPreservesOriginal() throws {
        let (model, _, cache) = reader(FakeSource())
        let url = cache.directory.appending(path: "damaged.json")
        let good = BookRecord(meta: model.book, inShelf: true)
        let valid = try JSONSerialization.jsonObject(with: JSONEncoder().encode(good))
        let original = try JSONSerialization.data(withJSONObject: [model.book.id: valid, "bad": 42])
        try original.write(to: url)
        let library = LibraryStore(fileURL: url)
        XCTAssertTrue(library.isInShelf(model.book.id))
        library.saveNow()
        let unchanged = try Data(contentsOf: url)
        XCTAssertEqual(unchanged, original)
        library.move(model.book.id, to: .finished)
        library.saveNow()
        let files = try FileManager.default.contentsOfDirectory(at: cache.directory, includingPropertiesForKeys: nil)
        guard let backup = files.first(where: { $0.lastPathComponent.hasPrefix("damaged.json.recovery-") }) else {
            return XCTFail("应保留无法完整解码的原文件")
        }
        let preserved = try Data(contentsOf: backup)
        XCTAssertEqual(preserved, original)
        XCTAssertEqual(LibraryStore(fileURL: url).records[model.book.id]?.group, .finished)
    }

    func testCloseDuringJumpKeepsLastReadableChapter() async {
        let gate = ChapterGate()
        let (model, library, _) = reader(
            FakeSource(
                chapters: refs,
                beforeChapter: { id in
                    if id == "4" { await gate.pause() }
                }))
        await model.start(chapterIndex: 0)
        let jump = Task { await model.openChapter(4) }
        await gate.waitForRequest()
        model.close()
        await gate.release()
        await jump.value
        XCTAssertEqual(library.progress(for: model.book.id)?.chapterId, "0")
    }

    func testUpdateDistinguishesRenameFromNewChapterWithSameTitle() throws {
        let (model, library, cache) = reader(FakeSource(chapters: refs))
        let book = model.book
        library.addToShelf(book, latestChapter: "开篇", latestChapterId: "1")
        library.updateLatest(book.id, latestChapter: "序章", latestChapterId: "1")
        XCTAssertNil(library.records[book.id]?.pendingUpdateFrom)
        library.updateLatest(book.id, latestChapter: "序章", latestChapterId: "2")
        try library.persist()
        let restored = LibraryStore(fileURL: cache.directory.appending(path: "library.json"))
        XCTAssertEqual(restored.records[book.id]?.pendingUpdateFrom?.id, "1")
        XCTAssertEqual(restored.records[book.id]?.latestChapterId, "2")
        XCTAssertEqual(restored.records[book.id]?.hasUpdate, true)
    }

    func testUpdatedCatalogDoesNotConsumePendingDownload() async throws {
        let source = FakeSource(chapters: refs)
        let (model, library, cache) = reader(source)
        let book = model.book
        let api = BookRepository(
            registry: SourceRegistry(sources: [source]), client: FakeClient(),
            cache: cache, shelfStore: cache, isShelved: library.isInShelf)
        let dir = cache.directory.appending(path: "pending")
        let manager = DownloadManager(api: api, library: library, fileURL: dir.appending(path: "jobs.json"))
        manager.setSuspended(true)
        library.addToShelf(book, latestChapter: refs[11].title)
        library.updateLatest(book.id, latestChapter: refs[12].title, latestChapterId: "12")
        library.updateLatest(book.id, latestChapter: refs[14].title, latestChapterId: "14")
        library.clearUpdate(book.id)
        _ = try await api.catalog(book.id)
        await manager.enqueueUpdates(for: book)
        XCTAssertNil(manager.job(for: book.id))
        XCTAssertEqual(library.records[book.id]?.pendingUpdateFrom?.title, refs[11].title)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        await manager.enqueueUpdates(for: book)
        XCTAssertEqual(manager.job(for: book.id)?.chapters.map(\.id), ["12", "13", "14"])
        XCTAssertNil(library.records[book.id]?.pendingUpdateFrom)
    }

    func testPauseCancelsPendingWriteAndResumeRetries() async throws {
        let gate = ChapterGate()
        let source = FakeSource(chapters: [refs[0]], beforeChapter: { _ in await gate.pause() })
        let (model, library, cache) = reader(source)
        let api = BookRepository(
            registry: SourceRegistry(sources: [source]), client: FakeClient(),
            cache: cache, shelfStore: cache, isShelved: library.isInShelf)
        let manager = DownloadManager(api: api, library: library, fileURL: cache.directory.appending(path: "jobs.json"))
        try await manager.enqueue(model.book, scope: .all)
        await gate.waitForRequest()
        manager.pause(model.book.id)
        XCTAssertEqual(manager.job(for: model.book.id)?.state, .paused)
        await gate.release()
        manager.resume(model.book.id)
        for _ in 0..<100 where manager.job(for: model.book.id)?.isActive == true {
            try await Task.sleep(for: .milliseconds(20))
        }
        let requests = await gate.requests
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(manager.job(for: model.book.id)?.state, .finished)
    }

    func testFailedSavesRetryUsingLatestState() async throws {
        let (model, library, cache) = reader(FakeSource(chapters: refs))
        let api = BookRepository(
            registry: SourceRegistry(sources: [FakeSource(chapters: refs)]),
            client: FakeClient(), cache: cache, shelfStore: cache, isShelved: library.isInShelf)
        let dir = cache.directory.appending(path: "state")
        let jobs = dir.appending(path: "jobs.json")
        let books = dir.appending(path: "books.json")
        let manager = DownloadManager(api: api, library: library, fileURL: jobs)
        manager.setSuspended(true)
        do {
            try await manager.enqueue(model.book, scope: .all)
            XCTFail("任务清单不可写时不应开始下载")
        } catch is CocoaError {}
        XCTAssertTrue(manager.jobs.isEmpty)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try await manager.enqueue(model.book, scope: .all)
        // 清单目录消失，先暂停再取消，重试不得把暂停的旧任务写回。
        try FileManager.default.removeItem(at: dir)
        manager.pause(model.book.id)
        manager.cancel(model.book.id)
        let store = LibraryStore(fileURL: books)
        store.addToShelf(model.book)
        store.saveNow()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: jobs.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let restored = try JSONDecoder().decode([DownloadManager.Job].self, from: Data(contentsOf: jobs))
        XCTAssertTrue(restored.isEmpty)
        XCTAssertTrue(LibraryStore(fileURL: books).isInShelf(model.book.id))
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

    func testFailedOpenPreservesProgressAndRetryTarget() async throws {
        let (model, library, cache) = reader(FakeSource(chapters: refs, beforeChapter: { _ in throw EngineError.blocked }))
        let saved = ReadingProgress(chapterIndex: 6, chapterId: "6", chapterTitle: "第六章", paragraph: 1, totalChapters: 15)
        library.updateProgress(model.book, progress: saved)
        await model.start(chapterIndex: nil)
        guard case .failed = model.phase else { return XCTFail("应加载失败") }
        model.commitProgress()
        XCTAssertEqual(library.progress(for: model.book.id), saved)
        let chapter = ChapterText(bookId: model.book.id, chapterId: "6", title: "第六章", paragraphs: ["春风", "夏雨"])
        try cache.write(chapter, as: "chapter-fake.42-6")
        await model.retry()
        XCTAssertEqual(model.position, ReadPosition(chapter: 6, paragraph: 1))
        model.retire()
    }

    func testCatalogInsertionPreservesChapterIdentity() async throws {
        let (model, library, cache) = reader(FakeSource(chapters: refs))
        try cache.write(Array(refs.dropFirst()), as: "catalog-fake.42")
        await model.start(chapterIndex: 2)
        model.commitProgress()
        XCTAssertEqual(library.progress(for: model.book.id)?.chapterId, "3")
        model.retire()
        let api = BookRepository(registry: SourceRegistry(sources: [FakeSource(chapters: refs)]),
                                 client: FakeClient(), cache: cache, shelfStore: cache) { _ in false }
        let reopened = ReaderModel(book: model.book, api: api, library: library, simplified: false)
        await reopened.start(chapterIndex: nil)
        XCTAssertEqual(reopened.position.chapter, 3)
        XCTAssertEqual(reopened.catalog[reopened.position.chapter].id, "3")
        reopened.retire()
    }

    func testDownloadStartsAtSavedChapterAfterReordering() async throws {
        let (model, library, cache) = reader(FakeSource(chapters: refs))
        let api = BookRepository(
            registry: SourceRegistry(sources: [FakeSource(chapters: refs)]),
            client: FakeClient(), cache: cache, shelfStore: cache, isShelved: library.isInShelf)
        let manager = DownloadManager(api: api, library: library, fileURL: cache.directory.appending(path: "jobs.json"))
        manager.setSuspended(true)
        let saved = ReadingProgress(
            chapterIndex: 2, chapterId: "3", chapterTitle: "第三章", paragraph: 0, totalChapters: 14)
        library.updateProgress(model.book, progress: saved)
        for scope in [DownloadManager.Scope.rest, .next50] {
            try await manager.enqueue(model.book, scope: scope)
            XCTAssertEqual(manager.job(for: model.book.id)?.chapters.first?.id, "3")
        }
        try await manager.enqueue(model.book, scope: .all)
        XCTAssertEqual(manager.job(for: model.book.id)?.chapters.first?.id, "0")
        XCTAssertEqual(saved.index(in: [refs[0]]), 0)
        XCTAssertNil(saved.index(in: []))
    }

    func testOnlyLatestNavigationResumesSpeech() async {
        let gate = ChapterGate()
        let (model, _, _) = reader(
            FakeSource(
                chapters: refs,
                beforeChapter: { id in
                    if id == "4" { await gate.pause() }
                }))
        await model.start(chapterIndex: 0)
        var phases: [ReaderModel.Phase] = []
        model.onNavigation = { phases.append($0) }
        let first = Task { await model.openChapter(4) }
        await gate.waitForRequest()
        XCTAssertEqual(phases, [.loading])
        await model.openChapter(10)
        await gate.release()
        await first.value
        XCTAssertEqual(phases, [.loading, .loading, .ready])
        XCTAssertEqual(model.position.chapter, 10)
        model.retire()
    }

    func testLateAppendCannotReplaceJump() async {
        let gate = ChapterGate()
        let (model, _, _) = reader(FakeSource(chapters: refs, beforeChapter: { id in
            if id == "1" { await gate.pause() }
        }))
        await model.start(chapterIndex: 0)
        let append = Task { await model.appendNext() }
        await gate.waitForRequest()
        await model.openChapter(10)
        await gate.release()
        await append.value
        XCTAssertEqual(model.scrollRange, 10...10)
        XCTAssertEqual(model.position.chapter, 10)
        model.retire()
    }

    func testSharedLoadPublishesDisplayBeforeReturning() async throws {
        let gate = ChapterGate()
        let (model, _, _) = reader(FakeSource(chapters: refs, beforeChapter: { id in
            if id == "1" { await gate.pause() }
        }))
        await model.start(chapterIndex: 0)
        let first = Task { try await model.load(1) }
        await gate.waitForRequest()
        let second = Task {
            try await model.load(1)
            XCTAssertNotNil(model.display[1])
        }
        await gate.release()
        try await first.value
        try await second.value
        let requests = await gate.requests
        XCTAssertEqual(requests, 1)
        model.retire()
    }

    func testScrollWindowAndLastChapterProgress() async {
        let (model, library, _) = reader(FakeSource(chapters: refs))
        await model.start(chapterIndex: 0)
        for i in 1...13 {
            await model.appendNext()
            model.updatePosition(ReadPosition(chapter: i, paragraph: 0))
        }
        await model.appendNext()
        model.updateScrollPosition(ReadPosition(chapter: 13, paragraph: 0), atBottom: false)
        model.commitProgress()
        XCTAssertNil(model.display[0])
        XCTAssertTrue(model.scrollRange.contains(13))
        XCTAssertNotEqual(library.progress(for: model.book.id)?.progressLabel, "100%")
        model.updateScrollPosition(ReadPosition(chapter: 13, paragraph: 0), atBottom: true)
        XCTAssertEqual(model.position.chapter, 14)
        model.commitProgress()
        XCTAssertEqual(library.progress(for: model.book.id)?.progressLabel, "100%")
        model.retire()
    }

    func testFailedWriteCanBeRetriedAndRemovalCancelsDownload() async throws {
        let (_, library, cache) = reader(FakeSource())
        let book = BookMeta(id: "fake.42", title: "测试", author: "甲")
        let storage = DiskCache(name: "DownloadTests." + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage.directory) }
        let api = BookRepository(registry: SourceRegistry(sources: [FakeSource()]), client: FakeClient(),
                                 cache: cache, shelfStore: storage, isShelved: library.isInShelf)
        let manager = DownloadManager(api: api, library: library, fileURL: cache.directory.appending(path: "jobs.json"))
        // 移除空目录模拟写盘失败，不依赖设备剩余空间。
        try FileManager.default.removeItem(at: storage.directory)
        try await manager.enqueue(book, scope: .all)
        for _ in 0..<100 where manager.job(for: book.id)?.isActive == true {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .failed = manager.job(for: book.id)?.state else { return XCTFail("写入失败应停止下载") }
        manager.clearFinished()
        XCTAssertEqual(manager.job(for: book.id)?.done, 0)
        try FileManager.default.createDirectory(at: storage.directory, withIntermediateDirectories: true)
        manager.resume(book.id)
        for _ in 0..<100 where manager.job(for: book.id)?.isActive == true {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(manager.job(for: book.id)?.state, .finished)
        XCTAssertTrue(storage.contains("chapter-fake.42-a/1"))
        library.removeFromShelf(book.id)
        XCTAssertNil(manager.job(for: book.id))
    }

    func testRemovalDuringDownloadStopsPendingWrite() async throws {
        let gate = ChapterGate()
        let source = FakeSource(chapters: [refs[0]], beforeChapter: { _ in await gate.pause() })
        let (_, library, cache) = reader(source)
        let api = BookRepository(registry: SourceRegistry(sources: [source]), client: FakeClient(),
                                 cache: cache, shelfStore: cache, isShelved: library.isInShelf)
        let book = BookMeta(id: "fake.42", title: "测试", author: "甲")
        let manager = DownloadManager(api: api, library: library, fileURL: cache.directory.appending(path: "jobs.json"))
        try await manager.enqueue(book, scope: .all)
        await gate.waitForRequest()
        library.removeFromShelf(book.id)
        // 后一个任务写入后，串行队列一定已经处理完旧请求。
        let next = BookMeta(id: "fake.43", title: "另一本", author: "甲")
        try await manager.enqueue(next, scope: .all)
        await gate.release()
        for _ in 0..<100 where manager.job(for: next.id)?.isActive == true {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(manager.job(for: next.id)?.state, .finished)
        XCTAssertNil(manager.job(for: book.id))
        XCTAssertFalse(cache.contains("chapter-fake.42-0"))
    }
}
