import SwiftUI

struct ReaderView: View {
    let route: ReaderRoute

    @Environment(AppModel.self) private var app
    @Environment(ReaderSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.scenePhase) private var scenePhase

    @State private var model: ReaderModel?
    @State private var showMenu = false
    @State private var showCatalog = false
    @State private var showStyle = false
    @State private var showSources = false
    @State private var blocking: BlockRule?
    @State private var sliderValue: Double = 0
    @State private var isSliding = false
    /// 进入阅读器时的系统亮度，离开时恢复
    @State private var systemBrightness: Double?
    @State private var autoState: AutoState = .off
    @State private var speech: SpeechController?

    enum AutoState { case off, running, paused }

    private var theme: ReaderTheme { settings.effectiveTheme(systemScheme) }

    var body: some View {
        ZStack {
            theme.background.ignoresSafeArea()
            if let model {
                content(model)
            }
            if autoState == .paused && !showMenu {
                VStack { Spacer(); autoPausedBar }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let speech, speech.isActive, !showMenu {
                VStack { Spacer(); speechBar(speech) }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if showMenu, let model {
                menuOverlay(model)
                    .transition(.opacity)
            }
        }
        .statusBarHidden(!showMenu)
        .persistentSystemOverlays(showMenu ? .automatic : .hidden)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .animation(.easeInOut(duration: 0.2), value: showMenu)
        .animation(.easeInOut(duration: 0.2), value: autoState)
        .sheet(isPresented: $showCatalog) {
            if let model { catalogSheet(model) }
        }
        .sheet(item: $blocking) { rule in
            BlockRuleEditor(rule: rule, paragraphs: model.flatMap { $0.display[$0.position.chapter]?.paragraphs } ?? [])
        }
        .sheet(isPresented: $showSources) {
            if let model {
                SourceSheet(book: model.book) { try await changeSource(to: $0) }
                    .presentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: $showStyle) {
            // 不开启背景交互：点击面板外区域即收起
            ReaderStyleSheet()
                .presentationDetents([.height(480), .large])
        }
        .task {
            FontManager.shared.prepare(settings.readerFont)
            let model = ReaderModel(book: route.book, api: app.api, library: library, simplified: settings.useSimplified,
                                    blockRules: settings.blockRules)
            self.model = model
            await model.start(chapterIndex: route.chapterIndex, paragraph: route.paragraph)
            guard !Task.isCancelled else { return }
            #if DEBUG || DEBUGHOOKS
            let defaults = UserDefaults.standard
            if let id = defaults.string(forKey: "debugSwitchSource"), let source = app.sources.source(id: id) {
                do {
                    if let hit = try await app.finder.find(model.book, in: source) {
                        try await changeSource(to: hit.meta)
                    } else {
                        NSLog("[Source] %@ 没有这本书", id)
                    }
                } catch { NSLog("[Source] 换源失败：%@", error.localizedDescription) }
            }
            if defaults.bool(forKey: "debugShowSources") { showSources = true }
            if defaults.string(forKey: "debugContentSearch") != nil { showCatalog = true }
            if let text = defaults.string(forKey: "debugApplyBlock") {
                try? await Task.sleep(for: .seconds(4))
                model.setBlockRules([BlockRule(text: text, wholeParagraph: true)])
            }
            if let text = defaults.string(forKey: "debugBlock") { blocking = BlockRule(text: text, wholeParagraph: false) }
            if defaults.bool(forKey: "debugAuto") { autoState = .running }
            if defaults.bool(forKey: "debugShowStyle") { showStyle = true }
            if defaults.bool(forKey: "debugSpeech") {
                let controller = SpeechController(model: model, settings: settings)
                speech = controller
                controller.start()
            }
            if let raw = defaults.string(forKey: "debugDownload"), let scope = DownloadManager.Scope(rawValue: raw) {
                try? await app.downloads.enqueue(model.book, scope: scope)
                NSLog("[Download] 已加入：%@ %@", model.book.title, raw)
            }
            #endif
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = settings.keepScreenOn
            applyReaderBrightness()
        }
        .onDisappear {
            speech?.stop()
            UIApplication.shared.isIdleTimerDisabled = false
            restoreSystemBrightness()
            model?.close()
            library.saveNow()
            app.stats.endSession()
        }
        .onChange(of: settings.useSimplified) { _, value in model?.setSimplified(value) }
        .onChange(of: settings.blockRules) { _, rules in model?.setBlockRules(rules) }
        .onChange(of: model?.position) { _, position in
            guard let model, let position else { return }
            app.stats.recordActivity(book: model.book, chapter: position.chapter)
        }
        .task(id: scenePhase) {
            // 阅读统计心跳：仅前台计时
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if let model, !Task.isCancelled { app.stats.tick(book: model.book, seconds: 5) }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // 退到后台时立即写入进度（之后可能被系统直接结束，防抖中的进度会丢失）
            if phase != .active {
                model?.commitProgress()
                library.saveNow()
                restoreSystemBrightness()
            } else {
                applyReaderBrightness()
            }
        }
    }

    // MARK: 正文

    @ViewBuilder
    private func content(_ model: ReaderModel) -> some View {
        switch model.phase {
        case .loading:
            VStack(spacing: 12) {
                ProgressView().tint(theme.secondary)
                Text(settings.display(route.book.title)).font(.footnote).foregroundStyle(theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { showMenu.toggle() }
        case .failed(let message):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(theme.secondary)
                Text(message).foregroundStyle(theme.foreground).multilineTextAlignment(.center)
                HStack {
                    Button("返回") { dismiss() }.buttonStyle(.glass)
                    Button("换源") { showSources = true }.buttonStyle(.glass)
                    Button("重试") {
                        Task {
                            if model.catalog.isEmpty {
                                await model.start(chapterIndex: route.chapterIndex, paragraph: route.paragraph)
                            } else {
                                await model.retry()
                            }
                        }
                    }
                    .buttonStyle(.glassProminent)
                }
            }
            .padding(32)
        case .ready:
            switch settings.pageMode {
            case .scroll:
                ScrollReader(model: model, theme: theme, onTapCenter: handleTap,
                             autoScrollSpeed: autoState == .running ? settings.autoScrollPointsPerSecond : nil,
                             autoActive: autoState != .off,
                             onBlock: { blocking = BlockRule(text: $0, wholeParagraph: false) })
                    .id(model.book.id)
            case .slide, .curl:
                PagedReader(model: model, style: pageStyle(model), anchorToken: model.anchorToken,
                            autoTurnInterval: autoState == .running ? settings.autoTurnInterval : nil,
                            autoActive: autoState != .off, speaking: model.speaking, onTapCenter: handleTap)
                    .id("\(settings.pageMode.rawValue)-\(model.book.id)")
                    .ignoresSafeArea()
            }
        }
    }

    private func pageStyle(_ model: ReaderModel) -> PageStyle {
        PageStyle(fontSize: settings.fontSize, lineSpacing: settings.lineSpacing,
                  paragraphSpacing: settings.paragraphSpacing, font: settings.readerFont,
                  fontVersion: FontManager.shared.version, textRevision: model.displayRevision, simplified: settings.useSimplified,
                  theme: theme, mode: settings.pageMode)
    }

    /// 换到另一个来源并从对应位置继续；失败时保持原样
    private func changeSource(to book: BookMeta) async throws {
        guard let old = model else { return }
        let resumeSpeech = speech?.isActive == true && speech?.isPaused == false
        let resumeAuto = autoState == .running
        if resumeSpeech { speech?.pause() }
        if resumeAuto { autoState = .paused }
        old.commitProgress()
        do {
            try await app.switchSource(from: old.book, to: book)
        } catch {
            if app.readerRoute?.id == route.id, old === model {
                if resumeSpeech { speech?.resume() }
                if resumeAuto { autoState = .running }
            }
            throw error
        }
        speech?.stop()
        speech = nil
        autoState = .off
        old.retire()
        let next = ReaderModel(book: book, api: app.api, library: library, simplified: settings.useSimplified,
                               blockRules: settings.blockRules)
        model = next
        showMenu = false
        // 换源已生效，面板收起不应再中止新阅读器的加载。退出阅读器时由 close 停用。
        await Task { await next.start(chapterIndex: nil) }.value
    }

    private func toggleMenu() {
        showMenu.toggle()
    }

    /// 自动阅读时点击屏幕用于暂停 / 继续，否则呼出菜单
    private func handleTap() {
        switch autoState {
        case .off: toggleMenu()
        case .running: autoState = .paused
        case .paused: autoState = .running
        }
    }

    // MARK: 听书播放条

    private func speechBar(_ speech: SpeechController) -> some View {
        HStack(spacing: 14) {
            Button {
                speech.isPaused ? speech.resume() : speech.pause()
            } label: {
                Image(systemName: speech.isPaused ? "play.fill" : "pause.fill").font(.title3)
            }
            .accessibilityLabel(speech.isPaused ? "继续朗读" : "暂停朗读")

            VStack(alignment: .leading, spacing: 2) {
                Text("听书中").font(.caption2).foregroundStyle(.secondary)
                Text(model?.currentTitle ?? "").font(.footnote).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Menu {
                Picker("语速", selection: Binding(get: { settings.ttsRate }, set: {
                    settings.ttsRate = $0
                    speech.restartCurrentParagraph()
                })) {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { Text(String(format: "%.2gx", $0)).tag($0) }
                }
            } label: {
                Text(String(format: "%.2gx", settings.ttsRate)).font(.footnote.weight(.semibold)).monospacedDigit()
            }

            Menu {
                Button("关闭定时") { speech.setSleepTimer(.off) }
                Button("读完本章") { speech.setSleepTimer(.endOfChapter) }
                ForEach([15, 30, 60], id: \.self) { minutes in
                    Button("\(minutes) 分钟后") { speech.setSleepTimer(.at(.now.addingTimeInterval(Double(minutes) * 60))) }
                }
            } label: {
                Image(systemName: speech.sleepTimer == .off ? "moon.zzz" : "moon.zzz.fill")
            }
            .accessibilityLabel("定时关闭")

            Menu {
                Picker("音色", selection: Binding(get: { settings.ttsVoice ?? "" }, set: {
                    settings.ttsVoice = $0.isEmpty ? nil : $0
                    speech.restartCurrentParagraph()
                })) {
                    Text("默认").tag("")
                    ForEach(SpeechController.chineseVoices, id: \.identifier) { voice in
                        Text("\(voice.name)（\(SpeechController.languageName(voice.language))）").tag(voice.identifier)
                    }
                }
            } label: {
                Image(systemName: "person.wave.2")
            }
            .accessibilityLabel("音色")

            Button {
                speech.stop()
            } label: {
                Image(systemName: "xmark")
            }
            .accessibilityLabel("停止听书")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding(.horizontal, 12)
        .padding(.bottom, 20)
    }

    /// 自动阅读暂停时的浮条
    private var autoPausedBar: some View {
        HStack(spacing: 16) {
            Label("自动阅读已暂停", systemImage: "pause.fill").font(.subheadline)
            Button("继续") { autoState = .running }
            Button("菜单") { showMenu = true }
            Button("退出", role: .destructive) { autoState = .off }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding(.bottom, 24)
    }

    /// 自动阅读速度调节（菜单中显示）
    @ViewBuilder
    private var autoSpeedRow: some View {
        if settings.pageMode == .scroll {
            Stepper(value: Binding(get: { settings.autoScrollLevel }, set: { settings.autoScrollLevel = $0 }), in: 1...10) {
                Label("滚动速度 \(settings.autoScrollLevel) 档", systemImage: "gauge.with.dots.needle.33percent")
            }
        } else {
            Stepper(value: Binding(get: { settings.autoTurnInterval }, set: { settings.autoTurnInterval = $0 }), in: 5...60, step: 5) {
                Label("每 \(Int(settings.autoTurnInterval)) 秒翻页", systemImage: "timer")
            }
        }
    }

    // MARK: 菜单

    private func menuOverlay(_ model: ReaderModel) -> some View {
        VStack {
            topBar(model)
            Spacer()
            bottomBar(model)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            // 点击菜单以外的区域收起菜单
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .onTapGesture { showMenu = false }
        }
    }

    private func topBar(_ model: ReaderModel) -> some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("关闭阅读")

                VStack(alignment: .leading, spacing: 2) {
                    Text(settings.display(model.book.title))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(model.currentTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(height: 44)
                .glassEffect(.regular, in: .capsule)

                Button { showSources = true } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("换源")

                let inShelf = library.isInShelf(model.book.id)
                Button {
                    if inShelf {
                        library.removeFromShelf(model.book.id)
                    } else {
                        let latest = model.catalog.last
                        library.addToShelf(model.book, latestChapter: latest?.title, latestChapterId: latest?.id)
                    }
                } label: {
                    Image(systemName: inShelf ? "books.vertical.fill" : "plus")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel(inShelf ? "移出书架" : "加入书架")
            }
        }
    }

    private func bottomBar(_ model: ReaderModel) -> some View {
        let count = max(model.catalog.count, 1)
        return VStack(spacing: 14) {
            if isSliding, model.catalog.indices.contains(Int(sliderValue)) {
                Text(settings.display(model.catalog[Int(sliderValue)].title))
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
            }
            HStack(spacing: 12) {
                Button("上一章") { Task { await model.openChapter(model.position.chapter - 1) } }
                    .disabled(!model.hasPrevious)
                Slider(value: $sliderValue, in: 0...Double(max(count - 1, 1)), step: 1) { editing in
                    isSliding = editing
                    if !editing { Task { await model.openChapter(Int(sliderValue)) } }
                }
                .disabled(count < 2)
                Button("下一章") { Task { await model.openChapter(model.position.chapter + 1) } }
                    .disabled(!model.hasNext)
            }
            .font(.subheadline)

            if autoState != .off { autoSpeedRow.font(.subheadline) }
            brightnessRow

            HStack {
                menuButton("目录", icon: "list.bullet") { showCatalog = true }
                menuButton(theme.isDark ? "日间" : "夜间", icon: theme.isDark ? "sun.max" : "moon") { toggleNight() }
                menuButton("排版", icon: "textformat.size") { showStyle = true }
                menuButton(settings.pageMode.name, icon: modeIcon) { cycleMode() }
                menuButton(speech?.isActive == true ? "停止听书" : "听书", icon: "headphones") {
                    if speech?.isActive == true {
                        speech?.stop()
                    } else {
                        autoState = .off
                        let controller = speech ?? SpeechController(model: model, settings: settings)
                        speech = controller
                        controller.start()
                        showMenu = false
                    }
                }
                menuButton(autoState == .off ? "自动" : "停止自动", icon: autoState == .off ? "play.circle" : "stop.circle") {
                    if autoState == .off {
                        // 自动阅读与听书互斥：自动滚动会和朗读跟随抢滚动位置
                        if speech?.isActive == true {
                            speech?.stop()
                        }
                        autoState = .running
                        showMenu = false
                    } else {
                        autoState = .off
                    }
                }
            }
        }
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .onAppear { sliderValue = Double(model.position.chapter) }
        .onChange(of: model.position.chapter) { _, value in
            if !isSliding { sliderValue = Double(value) }
        }
    }

    // MARK: 亮度（只在阅读时生效，离开后恢复系统亮度）

    private var screen: UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
    }

    private var brightnessRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "sun.min")
            Slider(value: Binding(
                get: { settings.readerBrightness ?? Double(screen?.brightness ?? 0.5) },
                set: { value in
                    if systemBrightness == nil { systemBrightness = Double(screen?.brightness ?? 0.5) }
                    settings.readerBrightness = value
                    screen?.brightness = CGFloat(value)
                }
            ), in: 0.02...1)
            Image(systemName: "sun.max")
            Button(settings.readerBrightness == nil ? "系统" : "跟随系统") {
                settings.readerBrightness = nil
                restoreSystemBrightness()
            }
            .font(.caption)
            .disabled(settings.readerBrightness == nil)
        }
        .font(.subheadline)
    }

    private func applyReaderBrightness() {
        guard let value = settings.readerBrightness, let screen else { return }
        if systemBrightness == nil { systemBrightness = Double(screen.brightness) }
        screen.brightness = CGFloat(value)
    }

    private func restoreSystemBrightness() {
        guard let original = systemBrightness else { return }
        screen?.brightness = CGFloat(original)
        systemBrightness = nil
    }

    private var modeIcon: String {
        switch settings.pageMode {
        case .scroll: "arrow.up.and.down.text.horizontal"
        case .slide: "arrow.left.and.right"
        case .curl: "book.pages"
        }
    }

    private func menuButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.title3)
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggleNight() {
        if theme.isDark {
            // 跟随系统导致的夜间：关闭跟随后切回日间主题
            if systemScheme == .dark { settings.followSystemDark = false }
            if settings.theme == .night { settings.theme = .paper }
        } else {
            settings.theme = .night
        }
    }

    private func cycleMode() {
        let all = PageMode.allCases
        let next = all[(all.firstIndex(of: settings.pageMode)! + 1) % all.count]
        settings.pageMode = next
    }

    private func catalogSheet(_ model: ReaderModel) -> some View {
        NavigationStack {
            CatalogList(bookId: model.book.id, chapters: model.catalog, currentIndex: model.position.chapter) { index, paragraph in
                showCatalog = false
                showMenu = false
                Task { await model.open(ReadPosition(chapter: index, paragraph: paragraph)) }
            }
            .navigationTitle("目录（\(model.catalog.count) 章）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    DownloadMenu(book: model.book) {
                        Label("下载", systemImage: "arrow.down.circle")
                    }
                }
            }
        }
        .presentationDetents([.large])
    }
}

