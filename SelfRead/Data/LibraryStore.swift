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

    @ObservationIgnored private let fileURL: URL
    /// 书架变动回调（书籍 ID，是否在书架），用于迁移离线内容的存储位置
    @ObservationIgnored var onShelfChange: ((String, Bool) -> Void)?
    @ObservationIgnored var onRemoval: ((String) -> Void)?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    convenience init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.init(fileURL: dir.appending(path: "library.json"))
    }

    init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: BookRecord].self, from: data) {
            records = decoded
        }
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

    func addToShelf(_ meta: BookMeta, latestChapter: String? = nil) {
        var record = records[meta.id] ?? BookRecord(meta: meta, inShelf: false)
        let added = !record.inShelf
        record.meta = meta
        record.inShelf = true
        record.addedAt = record.addedAt ?? .now
        if let latestChapter { record.latestChapter = latestChapter }
        records[meta.id] = record
        scheduleSave()
        if added { onShelfChange?(meta.id, true) }
    }

    func removeFromShelf(_ id: String) {
        records[id]?.inShelf = false
        scheduleSave()
        onRemoval?(id)
        onShelfChange?(id, false)
    }

    func removeRecord(_ id: String) {
        let wasShelved = records[id]?.inShelf == true
        records[id] = nil
        scheduleSave()
        onRemoval?(id)
        if wasShelved { onShelfChange?(id, false) }
    }

    func updateLatest(_ id: String, latestChapter: String, meta: BookMeta? = nil) {
        guard var record = records[id] else { return }
        // 最新章节变化，且不是已读到的那一章，才算有更新（首次记录不算）
        if let old = record.latestChapter, !latestChapter.isEmpty, old != latestChapter,
           record.progress?.chapterTitle != latestChapter {
            record.hasUpdate = true
        }
        if let old = record.latestChapter, !latestChapter.isEmpty, old != latestChapter { record.updatedAt = .now }
        record.latestChapter = latestChapter
        if let meta { record.meta = meta }
        records[id] = record
        scheduleSave()
    }

    /// 换源：用新来源的记录替换原记录，保留书架状态与加入时间
    func replace(_ oldId: String, with meta: BookMeta, progress: ReadingProgress?, latestChapter: String?) {
        guard oldId != meta.id, let old = records[oldId] else { return }
        let existing = records[meta.id]
        let inShelf = old.inShelf || existing?.inShelf == true
        records[meta.id] = BookRecord(
            meta: meta, inShelf: inShelf,
            addedAt: [old.addedAt, existing?.addedAt].compactMap { $0 }.min(),
            lastReadAt: old.lastReadAt, progress: progress ?? existing?.progress, latestChapter: latestChapter,
            updatedAt: old.updatedAt, group: old.group ?? existing?.group)
        records[oldId] = nil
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
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
