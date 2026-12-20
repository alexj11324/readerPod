import Foundation
@testable import ReaderPod
import ReaderPodCore
import SwiftUI
import UIKit
import XCTest

@MainActor
final class NotebookReviewAndRelatedNotesTests: XCTestCase {

    private func localized(_ key: String.LocalizationValue, locale identifier: String) -> String {
        var resource = LocalizedStringResource(key, bundle: .main)
        resource.locale = Locale(identifier: identifier)
        return String(localized: resource)
    }

    private func verifyHostedLayout<V: View>(
        _ view: V,
        size: CGSize = CGSize(width: 393, height: 852),
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let controller = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let fittedSize = controller.sizeThatFits(in: size)
        XCTAssertTrue(fittedSize.width.isFinite && fittedSize.height.isFinite, "Hosted view must produce finite layout dimensions", file: file, line: line)
        XCTAssertGreaterThan(fittedSize.width, 0, file: file, line: line)
        XCTAssertGreaterThan(fittedSize.height, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(
            fittedSize.width,
            size.width + 1.0,
            "Hosted view width (\(fittedSize.width)) must not overflow viewport width (\(size.width))",
            file: file,
            line: line
        )
        window.isHidden = true
        window.rootViewController = nil
    }

    func testDailyReviewAndRelatedNotesLocalizationKeysExistAcrossAllSevenLocales() throws {
        let requiredLocales = ["en", "zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]
        let nonEnglishLocales = ["zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]

        // CLDR pluralization invariants in English (singular != plural, counts preserved, never broken "1 Highlights")
        let enRevisitOne = localized("Revisit \(1) Highlights", locale: "en")
        let enRevisitFive = localized("Revisit \(5) Highlights", locale: "en")
        XCTAssertTrue(enRevisitOne.contains("1"))
        XCTAssertTrue(enRevisitFive.contains("5"))
        XCTAssertNotEqual(enRevisitOne, enRevisitFive)
        XCTAssertFalse(enRevisitOne.contains("1 Highlights"), "English CLDR singular must not use plural noun: \(enRevisitOne)")

        let enRelatedTwo = localized("\(2) from Notebook", locale: "en")
        XCTAssertTrue(enRelatedTwo.contains("2"))
        XCTAssertFalse(enRelatedTwo.isEmpty)

        let enRevisitedOne = localized("You revisited \(1) highlights from your library.", locale: "en")
        let enRevisitedFour = localized("You revisited \(4) highlights from your library.", locale: "en")
        XCTAssertTrue(enRevisitedOne.contains("1"))
        XCTAssertTrue(enRevisitedFour.contains("4"))
        XCTAssertNotEqual(enRevisitedOne, enRevisitedFour)
        XCTAssertFalse(enRevisitedOne.contains("1 highlights"), "English CLDR singular must not use plural noun: \(enRevisitedOne)")

        let enDailyReview = localized("Daily Review", locale: "en")
        let enFromNotebook = localized("From Your Notebook", locale: "en")
        let enOpenHighlight = localized("Open Highlight", locale: "en")
        let enCompareInFolio = localized("Compare in Folio", locale: "en")

        for locale in nonEnglishLocales {
            let revisitVal = localized("Revisit \(5) Highlights", locale: locale)
            XCTAssertTrue(revisitVal.contains("5"), "Expected count 5 in Daily Review label for \(locale): \(revisitVal)")
            XCTAssertNotEqual(revisitVal, enRevisitFive, "Expected localized Daily Review label for \(locale)")

            let relatedVal = localized("\(2) from Notebook", locale: locale)
            XCTAssertTrue(relatedVal.contains("2"), "Expected count 2 in Related Notes pill for \(locale): \(relatedVal)")
            XCTAssertNotEqual(relatedVal, enRelatedTwo, "Expected localized Related Notes pill for \(locale)")

            let sheetTitle = localized("From Your Notebook", locale: locale)
            XCTAssertFalse(sheetTitle.isEmpty)
            XCTAssertNotEqual(sheetTitle, enFromNotebook, "Expected localized From Your Notebook title for \(locale)")

            XCTAssertNotEqual(localized("Daily Review", locale: locale), enDailyReview, "Expected localized Daily Review title for \(locale)")
            XCTAssertNotEqual(localized("Open Highlight", locale: locale), enOpenHighlight, "Expected localized Open Highlight action for \(locale)")
            XCTAssertNotEqual(localized("Compare in Folio", locale: locale), enCompareInFolio, "Expected localized Compare in Folio action for \(locale)")
        }

        // Verify distinct zh-Hans vs zh-Hant regional terminology without hardcoding exact prose.
        let hansRevisit = localized("Revisit \(3) Highlights", locale: "zh-Hans")
        let hantRevisit = localized("Revisit \(3) Highlights", locale: "zh-Hant")
        XCTAssertTrue(hansRevisit.contains("3"))
        XCTAssertTrue(hantRevisit.contains("3"))
        XCTAssertNotEqual(hansRevisit, hantRevisit)

        for locale in requiredLocales {
            let dailyReview = localized("Daily Review", locale: locale)
            let compareInFolio = localized("Compare in Folio", locale: locale)
            let openHighlight = localized("Open Highlight", locale: locale)
            XCTAssertFalse(dailyReview.isEmpty)
            XCTAssertFalse(compareInFolio.isEmpty)
            XCTAssertFalse(openHighlight.isEmpty)
            // Canonical brand invariant (AGENTS.md §1): Folio is preserved everywhere; legacy Co-Reader never leaks.
            XCTAssertTrue(compareInFolio.contains("Folio"), "Compare action must preserve canonical Folio brand in \(locale): \(compareInFolio)")
            XCTAssertFalse(compareInFolio.localizedCaseInsensitiveContains("co-reader"), "Legacy Co-Reader brand forbidden in \(locale): \(compareInFolio)")
        }
    }

    func testDailyReviewAndRelatedNotesViewsRenderCleanlyInHostedHierarchy() async {
        let store = ReaderPodAppStore.previewStore()
        let now = Date()

        let candidate = HighlightReviewCandidate(
            annotationID: "ann-preview-1",
            itemID: store.items.first?.id ?? "item-1",
            articleID: store.items.first?.articleID ?? "art-1",
            quote: "Spaced resurfacing turns passive highlights into durable active recall.",
            note: "Connect this with evergreen notes.",
            articleTitle: "How to Remember What You Read",
            domain: "example.com",
            locatorID: "blk_1",
            highlightColor: .blue,
            createdAt: now.addingTimeInterval(-30 * 86_400)
        )

        verifyHostedLayout(
            NotebookDailyReviewCard(deck: [candidate], onStartReview: {})
                .padding()
        )

        verifyHostedLayout(
            NotebookDailyReviewSheetView(
                store: store,
                initialDeck: [candidate],
                allCandidates: [candidate],
                onOpenSource: { _ in },
                onJumpToArticleLocator: { _, _ in },
                onReviewRecorded: { _, _ in }
            )
        )

        let highlight = NotebookRecallHighlight(
            annotationID: "mem-1",
            itemID: "other-item",
            articleID: "other-art",
            articleTitle: "Distributed Consensus Notes",
            sourceDomain: "raft.github.io",
            locatorID: "blk_4",
            quote: "Leader election and quorum replication keep distributed state machines consistent.",
            note: "Compare with Paxos.",
            highlightColor: .green,
            createdAt: now
        )
        let match = NotebookRecallMatch(
            highlight: highlight,
            score: 14.2,
            matchedTerms: ["leader election", "quorum"],
            isExactPhraseMatch: true
        )

        verifyHostedLayout(
            RelatedNotesPillView(matchCount: 1, onOpen: {}, onDismiss: {})
                .padding()
        )

        verifyHostedLayout(
            RelatedNotesSheetView(
                currentArticleTitle: "Fault-Tolerant Replication",
                matches: [match],
                canJumpToMatch: { _ in true },
                onJumpToMatch: { _ in },
                onCompareInFolio: { _ in }
            )
        )

        let article = NotebookRecallArticleContext(
            itemID: "current-item",
            articleID: "current-art",
            title: "Fault-Tolerant Quorum Replication",
            tags: ["consensus"],
            plainTextSample: "Leader election and quorum replication keep distributed state machines linearizable."
        )
        let recalled = await NotebookRecallEngine.recall(for: article, in: [highlight])
        XCTAssertEqual(recalled.count, 1)
        XCTAssertEqual(recalled.first?.highlight.annotationID, "mem-1")
    }

    func testConnectionReasonChipsLocalizationIconsAndFolioPrompts() {
        let requiredLocales = ["en", "zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]
        let nonEnglishLocales = ["zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]
        let forbiddenTerms = ["Flash", "闪电", "Walk", "Brain"]

        // Verify restrained, renderable, distinct editorial SF Symbols (never bolt/sparkles/hype glyphs)
        let connectionKinds: [NotebookRecallConnection] = [
            .sameAuthor("Paul Graham"),
            .sharedConcept("Liquid Glass"),
            .sharedTag("swift"),
            .relatedPassage(["quorum"])
        ]
        let bannedSymbolTokens = ["sparkles", "bolt", "wand", "flame", "brain"]
        let symbols = connectionKinds.map(\.systemImageName)
        XCTAssertEqual(Set(symbols).count, connectionKinds.count, "Each connection kind must use a distinct SF Symbol")
        for symbol in symbols {
            XCTAssertFalse(symbol.isEmpty)
            XCTAssertNotNil(UIImage(systemName: symbol), "SF Symbol '\(symbol)' must exist and render on iOS")
            for banned in bannedSymbolTokens {
                XCTAssertFalse(symbol.localizedCaseInsensitiveContains(banned), "Connection symbol '\(symbol)' must avoid hype/AI-slop glyph '\(banned)'")
            }
        }

        for locale in requiredLocales {
            let values = [
                localized("Same author · \("Paul Graham")", locale: locale),
                localized("Shared concept · \("Liquid Glass")", locale: locale),
                localized("Shared topic · \("distributed-systems")", locale: locale),
                localized("Related passage · \("quorum")", locale: locale),
                localized("Related passage", locale: locale),
                localized("Connection: both articles are by \("Paul Graham").", locale: locale),
                localized("Connection: both discuss \("Liquid Glass").", locale: locale),
                localized("Connection: both are tagged \("swift").", locale: locale),
                localized("Connection: related ideas around \("quorum").", locale: locale)
            ]
            for val in values {
                XCTAssertFalse(val.isEmpty, "Empty localization for \(locale)")
                for forbidden in forbiddenTerms {
                    XCTAssertFalse(val.localizedCaseInsensitiveContains(forbidden), "Forbidden term \(forbidden) in \(locale): \(val)")
                }
            }
        }

        for locale in nonEnglishLocales {
            XCTAssertNotEqual(
                localized("Same author · \("Paul Graham")", locale: locale),
                "Same author · Paul Graham",
                "Expected localized Same author chip for \(locale)"
            )
            XCTAssertNotEqual(
                localized("Shared concept · \("Liquid Glass")", locale: locale),
                "Shared concept · Liquid Glass",
                "Expected localized Shared concept chip for \(locale)"
            )
            XCTAssertNotEqual(
                localized("Shared topic · \("swift")", locale: locale),
                "Shared topic · swift",
                "Expected localized Shared topic chip for \(locale)"
            )
        }

        // Verify Compare in Folio prompt carries connection context for Same Author & Shared Concept
        let authorHighlight = NotebookRecallHighlight(
            annotationID: "a-1",
            itemID: "item-a",
            articleID: "art-a",
            articleTitle: "Maker's Schedule",
            sourceDomain: "paulgraham.com",
            locatorID: "blk_1",
            quote: "One meeting can split an afternoon.",
            note: "Guard deep reading mornings.",
            authorName: "Paul Graham"
        )
        let authorMatch = NotebookRecallMatch(
            highlight: authorHighlight,
            score: 8.5,
            matchedTerms: [],
            isExactPhraseMatch: false,
            connections: [.sameAuthor("Paul Graham")]
        )
        let authorPrompt = ArticleReaderView.buildRelatedNoteComparativePrompt(for: authorMatch)
        XCTAssertTrue(authorPrompt.contains("Paul Graham"))
        XCTAssertTrue(authorPrompt.contains("Maker's Schedule"))
        XCTAssertTrue(authorPrompt.contains("Guard deep reading mornings."))

        let conceptMatch = NotebookRecallMatch(
            highlight: authorHighlight,
            score: 9.2,
            matchedTerms: ["Liquid Glass"],
            isExactPhraseMatch: false,
            connections: [.sharedConcept("Liquid Glass")]
        )
        let conceptPrompt = ArticleReaderView.buildRelatedNoteComparativePrompt(for: conceptMatch)
        XCTAssertTrue(conceptPrompt.contains("Liquid Glass"))

        // Verify RelatedNotesSheetView renders cleanly at AX3 Dynamic Type across all 4 connection kinds
        let allKindMatches: [NotebookRecallMatch] = [
            NotebookRecallMatch(
                highlight: authorHighlight,
                score: 9.5,
                matchedTerms: [],
                isExactPhraseMatch: false,
                connections: [.sameAuthor("Paul Graham")]
            ),
            NotebookRecallMatch(
                highlight: NotebookRecallHighlight(
                    annotationID: "a-2",
                    itemID: "item-b",
                    articleID: "art-b",
                    articleTitle: "Cloudflare Edge Systems",
                    sourceDomain: "blog.cloudflare.com",
                    locatorID: "blk_2",
                    quote: "Cloudflare Workers eliminates regional cold starts."
                ),
                score: 8.4,
                matchedTerms: ["Cloudflare Workers"],
                isExactPhraseMatch: false,
                connections: [.sharedConcept("Cloudflare Workers")]
            ),
            NotebookRecallMatch(
                highlight: NotebookRecallHighlight(
                    annotationID: "a-3",
                    itemID: "item-c",
                    articleID: "art-c",
                    articleTitle: "Distributed Consensus",
                    sourceDomain: "raft.github.io",
                    locatorID: "blk_3",
                    quote: "Quorum replication ensures safety.",
                    tags: ["distributed-systems"]
                ),
                score: 7.4,
                matchedTerms: ["distributed-systems"],
                isExactPhraseMatch: false,
                connections: [.sharedTag("distributed-systems")]
            ),
            NotebookRecallMatch(
                highlight: NotebookRecallHighlight(
                    annotationID: "a-4",
                    itemID: "item-d",
                    articleID: "art-d",
                    articleTitle: "Memory Curves",
                    sourceDomain: "sspai.com",
                    locatorID: "blk_4",
                    quote: "间隔重复与主动回忆结合对抗遗忘曲线。"
                ),
                score: 11.2,
                matchedTerms: ["间隔重复", "主动回忆"],
                isExactPhraseMatch: true,
                connections: [.relatedPassage(["间隔重复", "主动回忆"])]
            )
        ]

        verifyHostedLayout(
            RelatedNotesSheetView(
                currentArticleTitle: "Systems & Craft",
                matches: allKindMatches,
                canJumpToMatch: { _ in true },
                onJumpToMatch: { _ in },
                onCompareInFolio: { _ in }
            )
            .environment(\.dynamicTypeSize, .accessibility3)
        )
    }
}
