import Observation
import SwiftUI

struct ReaderRoute: Identifiable, Hashable {
    let id = UUID()
    var book: BookMeta
    /// 指定章节；为 nil 时恢复上次进度
    var chapterIndex: Int?
    /// 与 chapterIndex 一起使用，定位到该章的某一段
    var paragraph = 0
}

/// 全局依赖容器
@MainActor
@Observable
final class AppModel {
    let sources = SourceRegistry.builtIn
    let engine: WebEngine
    let cache = DiskCache()
    /// 书架书籍的离线内容（不会被系统清理）
    let shelfStore = DiskCache(name: "TwkanBooks", location: .persistent)
    let library: LibraryStore
    let settings: ReaderSettings
    @ObservationIgnored private let defaults: UserDefaults
    let stats = ReadingStats()
    @ObservationIgnored lazy var client = SiteClient(solver: engine, sites: sources.sites)
    @ObservationIgnored lazy var api = BookRepository(registry: sources, client: client, cache: cache, shelfStore: shelfStore) { [library] id in
        library.isInShelf(id)
    }

    @ObservationIgnored lazy var finder = SourceFinder(api: api)
    @ObservationIgnored lazy var search = SearchModel(api: api, finder: finder)
    @ObservationIgnored lazy var downloads = DownloadManager(api: api, library: library)

    convenience init() {
        self.init(library: LibraryStore(), defaults: .standard)
    }

    /// 单元测试可注入临时书架文件与独立偏好域
    init(library: LibraryStore, defaults: UserDefaults) {
        self.library = library
        self.defaults = defaults
        settings = ReaderSettings(defaults: defaults)
        currentSourceId = defaults.string(forKey: "currentSource") ?? sources.sources[0].id
        engine = WebEngine(sites: sources.sites)
        _ = NetworkMonitor.shared  // 尽早开始监听网络状态
        // 加入书架：已缓存内容迁入持久存储；移出书架：迁回普通缓存
        let migrationKey = "shelfCacheMigrationV1"
        library.onShelfChange = { [cache, shelfStore, defaults] id, shelved in
            if shelved {
                if !cache.moveBook(id, to: shelfStore) { defaults.removeObject(forKey: migrationKey) }
            } else {
                shelfStore.moveBook(id, to: cache)
            }
        }
        // 首次升级：把已在书架的书迁入持久存储
        if !defaults.bool(forKey: migrationKey) {
            var complete = true
            for record in library.shelf {
                if !cache.moveBook(record.id, to: shelfStore) { complete = false }
            }
            if complete { defaults.set(true, forKey: migrationKey) }
        }
    }

    /// 发现页使用的来源（记住上次选择）；搜索始终同时查所有来源
    var currentSourceId: String {
        didSet { defaults.set(currentSourceId, forKey: "currentSource") }
    }

    var currentSource: any BookSource { sources.source(id: currentSourceId) ?? sources.sources[0] }

    /// 当前打开的阅读器。打开时记录书籍，关闭时清除；冷启动时若记录仍在则自动恢复阅读
    var readerRoute: ReaderRoute? {
        didSet { persistOpenBook(readerRoute?.book) }
    }

    func openReader(_ book: BookMeta, chapterIndex: Int? = nil, paragraph: Int = 0) {
        readerRoute = ReaderRoute(book: book, chapterIndex: chapterIndex, paragraph: paragraph)
    }

    // MARK: 换源

    /// 最近一次换源，已打开的详情页据此跟随
    private(set) var lastSwitch: (from: String, to: BookMeta)?

    /// 把一本书换到另一个来源：先确认新来源的目录和对应章节都能读，再替换记录；失败时抛出错误，原记录不变
    func switchSource(from old: BookMeta, to new: BookMeta) async throws {
        let routeID = readerRoute?.id
        let catalog = try await api.catalog(new.id)
        var progress: ReadingProgress?
        if let current = library.progress(for: old.id) {
            let index = await Task.detached(priority: .userInitiated) {
                ChapterMatcher.index(of: current.chapterTitle, near: current.chapterIndex, in: catalog)
            }.value
            let chapter = try await api.chapter(bookId: new.id, chapterId: catalog[index].id)
            let before = api.cachedChapter(bookId: old.id, chapterId: current.chapterId)?.paragraphs ?? []
            // 对应到的不是同一章时，从章首开始
            let isSame = ChapterMatcher.isSame(current.chapterTitle, catalog[index].title)
            let paragraph = isSame ? ChapterMatcher.paragraph(current.paragraph, of: before, in: chapter.paragraphs) : 0
            progress = ReadingProgress(chapterIndex: index, chapterId: catalog[index].id, chapterTitle: catalog[index].title,
                                       paragraph: paragraph, totalChapters: catalog.count,
                                       bookFraction: BookProgress.fraction(chapter: index, total: catalog.count,
                                                                           offset: paragraph, count: chapter.paragraphs.count,
                                                                           atEnd: false))
            #if DEBUG || DEBUGHOOKS
            NSLog("[Source] %@ %@/%d -> %@ %@/%d", old.id, current.chapterTitle, current.paragraph,
                  new.id, catalog[index].title, paragraph)
            #endif
        } else {
            try await api.verifyFirstChapter(new.id, catalog: catalog)
        }
        try Task.checkCancellation()
        guard routeID == readerRoute?.id else { throw CancellationError() }
        guard library.records[old.id] != nil || readerRoute?.book.id == old.id else { return }
        library.replace(old.id, with: new, progress: progress, latestChapter: catalog.last)
        stats.move(from: old.id, to: new)
        if readerRoute?.book.id == old.id { readerRoute?.book = new }
        lastSwitch = (old.id, new)
    }

