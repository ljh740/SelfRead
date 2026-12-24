import Foundation

/// 判断不同来源的书是否为同一本：书名与作者统一成简体、去掉括号说明和标点后比较
struct BookKey: Hashable, Sendable {
    var title: String
    var author: String

    init(title: String, author: String) {
        self.title = Self.normalize(title)
        self.author = Self.normalize(author)
    }

    /// 作者缺失时只比较书名
    func matches(_ other: BookKey) -> Bool {
        !title.isEmpty && title == other.title && (author == other.author || author.isEmpty || other.author.isEmpty)
    }

    static func normalize(_ text: String) -> String {
        let bare = text.replacingOccurrences(of: #"[（(【\[].*?([）)】\]]|$)"#, with: "", options: .regularExpression)
        // 整个名字都在括号里时保留原文
        let source = bare.trimmingCharacters(in: .whitespaces).isEmpty ? text : bare
        return ChineseConverter.toSimplified(source).lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

/// 换源时在新目录、新正文里找到对应位置。各网站的章节序号、标题写法常有出入，不能只按序号
enum ChapterMatcher {
    struct Title: Equatable {
        var number: Int?
        var name: String

        init(_ raw: String) {
            let text = ChineseConverter.toSimplified(raw)
            var rest = text
            if let range = text.range(of: #"第\s*[0-9零〇一二两三四五六七八九十百千万]+\s*[章回节]"#, options: .regularExpression) {
                let digits = text[range].dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                number = Int(digits) ?? Self.parseChinese(digits)
                rest = String(text[range.upperBound...])
            }
            // “第568章 566：任意门”一类，章名前还有一个序号
            rest = rest.replacingOccurrences(of: #"^\s*\d+\s*[：:、.．]\s*"#, with: "", options: .regularExpression)
            name = BookKey.normalize(rest)
        }

        static func parseChinese(_ text: String) -> Int? {
            let digits: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
            let units: [Character: Int] = ["十": 10, "百": 100, "千": 1000]
            // “一二三”这种逐位写法
            if text.count > 1, text.allSatisfy({ digits[$0] != nil }) {
                return Int(text.compactMap { digits[$0].map(String.init) }.joined())
            }
            var total = 0, section = 0, current = 0
            for character in text {
                if let value = digits[character] {
                    current = value
                } else if let unit = units[character] {
                    section += max(current, 1) * unit
                    current = 0
                } else if character == "万" {
                    total = (section + current) * 10000
                    section = 0
                    current = 0
                } else {
                    return nil
                }
            }
            return total + section + current
        }
    }

    /// 依次按“章名与序号都相同”“章名相同”“序号相同”查找，同类取离原位置最近的；都没有时用原序号
    static func index(of title: String, near index: Int, in catalog: [ChapterRef]) -> Int {
        guard !catalog.isEmpty else { return 0 }
        let wanted = Title(title)
        let titles = catalog.map { Title($0.title) }
        func nearest(within limit: Int = .max, _ matches: (Title) -> Bool) -> Int? {
            titles.indices.filter { matches(titles[$0]) && abs($0 - index) <= limit }.min { abs($0 - index) < abs($1 - index) }
        }
        if !wanted.name.isEmpty {
            if let number = wanted.number, let hit = nearest({ $0.number == number && $0.name == wanted.name }) { return hit }
            // 常见章名会在相隔很远处重复，限制距离
            if wanted.name.count >= 2, let hit = nearest(within: 100, { $0.name == wanted.name }) { return hit }
        }
        if let number = wanted.number, let hit = nearest({ $0.number == number }) { return hit }
        return min(max(index, 0), catalog.count - 1)
    }

    static func isSame(_ a: String, _ b: String) -> Bool {
        let x = Title(a), y = Title(b)
        if !x.name.isEmpty, !y.name.isEmpty { return x.name == y.name }
        return x.number != nil && x.number == y.number
    }

    /// 在新正文里找到同一段：用当前段及后面几段的文字比对，找不到时按比例估算
    static func paragraph(_ index: Int, of old: [String], in new: [String]) -> Int {
        guard !new.isEmpty else { return 0 }
        guard index > 0, !old.isEmpty else { return 0 }
        let estimate = min(Int(Double(index) / Double(old.count) * Double(new.count)), new.count - 1)
        let targets = new.map(BookKey.normalize)
        for offset in 0..<5 where old.indices.contains(index + offset) {
            let text = BookKey.normalize(old[index + offset])
            guard text.count >= 6 else { continue }
            let hits = targets.indices.filter { targets[$0] == text || targets[$0].hasPrefix(text.prefix(12)) }
            if let hit = hits.min(by: { abs($0 - estimate) < abs($1 - estimate) }) { return max(hit - offset, 0) }
        }
        return estimate
    }
}

/// 聚合后的一本书：每个来源最多一条
struct SearchGroup: Identifiable, Equatable {
    var id: String
    var key: BookKey
    var items: [BookSummary]
    fileprivate var page: Int
    fileprivate var tier: Int
    fileprivate var rank: Int

    /// 优先使用已在书架或读过的来源，避免同一本书重复入库
    func primary(preferring known: (String) -> Bool) -> BookSummary {
        items.first { known($0.id) } ?? items[0]
    }
}

/// 合并多个来源的搜索结果（纯逻辑）
struct SearchAggregator {
    private(set) var groups: [SearchGroup] = []
    private let keyword: BookKey
    private let sourceOrder: [String]

    init(keyword: String, sourceOrder: [String]) {
        self.keyword = BookKey(title: keyword, author: "")
        self.sourceOrder = sourceOrder
    }

    /// 并入某个来源的一页结果。书名或作者与关键词完全一致的排最前；后续页只追加在后面，不打乱已显示的内容
    mutating func merge(_ items: [(summary: BookSummary, key: BookKey)], page: Int) {
        for (rank, item) in items.enumerated() {
            let source = BookID(item.summary.id).source
            guard !groups.contains(where: { $0.items.contains { $0.id == item.summary.id } }) else { continue }
            if let index = groups.firstIndex(where: { group in
                group.key.matches(item.key) && !group.items.contains { BookID($0.id).source == source }
            }) {
                var group = groups[index]
                group.items = (group.items + [item.summary]).sorted { order($0) < order($1) }
                group.page = min(group.page, page)
                group.rank = min(group.rank, rank)
                groups[index] = group
            } else {
                let tier = if item.key.title == keyword.title || item.key.author == keyword.title { 0 }
                    else if item.key.title.contains(keyword.title) { 1 } else { 2 }
                groups.append(SearchGroup(id: item.summary.id, key: item.key, items: [item.summary], page: page, tier: tier, rank: rank))
            }
        }
        groups = groups.enumerated().sorted { a, b in
            let x = a.element, y = b.element
            return (x.page, x.tier, x.rank, -x.items.count, a.offset) < (y.page, y.tier, y.rank, -y.items.count, b.offset)
        }.map(\.element)
    }

    private func order(_ item: BookSummary) -> Int {
        sourceOrder.firstIndex(of: BookID(item.id).source) ?? .max
    }
}
