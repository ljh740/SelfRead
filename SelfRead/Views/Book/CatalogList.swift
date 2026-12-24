import SwiftUI

/// 目录列表（目录页与阅读器共用），可搜索章节名、章号，或切换到正文搜索已下载的内容
struct CatalogList: View {
    @Environment(AppModel.self) private var app
    @Environment(ReaderSettings.self) private var settings
    var bookId: String
    var chapters: [ChapterRef]
    var currentIndex: Int?
    /// 章节序号、段落序号
    var onSelect: (Int, Int) -> Void
    @State private var scope = Scope.title
    @State private var content = ContentSearch()
    @State private var reversed = false
    @State private var query = ""
    @State private var titles: [String] = []

    enum Scope { case title, content }

    private struct SearchKey: Equatable {
        var query: String
        var scope: Scope
        var chapters: [ChapterRef]
        var simplified: Bool
        var rules: [BlockRule]
    }

    private var visibleIndices: [Int] {
        let base = reversed ? Array(chapters.indices.reversed()) : Array(chapters.indices)
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, titles.count == chapters.count else { return base }
        let simplifiedQuery = ChineseConverter.toSimplified(q)
        // 纯数字：匹配“第 N 章”，也匹配包含该数字的标题
        let number = Int(q)
        return base.filter { index in
            let title = titles[index]
            if let number, title.contains("第\(number)章") || title.contains("第 \(number) 章") { return true }
            return title.localizedCaseInsensitiveContains(simplifiedQuery)
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            // 两种范围各用一个列表，切换后互不影响滚动位置
            Group {
                if scope == .content {
                    List { contentResults }
                } else {
                    List {
                        ForEach(visibleIndices, id: \.self) { index in
                            Button {
                                onSelect(index, 0)
                            } label: {
                                HStack {
                                    Text(displayTitle(index))
                                        .foregroundStyle(index == currentIndex ? Color.accentColor : .primary)
                                        .lineLimit(1)
                                    Spacer()
                                    if index == currentIndex {
                                        Image(systemName: "bookmark.fill").foregroundStyle(.tint).font(.caption)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(index)
                        }
                    }
                    .onAppear {
                        if let currentIndex { proxy.scrollTo(currentIndex, anchor: .center) }
                    }
                }
            }
            .listStyle(.plain)
            .overlay {
                if scope == .content {
                    contentPlaceholder
                } else if !query.isEmpty && visibleIndices.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: scope == .title ? "搜索章节名或章号" : "搜索已下载的正文")
            .safeAreaBar(edge: .top, spacing: 0) {
                Picker("搜索范围", selection: $scope) {
                    Text("章节").tag(Scope.title)
                    Text("正文").tag(Scope.content)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if scope == .title { Button(reversed ? "正序" : "倒序") { reversed.toggle() } }
                }
            }
            .task(id: chapters) {
                // 预先把章节名转为简体用于搜索（后台执行，几千章也不卡）
                let source = chapters.map(\.title)
                titles = []
                let converted = await Task.detached(priority: .userInitiated) {
                    source.map(ChineseConverter.toSimplified)
                }.value
                guard !Task.isCancelled else { return }
                titles = converted
            }
            .task(
                id: SearchKey(
                    query: scope == .content ? query : "", scope: scope, chapters: chapters,
                    simplified: settings.useSimplified, rules: settings.blockRules)
            ) {
                guard scope == .content else { return }
                content = ContentSearch()
                // 输入停顿后再搜，关键词变化时上一次搜索随任务取消
                if !query.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
                guard !Task.isCancelled else { return }
                await content.run(query, chapters: chapters, in: app.api.localChapters(bookId),
                                  filter: ParagraphFilter(rules: settings.blockRules), simplified: settings.useSimplified)
                guard !Task.isCancelled else { return }
                #if DEBUG || DEBUGHOOKS
                NSLog("[Find] %@：%d 条，已搜 %d / 缓存 %d / 共 %d 章", query, content.hits.count, content.searched, content.available ?? -1, chapters.count)
                if UserDefaults.standard.bool(forKey: "debugOpenFirst"), let hit = content.hits.last {
                    NSLog("[Find] 跳转 %d/%d：%@", hit.chapter, hit.paragraph, hit.before + hit.match + hit.after)
                    onSelect(hit.chapter, hit.paragraph)
                }
                #endif
            }
            #if DEBUG || DEBUGHOOKS
            .task {
                if let word = UserDefaults.standard.string(forKey: "debugContentSearch") {
                    scope = .content
                    query = word
                }
            }
            #endif
        }
    }

    // MARK: 正文搜索

    @ViewBuilder
    private var contentResults: some View {
        if !query.isEmpty, let available = content.available, !content.hits.isEmpty || content.isSearching {
            HStack(spacing: 8) {
                Text(content.reachedLimit
                    ? "结果太多，只显示前 \(ContentSearch.maximumHits) 条"
                    : "\(content.hits.count) 条结果 · 已搜索 \(content.searched) / 共 \(chapters.count) 章\(available < chapters.count ? "（其余未下载）" : "")")
                if content.isSearching { ProgressView().controlSize(.mini) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        ForEach(content.hits) { hit in
            Button { onSelect(hit.chapter, hit.paragraph) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(chapters.indices.contains(hit.chapter) ? displayTitle(hit.chapter) : "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("\(Text(hit.before))\(Text(hit.match).bold().foregroundStyle(.tint))\(Text(hit.after))")
                        .font(.subheadline)
                        .lineLimit(3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var contentPlaceholder: some View {
        if let available = content.available, !content.isSearching {
            let coverage = "已下载 \(available) / 共 \(chapters.count) 章"
            if query.isEmpty {
                ContentUnavailableView("搜索正文", systemImage: "text.magnifyingglass",
                                       description: Text("只搜索已下载的章节，简体繁体都能搜到。\n" + coverage))
            } else if content.hits.isEmpty, content.finishedQuery == query {
                ContentUnavailableView("没有找到“\(query)”", systemImage: "magnifyingglass", description: Text(coverage))
            }
        }
    }

    private func displayTitle(_ index: Int) -> String {
        if settings.useSimplified, titles.count == chapters.count { return titles[index] }
        return chapters[index].title
    }
}
