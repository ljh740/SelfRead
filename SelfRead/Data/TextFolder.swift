import Foundation

/// 逐字折叠为“简体 + 小写”，用于不分简繁的匹配。
/// 折叠前后 UTF-16 长度不变，匹配到的位置可以直接用在原文上。
enum TextFolder {
    private static let table: [UInt16] = {
        var table = (0...0xFFFF).map { UInt16($0) }
        for code in 0x41...0x5A { table[code] = UInt16(code + 32) }
        // 逐字换行隔开后一次转换，避免相邻的字被当成词组处理
        let codes = Array(0x3400...0x4DBF) + Array(0x4E00...0x9FFF)
        let source = codes.compactMap { Unicode.Scalar($0).map { String(Character($0)) } }.joined(separator: "\n")
        let folded = ChineseConverter.toSimplified(source).split(separator: "\n", omittingEmptySubsequences: false)
        guard folded.count == codes.count else { return table }
        for (code, text) in zip(codes, folded) where text.utf16.count == 1 { table[code] = text.utf16.first! }
        return table
    }()

    static func fold(_ text: String) -> [UInt16] {
        text.utf16.map { table[Int($0)] }
    }

    /// 全部匹配位置（互不重叠）
    static func ranges(of needle: [UInt16], in text: [UInt16]) -> [Range<Int>] {
        guard !needle.isEmpty, text.count >= needle.count else { return [] }
        var result: [Range<Int>] = []
        var i = 0
        let last = text.count - needle.count
        while i <= last {
            if text[i] == needle[0], text[i..<(i + needle.count)].elementsEqual(needle) {
                result.append(i..<(i + needle.count))
                i += needle.count
            } else {
                i += 1
            }
        }
        return result
    }
}
