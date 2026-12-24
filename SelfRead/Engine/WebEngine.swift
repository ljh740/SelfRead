import Foundation
import Observation
import UIKit
import WebKit

enum EngineError: LocalizedError {
    case verificationCancelled
    case timeout
    case blocked
    case network(String)
    case parse(String)
    case unknownSource(String)
    /// 网站返回的提示
    case site(String)

    var errorDescription: String? {
        switch self {
        case .verificationCancelled: "已取消网站验证"
        case .timeout: "加载超时，请检查网络后重试"
        case .blocked: "网站验证未通过，请重试"
        case .network(let m): "网络错误：\(m)"
        case .parse(let m): "页面解析失败：\(m)"
        case .site(let m): m
        case .unknownSource(let id): "找不到这本书的来源网站（\(id)），只能阅读已缓存的章节"
        }
    }
}

/// Cloudflare 验证器。
///
/// 只在 URLSession 请求被验证拦截时才临时创建 WKWebView，整页打开目标地址让验证自动完成；
/// 需要人工点击时把 WebView 浮到最上层交给用户。验证通过后把 cookie 同步给 URLSession，
/// 随即释放 WebView，平时不常驻。
@MainActor
@Observable
final class WebEngine: NSObject, WKNavigationDelegate {
    /// 允许访问与同步 cookie 的网站
    @ObservationIgnored private let sites: [SiteProfile]

    init(sites: [SiteProfile] = SourceRegistry.builtIn.sites) {
        self.sites = sites
        super.init()
    }

    /// 验证浮层是否显示
    private(set) var isShowingOverlay = false

    @ObservationIgnored private var webView: WKWebView?
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var lastSolved: [String: Date] = [:]
    @ObservationIgnored private var idleRelease: Task<Void, Never>?
    @ObservationIgnored private var userCancelled = false
    @ObservationIgnored private var manualBrowsing = false
    @ObservationIgnored private var lastNavigationError: Error?
    @ObservationIgnored private lazy var overlay = VerificationOverlay()

    // MARK: - 公共接口

    /// 用网页打开目标地址，必要时由用户完成验证，返回验证后的页面源码。
    /// `force` 为 false 且同一网站刚验证过时返回 nil，调用方应先用新 cookie 重试（多个请求同时被拦截时只验证一次）
    func load(_ request: PageRequest, force: Bool) async throws -> String? {
        try await serialized { [self] in
            let host = request.url.host() ?? ""
            if !force, let lastSolved = lastSolved[host], Date().timeIntervalSince(lastSolved) < 15 { return nil }
            let start = Date()
            idleRelease?.cancel()
            let webView = makeWebView()
            defer {
                if Task.isCancelled && !manualBrowsing {
                    webView.stopLoading()
                    webView.loadHTMLString("", baseURL: nil)
                }
                scheduleRelease()
            }
            let html = try await navigate(webView, to: request)
            if isShowingOverlay { hideOverlay() }
            await syncCookiesToURLSession()
            lastSolved[host] = .now
            // 取到内容后立即清空页面，不让网站的广告脚本继续运行。
            // 不要用内容拦截规则屏蔽广告：会让 Cloudflare 验证卡住约 60 秒（真机实测）
            webView.stopLoading()
            webView.loadHTMLString("", baseURL: nil)
            #if DEBUG || DEBUGHOOKS
            NSLog("[WebEngine] 页面完成 %@ %dms", request.url.path, Int(Date().timeIntervalSince(start) * 1000))
            #endif
            return html
        }
    }

