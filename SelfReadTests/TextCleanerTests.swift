import XCTest
@testable import SelfRead

final class TextCleanerTests: XCTestCase {
    func testRemovesWatermarkLines() {
        XCTAssertNil(TwkanSource.cleaner.clean(line: "本書由𝕥𝕨𝕜𝕒𝕟.𝕔𝕠𝕞全網首發"))
        XCTAssertNil(TwkanSource.cleaner.clean(line: "記住首發網站域名𝕥𝕨𝕜𝕒𝕟.𝕔𝕠𝕞"))
        XCTAssertNil(TwkanSource.cleaner.clean(line: "𝟨𝟫sʜᴜx.ᴄᴏᴍ"))
    }

    func testCutsJunkTail() {
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "青城嘉園。♧✌６➈ＳĤ𝐮x.℃σΜ🎃♚"), "青城嘉園。")
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "雖然今天的風比昨天大一些，河邊還是有人散步。•´¯`•. ６❾丂𝓱𝓊ⓧ.ｃỖм .•´¯`•"),
                       "雖然今天的風比昨天大一些，河邊還是有人散步。")
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "浙海省杭港市。♙♕ 😲✌"), "浙海省杭港市。")
    }

    func testRemovesPromotionLines() {
        for line in [
            "【寫到這裡我希望讀者記一下我們域名 台灣小說網解無聊，ƚɯƙαɳ.ƈσɱ超實用 】",
            "【寫到這裡我希望讀者記一下我們域名 追台灣小說就上台灣小說網，🆃🆆🅺🅰🅽.🅲🅾🅼超實用 】",
            "【記住本站域名 台灣小說網超便捷，₮₩₭₳₦.₵Ø₥隨時享 】",
            "（請記住臺灣小説網→ⓣⓦⓚⓐⓝ.ⓒⓞⓜ網站，觀看最快的章節更新）",
            "写到这里我希望读者记一下我们域名", "追台湾小说就上台湾小说网", "臺灣小説網→", "→", ".",
        ] {
            XCTAssertNil(TwkanSource.cleaner.clean(line: line), line)
        }
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "他轉身離開。【記住本站域名 台灣小說網超便捷，₮₩₭₳₦.₵Ø₥隨時享 】"), "他轉身離開。")
    }

    func testRemovesJunkRunsAfterSentence() {
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "期望過於不切實際了。69รђยא.ς๏๓"), "期望過於不切實際了。")
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "喬桑痛心疾首。Wingdings: ⌛︎"), "喬桑痛心疾首。")
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "2%就是40分。♨♜\u{2003}６➈𝔰卄Ǘ𝐱.匚Ｏ爪\u{2003}💝♔"), "2%就是40分。")
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "「耽誤我學習嘛。🐼♡\u{2003}❻９şĤǗＸ.ⓒόⓂ\u{2003}🍮♪」喬桑一臉無辜。"),
                       "「耽誤我學習嘛。」喬桑一臉無辜。")
    }

    func testKeepsMeaningfulSymbols() {
        for line in ["？？？", "……", "【？】", "「！！！」", "周硯：(╯‵□′)╯︵┻━┻", "【副本評級：C→S】", "①先查線索。",
                     "陸繡清楚記得，這個網站超實用。", "【屬性：點擊查看詳情】", "鋒利的爪子。"] {
            XCTAssertEqual(TwkanSource.cleaner.clean(line: line), line)
        }
    }

    func testRemovesBeggingOnlyAtChapterEdges() {
        let body = (1...12).map { "正文第\($0)段。" }
        let story = "他低聲說要去求幾張月票。"
        var lines = body
        lines.insert(story, at: 6)
        XCTAssertEqual(TwkanSource.cleaner.clean(paragraphs: lines + ["啊，月底了，求個月票呀！"], title: ""), lines)
        // 整章只有作者留言时不能清成空章节
        XCTAssertEqual(TwkanSource.cleaner.clean(paragraphs: ["求收藏！"], title: ""), ["求收藏！"])
    }

    func testKeepsNormalText() {
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "  喬桑：「……」"), "喬桑：「……」")
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "「鳩比～」"), "「鳩比～」")
        XCTAssertEqual(TwkanSource.cleaner.clean(line: "C幢606。"), "C幢606。")
    }

    func testDropsRepeatedTitleAndEndMarker() {
        let raw = "第2章 揍一頓\n\n  正文第一段。\n(本章完)"
        XCTAssertEqual(TwkanSource.cleaner.paragraphs(from: raw, title: "第2章 揍一頓"), ["正文第一段。"])
    }

    func testSplitsJoinedParagraphs() {
        let cleaner = TwkanSource.cleaner
        XCTAssertEqual(cleaner.clean(paragraphs: ["变成了这样。 \u{2003}\u{2003}漠尾狐身上痛"], title: ""), ["变成了这样。", "漠尾狐身上痛"])
        XCTAssertEqual(cleaner.clean(paragraphs: ["姓名：乔桑\u{3000}\u{3000}等级：1"], title: "").count, 1)
    }

    func testSimplifiedConversion() {
        XCTAssertEqual(ChineseConverter.toSimplified("御獸從零分開始"), "御兽从零分开始")
        XCTAssertEqual(ChineseConverter.toTraditional("御兽"), "御獸")
    }
}
