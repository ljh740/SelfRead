import Foundation
import Observation

/// 离线下载：逐章串行下载，跳过已缓存章节，限速以免触发网站风控
@MainActor
@Observable
final class DownloadManager {
    enum Scope: String, CaseIterable, Identifiable {
        case next50, rest, all
        var id: String { rawValue }
        var title: String {
            switch self {
            case .next50: "后续 50 章"
            case .rest: "后续全部"
            case .all: "全本"
            }
        }
    }

    enum State: Codable, Equatable {
        case queued, running, paused, finished
        case failed(String)
    }

    struct Job: Codable, Identifiable {
        var meta: BookMeta
        var chapters: [ChapterRef]
        var done: Int
        var state: State
        var id: String { meta.id }
        var progress: Double { chapters.isEmpty ? 1 : Double(done) / Double(chapters.count) }
        var isActive: Bool { state == .queued || state == .running || state == .paused }
    }

    private(set) var jobs: [Job] = []

    @ObservationIgnored private let api: BookRepository
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private var runner: Task<Void, Never>?
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var activeRequest: (bookId: String, task: Task<ChapterText, Error>)?

    /// 任务清单文件。只在任务增删或状态变化时写入，进度在恢复时按已缓存章节重算
    @ObservationIgnored private let file: StateFile

    @ObservationIgnored private let sleep: AsyncDelay

    init(
        api: BookRepository, library: LibraryStore, fileURL: URL? = nil,
        sleep: @escaping AsyncDelay = { try await Task.sleep(for: $0) }
    ) {
        self.api = api
        self.library = library
        self.sleep = sleep
        file = StateFile(url: fileURL ?? URL.applicationSupportDirectory.appending(path: "downloads.json"), sleep: sleep)
        library.onRemoval = { [weak self] id in self?.cancel(id) }
        restore()
        startRunner()
    }

    // MARK: - 持久化

    private func save() {
        do { try file.write(jobs) } catch { file.retry(error) { [weak self] in self?.save() } }
    }

    /// 恢复上次未完成的任务：执行中的重新排队，暂停和失败的保持原状，已完成的不再显示
    private func restore() {
        let saved =
            file.read([Job].self) { data in
                try JSONDecoder().decode([Recoverable<Job>].self, from: data).compactMap(\.value)
            } ?? []
        jobs = saved.compactMap { saved in
            guard saved.state != .finished, library.isInShelf(saved.id) else { return nil }
            var job = saved
            job.done = cachedCount(job.id, job.chapters)
            if job.done == job.chapters.count { return nil }
            if job.state == .running { job.state = .queued }
            return job
        }
    }

    private func cachedCount(_ bookId: String, _ chapters: [ChapterRef]) -> Int {
        chapters.filter { api.isChapterCached(bookId: bookId, chapterId: $0.id) }.count
    }

    func job(for bookId: String) -> Job? { jobs.first { $0.id == bookId } }

    /// 新建下载任务（自动加入书架，保证内容存入不会被系统清理的目录）
    func enqueue(_ meta: BookMeta, scope: Scope) async throws {
        let wasShelved = library.isInShelf(meta.id)
        var catalog = api.cachedCatalog(meta.id) ?? []
        if catalog.isEmpty { catalog = try await api.catalog(meta.id) }
        try Task.checkCancellation()
        guard !wasShelved || library.isInShelf(meta.id) else { throw CancellationError() }
        let start: Int
        switch scope {
        case .all: start = 0
        case .next50, .rest: start = library.progress(for: meta.id)?.index(in: catalog) ?? 0
        }
        var slice = Array(catalog[start...])
        if scope == .next50 { slice = Array(slice.prefix(50)) }

        if !wasShelved {
            library.addToShelf(meta, latestChapter: catalog.last?.title, latestChapterId: catalog.last?.id)
        }
        try library.persist()
        let cached = cachedCount(meta.id, slice)
        let job = Job(meta: meta, chapters: slice, done: cached, state: cached == slice.count ? .finished : .queued)
        var proposed = jobs
        if let index = proposed.firstIndex(where: { $0.id == meta.id }) {
            proposed[index] = job
        } else {
            proposed.append(job)
        }
        // 手动开始下载前先持久化，失败时沿用下载菜单的错误提示。
        try file.write(proposed)
        if activeRequest?.bookId == meta.id { activeRequest?.task.cancel() }
        jobs = proposed
        startRunner()
    }

