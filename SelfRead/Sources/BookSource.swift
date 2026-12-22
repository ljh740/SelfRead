import Foundation
import SwiftSoup

/// 数据源：一个小说网站的全部差异（网址规则、页面解析、分类、广告规则）都封装在实现里。
///
/// 约定：
/// - 方法收发的书号、章号都是网站自己的原始编号；加来源前缀、缓存、正文清洗由 `BookRepository` 统一处理。
/// - 只通过 `PageClient` 取页面，Cloudflare 验证、cookie、UA 由它负责。
/// - 新增网站：在 `Sources/<网站>/` 实现本协议，并加入 `SourceRegistry.builtIn`。
protocol BookSource: Sendable {
    /// 唯一标识，只能用小写字母和数字；会写入书籍编号，发布后不能再改
    var id: String { get }
    var site: SiteProfile { get }
    /// 发现页的榜单与筛选项
    var discover: DiscoverOptions { get }
    /// 网站文字是否为繁体（决定搜索关键词转为繁体还是简体）
    var usesTraditional: Bool { get }
    /// 正文清洗器，含该网站的广告规则
    var cleaner: TextCleaner { get }

    func list(_ query: DiscoverQuery, page: Int, client: any PageClient) async throws -> ListPage
    func search(_ keyword: String, page: Int, client: any PageClient) async throws -> ListPage
    func book(_ id: String, client: any PageClient) async throws -> BookDetail
    func catalog(_ bookId: String, client: any PageClient) async throws -> [ChapterRef]
    func chapter(bookId: String, chapterId: String, client: any PageClient) async throws -> RawChapter
}

extension BookSource {
    var name: String { site.name }
}

/// 网站信息，供请求、验证与封面加载使用
struct SiteProfile: Sendable, Hashable {
    var name: String
    /// 首页地址，末尾带 /
    var origin: URL
    /// 会拒绝原生请求、需要直接用网页读取的路径前缀
    var browserPaths: [String] = []

    /// 主域名（去掉 www.）
    var domain: String {
        let host = origin.host() ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// 主域名及其子域名都算本站
    func owns(_ host: String?) -> Bool {
        guard let host else { return false }
        return host == domain || host.hasSuffix("." + domain)
    }

    func url(_ path: String) throws -> URL {
        guard let url = URL(string: path, relativeTo: origin) else { throw EngineError.parse("网址无效：\(path)") }
        return url.absoluteURL
    }
}

struct PageRequest: Sendable, Hashable {
    var url: URL
    /// 已编码的表单内容；不为空时用 POST 提交
    var form: String?

    init(_ url: URL, form: [(name: String, value: String)]? = nil, encoding: String.Encoding = .utf8) {
        self.url = url
        self.form = form?.map { Self.escape($0.name, encoding) + "=" + Self.escape($0.value, encoding) }.joined(separator: "&")
    }

