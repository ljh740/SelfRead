import SwiftUI
import UIKit

/// 分页排版参数
struct PageStyle: Equatable {
    var fontSize: Double
    var lineSpacing: Double
    /// 段距（字号的倍数）
    var paragraphSpacing: Double
    var font: ReaderFont
    /// 字体下载完成后递增，触发重新分页
    var fontVersion: Int
    /// 显示文字重新生成（简繁、屏蔽词）后变化，触发重新分页
    var textRevision = 0
    var theme: ReaderTheme
    var mode: PageMode

    var bodyFont: UIFont { font.uiFont(size: fontSize) }
    var titleFont: UIFont { font.uiFont(size: fontSize * 1.3, bold: true) }

    var background: UIColor { UIColor(theme.background) }
    var foreground: UIColor { UIColor(theme.foreground) }
    var secondary: UIColor { UIColor(theme.secondary) }
}

/// 一章的分页结果
struct PageLayout {
    let text: NSAttributedString
    let pages: [NSRange]
    let paragraphStarts: [Int]

    func page(forParagraph paragraph: Int) -> Int {
        guard !paragraphStarts.isEmpty, paragraph > 0 else { return 0 }
        let location = paragraphStarts[min(paragraph, paragraphStarts.count - 1)]
        return pages.lastIndex(where: { $0.location <= location }) ?? 0
    }

    /// 页面对应的段落：取本页内第一个开始的段落，使 page(forParagraph:) 能精确回到本页
    /// （若取页首所在段落，该段从上一页跨页延续时，恢复会落到上一页，反复恢复会不断前移）。
    /// 整页都在同一段内时，退回为该段。
    func paragraph(forPage page: Int) -> Int {
        guard pages.indices.contains(page) else { return 0 }
        let range = pages[page]
        if page == 0 { return 0 }
        if let first = paragraphStarts.firstIndex(where: { $0 >= range.location && $0 < NSMaxRange(range) }) {
            // 起点相同的是被屏蔽的空段落，取其中最后一个，即真正可见的段落
            return paragraphStarts.lastIndex(of: paragraphStarts[first]) ?? first
        }
        return paragraphStarts.lastIndex(where: { $0 <= range.location }) ?? 0
    }
}

enum Paginator {
    static func layout(title: String, paragraphs: [String], size: CGSize, style: PageStyle) -> PageLayout {
        let bodyStyle = NSMutableParagraphStyle()
        bodyStyle.lineSpacing = style.lineSpacing
        bodyStyle.paragraphSpacing = style.fontSize * style.paragraphSpacing
        bodyStyle.alignment = .justified
        // 不用 pushOut：它为避免末行过短而提前换行，两端对齐后会把上一行字距拉得很开
        bodyStyle.lineBreakStrategy = []

        let titleStyle = NSMutableParagraphStyle()
        titleStyle.lineSpacing = style.lineSpacing * 0.6
        titleStyle.paragraphSpacing = style.fontSize * 1.4

        let text = NSMutableAttributedString(string: title + "\n", attributes: [
            .font: style.titleFont, .foregroundColor: style.foreground, .paragraphStyle: titleStyle,
        ])
        let bodyAttributes: [NSAttributedString.Key: Any] = [
            .font: style.bodyFont, .foregroundColor: style.foreground, .paragraphStyle: bodyStyle,
        ]
        // 先拼接正文，再一次性设置相同的属性。按 UTF-16 记录位置，保留空段落序号。
        let body = NSMutableString(capacity: 0)
        let titleLength = text.length
        var starts: [Int] = []
        starts.reserveCapacity(paragraphs.count)
        let lastVisible = paragraphs.lastIndex { !$0.isEmpty }
        for (i, paragraph) in paragraphs.enumerated() {
            starts.append(titleLength + body.length)
            guard !paragraph.isEmpty else { continue }
            body.append("\u{3000}\u{3000}" + paragraph)
            if i != lastVisible { body.append("\n") }
        }
        text.append(NSAttributedString(string: body as String, attributes: bodyAttributes))

        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        var pages: [NSRange] = []
        while pages.count < 5000 {
            let container = NSTextContainer(size: size)
            container.lineFragmentPadding = 0
            manager.addTextContainer(container)
            let glyphs = manager.glyphRange(for: container)
            if glyphs.length == 0 { break }
            pages.append(manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
            if NSMaxRange(glyphs) >= manager.numberOfGlyphs { break }
        }
        if pages.isEmpty { pages = [NSRange(location: 0, length: text.length)] }
        return PageLayout(text: text, pages: pages, paragraphStarts: starts)
    }
}

// MARK: - SwiftUI 桥接

struct PagedReader: UIViewControllerRepresentable {
    var model: ReaderModel
    var style: PageStyle
    var anchorToken: Int
    /// 自动翻页间隔（秒），nil 表示关闭
    var autoTurnInterval: Double? = nil
    var autoActive = false
    /// 听书正在朗读的位置，翻到所在页
    var speaking: ReadPosition? = nil
    var onTapCenter: () -> Void

