import SwiftUI

/// 搜索：同时查所有来源，同一本书合并为一条
struct SearchView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryStore.self) private var library
    @AppStorage("searchHistory") private var historyRaw = ""
    @State private var path = NavigationPath()
    @State private var text = ""

    private var search: SearchModel { app.search }

    private var history: [String] {
        historyRaw.split(separator: "\n").map(String.init)
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if search.keyword.isEmpty {
                    historySection
                } else {
                    results
                }
            }
            .listStyle(.plain)
            .overlay { placeholder }
            .navigationTitle("搜索")
            .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "书名 / 作者")
            .onSubmit(of: .search, submit)
            .onChange(of: text) { _, newValue in
                if newValue.isEmpty { search.clear() }
            }
            .onChange(of: app.settings.useSimplified) { _, value in
                if !search.keyword.isEmpty { search.start(search.keyword, simplified: value) }
            }
            #if DEBUG || DEBUGHOOKS
            .task {
                // 调试：-debugSearch <关键词> 直接搜索（不写入历史）
                if let word = UserDefaults.standard.string(forKey: "debugSearch"), search.keyword != word {
                    text = word
                    search.start(word, simplified: app.settings.useSimplified)
                    if UserDefaults.standard.bool(forKey: "debugOpenFirst") {
                        await search.waitUntilIdle()
                        if let first = search.groups.first?.items.first { path.append(first.meta) }
                    }
                }
            }
            #endif
            .bookDestinations()
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if !history.isEmpty {
            Section {
                ForEach(history, id: \.self) { word in
                    Button {
                        text = word
                        submit()
                    } label: {
                        Label(word, systemImage: "clock.arrow.circlepath")
                    }
                    .tint(.primary)
                }
                .onDelete { offsets in
                    var list = history
                    list.remove(atOffsets: offsets)
                    historyRaw = list.joined(separator: "\n")
                }
            } header: {
                HStack {
                    Text("搜索历史")
                    Spacer()
                    Button("清空") { historyRaw = "" }.font(.footnote)
                }
            }
        }
    }

    @ViewBuilder
    private var results: some View {
        // 有来源还没返回或失败时说明情况，全部正常后不占位置
        ForEach(search.statuses) { status in
            switch status.state {
            case .loading where !search.groups.isEmpty && status.page == 0:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("\(status.name) 搜索中…")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            case .failed(let message) where !search.groups.isEmpty || search.isLoading:
                HStack {
                    Text("\(status.name)：\(message)").lineLimit(2)
                    Spacer()
                    Button("重试") { search.retry(status.id) }.buttonStyle(.borderless)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            default:
                EmptyView()
            }
        }
        ForEach(search.groups) { group in
            let book = group.primary { library.records[$0] != nil }
            NavigationLink(value: book.meta) {
                BookRow(book: book, sources: group.items.compactMap { app.sources.source(id: BookID($0.id).source)?.name })
            }
        }
        if !search.groups.isEmpty, !search.isLoading || search.statuses.contains(where: { $0.page > 0 && $0.state == .loading }) {
            LoadMoreFooter(state: search.isLoading ? .loading : .loaded, hasNext: search.hasNext) { search.loadMore() }
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        if search.keyword.isEmpty {
            if history.isEmpty { ContentUnavailableView("搜索书名或作者", systemImage: "magnifyingglass") }
        } else if search.groups.isEmpty {
            if search.isLoading {
                ProgressView("搜索中…")
            } else if let message = failureMessage {
                ErrorStateView(message: message) {
                    for status in search.statuses { if case .failed = status.state { search.retry(status.id) } }
                }
            } else {
                ContentUnavailableView.search(text: search.keyword)
            }
        }
    }

    private var failureMessage: String? {
        let messages = search.statuses.compactMap { status -> String? in
            if case .failed(let message) = status.state { return "\(status.name)：\(message)" }
            return nil
        }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }

    private func submit() {
        let word = text.trimmingCharacters(in: .whitespaces)
        guard !word.isEmpty else { return }
        var list = history.filter { $0 != word }
        list.insert(word, at: 0)
        historyRaw = list.prefix(15).joined(separator: "\n")
        search.start(word, simplified: app.settings.useSimplified)
    }
}
