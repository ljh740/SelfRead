import SwiftUI

struct ShelfView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryStore.self) private var library
    @Environment(ReaderSettings.self) private var settings
    @AppStorage("shelfGrid") private var useGrid = true
    @AppStorage("shelfSort") private var sort = ShelfSort.lastRead
    /// 空字符串表示全部
    @AppStorage("shelfGroup") private var groupFilter = ""
    @State private var showSettings = false
    @State private var checking = false
    @State private var showStats = false
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("shelfLastUpdateCheck") private var lastUpdateCheck: Double = 0
    var onDiscover: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                let hasBooks = library.records.values.contains(where: \.inShelf)
                let recent = groupFilter.isEmpty || !hasBooks ? library.recent : []
                if !hasBooks && recent.isEmpty {
                    ContentUnavailableView {
                        Label("书架空空如也", systemImage: "books.vertical")
                    } description: {
                        Text("去「发现」或「搜索」找本好书吧")
                    } actions: {
                        Button("去发现", action: onDiscover).buttonStyle(.glassProminent)
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            if hasBooks {
                                Picker("分组", selection: $groupFilter) {
                                    Text("全部").tag("")
                                    ForEach(ShelfGroup.allCases) { Text($0.name).tag($0.rawValue) }
                                }
                                .pickerStyle(.segmented)
                                .padding(.horizontal)
                                let group = ShelfGroup(rawValue: groupFilter)
                                let books = library.shelf(group: group, sort: sort)
                                if let group, books.isEmpty {
                                    ContentUnavailableView("「\(group.name)」里还没有书", systemImage: "books.vertical",
                                                           description: Text("在书架上长按一本书，可以移动到这个分组"))
                                } else if useGrid {
                                    grid(books)
                                } else {
                                    list(books)
                                }
                            }
                            if !recent.isEmpty {
                                Text("最近阅读")
                                    .font(.title3.bold())
                                    .padding(.horizontal)
                                list(recent)
                            }
                        }
                        .padding(.vertical)
                    }
                }
            }
            .navigationTitle("书架")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Picker("排序", selection: $sort) {
                            ForEach(ShelfSort.allCases) { Text($0.name).tag($0) }
                        }
                        Picker("视图", selection: $useGrid.animation()) {
                            Label("网格", systemImage: "square.grid.2x2").tag(true)
                            Label("列表", systemImage: "list.bullet").tag(false)
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("排序与视图")
                    Button { showStats = true } label: { Image(systemName: "chart.bar") }
                        .accessibilityLabel("阅读统计")
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("设置")
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .sheet(isPresented: $showStats) { StatsView() }
            .task { await repairIncompleteRecords() }
            #if DEBUG || DEBUGHOOKS
            .task { if UserDefaults.standard.bool(forKey: "debugShowStats") { showStats = true } }
            #endif
            // 放进独立任务：切换标签或视图刷新不会中断检查
            .refreshable { await Task { await checkUpdates() }.value }
            .task { await Task { await checkUpdatesIfStale() }.value }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await checkUpdatesIfStale() } }
            }
            .bookDestinations()
        }
    }

    private func grid(_ records: [BookRecord]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100, maximum: 140), spacing: 16, alignment: .top)], spacing: 20) {
            ForEach(records) { record in
                Button { app.openReader(record.meta) } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        CoverImage(url: record.meta.coverURL, title: settings.display(record.meta.title))
                            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                            .overlay(alignment: .topTrailing) { updateDot(record) }
                            .overlay(alignment: .bottomTrailing) { downloadRing(record) }
                        Text(settings.display(record.meta.title))
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(progressText(record))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .contextMenu { menu(record) }
            }
        }
        .padding(.horizontal)
    }

    private func list(_ records: [BookRecord]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(records) { record in
                Button { app.openReader(record.meta) } label: {
                    HStack(spacing: 12) {
                        CoverImage(url: record.meta.coverURL, title: settings.display(record.meta.title))
                            .frame(width: 52)
                            .overlay(alignment: .topTrailing) { updateDot(record) }
                            .overlay(alignment: .bottomTrailing) { downloadRing(record) }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(settings.display(record.meta.title)).font(.headline).lineLimit(1)
                            Text(settings.display(record.meta.author)).font(.caption).foregroundStyle(.secondary)
                            Text(progressText(record)).font(.caption).foregroundStyle(.tint).lineLimit(1)
                            if let latest = record.latestChapter, !latest.isEmpty {
                                Text("最新：" + settings.display(latest)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { menu(record) }
            }
        }
    }

    @ViewBuilder
    private func menu(_ record: BookRecord) -> some View {
        NavigationLink(value: record.meta) { Label("书籍详情", systemImage: "info.circle") }
        if record.inShelf {
            Picker(selection: Binding(get: { record.shelfGroup }, set: { group in
                withAnimation { library.move(record.id, to: group) }
            })) {
                ForEach(ShelfGroup.allCases) { Text($0.name).tag($0) }
            } label: {
                Label("移动到分组", systemImage: "folder")
            }
            .pickerStyle(.menu)
            Button(role: .destructive) { library.removeFromShelf(record.id) } label: {
                Label("移出书架", systemImage: "trash")
            }
        } else {
            Button { library.addToShelf(record.meta) } label: { Label("加入书架", systemImage: "plus") }
            Button(role: .destructive) { library.removeRecord(record.id) } label: {
                Label("删除阅读记录", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func downloadRing(_ record: BookRecord) -> some View {
        if let job = app.downloads.job(for: record.id), job.isActive {
            DownloadRing(job: job).padding(4)
        }
    }

    /// 封面右上角的更新红点
    @ViewBuilder
    private func updateDot(_ record: BookRecord) -> some View {
        if record.hasUpdate == true {
            Circle()
                .fill(.red)
                .frame(width: 12, height: 12)
                .overlay(Circle().stroke(.background, lineWidth: 2))
                .offset(x: 4, y: -4)
                .accessibilityLabel("有更新")
        }
    }

    /// 距上次检查超过 30 分钟才自动检查
    private func checkUpdatesIfStale() async {
        guard Date().timeIntervalSince1970 - lastUpdateCheck > 30 * 60 else { return }
        await checkUpdates()
    }

    /// 逐本请求详情页检查最新章节（串行，避免触发网站风控）
    private func checkUpdates() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        for record in library.shelf {
            guard let detail = try? await app.api.book(record.id) else { continue }
            library.updateLatest(
                record.id, latestChapter: detail.latestChapter,
                latestChapterId: detail.latestChapterId, meta: detail.meta)
            await app.downloads.enqueueUpdates(for: detail.meta)
        }
        lastUpdateCheck = Date().timeIntervalSince1970
    }

    /// 补全缺封面或作者的记录（逐本请求详情）
    private func repairIncompleteRecords() async {
        for record in library.incompleteRecords {
            let detail = app.api.cachedBook(record.id)
            if let meta = detail?.meta, meta.cover != nil {
                library.updateMeta(meta)
            } else if let fresh = try? await app.api.book(record.id) {
                library.updateMeta(fresh.meta)
            }
        }
    }

    private func progressText(_ record: BookRecord) -> String {
        guard let p = record.progress else { return "未开始阅读" }
        return "读到 " + settings.display(p.chapterTitle) + " · " + p.progressLabel
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(ReaderSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var cacheRevision = 0
    @State private var cacheSize = 0
    @State private var shelfSize = 0
    @State private var confirmClearSite = false

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            Form {
                Section("显示") {
                    Toggle("显示简体中文", isOn: $settings.useSimplified)
                    Toggle("夜间模式跟随系统", isOn: $settings.followSystemDark)
                    NavigationLink { BlockRulesView() } label: {
                        LabeledContent("屏蔽词", value: settings.blockRules.isEmpty ? "" : "\(settings.blockRules.count) 条")
                    }
                }
                if !app.downloads.jobs.isEmpty {
                    Section {
                        ForEach(app.downloads.jobs) { job in
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(settings.display(job.meta.title)).lineLimit(1)
                                    Text(job.statusText).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    if job.isActive { ProgressView(value: job.progress) }
                                }
                                Spacer()
                                if job.state == .paused || { if case .failed = job.state { return true } else { return false } }() {
                                    Button { app.downloads.resume(job.id) } label: { Image(systemName: "play.fill") }
                                        .buttonStyle(.borderless)
                                } else if job.isActive {
                                    Button { app.downloads.pause(job.id) } label: { Image(systemName: "pause.fill") }
                                        .buttonStyle(.borderless)
                                }
                            }
                            .swipeActions {
                                Button("取消", role: .destructive) { app.downloads.cancel(job.id) }
                            }
                        }
                        Button("清除已完成") { app.downloads.clearFinished() }
                    } header: {
                        Text("下载管理")
                    } footer: {
                        Text("下载只在 App 处于前台时进行，退到后台会暂停，回到前台自动继续。")
                    }
                }
                Section {
                    LabeledContent("书架书籍", value: ByteCountFormatter.string(fromByteCount: Int64(shelfSize), countStyle: .file))
                    LabeledContent("其他章节缓存", value: ByteCountFormatter.string(fromByteCount: Int64(cacheSize), countStyle: .file))
                    Button("清除章节缓存", role: .destructive) {
                        app.cache.clear()
                        cacheRevision += 1
                    }
                } header: {
                    Text("存储")
                } footer: {
                    Text("书架书籍的内容不会被系统清理；清除缓存只删除不在书架上的书的章节，不影响书架和阅读进度。")
                }
                Section {
                    Button("打开网站页面") {
                        dismiss()
                        app.engine.openBrowser(app.currentSource.site)
                    }
                    Button("重置网站验证状态", role: .destructive) { confirmClearSite = true }
                } header: {
                    Text("网站")
                } footer: {
                    Text("如果一直无法加载，可打开网站页面手动完成验证，或重置后重新验证。")
                }
                Section {
                    LabeledContent("数据来源", value: app.sources.sites.map(\.domain).joined(separator: "、"))
                    LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("重置后需要重新完成网站验证", isPresented: $confirmClearSite, titleVisibility: .visible) {
                Button("重置", role: .destructive) {
                    Task { await app.engine.clearWebsiteData() }
                }
            }
            .task(id: cacheRevision) {
                let size = await app.cache.sizeInBytes()
                if !Task.isCancelled { cacheSize = size }
            }
            .task {
                let size = await app.shelfStore.sizeInBytes()
                if !Task.isCancelled { shelfSize = size }
            }
        }
    }
}
