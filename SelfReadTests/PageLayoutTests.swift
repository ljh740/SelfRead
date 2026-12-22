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

    func testRoundTripIsStable() {
        for page in layout.pages.indices {
            let paragraph = layout.paragraph(forPage: page)
            let restored = layout.page(forParagraph: paragraph)
            // 第 4 页整页都在段 4 内，无法精确往返，退回到段 4 起点所在的第 3 页（只退一次，不会持续漂移）
            if page == 4 { XCTAssertEqual(restored, 3); continue }
            XCTAssertEqual(restored, page, "第 \(page) 页保存为段 \(paragraph) 后应恢复到同一页")
        }
    }

    func testRepeatedRestoreDoesNotDrift() {
        for start in layout.pages.indices {
            var page = start
            for _ in 0..<5 { page = layout.page(forParagraph: layout.paragraph(forPage: page)) }
            XCTAssertEqual(page, start == 4 ? 3 : start, "从第 \(start) 页反复恢复 5 次后不应持续前移")
        }
    }
}
