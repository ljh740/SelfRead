import XCTest

@testable import SelfRead

@MainActor
final class ReadingStateTests: XCTestCase {
    func testBookProgressLabel() {
        func label(_ chapter: Int, _ total: Int, _ offset: Int, _ count: Int, atEnd: Bool = false) -> String {
            BookProgress.label(BookProgress.fraction(chapter: chapter, total: total, offset: offset,
                                                     count: count, atEnd: atEnd))
        }
        XCTAssertEqual(label(0, 0, 0, 0), "—")
        XCTAssertEqual(label(0, 1, 0, 10), "0.0%")
        XCTAssertEqual(label(36, 100, 8, 10), "36.8%")
        XCTAssertEqual(label(2, 4, 0, 0, atEnd: true), "50.0%")
        XCTAssertEqual(label(9999, 10000, 8, 10), "99.9%")
        XCTAssertEqual(label(0, 1, 0, 1, atEnd: true), "100%")
    }

    func testLegacyProgressAndFractionRoundTrip() throws {
        let data = Data(#"{"chapterIndex":6,"chapterId":"88","chapterTitle":"第七章","paragraph":14,"totalChapters":20}"#.utf8)
        var saved = try JSONDecoder().decode(ReadingProgress.self, from: data)
        XCTAssertEqual(saved.progressLabel, "30.0%")
        saved.bookFraction = BookProgress.fraction(chapter: 6, total: 20, offset: 14, count: 20, atEnd: false)
        let restored = try JSONDecoder().decode(ReadingProgress.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(restored.progressLabel, "33.5%")
        XCTAssertEqual(restored.paragraph, 14)
    }

    private let book = BookMeta(id: "42", title: "春日", author: "甲", cover: "/42.jpg")
    private let progress = ReadingProgress(
        chapterIndex: 6, chapterId: "88", chapterTitle: "第七章", paragraph: 14, totalChapters: 20)

    private func storage() throws -> (URL, UserDefaults) {
        let name = "ReadingStateTests." + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appending(path: name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try FileManager.default.removeItem(at: directory)
        }
        return (directory.appending(path: "library.json"), defaults)
    }

    func testStatsRetryAfterFailedWriteWithoutNewActivity() throws {
        let directory = try storage().0.deletingLastPathComponent().appending(path: "pending")
        let url = directory.appending(path: "stats.json")
        let stats = ReadingStats(fileURL: url)
        stats.recordActivity(book: book, chapter: 0)
        stats.tick(book: book, seconds: 5)
        stats.save()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        stats.save()
        XCTAssertEqual(ReadingStats(fileURL: url).data.books[book.id], 5)
    }

    func testRemovingFromShelfPreservesRecentProgress() throws {
        let store = LibraryStore(fileURL: try storage().0)
        store.updateProgress(book, progress: progress)
        XCTAssertFalse(store.isInShelf(book.id))
        XCTAssertNotNil(store.recent.first?.lastReadAt)
        store.addToShelf(book, latestChapter: "尾声")
        let added = try XCTUnwrap(store.shelf.first?.addedAt)
        store.addToShelf(book)
        XCTAssertEqual(store.shelf.map(\.id), [book.id])
        XCTAssertEqual(store.shelf.first?.addedAt, added)
        XCTAssertTrue(store.recent.isEmpty)
        store.removeFromShelf(book.id)
        XCTAssertTrue(store.shelf.isEmpty)
        XCTAssertEqual(store.recent.first?.progress, progress)
        XCTAssertEqual(store.recent.first?.latestChapter, "尾声")
    }

    func testProgressUpdatesOnlyWhenPositionChanges() throws {
        let store = LibraryStore(fileURL: try storage().0)
        store.updateProgress(book, progress: progress)
        let original = try XCTUnwrap(store.records[book.id])
        store.updateProgress(book, progress: progress)
        XCTAssertEqual(store.records[book.id], original)
        var next = progress
        next.bookFraction = 0.335
        store.updateProgress(book, progress: next)
        XCTAssertEqual(store.records[book.id]?.lastReadAt, original.lastReadAt)
        XCTAssertEqual(store.progress(for: book.id)?.progressLabel, "33.5%")
        next.paragraph += 1
        store.updateProgress(book, progress: next)
        XCTAssertEqual(store.progress(for: book.id), next)
    }

    func testMetadataRepairsOnlyExistingRecords() throws {
        let store = LibraryStore(fileURL: try storage().0)
        store.updateMeta(book)
        XCTAssertTrue(store.records.isEmpty)
        var missingCover = book
        missingCover.cover = nil
        var missingAuthor = book
        missingAuthor.id = "43"
        missingAuthor.author = ""
        store.updateProgress(missingCover, progress: progress)
        store.addToShelf(missingAuthor)
        XCTAssertEqual(store.incompleteRecords.map(\.id).sorted(), ["42", "43"])
        store.updateMeta(book)
        XCTAssertEqual(store.incompleteRecords.map(\.id), ["43"])
        XCTAssertEqual(store.recent.first?.meta, book)
        XCTAssertEqual(store.progress(for: book.id), progress)
    }

    func testLibraryRoundTrip() throws {
        let url = try storage().0
        let store = LibraryStore(fileURL: url)
        store.addToShelf(book, latestChapter: "尾声")
        store.updateProgress(book, progress: progress)
        store.saveNow()
        let restored = LibraryStore(fileURL: url)
        XCTAssertEqual(restored.shelf.map(\.meta), [book])
        XCTAssertEqual(restored.progress(for: book.id), progress)
        XCTAssertEqual(restored.shelf.first?.latestChapter, "尾声")
        XCTAssertNotNil(restored.shelf.first?.lastReadAt)
    }

    func testOpenRestoreAndClose() throws {
        let (url, defaults) = try storage()
        let app = AppModel(library: LibraryStore(fileURL: url), defaults: defaults)
        app.openReader(book, chapterIndex: 6)
        let data = try XCTUnwrap(defaults.data(forKey: "openReaderBook"))
        XCTAssertEqual(try JSONDecoder().decode(BookMeta.self, from: data), book)
        let restored = AppModel(library: LibraryStore(fileURL: url), defaults: defaults)
        restored.restoreReaderIfNeeded()
        XCTAssertEqual(restored.readerRoute?.book, book)
        XCTAssertNil(restored.readerRoute?.chapterIndex)
        restored.readerRoute = nil
        XCTAssertNil(defaults.object(forKey: "openReaderBook"))
        restored.restoreReaderIfNeeded()
        XCTAssertNil(restored.readerRoute)
    }

    func testRestorePrefersLibraryAndPreservesActiveRoute() throws {
        let (url, defaults) = try storage()
        let store = LibraryStore(fileURL: url)
        store.addToShelf(book)
        var old = book
        old.title = "旧名"
        let app = AppModel(library: store, defaults: defaults)
        app.openReader(old, chapterIndex: 2)
        let routeID = app.readerRoute?.id
        app.restoreReaderIfNeeded()
        XCTAssertEqual(app.readerRoute?.id, routeID)
        XCTAssertEqual(app.readerRoute?.chapterIndex, 2)
        let restored = AppModel(library: store, defaults: defaults)
        restored.restoreReaderIfNeeded()
        XCTAssertEqual(restored.readerRoute?.book, book)
    }

    func testMalformedRestoreDataIsIgnored() throws {
        let (url, defaults) = try storage()
        defaults.set(Data("invalid".utf8), forKey: "openReaderBook")
        let app = AppModel(library: LibraryStore(fileURL: url), defaults: defaults)
        app.restoreReaderIfNeeded()
        XCTAssertNil(app.readerRoute)
    }

    func testSettingsDefaults() throws {
        let settings = ReaderSettings(defaults: try storage().1)
        XCTAssertEqual(settings.fontSize, 20)
        XCTAssertEqual(settings.lineSpacing, 6)
        XCTAssertEqual(settings.paragraphSpacing, 0.4)
        XCTAssertEqual(settings.theme, .paper)
        XCTAssertEqual(settings.pageMode, .scroll)
        XCTAssertEqual(settings.readerFont, .system)
        XCTAssertTrue(settings.useSimplified)
        XCTAssertTrue(settings.tapToPage)
        XCTAssertTrue(settings.keepScreenOn)
        XCTAssertTrue(settings.followSystemDark)
    }

    func testLegacySerifFallbackAndExplicitFontPriority() throws {
        let defaults = try storage().1
        defaults.set(false, forKey: "serifFont")
        XCTAssertEqual(ReaderSettings(defaults: defaults).readerFont, .system)
        defaults.set(true, forKey: "serifFont")
        defaults.set("obsolete", forKey: "readerFont")
        let settings = ReaderSettings(defaults: defaults)
        XCTAssertEqual(settings.readerFont, .songti)
        settings.readerFont = .kaiti
        XCTAssertEqual(ReaderSettings(defaults: defaults).readerFont, .kaiti)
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
}
