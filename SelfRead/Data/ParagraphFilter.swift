import Foundation

/// 用户添加的屏蔽内容
struct BlockRule: Codable, Hashable, Identifiable {
    var id = UUID()
    var text: String
    /// true：删掉含有这些字的整段；false：只删掉这些字
    var wholeParagraph: Bool

    /// 太短的词会误删大量正文
    static let minimumLength = 2

    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 按屏蔽词处理正文，只影响显示，不改缓存。
/// 被屏蔽的段落变成空字符串而不是移除：阅读进度记录的是段落序号，移除会让进度错位。
struct ParagraphFilter: Equatable, Sendable {
    private struct Needle: Equatable, Sendable {
        var text: [UInt16]
        var whole: Bool
    }

    private let needles: [Needle]

    init(rules: [BlockRule]) {
        needles = rules.compactMap {
            let text = BlockRule.normalized($0.text)
            return text.count >= BlockRule.minimumLength ? Needle(text: TextFolder.fold(text), whole: $0.wholeParagraph) : nil
        }
    }

    var isEmpty: Bool { needles.isEmpty }

    func matches(_ paragraph: String) -> Bool {
        let folded = TextFolder.fold(paragraph)
        return needles.contains { !TextFolder.ranges(of: $0.text, in: folded).isEmpty }
    }

    func apply(_ paragraph: String) -> String {
        guard !needles.isEmpty else { return paragraph }
        let folded = TextFolder.fold(paragraph)
        var removed = IndexSet()
        for needle in needles {
            let ranges = TextFolder.ranges(of: needle.text, in: folded)
            if ranges.isEmpty { continue }
            if needle.whole { return "" }
            ranges.forEach { removed.insert(integersIn: $0) }
        }
        guard !removed.isEmpty else { return paragraph }
        let kept = paragraph.utf16.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
        let text = String(decoding: kept, as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // 只剩标点时整段隐藏
        return text.contains { $0.isLetter || $0.isNumber } ? text : ""
    }
}
