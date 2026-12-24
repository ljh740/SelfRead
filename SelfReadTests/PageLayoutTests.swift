import XCTest
@testable import SelfRead

/// 分页模式的“页 ↔ 段落”映射必须可往返，否则每次恢复进度都会前移
final class PageLayoutTests: XCTestCase {
    /// 6 页：段 2 从第 1 页跨到第 2 页；段 4 从第 3 页开始并占满第 4 页（退化情况）
    private let layout = PageLayout(
        text: NSAttributedString(string: String(repeating: "字", count: 600)),
        pages: [
            NSRange(location: 0, length: 100), NSRange(location: 100, length: 100),
            NSRange(location: 200, length: 100), NSRange(location: 300, length: 100),
            NSRange(location: 400, length: 100), NSRange(location: 500, length: 100),
        ],
        paragraphStarts: [10, 60, 150, 230, 330, 520]
    )

    func testPageRoundTripAndRepeatedRestore() {
        for start in layout.pages.indices {
            // 第 4 页没有段落起点，首次恢复会回到第 3 页，此后不应继续前移。
            let expected = start == 4 ? 3 : start
            var page = start
            for attempt in 1...5 {
                page = layout.page(forParagraph: layout.paragraph(forPage: page))
                XCTAssertEqual(page, expected, "从第 \(start) 页第 \(attempt) 次恢复时位置错误")
            }
        }
    }
}