    func makeUIViewController(context: Context) -> PagedReaderController {
        PagedReaderController(model: model, style: style, onTapCenter: onTapCenter)
    }

    static func dismantleUIViewController(_ controller: PagedReaderController, coordinator: ()) {
        controller.cancelLoading()
        controller.setAutoTurn(interval: nil)
    }

    func updateUIViewController(_ controller: PagedReaderController, context: Context) {
        controller.onTapCenter = onTapCenter
        controller.autoActive = autoActive
        controller.apply(style: style)
        controller.handleAnchor(anchorToken)
        controller.setAutoTurn(interval: autoTurnInterval)
        controller.follow(speaking)
    }
}

// MARK: - 翻页控制器

final class PagedReaderController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    let model: ReaderModel
    var onTapCenter: () -> Void
    var autoActive = false
    private(set) var style: PageStyle
    private var loadingTask: Task<Void, Never>?
    private var autoTimer: Timer?
    private var autoInterval: Double?

    private var pageController: UIPageViewController!
    private var layouts: [Int: PageLayout] = [:]
    private var layoutSize: CGSize = .zero
    private var lastAnchorToken: Int
    private var currentPosition: ReadPosition
    /// 翻页动画进行中不能重设页面，需等动画结束后再刷新
    private var isTransitioning = false
    private var needsReshow = false

    /// 仿真翻页使用双面模式：每页背后附一张“纸背”，翻起时透出镜像文字。
    /// 以翻页控制器的实际配置为准，避免与样式不同步导致页数不符而崩溃。
    private var isCurl: Bool {
        pageController?.transitionStyle == .pageCurl && pageController?.isDoubleSided == true
    }

    init(model: ReaderModel, style: PageStyle, onTapCenter: @escaping () -> Void) {
        self.model = model
        self.style = style
        self.onTapCenter = onTapCenter
        self.lastAnchorToken = model.anchorToken
        self.currentPosition = model.position
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = style.background
        buildPageController()
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        view.addGestureRecognizer(tap)
    }

