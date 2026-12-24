import SwiftUI

struct DiscoverView: View {
    @Environment(AppModel.self) private var app
    /// 用户选过的筛选条件；为 nil 时使用数据源的默认值
    @State private var selected: DiscoverQuery?
    @State private var items: [BookSummary] = []
    @State private var page = 0
    @State private var hasNext = true
    @State private var state: LoadState = .idle
    /// 已加载内容对应的筛选条件；切换标签返回时条件未变则不重新加载
    @State private var loadedKey: String?
    @State private var generation = 0

    private var source: any BookSource { app.currentSource }
    private var query: DiscoverQuery { selected ?? source.discover.defaultQuery }
    private var queryBinding: Binding<DiscoverQuery> {
        Binding { query } set: { selected = $0 }
    }

    private var queryKey: String {
        "\(source.id)-\(query.rank)-\(query.category)-\(query.status)-\(app.settings.useSimplified)"
    }

    private var isFiltered: Bool {
        let initial = source.discover.defaultQuery
        return query.category != initial.category || query.status != initial.status
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            List {
                Section {
                    ForEach(items) { book in
                        NavigationLink(value: book.meta) { BookRow(book: book) }
                    }
                    if !items.isEmpty {
                        LoadMoreFooter(state: state, hasNext: hasNext) { Task { await loadMore() } }
                    }
                } header: {
                    Picker("榜单", selection: queryBinding.rank) {
                        ForEach(source.discover.ranks) { Text($0.title).tag($0.id) }
                    }
                    .pickerStyle(.segmented)
                    .textCase(nil)
                    .padding(.bottom, 4)
                }
            }
            .listStyle(.plain)
            #if DEBUG || DEBUGHOOKS
            .task {
                // 性能测试：自动向下滑动列表
                guard UserDefaults.standard.bool(forKey: "debugAutoScroll") else { return }
                var index = 0
                for _ in 0..<40 {
                    try? await Task.sleep(for: .milliseconds(700))
                    guard !items.isEmpty else { continue }
                    index = min(index + 4, items.count - 1)
                    withAnimation(.easeInOut(duration: 0.5)) { proxy.scrollTo(items[index].id, anchor: .top) }
                }
                print("[Perf] 发现页自动滑动结束")
            }
            #endif
            }
            .overlay {
                if items.isEmpty {
                    switch state {
                    case .failed(let msg): ErrorStateView(message: msg) { Task { await reload() } }
                    case .loaded: ContentUnavailableView("暂无书籍", systemImage: "book.closed")
                    default: ProgressView("加载中…")
                    }
                }
            }
            .refreshable { await reload() }
            .navigationTitle("发现")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        SourcePicker()
                        if !source.discover.categories.isEmpty {
                            Picker("分类", selection: queryBinding.category) {
                                ForEach(source.discover.categories) { Text($0.title).tag($0.id) }
                            }
                        }
                        if !source.discover.statuses.isEmpty {
                            Picker("状态", selection: queryBinding.status) {
                                ForEach(source.discover.statuses) { Text($0.title).tag($0.id) }
                            }
                        }
                    } label: {
                        Label("筛选", systemImage: isFiltered
                              ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    }
                }
            }
            .onChange(of: app.currentSourceId) { selected = nil }
            .task(id: queryKey) {
                guard loadedKey != queryKey || items.isEmpty else { return }
                await reload()
            }
            .bookDestinations()
        }
    }

    private func reload() async {
        // 切换筛选条件或下拉刷新时，旧请求不能占用新列表的加载状态。
        generation += 1
        state = .idle
        loadedKey = queryKey
        items = []
        page = 0
        hasNext = true
        await loadMore()
    }

    private func loadMore() async {
        guard state != .loading, hasNext else { return }
        let ticket = generation
        state = .loading
        do {
            let result = try await app.api.list(query, page: page + 1, source: source)
            guard ticket == generation else { return }
            let fresh = await result.items.prepared(simplified: app.settings.useSimplified)
            guard ticket == generation else { return }
            var known = Set(items.map(\.id))
            items += fresh.filter { known.insert($0.id).inserted }
            page += 1
            hasNext = result.hasNext
            state = .loaded
        } catch {
            guard ticket == generation else { return }
            state = .failed(NetworkMonitor.shared.describe(error))
        }
    }
}
