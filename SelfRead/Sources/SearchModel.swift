import Foundation
import Observation

/// 多来源并发搜索：各来源独立加载、独立失败，先返回的先显示
@MainActor
@Observable
final class SearchModel {
    struct SourceStatus: Identifiable {
        let id: String
        let name: String
        var state: LoadState = .idle
        var page = 0
        var hasNext = true
        var count = 0
    }

    private(set) var keyword = ""
    private(set) var groups: [SearchGroup] = []
    private(set) var statuses: [SourceStatus] = []

    @ObservationIgnored private let api: BookRepository
    @ObservationIgnored private let finder: SourceFinder
    @ObservationIgnored private var aggregator = SearchAggregator(keyword: "", sourceOrder: [])
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var simplified = true

    init(api: BookRepository, finder: SourceFinder) {
        self.api = api
        self.finder = finder
    }

    var isLoading: Bool { statuses.contains { $0.state == .loading } }
    var hasNext: Bool { statuses.contains { $0.hasNext && $0.state == .loaded } }

    func start(_ keyword: String, simplified: Bool) {
        clear()
        self.keyword = keyword
        self.simplified = simplified
        let sources = api.registry.sources
        aggregator = SearchAggregator(keyword: keyword, sourceOrder: sources.map(\.id))
        statuses = sources.map { SourceStatus(id: $0.id, name: $0.name) }
        for source in sources { load(source.id) }
    }

    func clear() {
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        keyword = ""
        groups = []
        statuses = []
    }

    /// 还有下一页的来源同时加载下一页
    func loadMore() {
        for status in statuses where status.hasNext && status.state == .loaded { load(status.id) }
    }

    func retry(_ id: String) { load(id) }

    /// 等待当前所有请求结束（供测试使用）
    func waitUntilIdle() async {
        for task in tasks.values { await task.value }
    }

    private func load(_ id: String) {
        guard let index = statuses.firstIndex(where: { $0.id == id }), statuses[index].state != .loading,
              let source = api.registry.source(id: id) else { return }
        statuses[index].state = .loading
        let page = statuses[index].page + 1
        let keyword = keyword, simplified = simplified
        tasks[id] = Task { [weak self, api] in
            do {
                let result = try await api.search(keyword, page: page, source: source)
                let items = await result.items.prepared(simplified: simplified)
                let keyed = await Task.detached(priority: .userInitiated) {
                    items.map { ($0, BookKey(title: $0.title, author: $0.author)) }
                }.value
                guard !Task.isCancelled else { return }
                self?.receive(keyed, from: id, page: page, hasNext: result.hasNext)
            } catch {
                guard !Task.isCancelled else { return }
                self?.update(id) { $0.state = .failed(NetworkMonitor.shared.describe(error)) }
            }
        }
    }

    private func receive(_ items: [(BookSummary, BookKey)], from id: String, page: Int, hasNext: Bool) {
        aggregator.merge(items.map { (summary: $0.0, key: $0.1) }, page: page)
        groups = aggregator.groups
        finder.remember(items)
        update(id) {
            $0.state = .loaded
            $0.page = page
            $0.hasNext = hasNext
            $0.count += items.count
        }
    }

    private func update(_ id: String, _ change: (inout SourceStatus) -> Void) {
        guard let index = statuses.firstIndex(where: { $0.id == id }) else { return }
        change(&statuses[index])
    }
}