    var urlRequest: URLRequest {
        var request = URLRequest(url: url)
        if let form {
            request.httpMethod = "POST"
            request.httpBody = Data(form.utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue(URL(string: "/", relativeTo: url)?.absoluteString, forHTTPHeaderField: "Referer")
        }
        return request
    }

    /// 按网站编码做百分号转义（GBK 网站的关键词必须用 GBK 字节）
    static func escape(_ text: String, _ encoding: String.Encoding) -> String {
        let data = text.data(using: encoding, allowLossyConversion: true) ?? Data(text.utf8)
        return data.map { byte in
            let isUnreserved = (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
            return isUnreserved ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
        }.joined()
    }
}

/// 页面请求。数据源只依赖本协议，测试可替换为本地样本
protocol PageClient: Sendable {
    func text(_ request: PageRequest) async throws -> String
}

extension PageClient {
    func text(_ url: URL) async throws -> String { try await text(PageRequest(url)) }

    /// 获取网页并在后台解析
    func fetch<T>(_ request: PageRequest, parse: (Document, URL) throws -> T) async throws -> T {
        let html = try await text(request)
        return try parse(SwiftSoup.parse(html, request.url.absoluteString), request.url)
    }

    func fetch<T>(_ url: URL, parse: (Document, URL) throws -> T) async throws -> T {
        try await fetch(PageRequest(url), parse: parse)
    }
}

extension String.Encoding {
    /// GBK / GB2312 统一按兼容范围更大的 GB18030 处理
    static let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
}

/// 网页解码：依次看响应头、网页 meta 声明的编码，都没有时按 UTF-8
enum PageDecoder {
    static func decode(_ data: Data, charset: String?) -> String {
        let name = (charset ?? declaredCharset(data) ?? "utf-8").lowercased()
        guard ["gbk", "gb2312", "gb18030"].contains(name) else { return String(decoding: data, as: UTF8.self) }
        if let text = String(data: data, encoding: .gbk) { return text }
        // 含个别非法字节时宽松解码，避免整页失败
        var converted: NSString?
        NSString.stringEncoding(for: data, encodingOptions: [
            .suggestedEncodingsKey: [String.Encoding.gbk.rawValue], .useOnlySuggestedEncodingsKey: true, .allowLossyKey: true,
        ], convertedString: &converted, usedLossyConversion: nil)
        return (converted as String?) ?? String(decoding: data, as: UTF8.self)
    }

    private static func declaredCharset(_ data: Data) -> String? {
        let head = String(decoding: data.prefix(2048), as: UTF8.self)
        guard let range = head.range(of: #"charset\s*=\s*["']?[\w-]+"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return head[range].split(whereSeparator: { "=\"' ".contains($0) }).last.map(String.init)
    }
}

// MARK: - 发现页筛选

struct FilterOption: Sendable, Hashable, Identifiable {
    var id: String
    var title: String
}

struct DiscoverQuery: Sendable, Hashable {
    var rank: String
    var category: String
    var status: String
}

/// 各项第一个为默认值；分类或状态为空时界面不显示该筛选
struct DiscoverOptions: Sendable {
    var ranks: [FilterOption]
    var categories: [FilterOption]
    var statuses: [FilterOption]

    var defaultQuery: DiscoverQuery {
        DiscoverQuery(rank: ranks.first?.id ?? "", category: categories.first?.id ?? "", status: statuses.first?.id ?? "")
    }
}

// MARK: - 书籍编号

/// 全局书籍编号。twkan 沿用网站原始编号（兼容已有书架、进度与缓存），
/// 其他来源为“来源.编号”，编号中的特殊字符会转义，可直接用作文件名
struct BookID: Hashable {
    static let legacySource = "twkan"

    var source: String
    var raw: String

    init(source: String, raw: String) {
        self.source = source
        self.raw = raw
    }

    init(_ value: String) {
        if let dot = value.firstIndex(of: ".") {
            source = String(value[..<dot])
            let encoded = String(value[value.index(after: dot)...])
            raw = encoded.removingPercentEncoding ?? encoded
        } else {
            source = Self.legacySource
            raw = value
        }
    }

    var value: String {
        if source == Self.legacySource { return raw }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return source + "." + (raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw)
    }
}

// MARK: - 注册表

struct SourceRegistry: Sendable {
    /// 内置数据源；第一个为默认来源
    static let builtIn = SourceRegistry(sources: [TwkanSource(), ShubaSource()])

    let sources: [any BookSource]

    var sites: [SiteProfile] { sources.map(\.site) }

    func source(id: String) -> (any BookSource)? { sources.first { $0.id == id } }

    func site(for url: URL) -> SiteProfile? { sites.first { $0.owns(url.host()) } }
}

/// 限制请求间隔：未到时间的调用会排队等待，取消的调用不占用名额
actor RateGate {
    private let interval: TimeInterval
    private var next = Date.distantPast

    init(interval: TimeInterval) { self.interval = interval }

    func wait() async throws {
        while true {
            let delay = next.timeIntervalSinceNow
            if delay <= 0 { break }
            try await Task.sleep(for: .seconds(delay))
        }
        try Task.checkCancellation()
        next = Date().addingTimeInterval(interval)
    }
}