    /// 连续阅读时复用同一个 WebView，闲置 30 秒后释放，不常驻
    private func scheduleRelease() {
        guard !manualBrowsing else { return }
        if isShowingOverlay { hideOverlay() }
        idleRelease = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self, !self.manualBrowsing else { return }
            self.releaseWebView()
        }
    }

    /// 把 WebKit 中的站点 cookie（含 cf_clearance）复制到 URLSession 使用的 cookie 存储
    func syncCookiesToURLSession() async {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        for cookie in cookies where isOwn(cookie) {
            HTTPCookieStorage.shared.setCookie(cookie)
        }
    }

    private func isOwn(_ cookie: HTTPCookie) -> Bool {
        let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
        return sites.contains { $0.owns(domain) }
    }

    /// 用户主动打开网站页面（用于手动验证或排查）
    func openBrowser(_ site: SiteProfile) {
        Task {
            manualBrowsing = true
            idleRelease?.cancel()
            let webView = makeWebView()
            webView.load(URLRequest(url: site.origin))
            showOverlay(webView, manualSite: site)
        }
    }

    func clearWebsiteData() async {
        let store = WKWebsiteDataStore.default()
        let records = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records)
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where isOwn(cookie) {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        lastSolved = [:]
    }

    // MARK: - 串行队列

    private func serialized<T>(_ op: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task { @MainActor () async throws -> T in
            await previous?.value
            try Task.checkCancellation()
            return try await op()
        }
        tail = Task { _ = try? await task.value }
        // 只取消本次导航，保证后续请求仍然按顺序访问共享 WebView。
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - WebView 生命周期

    private func makeWebView() -> WKWebView {
        if let webView { return webView }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.mediaTypesRequiringUserActionForPlayback = .all
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.customUserAgent = SiteClient.userAgent
        webView.navigationDelegate = self
        #if DEBUG
        webView.isInspectable = true
        #endif
        self.webView = webView
        attachHidden(webView)
        return webView
    }

    /// 挂在主窗口最底层（不可见），保证验证脚本按前台节奏运行
    private func attachHidden(_ webView: WKWebView) {
        guard !isShowingOverlay, webView.superview == nil || webView.superview !== hostWindow else { return }
        if let window = hostWindow {
            webView.frame = window.bounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            webView.alpha = 0.01
            webView.isUserInteractionEnabled = false
            window.insertSubview(webView, at: 0)
        }
    }

    private func releaseWebView() {
        if isShowingOverlay { hideOverlay() }
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        #if DEBUG || DEBUGHOOKS
        NSLog("[WebEngine] WebView 已释放")
        #endif
    }

    // MARK: - 导航并等待验证通过

    private static func stateJS(domain: String) -> String { """
    (() => {
      if (window.__twOld) return 'old';
      if (location.host !== '\(domain)' && !location.host.endsWith('.\(domain)')) return 'loading';
      if (document.readyState === 'loading') return 'loading';
      const t = document.title || '';
      if (/Just a moment|請稍候|请稍候|Attention Required/i.test(t)) return 'challenge';
      if (document.querySelector('#challenge-error-text, #challenge-stage, #cf-wrapper')) return 'challenge';
      for (const s of document.scripts) { if ((s.textContent || '').indexOf('_cf_chl_opt') >= 0) return 'challenge'; }
      // 网站自己的人机验证（通过后写 cookie 并刷新）
      for (const s of document.scripts) { if ((s.textContent || '').indexOf('turnstile.render') >= 0) return 'challenge'; }
      return 'ready';
    })()
    """ }

    private func navigate(_ webView: WKWebView, to page: PageRequest) async throws -> String {
        let url = page.url
        let stateJS = Self.stateJS(domain: sites.first { $0.owns(url.host()) }?.domain ?? url.host() ?? "")
        userCancelled = false
        lastNavigationError = nil
        // 给旧文档打标记，区分“新页面已就绪”与“旧页面尚未离开”
        _ = try? await webView.evaluateJavaScript("window.__twOld = true; true", in: nil, contentWorld: .defaultClient)
        try Task.checkCancellation()
        // 验证通过前浮层里显示的就是该页；隐藏时放回主窗口底层
        attachHidden(webView)
        webView.load(page.urlRequest)

        let start = Date()
        #if DEBUG || DEBUGHOOKS
        var lastState = ""
        #endif
        while true {
            try await Task.sleep(for: .milliseconds(250))
            if userCancelled {
                webView.stopLoading()
                throw EngineError.verificationCancelled
            }
            let elapsed = Date().timeIntervalSince(start)
            if let error = lastNavigationError, !webView.isLoading {
                throw EngineError.network(error.localizedDescription)
            }
            var state = (try? await webView.evaluateJavaScript(stateJS, in: nil, contentWorld: .defaultClient)) as? String ?? "loading"
            #if DEBUG || DEBUGHOOKS
            if state != lastState { NSLog("[WebEngine] 页面状态 %@ %.1fs", state, elapsed); lastState = state }
            // 调试：前 12 秒按“仍需验证”处理，让浮层真实弹出
            if elapsed < 12, UserDefaults.standard.bool(forKey: "debugForceOverlay") { state = "challenge" }
            #endif
            try Task.checkCancellation()
            switch state {
            case "ready":
                let html = try? await webView.evaluateJavaScript(
                    "document.documentElement.outerHTML", in: nil, contentWorld: .defaultClient) as? String
                guard let html else { break }
                return html
            case "challenge":
                // 自动验证一般几秒内完成，超过 6 秒则交给用户
                if elapsed > 6 && !isShowingOverlay { showOverlay(webView, manualSite: nil) }
            default:
                break
            }
            let limit: TimeInterval = isShowingOverlay ? 300 : 40
            if elapsed > limit { throw EngineError.timeout }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        recordNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        recordNavigationError(error)
    }

    private func recordNavigationError(_ error: Error) {
        let ns = error as NSError
        // 验证页面的跳转会取消上一次导航，忽略 -999
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }
        lastNavigationError = error
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        // 只允许在主框架打开本站与 Cloudflare 页面，避免广告跳转
        guard navigationAction.targetFrame?.isMainFrame == true, let host = navigationAction.request.url?.host else {
            return .allow
        }
        if sites.contains(where: { $0.owns(host) }) || host.hasSuffix("cloudflare.com") || navigationAction.request.url?.scheme == "about" {
            return .allow
        }
        return .cancel
    }

    // MARK: - 验证浮层

    private var hostWindow: UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { !($0 is OverlayWindow) }
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }

    private func showOverlay(_ webView: WKWebView, manualSite: SiteProfile?) {
        guard let scene = hostWindow?.windowScene else { return }
        isShowingOverlay = true
        overlay.present(webView: webView, in: scene, manualTitle: manualSite?.name) { [weak self] in
            guard let self else { return }
            self.userCancelled = true
            if self.manualBrowsing {
                self.manualBrowsing = false
                Task {
                    // 用户可能在页面里手动完成了验证，关闭前同步一次 cookie
                    await self.syncCookiesToURLSession()
                    self.releaseWebView()
                }
            } else {
                self.hideOverlay()
            }
        }
    }

    private func hideOverlay() {
        overlay.dismiss()
        isShowingOverlay = false
    }
}