    private func buildPageController() {
        if let old = pageController {
            old.willMove(toParent: nil)
            old.view.removeFromSuperview()
            old.removeFromParent()
        }
        isTransitioning = false
        let curl = style.mode == .curl
        let options: [UIPageViewController.OptionsKey: Any] = curl
            ? [.spineLocation: UIPageViewController.SpineLocation.min.rawValue]
            : [.interPageSpacing: 0]
        pageController = UIPageViewController(
            transitionStyle: curl ? .pageCurl : .scroll,
            navigationOrientation: .horizontal,
            options: options
        )
        pageController.isDoubleSided = curl
        pageController.dataSource = self
        pageController.delegate = self
        addChild(pageController)
        pageController.view.frame = view.bounds
        pageController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(pageController.view, at: 0)
        pageController.didMove(toParent: self)

        // 用自定义点击区域替代仿真翻页自带的点击翻页
        for recognizer in pageController.gestureRecognizers where recognizer is UITapGestureRecognizer {
            recognizer.isEnabled = false
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = textRect.size
        guard size.width > 0, size.height > 0, size != layoutSize else { return }
        layoutSize = size
        layouts.removeAll()
        show(currentPosition)
        #if DEBUG || DEBUGHOOKS
        if UserDefaults.standard.bool(forKey: "debugAutoTurn") { debugAutoTurn() }
        #endif
    }

    #if DEBUG || DEBUGHOOKS
    /// 调试：自动前后翻页，用于在真机上验证翻页逻辑不崩溃
    private func debugAutoTurn() {
        Task { @MainActor [weak self] in
            for step in 0..<30 {
                try? await Task.sleep(for: .milliseconds(900))
                self?.turn(forward: step < 22)
                print("[Paged] 自动翻页 \(step) -> \(String(describing: self?.currentPosition))")
            }
        }
    }
    #endif

    /// 正文区域：底部安全区上方留出章名和阅读进度
    private var textRect: CGRect {
        let insets = view.safeAreaInsets
        let top = max(insets.top, 20) + 4
        let bottom = max(insets.bottom, 12) + ReaderFooter.height
        return CGRect(x: 24, y: top, width: view.bounds.width - 48, height: view.bounds.height - top - bottom)
    }

    // MARK: 外部更新

    func apply(style newStyle: PageStyle) {
        guard newStyle != style else { return }
        let modeChanged = newStyle.mode != style.mode
        style = newStyle
        if modeChanged, isViewLoaded { buildPageController() }
        view.backgroundColor = style.background
        layouts.removeAll()
        if isViewLoaded, layoutSize != .zero { show(currentPosition) }
    }

    func handleAnchor(_ token: Int) {
        guard token != lastAnchorToken else { return }
        lastAnchorToken = token
        currentPosition = model.anchor
        if isViewLoaded, layoutSize != .zero { show(currentPosition) }
    }

    // MARK: 听书跟随

    /// 朗读位置不在当前页时翻到所在页（进度由 ReaderModel.followSpeech 记录，这里只负责显示）
    func follow(_ position: ReadPosition?) {
        guard let position, isViewLoaded, layoutSize != .zero, !isTransitioning,
              let layout = layout(for: position.chapter) else { return }
        let targetPage = layout.page(forParagraph: max(position.paragraph, 0))
        model.showPage(chapter: position.chapter, page: targetPage, count: layout.pages.count)
        if let shown = pageController.viewControllers?.first as? PageContentController,
           shown.chapter == position.chapter, shown.page == targetPage { return }
        let forward: Bool = {
            guard let shown = pageController.viewControllers?.first as? PageContentController else { return true }
            return (shown.chapter, shown.page) < (position.chapter, targetPage)
        }()
        currentPosition = ReadPosition(chapter: position.chapter, paragraph: max(position.paragraph, 0))
        let target = front(chapter: position.chapter, page: targetPage)
        isTransitioning = true
        pageController.setViewControllers(controllers(for: target, animated: true), direction: forward ? .forward : .reverse, animated: true) { [weak self] _ in
            guard let self else { return }
            self.isTransitioning = false
            if self.needsReshow {
                self.needsReshow = false
                self.show(self.currentPosition)
            }
        }
    }

    // MARK: 自动翻页

    func setAutoTurn(interval: Double?) {
        guard interval != autoInterval else { return }
        autoInterval = interval
        autoTimer?.invalidate()
        autoTimer = nil
        guard let interval else { return }
        autoTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.turn(forward: true) }
        }
    }

    deinit {
        autoTimer?.invalidate()
    }

    // MARK: 页面构建

    private func layout(for chapter: Int) -> PageLayout? {
        if let cached = layouts[chapter] { return cached }
        guard let text = model.display[chapter], layoutSize != .zero else { return nil }
        let result = Paginator.layout(title: text.title, paragraphs: text.paragraphs, size: layoutSize, style: style)
        layouts = layouts.filter { abs($0.key - chapter) <= 3 }
        layouts[chapter] = result
        return result
    }

    /// 正面页；page 为负数表示该章最后一页
    private func front(chapter: Int, page: Int) -> UIViewController {
        guard let layout = layout(for: chapter) else {
            return LoadingPageController(chapter: chapter, toEnd: page < 0, style: style, title: model.title(for: chapter))
        }
        let index = page < 0 ? layout.pages.count - 1 : min(page, layout.pages.count - 1)
        return PageContentController(
            chapter: chapter, page: index, pageCount: layout.pages.count, model: model,
            text: layout.text.attributedSubstring(from: layout.pages[index]),
            textRect: textRect, style: style
        )
    }

    private func nextFront(after vc: UIViewController) -> UIViewController? {
        if let page = vc as? PageContentController {
            if page.page + 1 < page.pageCount { return front(chapter: page.chapter, page: page.page + 1) }
            return page.chapter + 1 < model.catalog.count ? front(chapter: page.chapter + 1, page: 0) : nil
        }
        if let loading = vc as? LoadingPageController, loading.chapter + 1 < model.catalog.count {
            return front(chapter: loading.chapter + 1, page: 0)
        }
        return nil
    }

    private func previousFront(before vc: UIViewController) -> UIViewController? {
        if let page = vc as? PageContentController {
            if page.page > 0 { return front(chapter: page.chapter, page: page.page - 1) }
            return page.chapter > 0 ? front(chapter: page.chapter - 1, page: -1) : nil
        }
        if let loading = vc as? LoadingPageController, loading.chapter > 0 {
            return front(chapter: loading.chapter - 1, page: -1)
        }
        return nil
    }

    /// 双面仿真翻页（iOS 27 实测）：无动画设置页面时只接受正面 1 个；带动画翻页时需要正面 + 纸背 2 个
    private func controllers(for front: UIViewController, animated: Bool = false) -> [UIViewController] {
        isCurl && animated ? [front, BackPageController(front: front, style: style)] : [front]
    }

    private func show(_ position: ReadPosition) {
        if isTransitioning {
            needsReshow = true
            return
        }
        let page = layout(for: position.chapter)?.page(forParagraph: position.paragraph) ?? 0
        let target = front(chapter: position.chapter, page: page)
        (target as? LoadingPageController)?.fromAnchor = true
        pageController.setViewControllers(controllers(for: target), direction: .forward, animated: false)
        // 定位 / 重新排版只负责显示，不改写进度：保留原锚点，避免多次排版（尺寸变化）后位置逐步前移
        didShow(target, userInitiated: false)
    }

    /// userInitiated 为 true 表示用户翻页到达，此时才更新阅读进度
    private func didShow(_ controller: UIViewController, userInitiated: Bool = true) {
        cancelLoading()
        if let page = controller as? PageContentController, let layout = layout(for: page.chapter) {
            model.showPage(chapter: page.chapter, page: page.page, count: page.pageCount)
            if userInitiated {
                currentPosition = ReadPosition(chapter: page.chapter, paragraph: layout.paragraph(forPage: page.page))
                model.updatePosition(currentPosition)
            }
            if page.page >= page.pageCount - 3 {
                model.prefetchNext(after: page.chapter)
            }
        } else if let loading = controller as? LoadingPageController {
            startLoading(loading)
        }
    }

    func cancelLoading() {
        loadingTask?.cancel()
        loadingTask = nil
    }

    private func startLoading(_ loading: LoadingPageController) {
        cancelLoading()
        loading.showLoading()
        loadingTask = Task { @MainActor [weak self, weak loading] in
            guard let self, let loading else { return }
            do {
                try await self.model.load(loading.chapter)
                guard !Task.isCancelled, !self.isTransitioning, self.pageController.viewControllers?.first === loading
                else { return }
                let target: UIViewController
                if loading.fromAnchor {
                    // 定位到的章节加载完成：按锚点段落显示
                    let page = self.layout(for: loading.chapter)?.page(forParagraph: self.currentPosition.paragraph) ?? 0
                    target = self.front(chapter: loading.chapter, page: page)
                } else {
                    target = self.front(chapter: loading.chapter, page: loading.toEnd ? -1 : 0)
                }
                self.pageController.setViewControllers(self.controllers(for: target), direction: .forward, animated: false)
                self.didShow(target, userInitiated: !loading.fromAnchor)
            } catch {
                guard !Task.isCancelled, self.pageController.viewControllers?.first === loading else { return }
                let monitor = NetworkMonitor.shared
                loading.showError(monitor.describe(error, offlineHint: "网络不可用，联网后自动继续")) { [weak self, weak loading] in
                    guard let self, let loading else { return }
                    self.startLoading(loading)
                }
                if !monitor.isOnline {
                    await monitor.waitUntilOnline()
                    guard !Task.isCancelled, self.pageController.viewControllers?.first === loading else { return }
                    self.startLoading(loading)
                }
            }
        }
    }

    // MARK: UIPageViewControllerDataSource
    // 双面模式下页面序列为：正1、背1、正2、背2……

    func pageViewController(_ pvc: UIPageViewController, viewControllerBefore vc: UIViewController) -> UIViewController? {
        if isCurl {
            if let back = vc as? BackPageController { return back.front }
            guard let previous = previousFront(before: vc) else { return nil }
            return BackPageController(front: previous, style: style)
        }
        return previousFront(before: vc)
    }

    func pageViewController(_ pvc: UIPageViewController, viewControllerAfter vc: UIViewController) -> UIViewController? {
        if isCurl {
            if let back = vc as? BackPageController { return nextFront(after: back.front) }
            return BackPageController(front: vc, style: style)
        }
        return nextFront(after: vc)
    }

    // MARK: UIPageViewControllerDelegate

    func pageViewController(_ pvc: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
        isTransitioning = true
    }

    func pageViewController(_ pvc: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        isTransitioning = false
        if needsReshow {
            needsReshow = false
            show(currentPosition)
            return
        }
        guard let current = pvc.viewControllers?.first else { return }
        if completed {
            didShow(current)
        } else if let loading = current as? LoadingPageController, model.display[loading.chapter] != nil {
            // 手势取消时，补显示动画期间已经加载完成的正文。
            startLoading(loading)
        }
    }

    // MARK: 点击

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        if autoActive {
            onTapCenter()
            return
        }
        let x = recognizer.location(in: view).x
        let width = view.bounds.width
        if x < width / 3 {
            turn(forward: false)
        } else if x > width * 2 / 3 {
            turn(forward: true)
        } else {
            onTapCenter()
        }
    }

    private func turn(forward: Bool) {
        guard !isTransitioning, let current = pageController.viewControllers?.first else { return }
        guard let next = forward ? nextFront(after: current) : previousFront(before: current) else { return }
        isTransitioning = true
        pageController.setViewControllers(controllers(for: next, animated: true), direction: forward ? .forward : .reverse, animated: true) { [weak self] _ in
            guard let self else { return }
            self.isTransitioning = false
            if self.needsReshow {
                self.needsReshow = false
                self.show(self.currentPosition)
            } else {
                self.didShow(next)
            }
        }
    }
}

