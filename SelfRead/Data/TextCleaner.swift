import Foundation

/// 各网站自己的清洗规则
struct CleaningRules: Sendable {
    /// 网站规则版本，改动后加 1
    var revision: Int
    /// 广告特征（正则，简繁都要覆盖），叠加在通用特征之上
    var adPatterns: [String]
    /// 水印域名去掉符号后的样子，用于识别句中的变体域名
    var domainMarks: [String]
}

/// 正文清洗：去除站点插入的广告、水印、干扰符号、求票语与重复标题。通用规则在这里，网站专有规则由数据源提供。
/// 依据真实章节归纳，正文里的“……”“？？？”、颜文字、系统提示【】等必须保留。
struct TextCleaner: Sendable {
    /// 通用规则版本，改动后加 1
    static let baseVersion = 3

    /// 缓存标记。任一规则版本增加后，已缓存的章节会在下次读取时自动重新清洗
    let version: Int
    private let domainMarks: [String]
    /// 带广告特征的整个括号
    private let bracketAd: NSRegularExpression
    /// 带广告特征的单句（不越过句末标点，避免误删同段正文）
    private let sentenceAd: NSRegularExpression

    init(rules: CleaningRules) {
        version = Self.baseVersion + rules.revision
        domainMarks = rules.domainMarks
        let ad = (Self.commonAdPatterns + rules.adPatterns).joined(separator: "|")
        bracketAd = Self.regex(#"[【（(\[][^【】（）()\[\]]*(?:"# + ad + #")[^【】（）()\[\]]*[】）)\]]"#)
        sentenceAd = Self.regex(#"[^。！？「」『』]*(?:"# + ad + #")[^。！？「」『』]*[。！？]?"#)
    }

    private static let trimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{3000}\u{2003}\u{2002}\u{00A0}\u{FEFF}\u{200B}"))

    private static let watermarkWords = ["首發", "首发", "域名", "網站", "网站", "全網", "全网", "最新章節", "最新章节"]

    /// 各网站通用的广告特征（简繁都要覆盖）
    private static let commonAdPatterns = [
        #"[寫写]到[這这][裡裏里]我?希望[讀读]者"#,
        #"[記记]住.{0,6}(本站|[網网]站|首[發发]).{0,6}域名"#,
        #"[觀观]看最[快新]的?章[節节]"#,
        #"最快的?章[節节]更新"#,
        #"^本[書书]由.{0,40}首[發发]"#,
    ]

    /// 变体域名旁常见的推广词
    private static let promo = regex(
        "超[實实]用|超[讚赞]|超便捷|超方便|超[貼贴]心|超[順顺]|超好用|超靠[譜谱]|[體体][驗验]棒|任你|[隨随][時时][享看]|[輕轻][鬆松][讀读]|[書书][庫库]多|解[無无]聊")
    /// 章节首尾的求票语
    private static let begging = regex(
        "求.{0,8}(月票|推[薦荐]票|收藏|打[賞赏]|[訂订][閱阅]|追[讀读])|(月票|推[薦荐]票).{0,6}(支持|拜[託托])")

    func paragraphs(from raw: String, title: String) -> [String] {
        clean(paragraphs: raw.components(separatedBy: .newlines), title: title)
    }

    /// 逐段清洗；对已清洗过的内容再次执行结果不变
    func clean(paragraphs lines: [String], title: String) -> [String] {
        let normalizedTitle = Self.normalize(title)
        var result: [String] = []
        for line in lines.flatMap(Self.splitJoined) {
            guard let cleaned = clean(line: line) else { continue }
            // 正文开头常重复一次章节标题
            if result.count < 2, !normalizedTitle.isEmpty, Self.normalize(cleaned) == normalizedTitle { continue }
            result.append(cleaned)
        }
        // 求票语只在章节首尾、短句、非对话时删除；整章只有这些内容时保留，避免变成空章节
        let kept = result.enumerated().filter { index, text in
            let atEdge = index < 5 || index >= result.count - 5
            return !(atEdge && text.count <= 30 && !text.contains("「") && !text.contains("“") && Self.matches(Self.begging, text))
        }.map(\.element)
        return kept.isEmpty ? result : kept
    }

    /// 句末之后又出现段首缩进，说明两段粘在了一起
    private static let joinedParagraphs = regex(#"(?<=[。！？…”」』～])\s*[\u3000\u2003]{2,}"#)

    private static func splitJoined(_ line: String) -> [String] {
        guard line.contains("\u{3000}") || line.contains("\u{2003}") else { return [line] }
        return joinedParagraphs.stringByReplacingMatches(
            in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "\n"
        ).components(separatedBy: "\n")
    }

    func clean(line: String) -> String? {
        var s = line.trimmingCharacters(in: Self.trimSet)
        if s.isEmpty { return nil }

        // 先删括号广告，避免后面的整行规则连同段正文一起删掉
        s = Self.remove(bracketAd, from: s)

        // 含数学花体字母（𝕥𝕨𝕜𝕒𝕟.𝕔𝕠𝕞 一类）且带推广词的整行删除
        if s.unicodeScalars.contains(where: Self.isMathAlphanumeric) {
            let plain = String(String.UnicodeScalarView(s.unicodeScalars.filter { !Self.isMathAlphanumeric($0) }))
            if s.count <= 80, Self.watermarkWords.contains(where: plain.contains) { return nil }
        }
        // 变体域名 + 推广词的短行整行删除
        if s.count <= 80, s.contains("."), s.contains(where: Self.isOdd), Self.matches(Self.promo, s) { return nil }

        s = Self.remove(sentenceAd, from: s)
        s = removeJunkRuns(s)

        // 行尾干扰串：从第一个干扰符号开始，若尾部不含真正的汉字则整体截掉
        if let idx = s.firstIndex(where: Self.isJunk) {
            let tail = s[idx...]
            if !tail.contains(where: Self.isRealCJK), !Self.isKaomoji(s[...]) {
                s = String(s[..<idx])
            }
        }

        s = s.trimmingCharacters(in: Self.trimSet)
        if s.isEmpty || s.allSatisfy(Self.isStray) { return nil }
        if ["(本章完)", "（本章完）", "本章完", "未完待續", "未完待续"].contains(s) { return nil }
        return s
    }

    // MARK: 干扰串

    /// 删除句末（或行首）之后夹带的干扰串，例如“。♨♜ ６➈𝔰卄Ǘ𝐱.匚Ｏ爪 ♔」”。
    /// 干扰串是一段连续的非正文字符，且至少含一个异常字符；句中的符号（如颜文字、进度条）不处理
    private func removeJunkRuns(_ s: String) -> String {
        guard s.contains(where: Self.isOdd) else { return s }
        var out = ""
        var run = ""
        func flush() {
            guard !run.isEmpty else { return }
            let afterSentence = out.last.map { "。！？…」』”～".contains($0) } ?? true
            let folded = run.decomposedStringWithCompatibilityMapping.lowercased()
                .unicodeScalars.filter { $0.isASCII && $0.properties.isAlphabetic || ("0"..."9").contains($0) }
            let domain = String(String.UnicodeScalarView(folded))
            let isDomain = domainMarks.contains(where: domain.contains)
            if run.contains(where: Self.isOdd), afterSentence || isDomain, !Self.isKaomoji(run[...]) {
                // 丢弃
            } else {
                out += run
            }
            run = ""
        }
        for c in s {
            if Self.isRealCJK(c) || Self.isProsePunctuation(c) {
                flush()
                out.append(c)
            } else {
                run.append(c)
            }
        }
        flush()
        return out
    }

    /// 颜文字：成对的半角括号，且不含域名用的点号
    private static func isKaomoji(_ s: Substring) -> Bool {
        guard let open = s.firstIndex(of: "("), let close = s.lastIndex(of: ")") else { return false }
        return open < close && !s.contains(".")
    }

    /// 单独成段时没有意义的符号（“……”“？？？”不在其中）
    private static func isStray(_ c: Character) -> Bool {
        c.isWhitespace || ".。,，、:：;；'`·|→←↑↓【】（）()".contains(c)
    }

    private static func isProsePunctuation(_ c: Character) -> Bool {
        "。！？，、；：「」『』“”‘’（）【】《》〈〉…—～".contains(c)
    }

    /// 正文中不会正常出现的字符（异国字母、装饰符号、组合记号等）
    private static func isOdd(_ c: Character) -> Bool {
        if isJunk(c) { return true }
        return c.unicodeScalars.contains { u in
            switch u.value {
            case 0x0009...0x024F, 0x0391...0x03C9: return false    // 拉丁字母、拼音、希腊字母
            case 0x2000...0x206F, 0x2100...0x22FF: return u.value == 0x2219  // 常用标点、罗马数字、箭头、数学符号
            case 0x2460...0x2473: return false                     // ①–⑳
            case 0x3000...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF: return false
            case 0x20000...0x323AF: return false                   // 扩展区汉字
            default: return true
            }
        }
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // 模式均为常量，由单元测试覆盖
        try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }

    private static func matches(_ regex: NSRegularExpression, _ s: String) -> Bool {
        regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    private static func remove(_ regex: NSRegularExpression, from s: String) -> String {
        regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
    }

    private static func normalize(_ s: String) -> String {
        s.filter { !$0.isWhitespace }
    }

    private static func isMathAlphanumeric(_ u: Unicode.Scalar) -> Bool {
        (0x1D400...0x1D7FF).contains(u.value)
    }

    static func isJunk(_ c: Character) -> Bool {
        guard let u = c.unicodeScalars.first else { return false }
        switch u.value {
        case 0x00A4, 0x00AF, 0x00B4, 0x00B8, 0x2022: return true   // ¤ ¯ ´ ¸ •
        case 0x1D00...0x1D7F: return true                          // 小型大写字母 ᴄᴏᴍ
        case 0x2474...0x24FF: return true                          // 圈号字母 ⓢⓧ（①–⑳ 正文会用，保留）
        case 0x2600...0x27BF: return true                          // 杂项符号、丁巴特 ♔✌➅
        case 0x1D400...0x1D7FF: return true                        // 数学字母数字
        case 0x1F000...0x1FAFF: return true                        // Emoji
        default: return false
        }
    }

    /// 汉字，但不含常被拿来拼域名的形近字（如 卄=H、匚=C、爪=M）
    private static func isRealCJK(_ c: Character) -> Bool {
        guard let u = c.unicodeScalars.first, !"匚卄爪丂卩乇尺".contains(c) else { return false }
        return (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value)
            || (0x20000...0x323AF).contains(u.value)
    }
}

/// 简繁转换（带缓存）。
enum ChineseConverter {
    private static let cache = NSCache<NSString, NSString>()

    static func toSimplified(_ s: String) -> String {
        if s.isEmpty { return s }
        let key = s as NSString
        if let hit = cache.object(forKey: key) { return hit as String }
        let out = s.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? s
        cache.setObject(out as NSString, forKey: key, cost: s.utf16.count)
        return out
    }

    static func toTraditional(_ s: String) -> String {
        s.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? s
    }
}
