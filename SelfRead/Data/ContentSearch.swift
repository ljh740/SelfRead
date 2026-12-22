import Foundation
import Observation

/// 一本书已缓存的章节，可在后台线程读取
struct LocalChapters: Sendable {
    let bookId: String
    let stores: [DiskCache]
    let cleaner: TextCleaner?

    private func key(_ chapterId: String) -> String { "chapter-\(bookId)-\(chapterId)" }

    func contains(_ chapterId: String) -> Bool {
        stores.contains { $0.contains(key(chapterId)) }
    }

    func paragraphs(_ chapterId: String) -> [String]? {
        guard let chapter = stores.lazy.compactMap({ $0.load(ChapterText.self, from: key(chapterId)) }).first else { return nil }
        // 与打开章节时的清洗结果保持一致，否则段落序号对不上
        guard let cleaner, chapter.cleanVersion != cleaner.version else { return chapter.paragraphs }
        let cleaned = cleaner.clean(paragraphs: chapter.paragraphs, title: chapter.title)
        return cleaned.isEmpty ? chapter.paragraphs : cleaned
    }
}

/// 书内全文搜索：只搜已下载（缓存）的章节，不分简繁
@MainActor
@Observable
final class ContentSearch {
    struct Hit: Identifiable, Sendable, Equatable {
        var chapter: Int
        var paragraph: Int
        var before: String
        var match: String
        var after: String

        var id: String { "\(chapter)-\(paragraph)" }
    }

    static let maximumHits = 500

    private(set) var hits: [Hit] = []
    private(set) var searched = 0
    /// 已缓存的章节数；nil 表示还没统计
    private(set) var available: Int?
    private(set) var isSearching = false
    /// 已搜完的关键词；与输入框不同时说明结果还没更新
    private(set) var finishedQuery: String?
    var reachedLimit: Bool { hits.count >= Self.maximumHits }

    /// 关键词为空时只统计可搜索的章节数；所在任务被取消时停止
    func run(_ query: String, chapters: [ChapterRef], in local: LocalChapters, filter: ParagraphFilter, simplified: Bool) async {
        hits = []
        searched = 0
        finishedQuery = nil
        let needle = TextFolder.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        isSearching = !needle.isEmpty
        defer {
            if !Task.isCancelled {
                isSearching = false
                finishedQuery = query
            }
        }

        let cached = await Task.detached(priority: .userInitiated) {
            chapters.indices.filter { local.contains(chapters[$0].id) }
        }.value
        guard !Task.isCancelled else { return }
        available = cached.count
        guard !needle.isEmpty else { return }

        let width = 6, size = 8
        for start in stride(from: 0, to: cached.count, by: width * size) {
            let batch = Array(cached[start..<min(start + width * size, cached.count)])
            let found = await withTaskGroup(of: (Int, [Hit]).self) { group in
                for offset in stride(from: 0, to: batch.count, by: size) {
                    let part = Array(batch[offset..<min(offset + size, batch.count)])
                    group.addTask(priority: .userInitiated) {
                        (offset, part.flatMap { index in
                            Self.find(needle, in: local.paragraphs(chapters[index].id) ?? [], chapter: index, filter: filter, simplified: simplified)
                        })
                    }
                }
                var parts: [(Int, [Hit])] = []
                for await part in group { parts.append(part) }
                return parts.sorted { $0.0 < $1.0 }.flatMap(\.1)
            }
            guard !Task.isCancelled else { return }
            hits += found.prefix(Self.maximumHits - hits.count)
            searched = start + batch.count
            if reachedLimit { return }
        }
    }

    /// 每段最多一条结果，取第一处匹配及前后文
    nonisolated static func find(_ needle: [UInt16], in paragraphs: [String], chapter: Int,
                                 filter: ParagraphFilter, simplified: Bool) -> [Hit] {
        paragraphs.enumerated().compactMap { index, original in
            let text = filter.apply(original)
            guard let range = TextFolder.ranges(of: needle, in: TextFolder.fold(text)).first else { return nil }
            let units = Array(text.utf16)
            var start = max(range.lowerBound - 14, 0)
            var end = min(range.upperBound + 46, units.count)
            // 不从代理对中间切开
            if start > 0, UTF16.isTrailSurrogate(units[start]) { start += 1 }
            if end < units.count, UTF16.isTrailSurrogate(units[end]) { end -= 1 }
            func piece(_ r: Range<Int>) -> String {
                let s = String(decoding: units[r], as: UTF16.self)
                return simplified ? ChineseConverter.toSimplified(s) : s
            }
            return Hit(chapter: chapter, paragraph: index,
                       before: (start > 0 ? "…" : "") + piece(start..<range.lowerBound),
                       match: piece(range),
                       after: piece(range.upperBound..<end) + (end < units.count ? "…" : ""))
        }
    }
}