// MARK: - 纸背

/// 仿真翻页时页面背面：纸张底色上透出正面文字的淡淡镜像
final class BackPageController: UIViewController {
    let front: UIViewController
    private let style: PageStyle

    init(front: UIViewController, style: PageStyle) {
        self.front = front
        self.style = style
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = style.background
        let tint = UIView(frame: view.bounds)
        tint.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tint.backgroundColor = style.theme.isDark ? UIColor.white.withAlphaComponent(0.03) : UIColor.black.withAlphaComponent(0.04)
        view.addSubview(tint)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard view.viewWithTag(99) == nil, view.bounds.width > 0 else { return }
        front.loadViewIfNeeded()
        front.view.frame = view.bounds
        front.view.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
        let image = renderer.image { context in
            front.view.layer.render(in: context.cgContext)
        }
        let imageView = UIImageView(image: image)
        imageView.tag = 99
        imageView.frame = view.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.transform = CGAffineTransform(scaleX: -1, y: 1)
        imageView.alpha = style.theme.isDark ? 0.12 : 0.1
        view.addSubview(imageView)
    }
}

// MARK: - 单页

final class PageContentController: UIViewController {
    let chapter: Int
    let page: Int
    let pageCount: Int
    private let text: NSAttributedString
    private let textRect: CGRect
    private let model: ReaderModel
    private let style: PageStyle

