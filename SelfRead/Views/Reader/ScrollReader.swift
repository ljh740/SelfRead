import SwiftUI

/// 滚动几何信息。用普通引用类型保存，滚动时更新不会触发视图重绘。
private final class ScrollGeometryBox {
    struct Metrics: Equatable {
        let height: CGFloat
        let atBottom: Bool
    }

    var metrics: Metrics?
    /// 当前屏幕最上方可见的行（恢复位置时用于校验是否到位）
    var topVisible: ReadPosition?
    /// 当前可见的全部行（听书跟随时判断是否需要滚动）
    var visible: Set<ReadPosition> = []
    /// SwiftUI ScrollView 底层的 UIScrollView。LazyVStack 的估算高度会不断变化，
    /// scrollTo(y:) 与 contentOffset 的坐标对不上，按点滚动（自动滚动、翻屏）直接操作它才精确
    weak var scrollView: UIScrollView?
}

/// 放在滚动内容里，向上查找所在的 UIScrollView
private struct ScrollViewResolver: UIViewRepresentable {
    let onResolve: (UIScrollView) -> Void

    func makeUIView(context: Context) -> ResolverView {
        let view = ResolverView()
        view.onResolve = onResolve
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: ResolverView, context: Context) {}

    final class ResolverView: UIView {
        var onResolve: ((UIScrollView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            var view = superview
            while let current = view {
                if let scrollView = current as? UIScrollView {
                    onResolve?(scrollView)
                    return
                }
                view = current.superview
            }
        }
    }
}

/// 上下滚动模式：章节首尾相接，读到末尾自动加载下一章。
struct ScrollReader: View {
    @Environment(ReaderSettings.self) private var settings
    var model: ReaderModel
    var theme: ReaderTheme
    var onTapCenter: () -> Void
    /// 自动滚动速度（点 / 秒），nil 表示关闭
    var autoScrollSpeed: Double? = nil
    /// 自动阅读进行中：任意点击都交给 onTapCenter（用于暂停 / 继续）
    var autoActive = false
    /// 长按段落选择屏蔽
    var onBlock: (String) -> Void = { _ in }

    @State private var scrollPosition = ScrollPosition(idType: ReadPosition.self)
    @State private var geometry = ScrollGeometryBox()
    @State private var restoring = true

