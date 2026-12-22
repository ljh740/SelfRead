import Foundation

/// 台湾小说网 twkan.com
struct TwkanSource: BookSource {
    let id = BookID.legacySource
    let site = SiteProfile(name: "台湾小说网", origin: URL(string: "https://twkan.com/")!)
    static let template = JieqiTemplate(origin: URL(string: "https://twkan.com/")!)
    let usesTraditional = true
    var cleaner: TextCleaner { Self.cleaner }

    static let cleaner = TextCleaner(rules: CleaningRules(
        revision: 0,
        adPatterns: [
            #"[臺台][灣湾]小[說説说][網网]"#,
            #"[追看讀读上][臺台][灣湾]小[說説说]"#,
            #"twkan\s*[.。]\s*com"#,
        ],
        // 正文里会夹带 69shu 的水印
        domainMarks: ["twkan", "69shu"]
    ))

    let discover = DiscoverOptions(
        ranks: [
            .init(id: "weekvisit", title: "人气"), .init(id: "allvote", title: "推荐"),
            .init(id: "ticket", title: "月票"), .init(id: "newhot", title: "新书"),
        ],
        categories: [
            "全部分类", "玄幻奇幻", "武侠仙侠", "现代都市", "历史军事", "科幻小说",
            "游戏竞技", "恐怖灵异", "言情小说", "动漫同人", "其他类型",
        ].enumerated().map { FilterOption(id: String($0.offset), title: $0.element) },
        statuses: [.init(id: "2", title: "不限"), .init(id: "0", title: "连载"), .init(id: "1", title: "完本")]
    )

    func list(_ query: DiscoverQuery, page: Int, client: any PageClient) async throws -> ListPage {
        let url = try site.url("/novels/\(query.rank)_\(query.category)_\(query.status)_\(page).html")
        return JieqiTemplate.makePage(try await client.fetch(url, parse: Self.template.list), hasCategoryLabel: false)
    }

    func search(_ keyword: String, page: Int, client: any PageClient) async throws -> ListPage {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        let encoded = keyword.addingPercentEncoding(withAllowedCharacters: allowed) ?? keyword
        let url = try site.url("/search/\(encoded)/\(page).html")
        return JieqiTemplate.makePage(try await client.fetch(url, parse: Self.template.list), hasCategoryLabel: true)
    }

    func book(_ id: String, client: any PageClient) async throws -> BookDetail {
        try await client.fetch(site.url("/book/\(id).html"), parse: Self.template.book)
    }

    func catalog(_ bookId: String, client: any PageClient) async throws -> [ChapterRef] {
        try await client.fetch(site.url("/ajax_novels/chapterlist/\(bookId).html"), parse: Self.template.catalog)
    }

    func chapter(bookId: String, chapterId: String, client: any PageClient) async throws -> RawChapter {
        try await client.fetch(site.url("/txt/\(bookId)/\(chapterId)"), parse: Self.template.chapter)
    }
}
