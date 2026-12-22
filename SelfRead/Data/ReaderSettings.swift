import Observation
import SwiftUI

enum ReaderTheme: String, CaseIterable, Identifiable {
    case paper, white, green, gray, night
    var id: String { rawValue }

    var name: String {
        switch self {
        case .paper: "羊皮纸"
        case .white: "纯白"
        case .green: "护眼"
        case .gray: "浅灰"
        case .night: "夜间"
        }
    }

    var background: Color {
        switch self {
        case .paper: Color(red: 0.96, green: 0.93, blue: 0.85)
        case .white: Color(white: 0.99)
        case .green: Color(red: 0.80, green: 0.91, blue: 0.81)
        case .gray: Color(white: 0.90)
        case .night: Color(white: 0.07)
        }
    }

    var foreground: Color {
        switch self {
        case .paper: Color(red: 0.23, green: 0.20, blue: 0.15)
        case .white: Color(white: 0.13)
        case .green: Color(red: 0.13, green: 0.22, blue: 0.14)
        case .gray: Color(white: 0.15)
        case .night: Color(white: 0.58)
        }
    }

    var secondary: Color { foreground.opacity(0.55) }
    var isDark: Bool { self == .night }
}

enum PageMode: String, CaseIterable, Identifiable {
    case scroll, slide, curl
    var id: String { rawValue }
    var name: String {
        switch self {
        case .scroll: "上下滚动"
        case .slide: "左右平移"
        case .curl: "仿真翻页"
        }
    }
}

/// 阅读与显示偏好，持久化到 UserDefaults。
@MainActor
@Observable
final class ReaderSettings {
    @ObservationIgnored private let defaults: UserDefaults

    var fontSize: Double { didSet { defaults.set(fontSize, forKey: "fontSize") } }
    var lineSpacing: Double { didSet { defaults.set(lineSpacing, forKey: "lineSpacing") } }
    /// 段距，单位为字号的倍数（0–1），在行距之外额外增加
    var paragraphSpacing: Double { didSet { defaults.set(paragraphSpacing, forKey: "paragraphSpacing") } }
    var theme: ReaderTheme { didSet { defaults.set(theme.rawValue, forKey: "theme") } }
    var useSimplified: Bool { didSet { defaults.set(useSimplified, forKey: "useSimplified") } }
    var tapToPage: Bool { didSet { defaults.set(tapToPage, forKey: "tapToPage") } }
    var keepScreenOn: Bool { didSet { defaults.set(keepScreenOn, forKey: "keepScreenOn") } }
    var readerFont: ReaderFont { didSet { defaults.set(readerFont.rawValue, forKey: "readerFont") } }
    var pageMode: PageMode { didSet { defaults.set(pageMode.rawValue, forKey: "pageMode") } }
    var followSystemDark: Bool { didSet { defaults.set(followSystemDark, forKey: "followSystemDark") } }
    /// 自动滚动速度档位（1–10）与自动翻页间隔（秒）
    var autoScrollLevel: Int { didSet { defaults.set(autoScrollLevel, forKey: "autoScrollLevel") } }
    var autoTurnInterval: Double { didSet { defaults.set(autoTurnInterval, forKey: "autoTurnInterval") } }
    /// 听书语速倍率（0.5–2.0）与音色标识（nil 为默认中文音色）
    var ttsRate: Double { didSet { defaults.set(ttsRate, forKey: "ttsRate") } }
    var ttsVoice: String? { didSet { defaults.set(ttsVoice, forKey: "ttsVoice") } }
    /// 阅读亮度（0–1）；nil 表示跟随系统
    var readerBrightness: Double? { didSet { defaults.set(readerBrightness ?? -1, forKey: "readerBrightness") } }

    /// 屏蔽词
    var blockRules: [BlockRule] {
        didSet { defaults.set(try? JSONEncoder().encode(blockRules), forKey: "blockRules") }
    }

    /// 新增或更新；内容相同的旧规则会被替换
    func saveBlockRule(_ rule: BlockRule) {
        var rules = blockRules
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[index] = rule
        } else {
            rules.removeAll { $0.text == rule.text }
            rules.insert(rule, at: 0)
        }
        blockRules = rules
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            "fontSize": 20.0, "lineSpacing": 6.0, "paragraphSpacing": 0.4, "theme": ReaderTheme.paper.rawValue,
            "useSimplified": true, "tapToPage": true, "keepScreenOn": true,
            "pageMode": PageMode.scroll.rawValue, "followSystemDark": true, "readerBrightness": -1.0, "autoScrollLevel": 4, "autoTurnInterval": 15.0, "ttsRate": 1.0,
        ])
        fontSize = defaults.double(forKey: "fontSize")
        lineSpacing = defaults.double(forKey: "lineSpacing")
        paragraphSpacing = defaults.double(forKey: "paragraphSpacing")
        theme = ReaderTheme(rawValue: defaults.string(forKey: "theme") ?? "") ?? .paper
        useSimplified = defaults.bool(forKey: "useSimplified")
        tapToPage = defaults.bool(forKey: "tapToPage")
        keepScreenOn = defaults.bool(forKey: "keepScreenOn")
        // 旧版“衬线字体”开关迁移为宋体
        if let raw = defaults.string(forKey: "readerFont"), let font = ReaderFont(rawValue: raw) {
            readerFont = font
        } else {
            readerFont = defaults.bool(forKey: "serifFont") ? .songti : .system
        }
        pageMode = PageMode(rawValue: defaults.string(forKey: "pageMode") ?? "") ?? .scroll
        followSystemDark = defaults.bool(forKey: "followSystemDark")
        ttsRate = defaults.double(forKey: "ttsRate")
        ttsVoice = defaults.string(forKey: "ttsVoice")
        autoScrollLevel = defaults.integer(forKey: "autoScrollLevel")
        autoTurnInterval = defaults.double(forKey: "autoTurnInterval")
        blockRules = defaults.data(forKey: "blockRules").flatMap { try? JSONDecoder().decode([BlockRule].self, from: $0) } ?? []
        let brightness = defaults.double(forKey: "readerBrightness")
        readerBrightness = brightness >= 0 ? brightness : nil
    }

    /// 自动滚动速度（点 / 秒）
    var autoScrollPointsPerSecond: Double { Double(8 + autoScrollLevel * 8) }

    /// 实际生效的主题：开启“跟随系统”时，系统深色模式下使用夜间主题
    func effectiveTheme(_ scheme: ColorScheme) -> ReaderTheme {
        followSystemDark && scheme == .dark ? .night : theme
    }

    /// 按设置把站点的繁体文本转换为简体
    func display(_ text: String) -> String {
        useSimplified ? ChineseConverter.toSimplified(text) : text
    }

    var bodyFont: Font {
        // 读取 version 建立依赖：字体下载完成后视图自动刷新
        _ = FontManager.shared.version
        return Font(readerFont.uiFont(size: fontSize))
    }

    var titleFont: Font {
        _ = FontManager.shared.version
        return Font(readerFont.uiFont(size: fontSize * 1.3, bold: true))
    }
}
