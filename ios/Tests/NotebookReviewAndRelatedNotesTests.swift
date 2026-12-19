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
        XCTAssertGreaterThan(controller.view.bounds.width, 0, file: file, line: line)
        XCTAssertGreaterThan(controller.view.bounds.height, 0, file: file, line: line)
        window.isHidden = true
        window.rootViewController = nil
    }

    func testDailyReviewAndRelatedNotesLocalizationKeysExistAcrossAllSevenLocales() throws {
        let requiredLocales = ["en", "zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]
        let nonEnglishLocales = ["zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]

        let enRevisitOne = localized("Revisit \(1) Highlights", locale: "en")
        let enRevisitFive = localized("Revisit \(5) Highlights", locale: "en")
        XCTAssertEqual(enRevisitOne, "Revisit 1 Highlight")
        XCTAssertEqual(enRevisitFive, "Revisit 5 Highlights")

        let enRelatedTwo = localized("\(2) from Notebook", locale: "en")
        XCTAssertEqual(enRelatedTwo, "2 from Notebook")

        let enRevisitedOne = localized("You revisited \(1) highlights from your library.", locale: "en")
        let enRevisitedFour = localized("You revisited \(4) highlights from your library.", locale: "en")
        XCTAssertEqual(enRevisitedOne, "You revisited 1 highlight from your library.")
        XCTAssertEqual(enRevisitedFour, "You revisited 4 highlights from your library.")

        XCTAssertEqual(localized("Daily Review", locale: "zh-Hans"), "每日重温")
        XCTAssertEqual(localized("Revisit \(3) Highlights", locale: "zh-Hans"), "重温 3 条划线")
        XCTAssertEqual(localized("\(2) from Notebook", locale: "zh-Hans"), "2 条相关摘录")
        XCTAssertEqual(localized("From Your Notebook", locale: "zh-Hans"), "来自你的笔记")
        XCTAssertEqual(localized("Open Highlight", locale: "zh-Hans"), "跳转原处")
        XCTAssertEqual(localized("Compare in Folio", locale: "zh-Hans"), "在 Folio 中对照")

        for locale in nonEnglishLocales {
            let revisitVal = localized("Revisit \(5) Highlights", locale: locale)
            XCTAssertTrue(revisitVal.contains("5"), "Expected count 5 in Daily Review label for \(locale): \(revisitVal)")
            XCTAssertNotEqual(revisitVal, enRevisitFive, "Expected localized Daily Review label for \(locale)")

            let relatedVal = localized("\(2) from Notebook", locale: locale)
            XCTAssertTrue(relatedVal.contains("2"), "Expected count 2 in Related Notes pill for \(locale): \(relatedVal)")
            XCTAssertNotEqual(relatedVal, enRelatedTwo, "Expected localized Related Notes pill for \(locale)")

            let sheetTitle = localized("From Your Notebook", locale: locale)
            XCTAssertFalse(sheetTitle.isEmpty)
            XCTAssertNotEqual(sheetTitle, "From Your Notebook", "Expected localized From Your Notebook title for \(locale)")
        }

        // Verify distinct zh-Hans vs zh-Hant terminology.
        let hansRevisit = localized("Revisit \(3) Highlights", locale: "zh-Hans")
        let hantRevisit = localized("Revisit \(3) Highlights", locale: "zh-Hant")
        XCTAssertNotEqual(hansRevisit, hantRevisit)

        for locale in requiredLocales {
            XCTAssertFalse(localized("Daily Review", locale: locale).isEmpty)
            XCTAssertFalse(localized("Compare in Folio", locale: locale).isEmpty)
            XCTAssertFalse(localized("Open Highlight", locale: locale).isEmpty)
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
}
