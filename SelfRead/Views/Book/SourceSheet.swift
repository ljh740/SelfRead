import SwiftUI

/// 选择书源：列出每个来源是否有这本书，详情页与阅读器共用
struct SourceSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(ReaderSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    var book: BookMeta
    /// 切换到选中的来源；抛出错误时留在原来源并显示原因
    var onSelect: (BookMeta) async throws -> Void

    enum Status {
        case searching, missing
        case found(BookSummary)
        case failed(String)
    }

    @State private var statuses: [String: Status] = [:]
    @State private var switching: String?
    @State private var switchTask: Task<Void, Never>?
    @State private var error: String?

    private var currentSource: String { BookID(book.id).source }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(app.sources.sources, id: \.id) { row($0) }
                } footer: {
                    if let error {
                        Text("切换失败：" + error).foregroundStyle(.red)
                    } else {
                        Text("换源后会按章节名接着当前位置继续读，书架和阅读统计一并保留。")
                    }
                }
            }
            .navigationTitle("选择书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .disabled(switching != nil)
        }
        .onDisappear { switchTask?.cancel() }
        .task {
            await withTaskGroup(of: Void.self) { group in
                for source in app.sources.sources where source.id != currentSource {
                    group.addTask { await find(source) }
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ source: any BookSource) -> some View {
        let isCurrent = source.id == currentSource
        let status = statuses[source.id] ?? .searching
        Button {
            switch status {
            case .found(let summary): select(summary, source: source.id)
            case .failed: Task { await find(source) }
            default: break
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(source.name).foregroundStyle(.primary)
                    Text(isCurrent ? "正在使用" : describe(status))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if isCurrent {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                } else if switching == source.id {
                    ProgressView()
                } else if case .searching = status {
                    ProgressView()
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isCurrent)
    }

    private func describe(_ status: Status) -> String {
        switch status {
        case .searching: "查找中…"
        case .missing: "没有这本书"
        case .found(let summary): summary.latestChapter.isEmpty ? "可用" : "最新：" + settings.display(summary.latestChapter)
        case .failed(let message): message + "，点按重试"
        }
    }

    private func find(_ source: any BookSource) async {
        statuses[source.id] = .searching
        do {
            let hit = try await app.finder.find(book, in: source)
            statuses[source.id] = hit.map { .found($0) } ?? .missing
        } catch {
            guard !Task.isCancelled else { return }
            statuses[source.id] = .failed(NetworkMonitor.shared.describe(error))
        }
    }

    private func select(_ summary: BookSummary, source: String) {
        switching = source
        error = nil
        switchTask = Task {
            do {
                try await onSelect(summary.meta)
                dismiss()
            } catch {
                self.error = NetworkMonitor.shared.describe(error)
            }
            switching = nil
        }
    }
}
