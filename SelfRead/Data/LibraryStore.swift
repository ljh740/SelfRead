import Foundation
import Observation

struct ReadingProgress: Codable, Hashable {
    var chapterIndex: Int
    var chapterId: String
    var chapterTitle: String
    var paragraph: Int
    var totalChapters: Int
    /// 旧记录缺少章内比例，按章首估算，重新阅读后补齐。
    var bookFraction: Double?

    /// 目录插章或重排后按稳定章号定位，旧章被删除时才回退到邻近序号。
    func index(in chapters: [ChapterRef]) -> Int? {
        guard !chapters.isEmpty else { return nil }
        return chapters.firstIndex { $0.id == chapterId } ?? min(max(0, chapterIndex), chapters.count - 1)
    }

    var progressLabel: String {
        BookProgress.label(bookFraction ?? BookProgress.fraction(chapter: chapterIndex, total: totalChapters,
                                                                 offset: 0, count: 0, atEnd: false))
    }
}

/// 各章等权，章内按翻过的页数或滚过的段落数估算，不依赖未下载的正文。
enum BookProgress {
    static func fraction(chapter: Int, total: Int, offset: Int, count: Int, atEnd: Bool) -> Double? {
        guard (0..<total).contains(chapter) else { return nil }
        if chapter == total - 1 && atEnd { return 1 }
        let part = Double(max(0, min(offset, count - 1))) / Double(max(count, 1))
        return (Double(chapter) + part) / Double(total)
    }

    static func label(_ fraction: Double?) -> String {
        guard let fraction else { return "—" }
        if fraction >= 1 { return "100%" }
        // 避免长篇小说在末章之前因四舍五入显示已读完。
        return String(format: "%.1f%%", min(fraction * 100, 99.9))
    }
}

/// 书架分组；没有记录时视为在读
enum ShelfGroup: String, Codable, CaseIterable, Identifiable {
    case reading, saving, finished

    var id: String { rawValue }
    var name: String {
        switch self {
        case .reading: "在读"
        case .saving: "养肥"
        case .finished: "看完"
        }
    }
}

enum ShelfSort: String, CaseIterable, Identifiable {
    case lastRead, updated, added, title

    var id: String { rawValue }
    var name: String {
        switch self {
        case .lastRead: "最近阅读"
        case .updated: "最近更新"
        case .added: "加入时间"
        case .title: "书名"
        }
    }
}

struct BookRecord: Codable, Hashable, Identifiable {
    var meta: BookMeta
    var inShelf: Bool
    var addedAt: Date?
    var lastReadAt: Date?
    var progress: ReadingProgress?
    var latestChapter: String?
    var latestChapterId: String?
    /// 目录可能被详情页或阅读器提前刷新，独立保留待下载区间的起点。
    var pendingUpdateFrom: ChapterRef?
    /// 检查到新章节、且尚未打开阅读
    var hasUpdate: Bool?
    /// 最近一次检查到新章节的时间
    var updatedAt: Date?
    var group: ShelfGroup?

    var shelfGroup: ShelfGroup { group ?? .reading }

    var id: String { meta.id }
}

/// 书架与阅读进度，持久化到 Application Support/library.json。
@MainActor
@Observable
final class LibraryStore {
    private(set) var records: [String: BookRecord] = [:]

    @ObservationIgnored private let file: StateFile
    /// 书架变动回调（书籍 ID，是否在书架），用于迁移离线内容的存储位置
    @ObservationIgnored var onShelfChange: ((String, Bool) -> Void)?
    @ObservationIgnored var onRemoval: ((String) -> Void)?
    /// 每本书只有最近打开的阅读器能提交进度，避免旧实例的延迟回调覆盖新记录。
    @ObservationIgnored private var readers: [String: UUID] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    func beginReading(_ id: String, session: UUID) {
        readers[id] = session
    }

    func isReading(_ id: String, session: UUID) -> Bool { readers[id] == session }

    func endReading(_ id: String, session: UUID) {
        if isReading(id, session: session) { readers[id] = nil }
    }

