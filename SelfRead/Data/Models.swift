import Foundation

/// 书籍基础信息，用于导航、书架与阅读记录。
struct BookMeta: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var author: String
    var cover: String?

    var coverURL: URL? { cover.flatMap(URL.init(string:)) }
}

/// 列表中的书籍（排行榜、搜索结果）。
struct BookSummary: Hashable, Identifiable {
    var id: String
    var title: String
    var author: String
    var cover: String?
    var intro: String
    var status: String
    var category: String
    var latestChapter: String

    var meta: BookMeta { BookMeta(id: id, title: title, author: author, cover: cover) }

    /// 转为简体（耗时，需在后台调用）
    func simplified() -> BookSummary {
        var copy = self
        let convert = ChineseConverter.toSimplified
        copy.title = convert(title)
        copy.author = convert(author)
        copy.intro = convert(intro)
        copy.status = convert(status)
        copy.category = convert(category)
        copy.latestChapter = convert(latestChapter)
        return copy
    }
}

extension [BookSummary] {
    /// 在后台线程按需转换为简体，避免列表滑动时在主线程做转换
    func prepared(simplified: Bool) async -> [BookSummary] {
        guard simplified else { return self }
        let items = self
        return await Task.detached(priority: .userInitiated) { items.map { $0.simplified() } }.value
    }
}

struct ListPage {
    var items: [BookSummary]
    var hasNext: Bool
}

struct BookDetail: Codable, Hashable {
    var id: String
    var title: String
    var author: String
    var cover: String?
    var category: String
    var status: String
    var intro: String
    var latestChapter: String
    var latestChapterId: String?
    var updateTime: String
    var rating: String
    var wordCount: String

    var meta: BookMeta { BookMeta(id: id, title: title, author: author, cover: cover) }
}

struct ChapterRef: Codable, Hashable, Identifiable {
    var id: String
    var title: String
}

struct ChapterText: Codable, Hashable {
    var bookId: String
    var chapterId: String
    var title: String
    var paragraphs: [String]
    var prevId: String?
    var nextId: String?
    /// 清洗时的规则版本；旧缓存没有该字段
    var cleanVersion: Int?
}

// MARK: - 解析结果（原始结构）

struct RawList: Decodable {
    struct Item: Decodable {
        var id: String
        var title: String
        var cover: String?
        var labels: [String]
        var intro: String
        var latestChapter: String
    }
    var items: [Item]
    var hasNext: Bool
}

struct RawChapter: Decodable {
    var title: String
    var text: String
    var prevId: String?
    var nextId: String?
}
