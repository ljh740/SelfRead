import Foundation
import SwiftSoup

/// 杰奇类建站程序的通用页面解析（纯函数，可在任意线程调用）。
/// 使用同类程序的网站共用它，差异通过下面的配置表达；差异过大的网站不要往这里加特例，直接自己实现 `BookSource`。
struct JieqiTemplate: Sendable {
    var origin: URL
    /// 榜单与搜索结果中的书籍条目
    var listItems = "#article_list_content > li"
    /// 列表每页固定条数；页面上没有“下一页”链接的网站，用满页判断是否还有下一页
    var fullPageCount: Int?
    /// 完整目录中的章节链接
    var catalogLinks = "a[href*=/txt/]"
    /// 目录是否最新章节在前
    var isCatalogDescending = false
    /// 正文容器，依次尝试
    var contentBoxes = ["#txtcontent0", ".txtnav"]
    /// 完整简介；为空时用 og:description
    var fullIntro: String?

    private func absolute(_ href: String?) -> String? {
        guard let href, !href.isEmpty else { return nil }
        return URL(string: href, relativeTo: origin)?.absoluteString ?? href
    }

    private func firstMatch(_ pattern: String, in text: String?) -> String? {
        guard let text, let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    func bookId(_ href: String?) -> String? {
        firstMatch(#"/book/(\d+)"#, in: href) ?? firstMatch(#"/txt/(\d+)/"#, in: href)
    }

    func chapterId(_ href: String?) -> String? {
        firstMatch(#"/txt/\d+/(\d+)"#, in: href)
    }

    private func text(_ element: Element?) -> String {
        (try? element?.text()) ?? ""
    }

    // MARK: 书籍列表（排行榜 / 搜索结果）

    func list(_ doc: Document, url: URL) throws -> RawList {
        var items: [RawList.Item] = []
        for li in try doc.select(listItems) {
            let link = try li.select("h3 a").first() ?? li.select("a.imgbox").first()
            guard let id = bookId(try link?.attr("href")) else { continue }
            let img = try li.select("img").first()
            var cover = try img?.attr("data-src") ?? ""
            if cover.isEmpty { cover = try img?.attr("src") ?? "" }
            var title = text(try li.select("h3").first())
            if title.isEmpty { title = try img?.attr("alt") ?? "" }
            items.append(RawList.Item(
                id: id,
                title: title,
                cover: absolute(cover),
                labels: try li.select(".labelbox label").map { try $0.text() }.filter { !$0.isEmpty },
                intro: text(try li.select("ol").first()),
                latestChapter: try latestChapter(li.select(".zxzj p").first())
            ))
        }
        // 搜索只有一个结果时，网站会直接跳到书籍详情页
        if items.isEmpty, try doc.select("meta[property=og:novel:book_name]").first() != nil {
            let detail = try book(doc, url: url)
            return RawList(items: [RawList.Item(
                id: detail.id,
                title: detail.title,
                cover: detail.cover,
                labels: [detail.author, detail.category, detail.status].filter { !$0.isEmpty },
                intro: detail.intro.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces),
                latestChapter: detail.latestChapter
            )], hasNext: false)
        }
        // 网站的错误提示页（如搜索过于频繁），把原因原样告诉用户
        if items.isEmpty, let body = try doc.select("h3.mytitle:contains(出现错误) + div").first() {
            throw EngineError.site(try body.text().replacingOccurrences(of: #"^错误原因[:：]\s*"#, with: "", options: .regularExpression))
        }
        let nextLinks = try doc.select(".pagelink a.next, .pages a.next")
        let hasNext = fullPageCount.map { items.count >= $0 } ?? !nextLinks.isEmpty()
        return RawList(items: items, hasNext: hasNext)
    }

    /// “最近章节”一栏：去掉前面的说明文字
    private func latestChapter(_ element: Element?) throws -> String {
        guard let element else { return "" }
        if let link = try element.select("a").first() { return try link.text() }
        return element.ownText().trimmingCharacters(in: .whitespaces)
    }

    // MARK: 书籍详情

    func book(_ doc: Document, url: URL) throws -> BookDetail {
        func meta(_ name: String) -> String {
            (try? doc.select("meta[property=\(name)]").first()?.attr("content")) ?? ""
        }
        let id = meta("og:book_id").isEmpty ? (bookId(url.path) ?? "") : meta("og:book_id")
        var title = meta("og:novel:book_name")
        if title.isEmpty { title = meta("og:title") }
        guard !id.isEmpty, !title.isEmpty else { throw EngineError.parse("未找到书籍信息") }

        let fullText = try fullIntro.flatMap { try doc.select($0).first()?.html() } ?? ""
        let intro = (fullText.isEmpty ? meta("og:description") : fullText)
            .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: #"\n\s*\n+"#, with: "\n", options: .regularExpression)
        let infos = (try? doc.select(".booknav2 p").map { try $0.text() }) ?? []
        let wordCount = infos.lazy.compactMap { firstMatch(#"([\d.]+\s*[萬万]?字)"#, in: $0) }.first ?? ""

        return BookDetail(
            id: id,
            title: title,
            author: meta("og:novel:author"),
            cover: absolute(meta("og:image")),
            category: meta("og:novel:category"),
            status: meta("og:novel:status"),
            intro: intro,
            latestChapter: meta("og:novel:latest_chapter_name"),
            latestChapterId: chapterId(meta("og:novel:latest_chapter_url")),
            updateTime: meta("og:novel:update_time"),
            rating: text(try doc.select(".ratebadge b").first()),
            wordCount: wordCount
        )
    }

    // MARK: 完整目录

    func catalog(_ doc: Document, url: URL) throws -> [ChapterRef] {
        var seen = Set<String>()
        var chapters: [ChapterRef] = []
        for a in try doc.select(catalogLinks) {
            guard let id = chapterId(try a.attr("href")), seen.insert(id).inserted else { continue }
            chapters.append(ChapterRef(id: id, title: try a.text()))
        }
        guard !chapters.isEmpty else { throw EngineError.parse("目录为空") }
        return isCatalogDescending ? chapters.reversed() : chapters
    }

    // MARK: 章节正文

    func chapter(_ doc: Document, url: URL) throws -> RawChapter {
        guard let box = try contentBoxes.compactMap({ try doc.select($0).first() }).first else {
            throw EngineError.parse("未找到正文")
        }
        // 标题可能位于正文容器内，需在清理前读取
        let title = text(try doc.select(".txtnav h1").first())
        // 广告块可能直接夹在两段之间，删除前补上换行，避免前后两段粘连
        for block in try box.select("div") { try block.before("<br>") }
        // 去掉广告、脚本等嵌套元素，只保留正文文本与换行
        try box.select("script, style, ins, iframe, div, vmfive-ad-unit, a, img, h1, noscript, button").remove()
        let html = try box.html()
            .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"</p>"#, with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        let body = (try? Entities.unescape(html)) ?? html

        var prev: String?
        var next: String?
        for a in try doc.select(".page1 a") {
            let label = try a.text()
            if label.contains("上一") { prev = chapterId(try a.attr("href")) }
            if label.contains("下一") { next = chapterId(try a.attr("href")) }
        }
        return RawChapter(title: title, text: body, prevId: prev, nextId: next)
    }

    // MARK: 列表结果

    private static let statusWords = ["連載", "连载", "完本", "全本", "完結", "完结"]

    static func makePage(_ raw: RawList, hasCategoryLabel: Bool) -> ListPage {
        let items = raw.items.map { item -> BookSummary in
            // 排行榜标签：[作者, 状态]；搜索标签：[作者, 分类, 状态]
            let status = item.labels.last(where: { label in statusWords.contains(where: label.contains) }) ?? ""
            let others = item.labels.filter { $0 != status }
            return BookSummary(
                id: item.id,
                title: item.title,
                author: others.first ?? "",
                cover: item.cover,
                intro: item.intro,
                status: status,
                category: hasCategoryLabel && others.count > 1 ? others[1] : "",
                latestChapter: item.latestChapter
            )
        }
        return ListPage(items: items, hasNext: raw.hasNext && !items.isEmpty)
    }
}
