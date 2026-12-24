import Observation
import XCTest

@testable import SelfRead

@MainActor
final class DownloadManagerTests: XCTestCase {
    private let book = BookMeta(id: "fake.42", title: "春日", author: "甲")

    private func fixture(_ source: FakeSource, storage: DiskCache? = nil) -> (BookRepository, LibraryStore, DiskCache) {
        let cache = DiskCache(name: "DownloadTests." + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: cache.directory) }
        let library = LibraryStore(fileURL: cache.directory.appending(path: "library.json"))
        let api = BookRepository(
            registry: SourceRegistry(sources: [source]), client: FakeClient(),
            cache: cache, shelfStore: storage ?? cache, isShelved: library.isInShelf)
        return (api, library, cache)
    }

    private func makeManager(_ api: BookRepository, _ library: LibraryStore, _ cache: DiskCache) -> DownloadManager {
        DownloadManager(
            api: api, library: library, fileURL: cache.directory.appending(path: "jobs.json"),
            sleep: { duration in XCTAssertEqual(duration, .milliseconds(300)) })
    }

    private func chapters(_ range: ClosedRange<Int>) -> [ChapterRef] {
        range.map { ChapterRef(id: "\($0)", title: "第\($0)章") }
    }

    /// 首次观察也会读取当前状态，任务在注册前已经结束时同样有效。
    private func waitForCompletion(
        _ manager: DownloadManager, id: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let done = XCTestExpectation(description: "下载完成或失败")
        let observer = Task {
            for await state in Observations({ manager.job(for: id)?.state }) {
                switch state {
                case .finished, .failed:
                    done.fulfill()
                    return
                default:
                    continue
                }
            }
        }
        defer { observer.cancel() }
        let result = await XCTWaiter.fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(
            result, .completed, "任务未结束：\(String(describing: manager.job(for: id)?.state))", file: file, line: line)
    }

    func testNewChaptersOnlyContainsAddedOnes() {
        XCTAssertEqual(DownloadManager.newChapters(old: chapters(1...3), new: chapters(1...5)).map(\.id), ["4", "5"])
        XCTAssertTrue(DownloadManager.newChapters(old: chapters(1...3), new: chapters(1...3)).isEmpty)
        XCTAssertEqual(DownloadManager.newChapters(old: chapters(1...1), new: chapters(1...200)), chapters(151...200))
    }

    func testRestoresUnfinishedJobs() throws {
        let (api, library, cache) = fixture(FakeSource())
        cache.save(["占位"], as: "chapter-\(book.id)-1")
        library.addToShelf(book)
        let file = cache.directory.appending(path: "downloads.json")
        var finished = book
        finished.id = "43"
        library.addToShelf(finished)
        let jobs = [
            DownloadManager.Job(meta: book, chapters: chapters(1...3), done: 0, state: .paused),
            DownloadManager.Job(meta: finished, chapters: chapters(1...3), done: 3, state: .finished),
        ]
        try JSONEncoder().encode(jobs).write(to: file)

        let manager = DownloadManager(api: api, library: library, fileURL: file)
        XCTAssertEqual(manager.jobs.map(\.id), [book.id])
        XCTAssertEqual(manager.jobs.first?.state, .paused)
        XCTAssertEqual(manager.jobs.first?.done, 1)

        manager.cancel(book.id)
        XCTAssertTrue(DownloadManager(api: api, library: library, fileURL: file).jobs.isEmpty)
    }

    func testUpdatedCatalogDoesNotConsumePendingDownload() async throws {
        let source = FakeSource(chapters: refs)
        let (api, library, cache) = fixture(source)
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
        let (api, library, cache) = fixture(source)
        let manager = makeManager(api, library, cache)
        try await manager.enqueue(book, scope: .all)
        await gate.waitForRequest()
        manager.pause(book.id)
        XCTAssertEqual(manager.job(for: book.id)?.state, .paused)
        await gate.release()
        manager.resume(book.id)
        await waitForCompletion(manager, id: book.id)
        let requests = await gate.requests
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(manager.job(for: book.id)?.state, .finished)
    }

    func testFailedSavesRetryUsingLatestState() async throws {
        let (api, library, cache) = fixture(FakeSource(chapters: refs))
        let dir = cache.directory.appending(path: "state")
        let jobs = dir.appending(path: "jobs.json")
        let books = dir.appending(path: "books.json")
        let retried = XCTestExpectation(description: "清单与书架各重试一次")
        retried.expectedFulfillmentCount = 2
        let retryDelay: AsyncDelay = { duration in
            XCTAssertEqual(duration, .seconds(2))
            retried.fulfill()
        }
        let manager = DownloadManager(api: api, library: library, fileURL: jobs, sleep: retryDelay)
        manager.setSuspended(true)
        do {
            try await manager.enqueue(book, scope: .all)
            XCTFail("任务清单不可写时不应开始下载")
        } catch is CocoaError {}
        XCTAssertTrue(manager.jobs.isEmpty)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try await manager.enqueue(book, scope: .all)
        // 清单目录消失，先暂停再取消，重试不得把暂停的旧任务写回。
        try FileManager.default.removeItem(at: dir)
        manager.pause(book.id)
        manager.cancel(book.id)
        let store = LibraryStore(fileURL: books, sleep: retryDelay)
        store.addToShelf(book)
        store.saveNow()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let result = await XCTWaiter.fulfillment(of: [retried], timeout: 3)
        XCTAssertEqual(result, .completed)
        let restored = try JSONDecoder().decode([DownloadManager.Job].self, from: Data(contentsOf: jobs))
        XCTAssertTrue(restored.isEmpty)
        XCTAssertTrue(LibraryStore(fileURL: books).isInShelf(book.id))
    }

    func testDownloadStartsAtSavedChapterAfterReordering() async throws {
        let (api, library, cache) = fixture(FakeSource(chapters: refs))
        let manager = makeManager(api, library, cache)
        manager.setSuspended(true)
        let saved = ReadingProgress(
            chapterIndex: 2, chapterId: "3", chapterTitle: "第三章", paragraph: 0, totalChapters: 14)
        library.updateProgress(book, progress: saved)
        for scope in [DownloadManager.Scope.rest, .next50] {
            try await manager.enqueue(book, scope: scope)
            XCTAssertEqual(manager.job(for: book.id)?.chapters.first?.id, "3")
        }
        try await manager.enqueue(book, scope: .all)
        XCTAssertEqual(manager.job(for: book.id)?.chapters.first?.id, "0")
        XCTAssertEqual(saved.index(in: [refs[0]]), 0)
        XCTAssertNil(saved.index(in: []))
    }

    func testFailedWriteCanBeRetriedAndRemovalCancelsDownload() async throws {
        let storage = DiskCache(name: "DownloadTests." + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage.directory) }
        let (api, library, cache) = fixture(FakeSource(), storage: storage)
        let manager = makeManager(api, library, cache)
        // 移除空目录模拟写盘失败，不依赖设备剩余空间。
        try FileManager.default.removeItem(at: storage.directory)
        try await manager.enqueue(book, scope: .all)
        await waitForCompletion(manager, id: book.id)
        guard case .failed = manager.job(for: book.id)?.state else { return XCTFail("写入失败应停止下载") }
        manager.clearFinished()
        XCTAssertEqual(manager.job(for: book.id)?.done, 0)
        try FileManager.default.createDirectory(at: storage.directory, withIntermediateDirectories: true)
        manager.resume(book.id)
        await waitForCompletion(manager, id: book.id)
        XCTAssertEqual(manager.job(for: book.id)?.state, .finished)
        XCTAssertTrue(storage.contains("chapter-fake.42-a/1"))
        library.removeFromShelf(book.id)
        XCTAssertNil(manager.job(for: book.id))
    }

    func testRemovalDuringDownloadStopsPendingWrite() async throws {
        let gate = ChapterGate()
        let source = FakeSource(chapters: [refs[0]], beforeChapter: { _ in await gate.pause() })
        let (api, library, cache) = fixture(source)
        let manager = makeManager(api, library, cache)
        try await manager.enqueue(book, scope: .all)
        await gate.waitForRequest()
        library.removeFromShelf(book.id)
        // 后一个任务写入后，串行队列一定已经处理完旧请求。
        let next = BookMeta(id: "fake.43", title: "另一本", author: "甲")
        try await manager.enqueue(next, scope: .all)
        await gate.release()
        await waitForCompletion(manager, id: next.id)
        XCTAssertEqual(manager.job(for: next.id)?.state, .finished)
        XCTAssertNil(manager.job(for: book.id))
        XCTAssertFalse(cache.contains("chapter-fake.42-0"))
    }
}