    init(chapter: Int, page: Int, pageCount: Int, model: ReaderModel,
         text: NSAttributedString, textRect: CGRect, style: PageStyle) {
        self.chapter = chapter
        self.page = page
        self.pageCount = pageCount
        self.model = model
        self.text = text
        self.textRect = textRect
        self.style = style
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = style.background

        // 使用 TextKit 1，确保与分页计算的排版完全一致
        let textView = UITextView(usingTextLayoutManager: false)
        textView.frame = textRect
        textView.backgroundColor = .clear
        textView.isEditable = false
        textView.isSelectable = false
        textView.isScrollEnabled = false
        textView.isUserInteractionEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.attributedText = text
        view.addSubview(textView)

        let footer = UIHostingController(rootView: ReaderFooter(
            model: model, theme: style.theme, page: (chapter, page, pageCount)
        ))
        addChild(footer)
        footer.view.frame = CGRect(
            x: textRect.minX, y: textRect.maxY, width: textRect.width, height: ReaderFooter.height)
        footer.view.backgroundColor = .clear
        footer.view.isUserInteractionEnabled = false
        view.addSubview(footer.view)
        footer.didMove(toParent: self)
    }
}

// MARK: - 加载中页

final class LoadingPageController: UIViewController {
    let chapter: Int
    let toEnd: Bool
    /// 由定位（恢复进度 / 跳章）产生，而非用户翻页到达
    var fromAnchor = false
    private let style: PageStyle
    private let titleText: String
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let messageLabel = UILabel()
    private let retryButton = UIButton(configuration: .glass())
    private var retryAction: (() -> Void)?

    init(chapter: Int, toEnd: Bool, style: PageStyle, title: String) {
        self.chapter = chapter
        self.toEnd = toEnd
        self.style = style
        self.titleText = title
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = style.background
        spinner.color = style.secondary
        messageLabel.textColor = style.secondary
        messageLabel.font = .preferredFont(forTextStyle: .footnote)
        messageLabel.numberOfLines = 0
        messageLabel.textAlignment = .center
        var config = UIButton.Configuration.glass()
        config.title = "重试"
        retryButton.configuration = config
        retryButton.addAction(UIAction { [weak self] _ in self?.retryAction?() }, for: .primaryActionTriggered)

        let stack = UIStackView(arrangedSubviews: [spinner, messageLabel, retryButton])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
        ])
        showLoading()
    }

    func showLoading() {
        loadViewIfNeeded()
        spinner.startAnimating()
        messageLabel.text = "正在加载 " + titleText
        retryButton.isHidden = true
    }

    func showError(_ message: String, retry: @escaping () -> Void) {
        spinner.stopAnimating()
        messageLabel.text = message
        retryAction = retry
        retryButton.isHidden = false
    }
}
