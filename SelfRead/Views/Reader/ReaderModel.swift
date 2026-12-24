import Foundation
import Observation

/// 阅读位置：章节序号 + 段落序号（-1 表示章节标题）
struct ReadPosition: Hashable, Comparable {
    var chapter: Int
    var paragraph: Int

    static func < (lhs: ReadPosition, rhs: ReadPosition) -> Bool {
        (lhs.chapter, lhs.paragraph) < (rhs.chapter, rhs.paragraph)
    }
}

/// 已转换好显示文字（简繁）的章节
struct DisplayChapter {
    var title: String
    var paragraphs: [String]
}

/// 滚动模式的一行
struct ReaderLine: Identifiable {
    enum Kind {
        case title(String)
        case paragraph(String)
        case footer(Int)
    }

    var id: ReadPosition
    var kind: Kind
}

@MainActor
@Observable
final class ReaderModel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    private(set) var book: BookMeta
    @ObservationIgnored private let api: BookRepository
    @ObservationIgnored private let library: LibraryStore

    private(set) var catalog: [ChapterRef] = []
    private(set) var display: [Int: DisplayChapter] = [:]
    private(set) var failures: [Int: String] = [:]
    private(set) var loading: Set<Int> = []
    private(set) var phase: Phase = .loading

    /// 当前阅读位置（随滚动 / 翻页更新）
    private(set) var position = ReadPosition(chapter: 0, paragraph: 0)
    /// 需要视图跳转到的位置；anchorToken 变化即表示一次跳转
    private(set) var anchor = ReadPosition(chapter: 0, paragraph: 0)
    private(set) var anchorToken = 0

    /// 听书正在朗读的位置（视图据此高亮并跟随）
    private(set) var speaking: ReadPosition?
    /// 显式跳转开始时立即中断旧朗读，只有最新一次跳转能恢复播放。
    @ObservationIgnored var onNavigation: ((Phase) -> Void)?

    /// 滚动模式下连续展示的章节范围及对应的行（预先生成，避免视图每帧重算）
    private(set) var scrollRange = 0...0
    private(set) var scrollLines: [ReaderLine] = []

    @ObservationIgnored private var raw: [Int: ChapterText] = [:]
    @ObservationIgnored private var simplified = true
    @ObservationIgnored private var filter: ParagraphFilter
    /// 简繁或屏蔽词变化、显示文字重新生成后递增，分页模式据此重新排版
    private(set) var displayRevision = 0
    @ObservationIgnored private var pendingLoads: [Int: Task<Void, Error>] = [:]
    @ObservationIgnored private var requested: ReadPosition?
    @ObservationIgnored private var navigation = 0
    private let session = UUID()
    private var active: Bool { !isRetired && library.isReading(book.id, session: session) }
    /// 退出或换源后停用，不再写入进度
    @ObservationIgnored private var isRetired = false
    @ObservationIgnored private var progressTask: Task<Void, Never>?

    init(book: BookMeta, api: BookRepository, library: LibraryStore, simplified: Bool, blockRules: [BlockRule] = []) {
        self.book = book
        self.api = api
        self.library = library
        self.simplified = simplified
        filter = ParagraphFilter(rules: blockRules)
    }

    var currentTitle: String { title(for: position.chapter) }

    func title(for chapter: Int) -> String {
        if let title = display[chapter]?.title { return title }
        guard catalog.indices.contains(chapter) else { return "" }
        let title = catalog[chapter].title
        return simplified ? ChineseConverter.toSimplified(title) : title
    }

    var hasPrevious: Bool { position.chapter > 0 }
    var hasNext: Bool { position.chapter + 1 < catalog.count }

    func close() {
        commitProgress()
        retire()
    }

    /// 换源成功时旧记录已迁移，不能再次保存
    func retire() {
        isRetired = true
        library.endReading(book.id, session: session)
        progressTask?.cancel()
        pendingLoads.values.forEach { $0.cancel() }
    }

    // MARK: - 启动

    func start(chapterIndex: Int?, paragraph: Int = 0) async {
        guard !Task.isCancelled, !isRetired else { return }
        library.beginReading(book.id, session: session)
        phase = .loading
        var catalogFresh = false
        if catalog.isEmpty, let cached = api.cachedCatalog(book.id) {
            catalog = cached
        }
        if catalog.isEmpty {
            do {
                catalog = try await api.catalog(book.id)
                catalogFresh = true
            } catch {
                phase = .failed(NetworkMonitor.shared.describe(error, offlineHint: "网络不可用：这本书还没有缓存目录，联网后再打开"))
                return
            }
        }

        guard active, !Task.isCancelled else { return }
        guard !catalog.isEmpty else {
            phase = .failed("目录为空，请重试")
            return
        }
        var target = ReadPosition(chapter: 0, paragraph: 0)
        if let chapterIndex {
            target.chapter = chapterIndex
            target.paragraph = paragraph
        } else if let progress = library.progress(for: book.id) {
            // 优先按章节 ID 定位，目录变动后仍能找回位置
            target.chapter = progress.index(in: catalog) ?? 0
            target.paragraph = progress.paragraph
        }
        target.chapter = min(max(target.chapter, 0), catalog.count - 1)
        #if DEBUG || DEBUGHOOKS
        NSLog("[Reader] 打开 %@ 第 %d 章 第 %d 段", book.id, target.chapter, target.paragraph)
        #endif

        await open(target)
        guard active, !Task.isCancelled else { return }
        await refreshMeta()

        if !catalogFresh, active, !Task.isCancelled {
            // 本次阅读的正文、分页和听书都按序号索引。重排后的目录已写入缓存，
            // 下次打开按章节 ID 恢复，本次只接受不改变旧序号的更新。
            if let fresh = try? await api.catalog(book.id),
                active, !Task.isCancelled, fresh.starts(with: catalog, by: { $0.id == $1.id })
            {
                catalog = fresh
            }
        }
    }

    /// 用书籍详情（优先缓存）修正书名、作者、封面，保证书架与阅读记录信息准确
    private func refreshMeta() async {
        var detail = api.cachedBook(book.id)
        if detail == nil { detail = try? await api.book(book.id) }
        guard active, !Task.isCancelled, let meta = detail?.meta, meta != book else { return }
        book = meta
        library.updateMeta(meta)
    }

    // MARK: - 跳转

    func open(_ target: ReadPosition) async {
        guard active, !Task.isCancelled, catalog.indices.contains(target.chapter) else { return }
        navigation += 1
        let ticket = navigation
        requested = target
        onNavigation?(.loading)
        if display[target.chapter] == nil { phase = .loading }
        do {
            try await load(target.chapter)
            guard ticket == navigation, active, !Task.isCancelled else { return }
            let target = visible(target)
            scrollRange = target.chapter...target.chapter
            rebuildLines()
            showScroll(endVisible: false)
            position = target
            anchor = target
            anchorToken += 1
            requested = nil
            trimChapters()
            phase = .ready
            onNavigation?(.ready)
            library.clearUpdate(book.id)
            commitProgress()
            prefetchNext(after: target.chapter)
        } catch {
            guard ticket == navigation, active, !Task.isCancelled else { return }
            phase = .failed(NetworkMonitor.shared.describe(error, offlineHint: "网络不可用：该章节尚未缓存，联网后再试"))
            onNavigation?(phase)
        }
    }

    func openChapter(_ index: Int) async {
        await open(ReadPosition(chapter: index, paragraph: 0))
    }

    func retry() async {
        if let requested { await open(requested) }
    }

    /// 目标段落被屏蔽时，改为其后（没有则其前）最近的可见段落
    private func visible(_ target: ReadPosition) -> ReadPosition {
        guard let paragraphs = display[target.chapter]?.paragraphs, !paragraphs.isEmpty else { return target }
        // 缓存重新清洗或正文修订后，旧记录可能落在新正文范围之外。
        let target = ReadPosition(
            chapter: target.chapter, paragraph: min(max(0, target.paragraph), paragraphs.count - 1))
        guard paragraphs[target.paragraph].isEmpty else { return target }
        let next = paragraphs[target.paragraph...].firstIndex { !$0.isEmpty }
            ?? paragraphs[..<target.paragraph].lastIndex { !$0.isEmpty }
        return ReadPosition(chapter: target.chapter, paragraph: next ?? 0)
    }

    // MARK: - 简繁与屏蔽词

    func setBlockRules(_ rules: [BlockRule]) {
        let new = ParagraphFilter(rules: rules)
        guard new != filter else { return }
        filter = new
        rebuildDisplay()
    }

    private func rebuildDisplay() {
        for (index, chapter) in raw {
            display[index] = Self.makeDisplay(chapter, simplified: simplified, filter: filter)
        }
        rebuildLines()
        displayRevision += 1
    }

    func setSimplified(_ value: Bool) {
        guard value != simplified else { return }
        simplified = value
        rebuildDisplay()
    }

    nonisolated private static func makeDisplay(_ chapter: ChapterText, simplified: Bool, filter: ParagraphFilter) -> DisplayChapter {
        let convert: (String) -> String = simplified ? ChineseConverter.toSimplified : { $0 }
        return DisplayChapter(title: convert(chapter.title), paragraphs: chapter.paragraphs.map { convert(filter.apply($0)) })
    }

    // MARK: - 加载

    func load(_ index: Int) async throws {
        if display[index] != nil { return }
        guard catalog.indices.contains(index) else { throw EngineError.parse("章节不存在") }
        if let pending = pendingLoads[index] {
            return try await pending.value
        }

        // 所有调用方共享同一次请求和排版准备，直到 display 可读才返回。
        let task = Task { try await self.prepareChapter(index) }
        pendingLoads[index] = task
        loading.insert(index)
        defer {
            pendingLoads[index] = nil
            loading.remove(index)
        }
        try await task.value
    }

    private func prepareChapter(_ index: Int) async throws {
        let ref = catalog[index]
        do {
            try Task.checkCancellation()
            var chapter = try await api.chapter(bookId: book.id, chapterId: ref.id)
            if chapter.title.isEmpty { chapter.title = ref.title }
            // 繁简转换放到后台线程，避免卡住界面
            let simplified = self.simplified, filter = self.filter
            let converted = await Task.detached(priority: .userInitiated) {
                Self.makeDisplay(chapter, simplified: simplified, filter: filter)
            }.value
            try Task.checkCancellation()
            raw[index] = chapter
            // 转换期间设置可能已改变，以最新设置为准
            display[index] = simplified == self.simplified && filter == self.filter
                ? converted : Self.makeDisplay(chapter, simplified: self.simplified, filter: self.filter)
            failures[index] = nil
        } catch {
            failures[index] = NetworkMonitor.shared.describe(error, offlineHint: "网络不可用，已读到缓存的最后一章；联网后自动继续")
            throw error
        }
    }

    /// 稍后依次预取后两章（已缓存的直接读本地）；延迟执行，避免挤占用户当前操作的请求
    func prefetchNext(after index: Int) {
        let targets = [index + 1, index + 2].filter {
            catalog.indices.contains($0) && display[$0] == nil && pendingLoads[$0] == nil
        }
        guard !targets.isEmpty else { return }
        let ticket = navigation
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            for target in targets {
                guard ticket == navigation, active, abs(target - position.chapter) <= 4 else { return }
                try? await load(target)
            }
            trimChapters()
        }
    }

    /// 滚动模式：在末尾追加下一章
    func appendNext() async {
        let ticket = navigation
        let boundary = scrollRange.upperBound
        let next = boundary + 1
        guard catalog.indices.contains(next) else { return }
        do {
            try await load(next)
            guard !Task.isCancelled, active, ticket == navigation, scrollRange.upperBound == boundary else { return }
            scrollRange = scrollRange.lowerBound...next
            rebuildLines()
            prefetchNext(after: next)
        } catch {}
    }

    /// 滚动模式：在开头插入上一章
    func prependPrevious() async {
        let ticket = navigation
        let boundary = scrollRange.lowerBound
        let previous = boundary - 1
        guard previous >= 0 else { return }
        do {
            try await load(previous)
            guard !Task.isCancelled, active, ticket == navigation, scrollRange.lowerBound == boundary else { return }
            scrollRange = previous...scrollRange.upperBound
            rebuildLines()
        } catch {}
    }

    /// 保留屏幕附近的章节及正在朗读的章节，磁盘缓存不受影响。
    private func trimChapters() {
        let current = position.chapter
        if !scrollRange.contains(current) {
            scrollRange = current...current
            rebuildLines()
        } else if current - scrollRange.lowerBound > 5 || scrollRange.upperBound - current > 5 {
            scrollRange = max(scrollRange.lowerBound, current - 3)...min(scrollRange.upperBound, current + 3)
            rebuildLines()
        }
        for index in Array(display.keys) where !scrollRange.contains(index)
            && abs(index - current) > 4 && index != speaking?.chapter && index != requested?.chapter {
            display[index] = nil
            raw[index] = nil
        }
    }

    private func rebuildLines() {
        var lines: [ReaderLine] = []
        for index in scrollRange {
            guard let chapter = display[index] else { continue }
            lines.append(ReaderLine(id: ReadPosition(chapter: index, paragraph: -1), kind: .title(chapter.title)))
            for (i, text) in chapter.paragraphs.enumerated() where !text.isEmpty {
                lines.append(ReaderLine(id: ReadPosition(chapter: index, paragraph: i), kind: .paragraph("\u{3000}\u{3000}" + text)))
            }
        }
        lines.append(ReaderLine(id: ReadPosition(chapter: scrollRange.upperBound, paragraph: Int.max), kind: .footer(scrollRange.upperBound)))
        scrollLines = lines
    }

    // MARK: - 听书跟随

    /// 朗读推进到新段落：滚动模式确保该章已在列表中，并把朗读位置作为阅读进度
    func followSpeech(_ position: ReadPosition?) {
        speaking = position
        guard let position else { return }
        if !scrollRange.contains(position.chapter), display[position.chapter] != nil {
            if position.chapter == scrollRange.upperBound + 1 {
                scrollRange = scrollRange.lowerBound...position.chapter
            } else {
                scrollRange = position.chapter...position.chapter
            }
            rebuildLines()
            prefetchNext(after: position.chapter)
        }
        updatePosition(ReadPosition(chapter: position.chapter, paragraph: max(position.paragraph, 0)))
    }

    // MARK: - 进度

    typealias Page = (chapter: Int, index: Int, count: Int)

    /// 页码只用于估算百分比，不参与段落定位。切换到滚动模式时改用段落。
    @ObservationIgnored private var visiblePage: Page?
    private(set) var scrollEndVisible = false

    func showPage(chapter: Int, page: Int, count: Int) {
        visiblePage = (chapter, page, count)
        if scrollEndVisible { scrollEndVisible = false }
    }

    func showScroll(endVisible: Bool) {
        visiblePage = nil
        if scrollEndVisible != endVisible { scrollEndVisible = endVisible }
    }

    /// 极短的尾章可能一直排在屏幕下方，仅在真正滚到底后才记作读完。
    func updateScrollPosition(_ first: ReadPosition, atBottom: Bool) {
        let finished = atBottom && scrollRange.upperBound == catalog.count - 1
        showScroll(endVisible: finished)
        let target = finished && first.chapter < scrollRange.upperBound
            ? ReadPosition(chapter: scrollRange.upperBound, paragraph: 0)
            : ReadPosition(chapter: first.chapter, paragraph: max(0, first.paragraph))
        updatePosition(target)
    }

    func bookFraction(for page: Page?) -> Double? {
        if let page {
            return BookProgress.fraction(chapter: page.chapter, total: catalog.count, offset: page.index,
                                         count: page.count, atEnd: page.index == page.count - 1)
        }
        if scrollEndVisible && position.chapter == catalog.count - 1 { return 1 }
        return BookProgress.fraction(chapter: position.chapter, total: catalog.count, offset: position.paragraph,
                                     count: display[position.chapter]?.paragraphs.count ?? 0, atEnd: false)
    }

    func updatePosition(_ newValue: ReadPosition) {
        guard newValue != position, catalog.indices.contains(newValue.chapter) else { return }
        #if DEBUG || DEBUGHOOKS
        NSLog("[Reader] 位置更新 %d/%d", newValue.chapter, newValue.paragraph)
        #endif
        let changedChapter = position.chapter != newValue.chapter
        position = newValue
        if changedChapter { trimChapters() }
        // 阅读过程中位置变化非常频繁，合并后再写入书架，避免书架界面跟着反复刷新
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.commitProgress()
        }
    }

    func commitProgress() {
        progressTask?.cancel()
        progressTask = nil
        guard active, anchorToken > 0, catalog.indices.contains(position.chapter) else { return }
        let ref = catalog[position.chapter]
        library.updateProgress(book, progress: ReadingProgress(
            chapterIndex: position.chapter,
            chapterId: ref.id,
            chapterTitle: ref.title,
            paragraph: max(position.paragraph, 0),
            totalChapters: catalog.count,
            bookFraction: bookFraction(for: visiblePage?.chapter == position.chapter ? visiblePage : nil)
        ))
    }
}