    var body: some View {
        let bodyFont = settings.bodyFont
        let titleFont = settings.titleFont
        let lineSpacing = settings.lineSpacing

        ScrollView {
            LazyVStack(alignment: .leading, spacing: paragraphGap) {
                if model.scrollRange.lowerBound > 0 {
                    Button {
                        Task { await prependKeepingPosition() }
                    } label: {
                        Label("加载上一章", systemImage: "arrow.up")
                            .font(.footnote)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.secondary)
                    .padding(.vertical, 8)
                }
                ForEach(model.scrollLines) { line in
                    switch line.kind {
                    case .title(let title):
                        Text(title)
                            .font(titleFont)
                            .foregroundStyle(theme.foreground)
                            .padding(.top, 24)
                            .padding(.bottom, 8)
                    case .paragraph(let text):
                        Text(text)
                            .font(bodyFont)
                            .lineSpacing(lineSpacing)
                            .foregroundStyle(theme.foreground)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .contextMenu {
                                Button("屏蔽这类内容", systemImage: "nosign") { onBlock(plain(text)) }
                                Button("拷贝", systemImage: "doc.on.doc") { UIPasteboard.general.string = plain(text) }
                            }
                            .background {
                                // 听书时高亮正在朗读的段落
                                if model.speaking == line.id {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.accentColor.opacity(theme.isDark ? 0.22 : 0.14))
                                        .padding(-6)
                                }
                            }
                    case .footer(let index):
                        footer(index)
                    }
                }
            }
            .scrollTargetLayout()
            .background { ScrollViewResolver { geometry.scrollView = $0 } }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
        }
        .clipped()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ReaderFooter(model: model, theme: theme)
                .padding(.horizontal, 22)
                .background(theme.background)
        }
        .onAppear { model.showScroll(endVisible: false) }
        .scrollIndicators(.hidden)
        .scrollPosition($scrollPosition, anchor: .top)
        .onScrollGeometryChange(for: ScrollGeometryBox.Metrics.self) { value in
            let height = value.containerSize.height
            let bottom = value.contentSize.height + value.contentInsets.bottom
            return .init(height: height, atBottom: value.contentSize.height > 0 && value.contentOffset.y + height >= bottom - 1)
        } action: { old, new in
            geometry.metrics = new
            if old.atBottom != new.atBottom { recordPosition() }
        }
        .onScrollTargetVisibilityChange(idType: ReadPosition.self, threshold: 0.3) { ids in
            geometry.visible = Set(ids)
            geometry.topVisible = ids.lazy.filter { $0.paragraph != Int.max }.min()
            recordPosition()
        }
        .task(id: model.anchorToken) {
            restoring = true
            let target = model.position.paragraph <= 0
                ? ReadPosition(chapter: model.position.chapter, paragraph: -1)
                : model.position
            await Task.yield()
            await settle(to: target)
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            restoring = false
            if geometry.metrics?.atBottom == true && geometry.visible.contains(ReadPosition(chapter: model.catalog.count - 1, paragraph: Int.max)) {
                model.updateScrollPosition(model.position, atBottom: true)
            }
        }
        .onTapGesture(coordinateSpace: .local) { location in
            if autoActive { onTapCenter() } else { handleTap(location) }
        }
        .onChange(of: model.speaking) { _, speaking in
            // 朗读段落不在屏幕上时滚过去
            guard let speaking, !geometry.visible.contains(speaking) else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                scrollPosition.scrollTo(id: speaking, anchor: UnitPoint(x: 0.5, y: 0.25))
            }
        }
        .task(id: autoScrollSpeed) {
            guard let speed = autoScrollSpeed else { return }
            var last = Date()
            var pending: CGFloat = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                let now = Date()
                let dt = now.timeIntervalSince(last)
                last = now
                guard let scrollView = geometry.scrollView, !restoring,
                      !scrollView.isTracking, !scrollView.isDecelerating else { pending = 0; continue }
                // 按像素累积，慢速时每帧位移不足一个像素也不会被舍掉
                let scale = scrollView.traitCollection.displayScale
                pending += speed * dt
                let step = (pending * scale).rounded(.down) / scale
                guard step > 0 else { continue }
                pending -= step
                let maxY = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
                let y = min(scrollView.contentOffset.y + step, maxY)
                if y > scrollView.contentOffset.y {
                    scrollView.contentOffset.y = y
                }
            }
        }
        #if DEBUG || DEBUGHOOKS
        .task {
            // 调试：自动触发“加载上一章”，验证插入后位置不跳动
            guard UserDefaults.standard.bool(forKey: "debugPrepend") else { return }
            try? await Task.sleep(for: .seconds(3))
            await prependKeepingPosition()
        }
        .task {
            // 性能测试：自动向下翻屏（会跨章节触发加载）
            guard UserDefaults.standard.bool(forKey: "debugAutoScroll") else { return }
            try? await Task.sleep(for: .seconds(2))
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(600))
                page(by: 1)
            }
            print("[Perf] 阅读器自动翻屏结束")
        }
        #endif
    }

    private func recordPosition() {
        guard !restoring, let first = geometry.topVisible, model.scrollRange.contains(first.chapter) else { return }
        let end = ReadPosition(chapter: model.catalog.count - 1, paragraph: Int.max)
        let lowerBound = model.scrollRange.lowerBound
        model.updateScrollPosition(first, atBottom: geometry.metrics?.atBottom == true && geometry.visible.contains(end))
        // 移除上方旧章节后，按段落重新定位，避免沿用原来的滚动偏移量。
        if model.scrollRange.lowerBound > lowerBound {
            scrollPosition.scrollTo(id: first, anchor: .top)
        }
    }

    /// 在顶部插入上一章后，把原先位于顶部的段落重新对齐，避免阅读位置跳动
    private func prependKeepingPosition() async {
        let token = model.anchorToken
        let keep = geometry.topVisible
        restoring = true
        await model.prependPrevious()
        guard token == model.anchorToken else { return }
        if let keep { await settle(to: keep) }
        #if DEBUG || DEBUGHOOKS
        NSLog("[Reader] 插入上一章：之前顶部 %@，之后顶部 %@", String(describing: keep), String(describing: geometry.topVisible))
        #endif
        restoring = false
    }

    /// 把指定行对齐到顶部。懒加载列表中目标之前的行尚未排版时只能按估算高度跳转，会落在目标附近，
    /// 因此反复跳转直到目标确实位于顶部（调用方负责在此期间暂停记录进度）
    private func settle(to target: ReadPosition) async {
        let token = model.anchorToken
        for attempt in 0..<8 {
            guard !Task.isCancelled, token == model.anchorToken else { return }
            scrollPosition.scrollTo(id: target, anchor: .top)
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 150 : 100))
            #if DEBUG || DEBUGHOOKS
            NSLog("[Reader] 第 %d 次对齐后顶部 %@，目标 %@", attempt,
                  String(describing: geometry.topVisible), String(describing: target))
            #endif
            if geometry.topVisible == target { return }
        }
    }

    @ViewBuilder
    private func footer(_ index: Int) -> some View {
        let next = index + 1
        VStack(spacing: 12) {
            Divider().overlay(theme.secondary.opacity(0.4))
            if next >= model.catalog.count {
                Text("已经是最后一章了").font(.footnote).foregroundStyle(theme.secondary)
            } else if let error = model.failures[next], !model.loading.contains(next) {
                Text(error).font(.footnote).foregroundStyle(theme.secondary).multilineTextAlignment(.center)
                Button("重新加载下一章") { Task { await model.appendNext() } }
                    .buttonStyle(.glass)
                    .task(id: next) {
                        // 断网导致的失败：网络恢复后自动重试
                        guard !NetworkMonitor.shared.isOnline else { return }
                        await NetworkMonitor.shared.waitUntilOnline()
                        guard !Task.isCancelled, model.scrollRange.upperBound == index else { return }
                        await model.appendNext()
                    }
            } else {
                ProgressView()
                    .tint(theme.secondary)
                    .task(id: next) { await model.appendNext() }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private func plain(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func handleTap(_ location: CGPoint) {
        guard settings.tapToPage, let height = geometry.metrics?.height else { onTapCenter(); return }
        if location.y < height * 0.3 {
            page(by: -1)
        } else if location.y > height * 0.7 {
            page(by: 1)
        } else {
            onTapCenter()
        }
    }

    /// 段与段的间隔。TextKit 分页时段末也带行距，这里加上行距，使两种模式观感一致
    private var paragraphGap: CGFloat {
        settings.lineSpacing + settings.fontSize * settings.paragraphSpacing
    }

    /// 翻一屏（保留两行重叠，避免漏读）
    private func page(by direction: CGFloat) {
        guard let scrollView = geometry.scrollView else { return }
        let step = scrollView.bounds.height - scrollView.adjustedContentInset.top - scrollView.adjustedContentInset.bottom
            - settings.fontSize * 2.5 - settings.lineSpacing * 2
        let minY = -scrollView.adjustedContentInset.top
        let maxY = max(scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom, minY)
        let y = min(max(scrollView.contentOffset.y + step * direction, minY), maxY)
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: true)
    }
}