    /// 书架的更新标记独立于阅读红点和目录缓存。只有清单保存成功才消费标记。
    func enqueueUpdates(for meta: BookMeta) async {
        guard let record = library.records[meta.id], record.inShelf,
            let previous = record.pendingUpdateFrom, let latest = record.latestChapter
        else { return }
        let old = api.cachedCatalog(meta.id) ?? []
        do {
            let catalog = try await api.catalog(meta.id)
            guard !Task.isCancelled, let current = library.records[meta.id], current.inShelf,
                current.pendingUpdateFrom == previous, current.latestChapter == latest,
                current.latestChapterId == record.latestChapterId,
                let end = catalog.lastIndex(where: { ref in
                    if let id = record.latestChapterId { return ref.id == id }
                    return ref.title == latest
                })
            else { return }
            let start = catalog.lastIndex { $0.id == previous.id } ?? catalog.lastIndex { $0.title == previous.title }
            let candidates: [ChapterRef]
            if let start, start < end {
                candidates = Array(catalog[(start + 1)...end].suffix(50))
            } else {
                // 原章节已被删除或更名时优先使用差集，无法比较时只补最新章。
                let added = old.isEmpty ? [] : Self.newChapters(old: old, new: catalog)
                candidates = added.isEmpty ? [catalog[end]] : added
            }
            let added = candidates.filter { !api.isChapterCached(bookId: meta.id, chapterId: $0.id) }
            if !added.isEmpty {
                var proposed = jobs
                if let index = proposed.firstIndex(where: { $0.id == meta.id && $0.state != .finished }) {
                    let existing = Set(proposed[index].chapters.map(\.id))
                    proposed[index].chapters += added.filter { !existing.contains($0.id) }
                } else {
                    proposed.removeAll { $0.id == meta.id }
                    proposed.append(Job(meta: meta, chapters: added, done: 0, state: .queued))
                }
                try file.write(proposed)
                jobs = proposed
                startRunner()
            }
            library.finishUpdateDownload(meta.id)
        } catch {
            NSLog("[Download] 新章节未入队，等待下次检查：%@", error.localizedDescription)
        }
    }

    /// 新目录比旧目录多出的章节，最多 50 章，避免目录大改时触发整本下载
    nonisolated static func newChapters(old: [ChapterRef], new: [ChapterRef], limit: Int = 50) -> [ChapterRef] {
        let known = Set(old.map(\.id))
        return Array(new.filter { !known.contains($0.id) }.prefix(limit))
    }

    func pause(_ id: String) {
        if activeRequest?.bookId == id { activeRequest?.task.cancel() }
        update(id) { if $0.state == .running || $0.state == .queued { $0.state = .paused } }
    }

    func resume(_ id: String) {
        update(id) { if $0.state != .finished { $0.state = .queued } }
        startRunner()
    }

    func cancel(_ id: String) {
        guard job(for: id) != nil else { return }
        if activeRequest?.bookId == id { activeRequest?.task.cancel() }
        jobs.removeAll { $0.id == id }
        save()
    }

    func clearFinished() {
        jobs.removeAll { $0.state == .finished }
        save()
    }

    /// App 进入后台时暂停、回到前台时继续
    func setSuspended(_ value: Bool) {
        suspended = value
        if value {
            activeRequest?.task.cancel()
        } else {
            startRunner()
        }
    }

    // MARK: - 执行

    private func update(_ id: String, _ change: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        let state = jobs[index].state
        change(&jobs[index])
        if jobs[index].state != state { save() }
    }

    private func startRunner() {
        guard runner == nil else { return }
        runner = Task { [weak self] in
            await self?.run()
            self?.runner = nil
        }
    }

    private func run() async {
        while !suspended, let index = jobs.firstIndex(where: { $0.state == .queued || $0.state == .running }) {
            let id = jobs[index].id
            update(id) { $0.state = .running }
            await download(id)
        }
    }

    private func download(_ id: String) async {
        var failures = 0
        // 游标只在本轮有效，恢复任务时重新核对缓存。追加章节仍在同一轮处理。
        var cursor = 0
        while !suspended, let job = job(for: id), job.state == .running {
            while cursor < job.chapters.count,
                  api.isChapterCached(bookId: id, chapterId: job.chapters[cursor].id) {
                cursor += 1
            }
            guard cursor < job.chapters.count else {
                update(id) {
                    $0.done = $0.chapters.count
                    $0.state = .finished
                }
                return
            }
            let chapter = job.chapters[cursor]
            let request = Task { [api] in
                try Task.checkCancellation()
                return try await api.chapter(bookId: id, chapterId: chapter.id, requirePersistence: true)
            }
            activeRequest = (id, request)
            let result = await request.result
            activeRequest = nil
            guard !request.isCancelled, !suspended, self.job(for: id)?.state == .running else { return }
            do {
                _ = try result.get()
                failures = 0
                cursor += 1
                update(id) { $0.done = min($0.done + 1, $0.chapters.count) }
                #if DEBUG || DEBUGHOOKS
                if let job = self.job(for: id) { NSLog("[Download] %@ %d/%d", id, job.done, job.chapters.count) }
                #endif
                try? await sleep(.milliseconds(300))
            } catch {
                if error is CocoaError {
                    update(id) { $0.state = .failed("章节保存失败：\(error.localizedDescription)") }
                    return
                }
                if !NetworkMonitor.shared.isOnline {
                    await NetworkMonitor.shared.waitUntilOnline()
                    continue
                }
                failures += 1
                if failures > 2 {
                    update(id) { $0.state = .failed("第「\(chapter.title)」章下载失败：\(error.localizedDescription)") }
                    return
                }
                try? await sleep(.seconds(failures))
            }
        }
    }
}