    convenience init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.init(fileURL: dir.appending(path: "library.json"))
    }

    init(fileURL: URL, sleep: @escaping AsyncDelay = { try await Task.sleep(for: $0) }) {
        file = StateFile(url: fileURL, sleep: sleep)
        records =
            file.read([String: BookRecord].self) { data in
                // 单条记录损坏时保留其他可读书籍，原文件在下次写入前另存。
                let partial = try JSONDecoder().decode([String: Recoverable<BookRecord>].self, from: data)
                return partial.compactMapValues(\.value)
            } ?? [:]
    }

    var shelf: [BookRecord] {
        records.values.filter(\.inShelf).sorted {
            ($0.lastReadAt ?? $0.addedAt ?? .distantPast) > ($1.lastReadAt ?? $1.addedAt ?? .distantPast)
        }
    }

    func shelf(group: ShelfGroup?, sort: ShelfSort) -> [BookRecord] {
        // shelf 已按最近阅读排好；其他排序值相同或缺失时保持这个顺序
        let books = shelf.filter { group == nil || $0.shelfGroup == group }
        func stable(_ precedes: (BookRecord, BookRecord) -> ComparisonResult) -> [BookRecord] {
            books.enumerated().sorted {
                let order = precedes($0.element, $1.element)
                return order == .orderedSame ? $0.offset < $1.offset : order == .orderedAscending
            }.map(\.element)
        }
        func newer(_ a: Date?, _ b: Date?) -> ComparisonResult { (b ?? .distantPast).compare(a ?? .distantPast) }
        switch sort {
        case .lastRead: return books
        case .updated: return stable { newer($0.updatedAt, $1.updatedAt) }
        case .added: return stable { newer($0.addedAt, $1.addedAt) }
        case .title:
            let locale = Locale(identifier: "zh-Hans")
            return stable {
                let a = ChineseConverter.toSimplified($0.meta.title), b = ChineseConverter.toSimplified($1.meta.title)
                return a.compare(b, options: [.numeric, .caseInsensitive], locale: locale)
            }
        }
    }

    func move(_ id: String, to group: ShelfGroup) {
        guard records[id] != nil else { return }
        records[id]?.group = group
        scheduleSave()
    }

    var recent: [BookRecord] {
        records.values.filter { !$0.inShelf && $0.progress != nil }
            .sorted { ($0.lastReadAt ?? .distantPast) > ($1.lastReadAt ?? .distantPast) }
            .prefix(20).map { $0 }
    }

    func isInShelf(_ id: String) -> Bool { records[id]?.inShelf == true }

    func progress(for id: String) -> ReadingProgress? { records[id]?.progress }

    func addToShelf(_ meta: BookMeta, latestChapter: String? = nil, latestChapterId: String? = nil) {
        var record = records[meta.id] ?? BookRecord(meta: meta, inShelf: false)
        let added = !record.inShelf
        record.meta = meta
        record.inShelf = true
        record.addedAt = record.addedAt ?? .now
        if let latestChapter, !latestChapter.isEmpty {
            record.latestChapter = latestChapter
            record.latestChapterId = latestChapterId
        }
        records[meta.id] = record
        scheduleSave()
        if added { onShelfChange?(meta.id, true) }
    }

    func removeFromShelf(_ id: String) {
        records[id]?.inShelf = false
        records[id]?.pendingUpdateFrom = nil
        scheduleSave()
        onRemoval?(id)
        onShelfChange?(id, false)
    }

    func removeRecord(_ id: String) {
        let wasShelved = records[id]?.inShelf == true
        records[id] = nil
        readers[id] = nil
        scheduleSave()
        onRemoval?(id)
        if wasShelved { onShelfChange?(id, false) }
    }

    func updateLatest(_ id: String, latestChapter: String, latestChapterId: String? = nil, meta: BookMeta? = nil) {
        guard var record = records[id] else { return }
        if let meta { record.meta = meta }
        if !latestChapter.isEmpty {
            // 有可靠章号时，区分同名的新章和同一章改名。
            let changed: Bool
            if let oldID = record.latestChapterId, let latestChapterId {
                changed = oldID != latestChapterId
            } else {
                changed = record.latestChapter != latestChapter
            }
            if let old = record.latestChapter, !old.isEmpty, changed {
                let read =
                    latestChapterId.map { $0 == record.progress?.chapterId }
                    ?? (record.progress?.chapterTitle == latestChapter)
                if !read { record.hasUpdate = true }
                record.updatedAt = .now
                if record.inShelf, record.pendingUpdateFrom == nil {
                    record.pendingUpdateFrom = ChapterRef(id: record.latestChapterId ?? "", title: old)
                }
            }
            if latestChapter != record.latestChapter || latestChapterId != nil {
                record.latestChapterId = latestChapterId
            }
            record.latestChapter = latestChapter
        }
        records[id] = record
        scheduleSave()
    }

    func finishUpdateDownload(_ id: String) {
        records[id]?.pendingUpdateFrom = nil
        scheduleSave()
    }

    /// 换源：用新来源的记录替换原记录，保留书架状态与加入时间
    func replace(_ oldId: String, with meta: BookMeta, progress: ReadingProgress?, latestChapter: ChapterRef?) {
        guard oldId != meta.id, let old = records[oldId] else { return }
        let existing = records[meta.id]
        let inShelf = old.inShelf || existing?.inShelf == true
        records[meta.id] = BookRecord(
            meta: meta, inShelf: inShelf,
            addedAt: [old.addedAt, existing?.addedAt].compactMap { $0 }.min(),
            lastReadAt: old.lastReadAt, progress: progress ?? existing?.progress,
            latestChapter: latestChapter?.title, latestChapterId: latestChapter?.id,
            updatedAt: old.updatedAt, group: old.group ?? existing?.group)
        records[oldId] = nil
        readers[oldId] = nil
        scheduleSave()
        onRemoval?(oldId)
        if old.inShelf { onShelfChange?(oldId, false) }
        if inShelf { onShelfChange?(meta.id, true) }
    }

    /// 打开阅读后清除更新标记
    func clearUpdate(_ id: String) {
        guard records[id]?.hasUpdate == true else { return }
        records[id]?.hasUpdate = nil
        scheduleSave()
    }

    /// 用最新的书籍信息修正记录（书名、作者、封面）
    func updateMeta(_ meta: BookMeta) {
        guard var record = records[meta.id], record.meta != meta else { return }
        record.meta = meta
        records[meta.id] = record
        scheduleSave()
    }

    /// 信息不完整（缺封面或作者）的记录
    var incompleteRecords: [BookRecord] {
        records.values.filter { $0.meta.cover == nil || $0.meta.author.isEmpty }
    }

    func updateProgress(_ meta: BookMeta, progress: ReadingProgress) {
        var record = records[meta.id] ?? BookRecord(meta: meta, inShelf: false)
        if record.meta.cover == nil, meta.cover != nil { record.meta = meta }
        if record.progress == progress { return }
        // 重新排版或补齐旧记录的百分比不算一次新的阅读。
        if record.progress?.chapterId != progress.chapterId || record.progress?.paragraph != progress.paragraph {
            record.lastReadAt = .now
        }
        record.progress = progress
        records[meta.id] = record
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        guard saveTask != nil else { return }
        do { try persist() } catch { file.retry(error) { [weak self] in self?.saveNow() } }
    }

    func persist() throws {
        try file.write(records)
        saveTask?.cancel()
        saveTask = nil
    }
}

