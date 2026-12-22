import SwiftUI

/// 封面加载器：站点会拒绝 CFNetwork 默认 UA，需带浏览器 UA 与对应网站的 Referer 请求
actor CoverLoader {
    static let shared = CoverLoader()
    private let session: URLSession
    private let memory = NSCache<NSURL, UIImage>()
    private var inflight: [URL: Task<UIImage?, Never>] = [:]

    init() {
        let config = URLSessionConfiguration.default
        config.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1",
        ]
        config.urlCache = URLCache(memoryCapacity: 8 << 20, diskCapacity: 100 << 20)
        config.requestCachePolicy = .returnCacheDataElseLoad
        session = URLSession(configuration: config)
        memory.countLimit = 300
    }

    func image(for url: URL) async -> UIImage? {
        if let hit = memory.object(forKey: url as NSURL) { return hit }
        if let task = inflight[url] { return await task.value }
        let task = Task { [session] () -> UIImage? in
            var request = URLRequest(url: url)
            if let site = SourceRegistry.builtIn.site(for: url) {
                request.setValue(site.origin.absoluteString, forHTTPHeaderField: "Referer")
            }
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return await UIImage(data: data)?.byPreparingForDisplay()
        }
        inflight[url] = task
        let image = await task.value
        inflight[url] = nil
        if let image { memory.setObject(image, forKey: url as NSURL) }
        return image
    }
}

/// 封面图
struct CoverImage: View {
    var url: URL?
    var title: String = ""
    var cornerRadius: CGFloat = 6
    @State private var image: UIImage?

    var body: some View {
        Color.clear
            .aspectRatio(3 / 4, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    placeholder
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
            }
            .task(id: url) {
                guard let url else { image = nil; return }
                let loaded = await CoverLoader.shared.image(for: url)
                withAnimation(.easeOut(duration: 0.2)) { image = loaded }
            }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [Color.accentColor.opacity(0.35), Color.accentColor.opacity(0.15)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(6)
        }
    }
}

/// 列表中的一本书（文字已在加载时完成简繁转换，这里直接显示）
struct BookRow: View {
    var book: BookSummary
    /// 拥有这本书的来源名称（搜索结果显示）
    var sources: [String] = []

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            CoverImage(url: book.cover.flatMap(URL.init(string:)), title: book.title)
                .frame(width: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(book.intro)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if !book.latestChapter.isEmpty {
                    Text("最新：" + book.latestChapter)
                        .font(.caption)
                        .foregroundStyle(.tint)
                        .lineLimit(1)
                }
                if !sources.isEmpty {
                    // 列表里的 Label 会把图标按整列对齐，间距过大
                    HStack(spacing: 4) {
                        Image(systemName: "globe").accessibilityHidden(true)
                        Text(sources.joined(separator: "、"))
                    }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var subtitle: String {
        [book.author, book.category, book.status].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// 列表加载状态
enum LoadState: Equatable {
    case idle, loading, loaded, failed(String)
}

struct ErrorStateView: View {
    var message: String
    var retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("加载失败", systemImage: "wifi.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            Button("重试", action: retry)
                .buttonStyle(.glassProminent)
        }
    }
}

/// 分页列表底部的“加载更多”
struct LoadMoreFooter: View {
    var state: LoadState
    var hasNext: Bool
    var load: () -> Void

    var body: some View {
        HStack {
            Spacer()
            switch state {
            case .loading:
                ProgressView()
            case .failed(let msg):
                Button("加载失败，点此重试") { load() }
                    .font(.footnote)
                    .help(msg)
            default:
                if hasNext {
                    ProgressView().onAppear(perform: load)
                } else {
                    Text("没有更多了").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .listRowSeparator(.hidden)
        .padding(.vertical, 8)
    }
}

extension View {
    /// 各标签页共用的导航目的地
    func bookDestinations() -> some View {
        navigationDestination(for: BookMeta.self) { BookDetailView(meta: $0) }
            .navigationDestination(for: CatalogRoute.self) { CatalogPage(route: $0) }
    }
}

struct CatalogRoute: Hashable {
    var book: BookMeta
}

/// 离线下载菜单（详情页与阅读器目录共用）
struct DownloadMenu<Label: View>: View {
    @Environment(AppModel.self) private var app
    var book: BookMeta
    @ViewBuilder var label: () -> Label
    @State private var error: String?

    var body: some View {
        Menu {
            if let job = app.downloads.job(for: book.id), job.isActive {
                if job.state == .paused {
                    Button("继续下载", systemImage: "play") { app.downloads.resume(book.id) }
                } else {
                    Button("暂停下载", systemImage: "pause") { app.downloads.pause(book.id) }
                }
                Button("取消下载", systemImage: "xmark", role: .destructive) { app.downloads.cancel(book.id) }
            } else {
                ForEach(DownloadManager.Scope.allCases) { scope in
                    Button(scope.title) {
                        Task {
                            do { try await app.downloads.enqueue(book, scope: scope) }
                            catch { self.error = NetworkMonitor.shared.describe(error) }
                        }
                    }
                }
            }
        } label: {
            label()
        }
        .alert("无法开始下载", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") {}
        } message: {
            Text(error ?? "")
        }
    }
}

/// 下载进度环（书架封面右下角）
struct DownloadRing: View {
    var job: DownloadManager.Job

    var body: some View {
        ZStack {
            Circle().fill(.ultraThinMaterial)
            Circle().stroke(.secondary.opacity(0.3), lineWidth: 3)
            Circle()
                .trim(from: 0, to: job.progress)
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: job.state == .paused ? "pause.fill" : "arrow.down")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.tint)
        }
        .frame(width: 26, height: 26)
        .accessibilityLabel("下载中 \(Int(job.progress * 100))%")
    }
}

extension DownloadManager.Job {
    var statusText: String {
        switch state {
        case .queued: "等待下载 \(done)/\(chapters.count)"
        case .running: "下载中 \(done)/\(chapters.count)"
        case .paused: "已暂停 \(done)/\(chapters.count)"
        case .finished: "已完成 \(chapters.count) 章"
        case .failed(let message): message
        }
    }
}

/// 发现页的来源选择，放在菜单里使用（各网站的榜单不同，无法合并）
struct SourcePicker: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        Picker("来源", selection: $app.currentSourceId) {
            ForEach(app.sources.sources, id: \.id) { Text($0.name).tag($0.id) }
        }
    }
}