    // MARK: 冷启动恢复阅读

    @ObservationIgnored private let openBookKey = "openReaderBook"

    private func persistOpenBook(_ book: BookMeta?) {
        if let book, let data = try? JSONEncoder().encode(book) {
            defaults.set(data, forKey: openBookKey)
        } else {
            defaults.removeObject(forKey: openBookKey)
        }
    }

    #if DEBUG || DEBUGHOOKS
    /// 调试：抓取网页样本（空格分隔的网址，“网址|表单”为 POST），存到 Documents/dump/序号.html，用于编写解析器
    func dumpPages(_ list: String) async {
        let directory = URL.documentsDirectory.appending(path: "dump")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (index, item) in list.split(separator: " ").enumerated() {
            let parts = item.split(separator: "|", maxSplits: 1).map(String.init)
            guard let url = URL(string: parts[0]) else { continue }
            var request = PageRequest(url)
            if parts.count > 1 { request.form = parts[1] }
            do {
                let html = try await client.text(request)
                try html.write(to: directory.appending(path: "\(index).html"), atomically: true, encoding: .utf8)
                NSLog("[Dump] %d %@ %d 字符", index, parts[0], html.count)
            } catch {
                NSLog("[Dump] %d %@ 失败：%@", index, parts[0], error.localizedDescription)
            }
        }
        NSLog("[Dump] 完成")
    }
    #endif

    /// 上次退出时仍在阅读（未主动关闭阅读器）则重新打开该书，进度由阅读记录恢复
    func restoreReaderIfNeeded() {
        guard readerRoute == nil,
              let data = defaults.data(forKey: openBookKey),
              let saved = try? JSONDecoder().decode(BookMeta.self, from: data) else { return }
        // 优先使用书架记录中的最新书籍信息
        let meta = library.records[saved.id]?.meta ?? saved
        readerRoute = ReaderRoute(book: meta, chapterIndex: nil)
    }
}

@main
struct SelfReadApp: App {
    // 单元测试宿主不加载真实书架，也不触发冷启动恢复和后台保存
    @State private var app: AppModel? =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            && NSClassFromString("XCTestCase") == nil ? AppModel() : nil
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            if let app {
                RootView()
                    .environment(app)
                    .environment(app.settings)
                    .environment(app.library)
                    .onChange(of: scenePhase) { _, phase in
                        if phase != .active {
                            app.library.saveNow()
                            app.stats.save()
                        }
                        // 离线下载只在前台进行
                        app.downloads.setSuspended(phase == .background)
                    }
            }
        }
    }
}

enum AppTab: Hashable {
    case shelf, discover, search
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    @State private var tab: AppTab = .shelf

    var body: some View {
        @Bindable var app = app
        TabView(selection: $tab) {
            Tab("书架", systemImage: "books.vertical", value: AppTab.shelf) {
                ShelfView(onDiscover: { tab = .discover })
            }
            Tab("发现", systemImage: "safari", value: AppTab.discover) {
                DiscoverView()
            }
            Tab("搜索", systemImage: "magnifyingglass", value: AppTab.search) {
                SearchView()
            }
        }
        .tint(Color.accentColor)
        .fullScreenCover(item: $app.readerRoute) { route in
            ReaderView(route: route)
                .environment(app)
                .environment(app.settings)
                .environment(app.library)
        }
        .task {
            #if DEBUG || DEBUGHOOKS
            // 调试入口：-debugTab discover|search / -debugOpenBook <书号>
            let defaults = UserDefaults.standard
            if defaults.bool(forKey: "debugResetSite") { await app.engine.clearWebsiteData() }
            if let list = defaults.string(forKey: "debugDump") { await app.dumpPages(list) }
            if defaults.string(forKey: "debugTab") == "discover" { tab = .discover }
            if defaults.string(forKey: "debugTab") == "search" { tab = .search }
            if let id = defaults.string(forKey: "debugOpenBook") {
                app.openReader(BookMeta(id: id, title: "调试", author: "", cover: nil))
            }
            #endif
            #if DEBUG || DEBUGHOOKS
            // 打开统计页验证时不恢复阅读器，避免遮挡
            if !UserDefaults.standard.bool(forKey: "debugShowStats") { app.restoreReaderIfNeeded() }
            #else
            app.restoreReaderIfNeeded()
            #endif
        }
    }
}
