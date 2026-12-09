import Foundation
import ReaderPodCore
import Testing

@Suite("Script-Paired Typography Run Detector Tests")
struct ScriptFontRunDetectorTests {

    @Test("Pure Latin and ASCII prose short-circuits with zero CJK runs")
    func pureLatinReturnsEmpty() {
        let text = "It’s a “modern” — classic with 170 rows and 40 queries."
        #expect(ScriptFontRunDetector.containsCJK(text) == false)
        #expect(ScriptFontRunDetector.cjkCharacterRanges(in: text).isEmpty)
    }

    @Test("Mixed Chinese and English splits cleanly so Latin nouns stay in Latin font")
    func mixedChineseEnglishSplitsCleanly() {
        let text = "标准答案（Gold）：被移除的引文"
        let slices = ScriptFontRunDetector.cjkCharacterRanges(in: text).map { String(text[$0]) }
        #expect(slices == ["标准答案（", "）：被移除的引文"])
    }

    @Test("Font pairing summary keeps spaced interpunct outside CJK run")
    func fontPairingSummarySeparatesLatinAndChinese() {
        let text = "Newsreader · 思源宋体"
        let slices = ScriptFontRunDetector.cjkCharacterRanges(in: text).map { String(text[$0]) }
        #expect(slices == ["思源宋体"])
    }

    @Test("CJK-adjacent smart quotes, em-dashes, ellipsis, and middle dots merge into Chinese run")
    func cjkAdjacentPunctuationMergesIntoChineseRun() {
        let text = "“独立思考”——亚当·斯密如是说……"
        let slices = ScriptFontRunDetector.cjkCharacterRanges(in: text).map { String(text[$0]) }
        #expect(slices == [text])
    }

    @Test("Numerals embedded in Chinese prose stay in Latin font for crisp figures")
    func embeddedNumeralsStayLatin() {
        let text = "170 条记录中的 40 条"
        let slices = ScriptFontRunDetector.cjkCharacterRanges(in: text).map { String(text[$0]) }
        #expect(slices == ["条记录中的", "条"])
    }
}
