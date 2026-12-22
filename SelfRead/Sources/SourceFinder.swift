import Foundation

/// 查找同一本书在其他来源的版本。搜索时见过的直接使用，没见过的按书名去该来源搜索
@MainActor
final class SourceFinder {
    private let api: BookRepository
    private var known: [String: [(summary: BookSummary, key: BookKey)]] = [:]

    init(api: BookRepository) {
        self.api = api
    }

    func remember(_ items: [(BookSummary, BookKey)]) {
        for (summary, key) in items {
            let source = BookID(summary.id).source
            known[source, default: []].removeAll { $0.summary.id == summary.id }
            known[source, default: []].append((summary, key))
        }
    }

    /// 返回 nil 表示该来源没有这本书
    func find(_ book: BookMeta, in source: any BookSource) async throws -> BookSummary? {
        let key = BookKey(title: book.title, author: book.author)
        if let hit = known[source.id]?.first(where: { $0.key.matches(key) }) { return hit.summary }
        let keyword = book.title.replacingOccurrences(of: #"[（(【\[].*$"#, with: "", options: .regularExpression)
        let page = try await api.search(keyword.isEmpty ? book.title : keyword, page: 1, source: source)
        let keyed = page.items.map { ($0, BookKey(title: $0.title, author: $0.author)) }
        remember(keyed)
        return keyed.first { $0.1.matches(key) }?.0
    }
}
