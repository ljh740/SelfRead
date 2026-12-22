import Foundation
import UIKit

/// 站点访问客户端：所有数据源共用，日常请求走原生 URLSession。
///
/// 部分网站受 Cloudflare 防护。验证通过后得到的 cf_clearance cookie 与 UA 绑定，
/// 因此 URLSession 与验证用的 WebView 必须使用同一个 UA。遇到验证页时交给
/// `WebEngine` 临时创建 WebView 完成验证，同步 cookie 后重试。
actor SiteClient: PageClient {
    /// 与 iOS Safari 同格式的 UA（WebView 与 URLSession 共用）
    nonisolated static let userAgent: String = {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(major).0 Mobile/15E148 Safari/604.1"
    }()

    private let session: URLSession
    private let solver: WebEngine
    private let sites: [SiteProfile]
    private var cookiesSynced = false
    /// 只能用网页读取的页面类别（本次运行内有效）
    private var browserOnly: Set<String> = []

    init(solver: WebEngine, sites: [SiteProfile] = SourceRegistry.builtIn.sites) {
        self.solver = solver
        self.sites = sites
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        config.httpShouldSetCookies = true
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = [
            "User-Agent": Self.userAgent,
            "Accept": "text/html,application/xhtml+xml,*/*;q=0.8",
            "Accept-Language": "zh-TW,zh-Hant;q=0.9,zh-CN;q=0.8",
        ]
        session = URLSession(configuration: config)
    }

    /// 获取页面源码（解析见 PageClient.fetch）
    func text(_ request: PageRequest) async throws -> String {
        let start = Date()
        let html = try await html(request)
        #if DEBUG || DEBUGHOOKS
        NSLog("[SiteClient] %@ %dms", request.url.path, Int(Date().timeIntervalSince(start) * 1000))
        #endif
        return html
    }

    /// 是否为 Cloudflare 验证页
    static func isChallenge(_ html: String) -> Bool {
        html.contains("_cf_chl_opt") || html.contains("turnstile.render(")
            || html.range(of: #"<title>\s*(Just a moment|請稍候|请稍候|Attention Required)"#, options: .regularExpression) != nil
    }

    private func html(_ request: PageRequest) async throws -> String {
        if !cookiesSynced {
            await solver.syncCookiesToURLSession()
            cookiesSynced = true
        }
        let area = Self.area(of: request)
        if browserOnly.contains(area) || needsBrowser(request.url) {
            if let html = try await solver.load(request, force: true) { return html }
            throw EngineError.blocked
        }
        if !Self.consumeForcedChallenge(), let html = try await attempt(request) { return html }
        // 被验证拦截：由网页完成验证
        var page = try await solver.load(request, force: false)
        if let html = try await attempt(request) { return html }
        if page == nil { page = try await solver.load(request, force: true) }
        // 验证已通过但原生请求仍被拒：这类页面改为一直用网页读取
        guard let page else { throw EngineError.blocked }
        browserOnly.insert(area)
        #if DEBUG || DEBUGHOOKS
        NSLog("[SiteClient] %@ 改用网页读取", area)
        #endif
        return page
    }

    private func needsBrowser(_ url: URL) -> Bool {
        sites.first { $0.owns(url.host()) }?.browserPaths.contains { url.path.hasPrefix($0) } ?? false
    }

    /// 同一网站、同一类路径（如 /txt/）的防护策略相同
    private static func area(of request: PageRequest) -> String {
        let first = request.url.pathComponents.dropFirst().first ?? ""
        return "\(request.url.host() ?? "")/\(first)"
    }

    #if DEBUG || DEBUGHOOKS
    private static var forcedChallengeUsed = false
    #endif

    /// 调试：-debugForceChallenge YES 时把首个请求当作被拦截，走一遍完整的验证与重试流程
    private static func consumeForcedChallenge() -> Bool {
        #if DEBUG || DEBUGHOOKS
        guard !forcedChallengeUsed, UserDefaults.standard.bool(forKey: "debugForceChallenge") else { return false }
        forcedChallengeUsed = true
        NSLog("[SiteClient] 模拟被拦截")
        return true
        #else
        return false
        #endif
    }

    /// 返回 nil 表示遇到 Cloudflare 验证
    private func attempt(_ page: PageRequest) async throws -> String? {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: page.urlRequest)
        } catch {
            throw EngineError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let html = PageDecoder.decode(data, charset: response.textEncodingName)
        if status == 403 || status == 503 || Self.isChallenge(html) { return nil }
        guard (200..<300).contains(status) else { throw EngineError.network("HTTP \(status)") }
        return html
    }
}