/// 排版设置面板
struct ReaderStyleSheet: View {
    @Environment(ReaderSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Button { settings.fontSize = max(14, settings.fontSize - 1) } label: {
                            Image(systemName: "textformat.size.smaller").frame(width: 44, height: 32)
                        }
                        .buttonStyle(.glass)
                        Spacer()
                        Text("字号 \(Int(settings.fontSize))").monospacedDigit()
                        Spacer()
                        Button { settings.fontSize = min(34, settings.fontSize + 1) } label: {
                            Image(systemName: "textformat.size.larger").frame(width: 44, height: 32)
                        }
                        .buttonStyle(.glass)
                    }
                    spacingRow("行距", value: $settings.lineSpacing, range: 0...20, step: 1,
                               label: "\(Int(settings.lineSpacing))")
                    spacingRow("段距", value: $settings.paragraphSpacing, range: 0...1, step: 0.1,
                               label: String(format: "%.1f", settings.paragraphSpacing))
                }

                Section("背景") {
                    HStack(spacing: 14) {
                        ForEach(ReaderTheme.allCases) { theme in
                            Button { settings.theme = theme } label: {
                                Circle()
                                    .fill(theme.background)
                                    .overlay(Text("文").font(.caption).foregroundStyle(theme.foreground))
                                    .overlay {
                                        Circle().strokeBorder(settings.theme == theme ? Color.accentColor : .gray.opacity(0.3),
                                                              lineWidth: settings.theme == theme ? 2.5 : 1)
                                    }
                                    .frame(width: 40, height: 40)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(theme.name)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    Toggle("夜间模式跟随系统", isOn: $settings.followSystemDark)
                }

                Section("翻页") {
                    Picker("翻页方式", selection: $settings.pageMode) {
                        ForEach(PageMode.allCases) { Text($0.name).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if settings.pageMode == .scroll {
                        Toggle("点击屏幕上下方翻屏", isOn: $settings.tapToPage)
                    }
                }

                Section("字体") {
                    FontPicker()
                }

                Section {
                    Toggle("显示简体中文", isOn: $settings.useSimplified)
                    Toggle("阅读时屏幕常亮", isOn: $settings.keepScreenOn)
                    NavigationLink { BlockRulesView() } label: {
                        LabeledContent("屏蔽词", value: settings.blockRules.isEmpty ? "" : "\(settings.blockRules.count) 条")
                    }
                }
            }
            .navigationTitle("排版")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func spacingRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                            step: Double, label: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Slider(value: value, in: range, step: step) { Text(title) }
            Text(label).monospacedDigit().foregroundStyle(.secondary).frame(width: 32, alignment: .trailing)
        }
    }
}

/// 字体选择：未下载的字体点击后自动下载并应用
struct FontPicker: View {
    @Environment(ReaderSettings.self) private var settings
    private let fonts = FontManager.shared

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(ReaderFont.allCases) { font in
                    chip(font)
                }
            }
            .padding(.vertical, 4)
        }
        .scrollClipDisabled()
    }

    private func chip(_ font: ReaderFont) -> some View {
        let state = fonts.state(font)
        let selected = settings.readerFont == font
        return Button {
            if state == .ready {
                settings.readerFont = font
            } else {
                fonts.prepare(font) { ok in
                    if ok { settings.readerFont = font }
                }
            }
        } label: {
            VStack(spacing: 4) {
                Text(font.name)
                    .font(Font(font.uiFont(size: 17)))
                    .foregroundStyle(selected ? Color.accentColor : .primary)
                Group {
                    switch state {
                    case .ready:
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    case .notDownloaded:
                        Image(systemName: "icloud.and.arrow.down")
                    case .downloading(let progress):
                        ProgressView(value: progress).frame(width: 36)
                    case .failed:
                        Image(systemName: "exclamationmark.arrow.circlepath")
                    }
                }
                .font(.caption2)
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .frame(height: 14)
            }
            .frame(width: 72, height: 58)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.5)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(font.name)
    }
}

