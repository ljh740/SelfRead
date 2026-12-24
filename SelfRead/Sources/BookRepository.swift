import Foundation

/// 书籍内容的统一入口：按书籍编号找到数据源，负责编号转换、缓存与正文清洗。
/// 对外的书号都是全局编号（见 `BookID`），章号为网站原始编号。
@MainActor
final class BookRepository {
    let registry: SourceRegistry
    private let client: any PageClient
    private let cache: DiskCache
    private let shelfStore: DiskCache
    /// 判断书籍是否在书架：书架书籍的内容写入不会被系统清理的 shelfStore
    private let isShelved: @MainActor (String) -> Bool

    init(registry: SourceRegistry = .builtIn, client: any PageClient, cache: DiskCache, shelfStore: DiskCache,
         isShelved: @escaping @MainActor (String) -> Bool) {
        self.registry = registry
        self.client = client
        self.cache = cache
        self.shelfStore = shelfStore
        self.isShelved = isShelved
    }

    private func store(for bookId: String) -> DiskCache {
        isShelved(bookId) ? shelfStore : cache
    }

    private func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        shelfStore.load(type, from: key) ?? cache.load(type, from: key)
    }

    private func resolve(_ bookId: String) throws -> (source: any BookSource, raw: String) {
        let id = BookID(bookId)
        guard let source = registry.source(id: id.source) else { throw EngineError.unknownSource(id.source) }
        return (source, id.raw)
    }

    // MARK: 列表

    func list(_ query: DiscoverQuery, page: Int, source: any BookSource) async throws -> ListPage {
        Self.globalized(try await source.list(query, page: page, client: client), source: source)
    }

    func search(_ keyword: String, page: Int, source: any BookSource) async throws -> ListPage {
        let query = source.usesTraditional ? ChineseConverter.toTraditional(keyword) : ChineseConverter.toSimplified(keyword)
        return Self.globalized(try await source.search(query, page: page, client: client), source: source)
    }

    /// 把网站原始书号换成全局编号
    private static func globalized(_ page: ListPage, source: any BookSource) -> ListPage {
        var page = page
        for index in page.items.indices {
            page.items[index].id = BookID(source: source.id, raw: page.items[index].id).value
        }
        return page
    }

    // MARK: 详情与目录

    func book(_ id: String) async throws -> BookDetail {
        let (source, raw) = try resolve(id)
        var detail = try await source.book(raw, client: client)
        detail.id = BookID(source: source.id, raw: detail.id).value
        store(for: id).save(detail, as: "book-\(id)")
        return detail
    }

    func cachedBook(_ id: String) -> BookDetail? {
        load(BookDetail.self, key: "book-\(id)")
    }

    func cachedCatalog(_ bookId: String) -> [ChapterRef]? {
        load([ChapterRef].self, key: "catalog-\(bookId)")
    }

    func catalog(_ bookId: String) async throws -> [ChapterRef] {
        let (source, raw) = try resolve(bookId)
        let list = try await source.catalog(raw, client: client)
        guard !list.isEmpty else { throw EngineError.parse("目录为空") }
        store(for: bookId).save(list, as: "catalog-\(bookId)")
        return list
    }

    /// 未读书籍换源时也要验证正文，不能仅凭目录可用就替换原书。
    func verifyFirstChapter(_ bookId: String, catalog: [ChapterRef]) async throws {
        guard let first = catalog.first else { throw EngineError.parse("目录为空") }
        _ = try await chapter(bookId: bookId, chapterId: first.id)
    }

    /// 供后台全文搜索读取的本地章节
    func localChapters(_ bookId: String) -> LocalChapters {
        LocalChapters(bookId: bookId, stores: [shelfStore, cache], cleaner: registry.source(id: BookID(bookId).source)?.cleaner)
    }

    // MARK: 正文

    func isChapterCached(bookId: String, chapterId: String) -> Bool {
        let key = "chapter-\(bookId)-\(chapterId)"
        return shelfStore.contains(key) || (!isShelved(bookId) && cache.contains(key))
    }

    func cachedChapter(bookId: String, chapterId: String) -> ChapterText? {
        load(ChapterText.self, key: "chapter-\(bookId)-\(chapterId)")
    }

    func chapter(bookId: String, chapterId: String, requirePersistence: Bool = false) async throws -> ChapterText {
        let key = "chapter-\(bookId)-\(chapterId)"
        let cached = cachedChapter(bookId: bookId, chapterId: chapterId)
        // 迁移中断时普通缓存仍可阅读，但离线下载必须确认已写入书架存储。
        if requirePersistence, let cached, !shelfStore.contains(key) {
            try shelfStore.write(cached, as: key)
        }
        // 数据源已移除时，缓存过的章节仍可阅读
        if let cached, registry.source(id: BookID(bookId).source) == nil { return cached }
        let (source, raw) = try resolve(bookId)
        let cleaner = source.cleaner
        if let cached {
            guard cached.cleanVersion != cleaner.version else { return cached }
            // 旧规则清洗的缓存：用新规则重新清洗并回写，不需要重新下载
            var updated = cached
            updated.paragraphs = await Task.detached(priority: .userInitiated) {
                cleaner.clean(paragraphs: cached.paragraphs, title: cached.title)
            }.value
            if updated.paragraphs.isEmpty { updated.paragraphs = cached.paragraphs }
            updated.cleanVersion = cleaner.version
            store(for: bookId).save(updated, as: "chapter-\(bookId)-\(chapterId)")
            return updated
        }
        let page = try await source.chapter(bookId: raw, chapterId: chapterId, client: client)
        let paragraphs = await Task.detached(priority: .userInitiated) {
            cleaner.paragraphs(from: page.text, title: page.title)
        }.value
        guard !paragraphs.isEmpty else { throw EngineError.parse("正文为空") }
        let chapter = ChapterText(
            bookId: bookId, chapterId: chapterId, title: page.title,
            paragraphs: paragraphs, prevId: page.prevId, nextId: page.nextId,
            cleanVersion: cleaner.version
        )
        if requirePersistence {
            try Task.checkCancellation()
            guard isShelved(bookId) else { throw CancellationError() }
            try shelfStore.write(chapter, as: key)
        } else {
            store(for: bookId).save(chapter, as: key)
        }
        return chapter
    }
}
