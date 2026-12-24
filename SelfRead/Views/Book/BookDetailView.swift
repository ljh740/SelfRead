import SwiftUI

struct BookDetailView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryStore.self) private var library
    @Environment(ReaderSettings.self) private var settings
    /// 当前查看的来源；换源后会改变
    @State private var meta: BookMeta
    @State private var showSources = false
    @State private var detail: BookDetail?
    @State private var state: LoadState = .idle
    @State private var introExpanded = false

    init(meta: BookMeta) {
        _meta = State(initialValue: meta)
    }

    private var currentMeta: BookMeta { detail?.meta ?? meta }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                actions
                sourceRow
                if let detail {
                    infoSection(detail)
                } else if case .failed(let msg) = state {
                    ErrorStateView(message: msg) { Task { await load() } }
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding()
                }
            }
            .padding()
        }
        .background(alignment: .top) {
            CoverImage(url: currentMeta.coverURL, cornerRadius: 0)
                .frame(maxWidth: .infinity)
                .frame(height: 320)
                .clipped()
                .blur(radius: 40)
                .opacity(0.45)
                .mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom))
                .ignoresSafeArea()
        }
        .navigationTitle(settings.display(currentMeta.title))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: meta.id) { await load() }
        .onChange(of: app.lastSwitch?.to) {
            // 在阅读器里换了源，详情页跟着换
            if let change = app.lastSwitch, change.from == meta.id { show(change.to) }
        }
        .sheet(isPresented: $showSources) {
            SourceSheet(book: currentMeta) { book in
                if library.records[meta.id] != nil {
                    try await app.switchSource(from: currentMeta, to: book)
                }
                show(book)
            }
            .presentationDetents([.medium, .large])
        }
        #if DEBUG || DEBUGHOOKS
        .task { if UserDefaults.standard.bool(forKey: "debugShowSources") { showSources = true } }
        #endif
    }

    private func show(_ book: BookMeta) {
        guard book.id != meta.id else { return }
        detail = nil
        meta = book
    }

    private var sourceRow: some View {
        Button { showSources = true } label: {
            HStack {
                Label("书源", systemImage: "globe")
                Spacer()
                Text(app.sources.source(id: BookID(meta.id).source)?.name ?? "未知来源")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.tertiary)
            }
            .padding()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            CoverImage(url: currentMeta.coverURL, title: settings.display(currentMeta.title), cornerRadius: 8)
                .frame(width: 110)
                .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
            VStack(alignment: .leading, spacing: 6) {
                Text(settings.display(currentMeta.title))
                    .font(.title2.bold())
                    .lineLimit(3)
                Text(settings.display(currentMeta.author))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let detail {
                    Text([detail.category, detail.status, detail.wordCount].filter { !$0.isEmpty }.map(settings.display).joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !detail.rating.isEmpty {
                        Label(detail.rating + " 分", systemImage: "star.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var actions: some View {
        let inShelf = library.isInShelf(meta.id)
        let progress = library.progress(for: meta.id)
        return HStack(spacing: 12) {
            Button {
                app.openReader(currentMeta)
            } label: {
                Label(progress == nil ? "开始阅读" : "继续阅读", systemImage: "book")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)

            Button {
                if inShelf {
                    library.removeFromShelf(meta.id)
                } else {
                    library.addToShelf(
                        currentMeta, latestChapter: detail?.latestChapter, latestChapterId: detail?.latestChapterId)
                }
            } label: {
                Label(inShelf ? "已在书架" : "加入书架", systemImage: inShelf ? "checkmark" : "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)

            DownloadMenu(book: currentMeta) {
                Image(systemName: app.downloads.job(for: meta.id)?.isActive == true ? "arrow.down.circle.fill" : "arrow.down.circle")
                    .font(.title2)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("离线下载")
        }
    }

    private func infoSection(_ detail: BookDetail) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let job = app.downloads.job(for: meta.id) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(job.statusText, systemImage: "arrow.down.circle")
                        .font(.subheadline)
                    if job.isActive { ProgressView(value: job.progress) }
                }
            }
            if let progress = library.progress(for: meta.id) {
                Label("读到：" + settings.display(progress.chapterTitle), systemImage: "bookmark")
                    .font(.subheadline)
                    .foregroundStyle(.tint)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("简介").font(.headline)
                Text(settings.display(detail.intro.trimmingCharacters(in: .whitespacesAndNewlines)))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
                    .lineLimit(introExpanded ? nil : 5)
                Button(introExpanded ? "收起" : "展开") {
                    withAnimation { introExpanded.toggle() }
                }
                .font(.footnote)
            }

            VStack(spacing: 0) {
                NavigationLink(value: CatalogRoute(book: currentMeta)) {
                    HStack {
                        Label("目录", systemImage: "list.bullet")
                        Spacer()
                        Text(settings.display(detail.latestChapter))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .padding()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !detail.updateTime.isEmpty {
                    Divider().padding(.leading)
                    HStack {
                        Label("更新时间", systemImage: "clock")
                        Spacer()
                        Text(detail.updateTime).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding()
                }
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func load() async {
        let id = meta.id
        if detail == nil, let cached = app.api.cachedBook(id) { detail = cached }
        state = .loading
        do {
            let fresh = try await app.api.book(id)
            guard id == meta.id else { return }
            detail = fresh
            state = .loaded
            if library.isInShelf(id) {
                library.updateLatest(
                    id, latestChapter: fresh.latestChapter, latestChapterId: fresh.latestChapterId, meta: fresh.meta)
            }
        } catch {
            guard id == meta.id, !Task.isCancelled else { return }
            state = detail == nil ? .failed(error.localizedDescription) : .loaded
        }
    }
}

/// 目录页（从详情页进入）
struct CatalogPage: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryStore.self) private var library
    var route: CatalogRoute
    @State private var chapters: [ChapterRef] = []
    @State private var state: LoadState = .idle

    var body: some View {
        Group {
            if chapters.isEmpty {
                if case .failed(let msg) = state {
                    ErrorStateView(message: msg) { Task { await load() } }
                } else {
                    ProgressView("加载目录…")
                }
            } else {
                CatalogList(bookId: route.book.id, chapters: chapters,
                    currentIndex: library.progress(for: route.book.id)?.index(in: chapters)
                ) { index, paragraph in
                    app.openReader(route.book, chapterIndex: index, paragraph: paragraph)
                }
            }
        }
        .navigationTitle("目录")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        if chapters.isEmpty, let cached = app.api.cachedCatalog(route.book.id) { chapters = cached }
        state = .loading
        do {
            chapters = try await app.api.catalog(route.book.id)
            state = .loaded
        } catch {
            state = chapters.isEmpty ? .failed(error.localizedDescription) : .loaded
        }
    }
}