/// 分页和滚动共用底栏。分页预加载的每一页按自己的章节和页码显示。
struct ReaderFooter: View {
    let model: ReaderModel
    let theme: ReaderTheme
    var page: (chapter: Int, index: Int, count: Int)? = nil

    var body: some View {
        let total = model.catalog.count
        let chapter = page?.chapter ?? model.position.chapter
        let fraction = page.map {
            BookProgress.fraction(chapter: $0.chapter, total: total, offset: $0.index,
                                  count: $0.count, atEnd: $0.index == $0.count - 1)
        } ?? model.scrollFraction
        VStack(spacing: 2) {
            HStack(spacing: 12) {
                Text(model.display[chapter]?.title ?? model.currentTitle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if let page {
                        Text("\(page.index + 1) / \(page.count)")
                    } else {
                        Text("第 \(chapter + 1) / \(total) 章")
                    }
                }
                .monospacedDigit()
                .fixedSize()
            }
            .font(.system(size: 12))
            .frame(height: 18)
            HStack {
                TimelineView(.everyMinute) { context in
                    Text(context.date, style: .time)
                }
                Spacer()
                Text(BookProgress.label(fraction))
            }
            .font(.system(size: 11).monospacedDigit())
            .opacity(0.85)
            .frame(height: 16)
        }
        .lineLimit(1)
        .foregroundStyle(theme.secondary)
    }
}