/// 仅在完整文件解码失败后逐条恢复，未能恢复的内容仍在原文件中。
struct Recoverable<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

/// 延时策略由调用方提供，默认按真实时间等待。
typealias AsyncDelay = @MainActor (Duration) async throws -> Void

/// 原子保存书架、统计和下载清单。重试时重新读取内存状态，避免旧快照覆盖新操作。
@MainActor
final class StateFile {
    private let url: URL
    private var preserveOriginal = false
    private var retryTask: Task<Void, Never>?
    private var delay = 2

    private let sleep: AsyncDelay

    init(url: URL, sleep: @escaping AsyncDelay = { try await Task.sleep(for: $0) }) {
        self.url = url
        self.sleep = sleep
    }

    func read<T: Decodable>(_ type: T.Type, recover: ((Data) throws -> T)? = nil) -> T? {
        do {
            let data = try Data(contentsOf: url)
            do {
                return try JSONDecoder().decode(type, from: data)
            } catch {
                preserveOriginal = true
                NSLog("[Storage] %@ 无法完整解码：%@", url.lastPathComponent, error.localizedDescription)
                return try recover?(data)
            }
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            preserveOriginal = true
            NSLog("[Storage] %@ 读取失败：%@", url.lastPathComponent, error.localizedDescription)
            return nil
        }
    }

    func write<T: Encodable>(_ value: T) throws {
        let data = try JSONEncoder().encode(value)
        if preserveOriginal {
            let backup = url.appendingPathExtension("recovery-" + UUID().uuidString)
            try FileManager.default.copyItem(at: url, to: backup)
            preserveOriginal = false
        }
        try data.write(to: url, options: .atomic)
        retryTask?.cancel()
        retryTask = nil
        delay = 2
    }

    func retry(_ error: Error, save: @escaping @MainActor () -> Void) {
        NSLog("[Storage] %@ 保存失败：%@", url.lastPathComponent, error.localizedDescription)
        guard retryTask == nil else { return }
        retryTask = Task { [weak self, delay, sleep] in
            do { try await sleep(.seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            self.delay = min(delay * 2, 60)
            save()
        }
    }
}
