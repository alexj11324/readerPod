#if DEBUG && targetEnvironment(simulator)
import Foundation
import ReaderPodCore

/// A real Markdown source and text-only terminal receipts, with no provider.
/// The installed receipt contains no href or model-directed presentation.
enum ReaderStructureFixture {
    static let markdown = #"""
| Title | First guide | Second guide | Format | Revision | Note |
| :--- | ---: | :---: | :--- | ---: | :---: |
| 中文🙂 | See🙂 [Reference](https://destination.example/reference/languages/reader/inline-resources/installation-and-devices-for-english-readers?edition=27&track=print#page-4) | Other: [Reference](https://other.example/library/approved-guides/reading-bridges/international-preservation-and-punctuation-supported-formats?release=2026-12&view=mobile#table-11) | 甲\|乙 | 版本二 | 文本 |
| 松柏 | metadata | no link | 字符 | 03 | Already preserved |

A **[field guide](https://reference.example/long/original?section=reader#introduction)** and a second [field guide](https://reference.example/other/original?section=reader#introduction).
"""#

    static func finished(
        on block: ContentBlock, scope: ReaderTextScope, omitLast: Bool = false
    ) -> [String: String]? {
        guard let graph = ReaderStructuredTranslation(block, scope: scope.namespace),
              let revision = StableTranslationContract.revision(
                  scope: scope, title: "Reference Tables", language: .zhHans,
                  blocks: MarkdownBlockProjector.project(markdown: markdown).blocks
              ) else { return nil }
        func wireID(_ locator: String) -> String {
            StableTranslationContract.identifier(for: locator, revision: revision)
        }
        var entries: [String: String] = [:]
        let all = graph.leaves
        for start in stride(from: 0, to: all.count, by: 4) {
            let requested = Array(all[start..<min(all.count, start + 4)])
            let body: [[String: String]] = requested.reversed().map { leaf in
                let text: String
                if leaf.id.contains("_r1c1_a0_") { text = "安装指南" }
                else if leaf.id.contains("_r1c2_a0_") { text = "标点与格式说明" }
                else if leaf.id.contains("_r1c1_t0_") { text = "请先查阅🙂：" }
                else if leaf.id.contains("_r1c2_t0_") { text = "另外可查看：" }
                else if leaf.id.contains("_p_a0_") { text = "现场手册" }
                else if leaf.id.contains("_p_a1_") { text = "田野指南" }
                else {
                    text = [
                        "Title": "标题", "First guide": "第一部分", "Second guide": "第二部分",
                        "Format": "格式", "Revision": "版本", "Note": "备注",
                        "metadata": "元数据", "no link": "无链接", "Already preserved": "完整保留",
                        "A": "第一本", "and a second": "还有另一本"
                    ][leaf.text] ?? leaf.text
                }
                return ["locator_id": wireID(leaf.id), "translated_text": text]
            }
            guard let delivery = TranslationDelivery(
                batch: requested.map { (wireID($0.id), $0.text) }, language: "zh-Hans", revision: revision
            ),
                  let data = try? JSONSerialization.data(withJSONObject: [
                    "target_lang": "zh-Hans", "validated_count": body.count, "blocks": body,
                    "locator_revision": revision, "unresolved_locator_ids": []
                  ]) else { return nil }
            let response = delivery.decodeJSON(data)
            guard response.complete else { return nil }
            for (id, text) in response.pairs {
                guard let intent = requested.first(where: { wireID($0.id) == id }),
                      ReaderStructuredTranslation.accepts(text) else { return nil }
                if omitLast && intent.id == all.last?.id { continue }
                entries[scope.key(locatorID: intent.id, source: intent.text, targetLanguage: .zhHans)] = text
            }
        }
        return entries
    }

    @MainActor static func installCopyAndScroll(_ store: ReaderPodAppStore, control: Bool) {
        guard ReaderPodIsolatedAcceptance.requested else { return }
        let firstCode = "\tlet literal = \"资料🙂 | 猫\"  \n\n    print(literal)\n    // preserve tail  "
        let secondCode = "  SELECT 'emoji🙂';  \n\n\t-- second fence\n  -- second tail  "
        let paragraphs = (0..<120).map { index in
            let marker = String(format: "%03d", index)
            var value = "Reader fixture anchor \(marker) · baseline prose. This is a fixed offline passage for checking scroll and stable block position. It is intentionally long enough to wrap in the ordinary reader."
            if !control && index == 1 {
                value += "\n\n| A | B |\n| --- | --- |\n| Reference | literal \\| pipe |"
            }
            if !control && index == 2 {
                value += "\n\n```swift\n\(firstCode)\n```\n\n```\n\(secondCode)\n```"
            }
            return value
        }
        let source = MarkdownBlockProjector.project(markdown: paragraphs.joined(separator: "\n\n"))
        guard let noteBlock = source.blocks.first(where: { $0.plainText.hasPrefix("Reader fixture anchor 003") }) else {
            return
        }
        let card = DiscoverCardItem(
            id: "isolated-reader-copy-scroll", articleID: "isolated-reader-copy-scroll-article",
            canonicalURL: "https://reader-fixture.example/articles/code-and-scroll",
            sourceName: "Reader fixture", sourceDomain: "reader-fixture.example", authors: [],
            title: "Reader Copy & Scroll Fixture", summary: "", detectedLanguage: "en",
            translatedTitle: nil, translatedSummary: nil, readingTimeMinutes: 8, coverImageURL: nil,
            editorialTone: .slate, topics: [], reasonKind: .editorialPick, reasonLabel: "Top Picks",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            blocks: source.blocks, contentKind: "article", bodyCompleteness: .full
        )
        let item = store.saveDiscoverCard(card, recordSaveSignal: false, suppressBanner: true)
        store.languagePreferences.preferredReadLanguage = .en
        store.languagePreferences.autoTranslateArticles = false
        guard !control, let anchor = HighlightAnchorResolver.makeAnchor(
            locatorID: noteBlock.locatorID, in: noteBlock.plainText,
            selectedUTF16Range: UTF16TextRange(location: 0, length: 6),
            track: .original, viewLanguage: "en", contentVersion: item.contentVersion
        ) else { return }
        store.upsertAnchoredAnnotation(item: item, anchor: anchor, noteBody: "Fixture replacement target")
    }

    @MainActor static func install(_ store: ReaderPodAppStore) {
        guard ReaderPodIsolatedAcceptance.requested else { return }
        let source = MarkdownBlockProjector.project(markdown: markdown)
        guard source.blocks.count == 2, source.blocks.first?.tableData?.cellLinks.count == 2 else { return }
        let card = DiscoverCardItem(
            id: "isolated-gfm", articleID: "isolated-gfm-reader", canonicalURL: "https://source.example/guides",
            sourceName: "Field notes", sourceDomain: "source.example", authors: [],
            title: "Reference Tables", summary: "", detectedLanguage: "en", translatedTitle: nil,
            translatedSummary: nil, readingTimeMinutes: 1, coverImageURL: nil, editorialTone: .slate, topics: [],
            reasonKind: .editorialPick, reasonLabel: "Top Picks", publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            blocks: source.blocks, contentKind: "article", bodyCompleteness: .full
        )
        let item = store.saveDiscoverCard(card, recordSaveSignal: false, suppressBanner: true)
        store.languagePreferences.preferredReadLanguage = .zhHans
        store.languagePreferences.autoTranslateArticles = false
        let scope = item.textScope
        let cache = LiveTranslationCache.shared
        let title = cache.titleLocatorID(for: item.articleID, originalTitle: item.title)
        var entries = [scope.key(locatorID: title, source: item.title, targetLanguage: .zhHans): "参考表格"]
        for block in source.blocks {
            guard let values = finished(on: block, scope: scope) else { return }
            entries.merge(values) { _, latest in latest }
        }
        cache.installFixture(entries)
    }
}
#endif
