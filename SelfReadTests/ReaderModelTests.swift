import XCTest

@testable import SelfRead

@MainActor
final class ReaderModelTests: XCTestCase {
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

    func testFailedOpenPreservesProgressAndRetryTarget() async throws {
        let (model, library, cache) = reader(
            FakeSource(chapters: refs, beforeChapter: { _ in throw EngineError.blocked }))
        let saved = ReadingProgress(
            chapterIndex: 6, chapterId: "6", chapterTitle: "第六章", paragraph: 1, totalChapters: 15)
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
        let api = BookRepository(
            registry: SourceRegistry(sources: [FakeSource(chapters: refs)]),
            client: FakeClient(), cache: cache, shelfStore: cache
        ) { _ in false }
        let reopened = ReaderModel(book: model.book, api: api, library: library, simplified: false)
        await reopened.start(chapterIndex: nil)
        XCTAssertEqual(reopened.position.chapter, 3)
        XCTAssertEqual(reopened.catalog[reopened.position.chapter].id, "3")
        reopened.retire()
    }

    func testOnlyLatestNavigationReportsReady() async {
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
        let (model, _, _) = reader(
            FakeSource(
                chapters: refs,
                beforeChapter: { id in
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
        let (model, _, _) = reader(
            FakeSource(
                chapters: refs,
                beforeChapter: { id in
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
}
