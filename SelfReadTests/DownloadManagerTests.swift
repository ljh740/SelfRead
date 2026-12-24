import XCTest

@testable import SelfRead

@MainActor
final class DownloadManagerTests: XCTestCase {
    private let book = BookMeta(id: "42", title: "春日", author: "甲", cover: nil)

    private func chapters(_ range: ClosedRange<Int>) -> [ChapterRef] {
        range.map { ChapterRef(id: "\($0)", title: "第\($0)章") }
    }

    func testNewChaptersOnlyContainsAddedOnes() {
        XCTAssertEqual(DownloadManager.newChapters(old: chapters(1...3), new: chapters(1...5)).map(\.id), ["4", "5"])
        XCTAssertTrue(DownloadManager.newChapters(old: chapters(1...3), new: chapters(1...3)).isEmpty)
        XCTAssertEqual(DownloadManager.newChapters(old: chapters(1...1), new: chapters(1...200)).count, 50)
    }

    func testRestoresUnfinishedJobs() throws {
        let name = "DownloadManagerTests." + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appending(path: name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = DiskCache(name: name)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: cache.directory)
        }
        cache.save(["占位"], as: "chapter-42-1")
        let api = BookRepository(client: SiteClient(solver: WebEngine()), cache: cache, shelfStore: cache) { _ in false }
        let library = LibraryStore(fileURL: directory.appending(path: "library.json"))
        library.addToShelf(book)
        let file = directory.appending(path: "downloads.json")
        var finished = book
        finished.id = "43"
        let jobs = [
            DownloadManager.Job(meta: book, chapters: chapters(1...3), done: 0, state: .paused),
            DownloadManager.Job(meta: finished, chapters: chapters(1...3), done: 3, state: .finished),
        ]
        try JSONEncoder().encode(jobs).write(to: file)

        let manager = DownloadManager(api: api, library: library, fileURL: file)
        XCTAssertEqual(manager.jobs.map(\.id), ["42"])
        XCTAssertEqual(manager.jobs.first?.state, .paused)
        XCTAssertEqual(manager.jobs.first?.done, 1)

        manager.cancel("42")
        XCTAssertTrue(DownloadManager(api: api, library: library, fileURL: file).jobs.isEmpty)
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
