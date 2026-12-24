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
}
