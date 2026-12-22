import Foundation

/// 69书吧 69shuba.com（简体，GBK 编码）
///
/// 搜索前有网站自己的 Turnstile 人机验证，由用户在浮层里完成；正文页会拒绝原生请求，直接用网页读取。
struct ShubaSource: BookSource {
    let id = "shuba"
    let site = SiteProfile(name: "69书吧", origin: URL(string: "https://www.69shuba.com/")!, browserPaths: ["/txt/"])
    let usesTraditional = false
    var cleaner: TextCleaner { Self.cleaner }

    static let template = JieqiTemplate(
        origin: URL(string: "https://www.69shuba.com/")!,
        listItems: "#article_list_content > li, .newbox > ul > li",
        fullPageCount: 50,
        catalogLinks: "#catalog a[href*=/txt/]",
        isCatalogDescending: true,
        contentBoxes: [".txtnav"],
        fullIntro: ".navtxt p"
    )

    private static let searchGate = RateGate(interval: 5.5)

    static let cleaner = TextCleaner(rules: CleaningRules(
        revision: 0,
        adPatterns: [#"69[書书]吧"#, #"69shu(ba)?\s*[.。]\s*(com|cx|me|top|pro)"#],
        domainMarks: ["69shu"]
    ))

    let discover = DiscoverOptions(
        ranks: [.init(id: "monthvisit", title: "人气"), .init(id: "allvote", title: "推荐"), .init(id: "newhot", title: "新书")],
        categories: [
            "全部分类", "玄幻魔法", "修真武侠", "言情小说", "历史军事", "游戏竞技", "科幻空间",
            "悬疑惊悚", "同人小说", "都市小说", "官场职场", "穿越时空", "青春校园",
        ].enumerated().map { FilterOption(id: String($0.offset), title: $0.element) },
        statuses: [.init(id: "0", title: "不限"), .init(id: "2", title: "连载"), .init(id: "1", title: "完本")]
    )

    func list(_ query: DiscoverQuery, page: Int, client: any PageClient) async throws -> ListPage {
        let url = try site.url("/novels/\(query.rank)_\(query.category)_\(query.status)_\(page).htm")
        return JieqiTemplate.makePage(try await client.fetch(url, parse: Self.template.list), hasCategoryLabel: false)
    }

    /// 搜索只有一页结果；网站限制两次搜索至少间隔 5 秒，由 searchGate 排队等待
    func search(_ keyword: String, page: Int, client: any PageClient) async throws -> ListPage {
        guard page == 1 else { return ListPage(items: [], hasNext: false) }
        try await Self.searchGate.wait()
        let request = PageRequest(try site.url("/modules/article/search.php"),
                                  form: [("searchkey", keyword), ("searchtype", "all")], encoding: .gbk)
        var result = JieqiTemplate.makePage(try await client.fetch(request, parse: Self.template.list), hasCategoryLabel: true)
        result.hasNext = false
        return result
    }

    func book(_ id: String, client: any PageClient) async throws -> BookDetail {
        try await client.fetch(site.url("/book/\(id).htm"), parse: Self.template.book)
    }

    func catalog(_ bookId: String, client: any PageClient) async throws -> [ChapterRef] {
        try await client.fetch(site.url("/book/\(bookId)/"), parse: Self.template.catalog)
    }

    func chapter(bookId: String, chapterId: String, client: any PageClient) async throws -> RawChapter {
        try await client.fetch(site.url("/txt/\(bookId)/\(chapterId)"), parse: Self.template.chapter)
    }
}
