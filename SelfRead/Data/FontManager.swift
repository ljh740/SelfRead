import CoreText
import Observation
import UIKit

/// 阅读字体。除苹方外均为 Apple 提供的可下载系统字体，首次使用时按需下载。
enum ReaderFont: String, CaseIterable, Identifiable {
    case system, songti, kaiti, yuanti, hannotate, hanzipen, libian

    var id: String { rawValue }

    var name: String {
        switch self {
        case .system: "苹方"
        case .songti: "宋体"
        case .kaiti: "楷体"
        case .yuanti: "圆体"
        case .hannotate: "手札体"
        case .hanzipen: "翩翩体"
        case .libian: "隶变"
        }
    }

    var postScriptName: String? {
        switch self {
        case .system: nil
        case .songti: "STSongti-SC-Regular"
        case .kaiti: "STKaitiSC-Regular"
        case .yuanti: "STYuanti-SC-Regular"
        case .hannotate: "HannotateSC-W5"
        case .hanzipen: "HanziPenSC-W3"
        case .libian: "STLibianSC-Regular"
        }
    }

    /// 正文字体；字体尚未就绪时回退到系统字体
    func uiFont(size: CGFloat, bold: Bool = false) -> UIFont {
        if let ps = postScriptName, let font = UIFont(name: ps, size: size) {
            return font
        }
        return .systemFont(ofSize: size, weight: bold ? .bold : .regular)
    }
}

@MainActor
@Observable
final class FontManager {
    static let shared = FontManager()

    enum State: Equatable {
        case ready
        case notDownloaded
        case downloading(Double)
        case failed
    }

    private(set) var states: [ReaderFont: State] = [:]
    /// 每次有字体就绪时递增，供排版缓存失效使用
    private(set) var version = 0

    private init() {
        for font in ReaderFont.allCases { states[font] = Self.isInstalled(font) ? .ready : .notDownloaded }
    }

    func state(_ font: ReaderFont) -> State { states[font] ?? .notDownloaded }

    private static func isInstalled(_ font: ReaderFont) -> Bool {
        guard let ps = font.postScriptName else { return true }
        return UIFont(name: ps, size: 12) != nil
    }

    /// 下载（或在本进程注册已下载的）字体，完成后回调
    func prepare(_ font: ReaderFont, completion: (@MainActor (Bool) -> Void)? = nil) {
        if Self.isInstalled(font) {
            states[font] = .ready
            completion?(true)
            return
        }
        if case .downloading = state(font) { return }
        guard let ps = font.postScriptName else { return }
        states[font] = .downloading(0)

        let descriptor = CTFontDescriptorCreateWithNameAndSize(ps as CFString, 0)
        CTFontDescriptorMatchFontDescriptorsWithProgressHandler([descriptor] as CFArray, nil) { stage, parameter in
            let info = parameter as NSDictionary
            let progress = (info[kCTFontDescriptorMatchingPercentage] as? Double) ?? 0
            Task { @MainActor in
                let manager = FontManager.shared
                switch stage {
                case .downloading:
                    manager.states[font] = .downloading(progress / 100)
                case .didFinish:
                    let ok = Self.isInstalled(font)
                    manager.states[font] = ok ? .ready : .failed
                    if ok { manager.version += 1 }
                    completion?(ok)
                case .didFailWithError:
                    manager.states[font] = .failed
                    completion?(false)
                default:
                    break
                }
            }
            return true
        }
    }
}
