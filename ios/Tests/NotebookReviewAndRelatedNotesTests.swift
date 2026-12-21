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

    // MARK: - Permanent Reader UI Overlap, Access Banner & Extraction Regression Guards

    func testRelatedNotesOverlayPolicyIsZeroOverlapAndMutuallyExclusiveWithBottomPills() {
        // Visible at top of article when matches exist and bottom pills are inactive.
        XCTAssertTrue(
            RelatedNotesOverlayPolicy.shouldShowBottomPill(
                matchCount: 1,
                isDismissed: false,
                isAwaitingExtraction: false,
                isScrolledPastMasthead: false,
                isArticleMode: true,
                isFindVisible: false,
                isNearArticleEnd: false,
                bottomOverscroll: 0,
                isArmedForNextArticle: false
            )
        )

        // Mutually exclusive with ReaderBottomFloatingPills (More like this / Release for next).
        XCTAssertFalse(
            RelatedNotesOverlayPolicy.shouldShowBottomPill(
                matchCount: 2,
                isDismissed: false,
                isAwaitingExtraction: false,
                isScrolledPastMasthead: false,
                isArticleMode: true,
                isFindVisible: false,
                isNearArticleEnd: true,
                bottomOverscroll: 0,
                isArmedForNextArticle: false
            )
        )
        XCTAssertFalse(
            RelatedNotesOverlayPolicy.shouldShowBottomPill(
                matchCount: 2,
                isDismissed: false,
                isAwaitingExtraction: false,
                isScrolledPastMasthead: false,
                isArticleMode: true,
                isFindVisible: false,
                isNearArticleEnd: false,
                bottomOverscroll: 12,
                isArmedForNextArticle: false
            )
        )
        XCTAssertFalse(
            RelatedNotesOverlayPolicy.shouldShowBottomPill(
                matchCount: 2,
                isDismissed: false,
                isAwaitingExtraction: false,
                isScrolledPastMasthead: false,
                isArticleMode: true,
                isFindVisible: false,
                isNearArticleEnd: false,
                bottomOverscroll: 0,
                isArmedForNextArticle: true
            )
        )

        // Hidden when scrolled past masthead, dismissed, awaiting extraction, in HN mode, Find visible, or 0 matches.
        let hiddenScenarios: [(Int, Bool, Bool, Bool, Bool, Bool)] = [
            (0, false, false, false, true, false),
            (1, true, false, false, true, false),
            (1, false, true, false, true, false),
            (1, false, false, true, true, false),
            (1, false, false, false, false, false),
            (1, false, false, false, true, true)
        ]
        for (count, dismissed, awaiting, pastMasthead, articleMode, findVisible) in hiddenScenarios {
            XCTAssertFalse(
                RelatedNotesOverlayPolicy.shouldShowBottomPill(
                    matchCount: count,
                    isDismissed: dismissed,
                    isAwaitingExtraction: awaiting,
                    isScrolledPastMasthead: pastMasthead,
                    isArticleMode: articleMode,
                    isFindVisible: findVisible,
                    isNearArticleEnd: false,
                    bottomOverscroll: 0,
                    isArmedForNextArticle: false
                )
            )
        }

        // Verify hosted bottom overlay + pill fit cleanly across iPhone SE, iPhone Pro, and iPad at Default & AX3.
        let pillState = ReaderBottomPillState()
        let viewports = [
            CGSize(width: 375, height: 667),
            CGSize(width: 393, height: 852),
            CGSize(width: 1024, height: 1366)
        ]
        for size in viewports {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                verifyHostedLayout(
                    ReaderRelatedNotesBottomOverlay(
                        matchCount: 3,
                        isDismissed: false,
                        isAwaitingExtraction: false,
                        isScrolledPastMasthead: false,
                        isArticleMode: true,
                        isFindVisible: false,
                        bottomPillState: pillState,
                        reduceMotion: true,
                        onOpen: {},
                        onDismiss: {}
                    )
                    .environment(\.dynamicTypeSize, typeSize),
                    size: size
                )
            }
        }
    }

    func testAccessStateBannerFailsClosedNeverShowsGreenShieldAndLocalizesSignInReason() {
        // Exhaustive fail-closed check across every AccessState x importStatus combination.
        let statuses = ["", "ready", "queued", "fallback", "failed"]
        for state in [AccessState.publicFull, .authorizedFull, .partialExtraction, .paywallPreview, .fetchFailed, .unsupportedFormat] {
            for status in statuses {
                let banner = AccessStateBannerView(
                    accessState: state,
                    importStatus: status,
                    fallbackReason: ExtractionError.signInRequired.localizedDescription,
                    onOpenOriginal: {},
                    onRetry: {}
                )
                XCTAssertNotEqual(banner.iconName, "checkmark.shield", "AccessStateBannerView must never render green checkmark.shield for (\(state), \(status))")
                XCTAssertNotEqual(banner.tintColor, .green, "AccessStateBannerView must never render green tint for (\(state), \(status))")
            }
        }
        XCTAssertEqual(AccessStateBannerView.resolvedBannerKind(accessState: .publicFull, importStatus: "failed"), .fetchFailed)
        XCTAssertEqual(AccessStateBannerView.resolvedBannerKind(accessState: .authorizedFull, importStatus: "failed"), .fetchFailed)
        XCTAssertEqual(AccessStateBannerView.resolvedBannerKind(accessState: .publicFull, importStatus: "ready"), .partialExtraction)
        XCTAssertEqual(AccessStateBannerView.resolvedBannerKind(accessState: .authorizedFull, importStatus: ""), .partialExtraction)

        // Suppress raw machine codes while preserving clean localized human prose.
        XCTAssertNil(AccessStateBannerView.displayableFallbackReason(nil))
        XCTAssertNil(AccessStateBannerView.displayableFallbackReason("   "))
        XCTAssertNil(AccessStateBannerView.displayableFallbackReason("fetch_failed"))
        XCTAssertNil(AccessStateBannerView.displayableFallbackReason("http200_incomplete"))
        XCTAssertNil(AccessStateBannerView.displayableFallbackReason("paywall_allowlist_handoff"))
        XCTAssertNil(AccessStateBannerView.displayableFallbackReason("unreadable_content"))
        XCTAssertEqual(
            AccessStateBannerView.displayableFallbackReason("Sign in to ReaderPod to load this article."),
            "Sign in to ReaderPod to load this article."
        )

        // Verify ExtractionError.signInRequired localization across all 7 locales & error categorization.
        XCTAssertEqual(
            AppNetworkErrorCategory.classify(ExtractionError.signInRequired, isDeviceOffline: false),
            .unauthorized
        )
        let enSignIn = localized("Sign in to ReaderPod to load this article.", locale: "en")
        for locale in ["zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"] {
            let value = localized("Sign in to ReaderPod to load this article.", locale: locale)
            XCTAssertFalse(value.isEmpty)
            XCTAssertNotEqual(value, enSignIn, "Expected localized signInRequired copy for \(locale)")
            XCTAssertTrue(value.contains("ReaderPod"), "Expected ReaderPod brand in \(locale): \(value)")
        }

        // Verify AccessStateBannerView renders cleanly across Default & AX3 on iPhone SE, iPhone, and iPad.
        for size in [CGSize(width: 375, height: 667), CGSize(width: 393, height: 852), CGSize(width: 1024, height: 1366)] {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                verifyHostedLayout(
                    AccessStateBannerView(
                        accessState: .fetchFailed,
                        importStatus: "failed",
                        fallbackReason: enSignIn,
                        onOpenOriginal: {},
                        onRetry: {}
                    )
                    .padding()
                    .environment(\.dynamicTypeSize, typeSize),
                    size: size
                )
            }
        }
    }

    func testMarkExtractionFailedSetsFetchFailedWithoutMixedLanguageProseAndNeverClobbersReadableArticles() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, overrideOnboardingCompleted: true)

        // 1. Placeholder-only item failing extraction MUST set accessState = .fetchFailed, bodyCompleteness = .empty,
        //    and empty blocks (ZERO green .publicFull shield, ZERO unlocalized English "Extraction failed: ..." block).
        let placeholderText = "Queued for extraction from example.org. Offline copy will sync automatically."
        let queuedItem = LibraryItemViewModel(
            id: "item-queued-fail-test",
            articleID: "art-queued-fail-test",
            sourceType: .web,
            canonicalURL: "https://example.org/post",
            sourceDomain: "example.org",
            title: "Queued Post",
            authors: ["Author"],
            summary: placeholderText,
            state: .queue,
            queueOrder: 10,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 0,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(
                    locatorID: "blk_q0",
                    position: 0,
                    blockType: "paragraph",
                    plainText: placeholderText
                )
            ],
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .empty
        )
        store.items.insert(queuedItem, at: 0)
        store.persistImportedItem(queuedItem, includeContent: true)

        store.markExtractionFailed(
            targetID: queuedItem.id,
            fallbackLocalID: queuedItem.id,
            error: .signInRequired,
            showBanner: false
        )

        let failed = try XCTUnwrap(store.items.first(where: { $0.id == queuedItem.id }))
        XCTAssertEqual(failed.accessState, .fetchFailed)
        XCTAssertEqual(failed.importStatus, "failed")
        XCTAssertEqual(failed.bodyCompleteness, .empty)
        XCTAssertTrue(failed.blocks.isEmpty, "Failed extraction must not inject unlocalized 'Extraction failed: ...' prose blocks")
        XCTAssertEqual(failed.fallbackReason, ExtractionError.signInRequired.localizedDescription)
        XCTAssertFalse(failed.summary.contains("Open the original link in Safari or retry later."))
        XCTAssertFalse(ArticleReaderView.canRunFullArticleFeatures(for: failed, blocks: ArticleReaderView.computeDisplayBlocks(for: failed)))

        // Persisted GRDB content blocks must also be cleared so stale placeholders cannot resurrect on relaunch.
        let persistedBlocks = try LibraryStore(database: db).fetchContentBlocks(articleID: queuedItem.articleID)
        XCTAssertTrue(persistedBlocks.isEmpty)

        // Legacy persisted "Extraction failed: ..." blocks must also be stripped by computeDisplayBlocks.
        var legacyCorrupted = failed
        legacyCorrupted.blocks = [
            ContentBlock(
                locatorID: "blk_legacy_fail",
                position: 0,
                blockType: "paragraph",
                plainText: "Extraction failed: HTTP 401. Open the original link in Safari or retry later."
            )
        ]
        XCTAssertTrue(ArticleReaderView.computeDisplayBlocks(for: legacyCorrupted).isEmpty)

        // 2. Genuine complete readable article (both explicit .full and legacy ready/.unknown) MUST NEVER be clobbered!
        var fullRiver = try XCTUnwrap(ReaderPodAppStore.sampleItems.first(where: { $0.id == "item-queue-4" }))
        fullRiver.importStatus = "fallback"
        fullRiver.bodyCompleteness = .full
        store.items.insert(fullRiver, at: 0)

        store.markExtractionFailed(
            targetID: fullRiver.id,
            fallbackLocalID: fullRiver.id,
            error: .httpStatus(401),
            showBanner: false
        )

        let preserved = try XCTUnwrap(store.items.first(where: { $0.id == fullRiver.id }))
        XCTAssertEqual(preserved.accessState, .publicFull, "Readable full article must never be downgraded to .fetchFailed")
        XCTAssertEqual(preserved.importStatus, "fallback", "Readable full article importStatus must not be clobbered to failed")
        XCTAssertEqual(preserved.blocks.count, fullRiver.blocks.count)

        var legacyReadyRiver = try XCTUnwrap(ReaderPodAppStore.sampleItems.first(where: { $0.id == "item-queue-1" }))
        legacyReadyRiver.bodyCompleteness = .unknown
        legacyReadyRiver.importStatus = "ready"
        XCTAssertTrue(ReaderPodAppStore.hasReadableArticleBody(legacyReadyRiver))

        // 2a. Heading + truncated teaser or long truncated RSS snippet MUST NOT be classified as a complete readable body.
        let headingAndTeaser = LibraryItemViewModel(
            id: "item-rss-teaser",
            articleID: "art-rss-teaser",
            sourceType: .web,
            canonicalURL: "https://example.org/rss-teaser",
            sourceDomain: "example.org",
            title: "Short Teaser",
            authors: ["Writer"],
            summary: "Short teaser... Read more",
            state: .inbox,
            queueOrder: 20,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 0,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(locatorID: "h0", position: 0, blockType: "heading", level: 1, plainText: "Short Teaser"),
                ContentBlock(locatorID: "p1", position: 1, blockType: "paragraph", plainText: "Short teaser... Read more")
            ],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .summaryOnly
        )
        XCTAssertFalse(ReaderPodAppStore.hasReadableArticleBody(headingAndTeaser))

        // 2b. Multi-block / 240+ char truncated RSS stub failing extraction preserves excerpts AND records .partialExtraction + fallbackReason.
        let truncatedLongStub = LibraryItemViewModel(
            id: "item-rss-truncated-stub",
            articleID: "art-rss-truncated-stub",
            sourceType: .web,
            canonicalURL: "https://example.org/rss-stub",
            sourceDomain: "example.org",
            title: "Truncated RSS Story",
            authors: ["Writer"],
            summary: "First excerpt paragraph",
            state: .inbox,
            queueOrder: 30,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 0,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(locatorID: "stub_0", position: 0, blockType: "paragraph", plainText: String(repeating: "Detailed summary prose sentence. ", count: 6)),
                ContentBlock(locatorID: "stub_1", position: 1, blockType: "paragraph", plainText: "Continued teaser excerpt ... 查看全文")
            ],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .partial
        )
        XCTAssertFalse(ReaderPodAppStore.hasReadableArticleBody(truncatedLongStub))
        store.items.insert(truncatedLongStub, at: 0)
        store.markExtractionFailed(
            targetID: truncatedLongStub.id,
            fallbackLocalID: truncatedLongStub.id,
            error: .signInRequired,
            showBanner: false
        )
        let failedStub = try XCTUnwrap(store.items.first(where: { $0.id == truncatedLongStub.id }))
        XCTAssertEqual(failedStub.accessState, .partialExtraction, "Failed truncated RSS stub must downgrade from .publicFull to .partialExtraction")
        XCTAssertEqual(failedStub.importStatus, "failed")
        XCTAssertEqual(failedStub.fallbackReason, ExtractionError.signInRequired.localizedDescription)
        XCTAssertEqual(failedStub.bodyCompleteness, .partial)
        XCTAssertEqual(failedStub.blocks.count, 2, "Truncated RSS stub must keep its readable excerpts intact")

        // 2d. [cover, "Queued for extraction..."] has zero readable prose -> .fetchFailed, .empty, blocks = [] (never "Preview Only").
        let coverPlusQueued = LibraryItemViewModel(
            id: "item-cover-queued",
            articleID: "art-cover-queued",
            sourceType: .web,
            canonicalURL: "https://example.org/cover-only",
            sourceDomain: "example.org",
            title: "Cover Only Queued",
            authors: ["Writer"],
            summary: placeholderText,
            state: .queue,
            queueOrder: 40,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 0,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(locatorID: "cov_0", position: 0, blockType: "cover", plainText: "", mediaRef: "https://example.org/hero.jpg"),
                ContentBlock(locatorID: "q_1", position: 1, blockType: "paragraph", plainText: placeholderText)
            ],
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .empty
        )
        store.items.insert(coverPlusQueued, at: 0)
        store.markExtractionFailed(
            targetID: coverPlusQueued.id,
            fallbackLocalID: coverPlusQueued.id,
            error: .signInRequired,
            showBanner: false
        )
        let failedCoverOnly = try XCTUnwrap(store.items.first(where: { $0.id == coverPlusQueued.id }))
        XCTAssertEqual(failedCoverOnly.accessState, .fetchFailed, "Cover + queued placeholder must become .fetchFailed, never .partialExtraction")
        XCTAssertEqual(failedCoverOnly.bodyCompleteness, .empty)
        XCTAssertEqual(failedCoverOnly.importStatus, "failed")
        XCTAssertTrue(failedCoverOnly.blocks.isEmpty)
    }

    func testExplicitForceRetryExecutesOnPartialBannerItemWithoutNoOp() async throws {
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil, overrideOnboardingCompleted: true)

        // 2c. A <5-block partial item displaying AccessStateBannerView (non-full accessState / completeness)
        //     must execute extraction when the user explicitly taps Retry (forceRetry: true), updating failure state
        //     instead of silently no-oping while still preserving its readable excerpts.
        let partialItem = LibraryItemViewModel(
            id: "item-partial-retry",
            articleID: "art-partial-retry",
            sourceType: .web,
            canonicalURL: "https://example.org/partial-retry",
            sourceDomain: "example.org",
            title: "Partial Extraction Item",
            authors: ["Writer"],
            summary: "Excerpt summary",
            state: .queue,
            queueOrder: 50,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .partialExtraction,
            fallbackReason: "http200_incomplete",
            importStatus: "fallback",
            estimatedMinutes: 2,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(locatorID: "p0", position: 0, blockType: "paragraph", plainText: "First partial paragraph from publisher."),
                ContentBlock(locatorID: "p1", position: 1, blockType: "paragraph", plainText: "Second partial paragraph from publisher.")
            ],
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .partial
        )

        // Preview path (not in store.items) with forceRetry: true must execute and update fallbackReason & importStatus.
        let retriedPreview = await store.extractPreviewItem(partialItem, forceRetry: true)
        XCTAssertEqual(retriedPreview.importStatus, "failed")
        XCTAssertEqual(retriedPreview.accessState, .partialExtraction)
        XCTAssertEqual(retriedPreview.fallbackReason, ExtractionError.signInRequired.localizedDescription)
        XCTAssertEqual(retriedPreview.blocks.count, 2, "Retry failure must keep existing partial excerpts intact")

        // Persisted store path (ensureExtractedIfPlaceholder with forceRetry: true) must likewise execute.
        store.items.insert(partialItem, at: 0)
        await store.ensureExtractedIfPlaceholder(for: partialItem.id, forceRetry: true)
        let retriedStored = try XCTUnwrap(store.items.first(where: { $0.id == partialItem.id }))
        XCTAssertEqual(retriedStored.importStatus, "failed")
        XCTAssertEqual(retriedStored.accessState, .partialExtraction)
        XCTAssertEqual(retriedStored.fallbackReason, ExtractionError.signInRequired.localizedDescription)
        XCTAssertEqual(retriedStored.blocks.count, 2)
    }

    func testSeedCatalogAndPreviewExtractionNeverClobberFullBodyArticles() async throws {
        // Every seed & acceptance fixture must declare .full and open directly without refetching.
        var fixtures = ReaderPodAppStore.sampleItems
        #if DEBUG
        fixtures.append(ReaderContinuityAcceptanceSeed.makeSeedItem())
        fixtures.append(ReaderNativeAcceptanceSeed.makeSeedItem())
        #endif
        for fixture in fixtures {
            XCTAssertEqual(fixture.bodyCompleteness, .full, "Seed fixture \(fixture.id) must declare bodyCompleteness == .full")
            let proseCount = fixture.blocks.filter {
                $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
            }.count
            let action = BodyCompletenessPolicy.decideReaderOpenAction(
                accessState: fixture.accessState,
                bodyCompleteness: fixture.bodyCompleteness,
                importStatus: fixture.importStatus,
                proseBlockCount: proseCount,
                isTranscriptOrMedia: fixture.isTranscriptItem
            )
            XCTAssertEqual(action, .renderCachedFull, "Seed fixture \(fixture.id) must render immediately without refetch")
        }

        // extractPreviewItem on an unstored full-body item (even with legacy .unknown bodyCompleteness)
        // must resolve completeness and NEVER clobber readable paragraphs with .fetchFailed!
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil, overrideOnboardingCompleted: true)
        var legacyRiver = try XCTUnwrap(ReaderPodAppStore.sampleItems.first(where: { $0.id == "item-queue-4" }))
        legacyRiver.bodyCompleteness = .unknown

        let result = await store.extractPreviewItem(legacyRiver)
        XCTAssertEqual(result.accessState, .publicFull)
        XCTAssertEqual(result.importStatus, "ready")
        XCTAssertEqual(result.blocks.count, legacyRiver.blocks.count)
        XCTAssertNil(result.fallbackReason)
    }

    func testExtractionPipelineSeparatesAdmissionErrorsFromPublisher401AndFallsBackWhenAdmitted() async throws {
        let publicURL = try XCTUnwrap(URL(string: "https://example.org/essays/river"))
        let paywallURL = try XCTUnwrap(URL(string: "https://www.wsj.com/articles/sample"))
        let wrapperURL = try XCTUnwrap(URL(string: "https://apple.news/A1234567890"))
        let directArticle = ExtractedWebArticle(
            title: "River Essay",
            authors: ["Example Author"],
            summary: "Direct summary",
            heroImageURL: nil,
            blocks: [
                ContentBlock(locatorID: "p0", position: 0, blockType: "paragraph", plainText: "First direct paragraph."),
                ContentBlock(locatorID: "p1", position: 1, blockType: "paragraph", plainText: "Second direct paragraph.")
            ],
            estimatedReadingMinutes: 3,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .publicFull
        )

        actor Counter {
            var directCalls = 0
            func increment() { directCalls += 1 }
        }

        // 1. Signed-out / unadmitted session -> .signInRequired (NOT misleading publisher .httpStatus(401)) & 0 direct fetches (ADR-0307).
        let unadmittedCounter = Counter()
        let unadmitted = await LiveWebArticleExtractor.runAdmittedExtractionPipeline(
            url: publicURL,
            requireAdmission: { () async throws -> String in throw URLError(.userAuthenticationRequired) },
            hasAdmission: { _ in false },
            extractViaEdge: { _, _ in nil },
            extractDirect: { _, _ in
                await unadmittedCounter.increment()
                return .success(directArticle)
            }
        )
        XCTAssertEqual(unadmitted, .failure(.signInRequired))
        let unadmittedDirectCalls = await unadmittedCounter.directCalls
        XCTAssertEqual(unadmittedDirectCalls, 0)

        // 2. Admitted session where Edge rejects admission with 401 -> .signInRequired & 0 direct fetches (ADR-0307).
        let edge401Counter = Counter()
        let edge401 = await LiveWebArticleExtractor.runAdmittedExtractionPipeline(
            url: publicURL,
            requireAdmission: { "lease-1" },
            hasAdmission: { _ in true },
            extractViaEdge: { _, _ in throw URLError(.userAuthenticationRequired) },
            extractDirect: { _, _ in
                await edge401Counter.increment()
                return .success(directArticle)
            }
        )
        XCTAssertEqual(edge401, .failure(.signInRequired))
        let edge401DirectCalls = await edge401Counter.directCalls
        XCTAssertEqual(edge401DirectCalls, 0)

        // 3. Admitted session where Edge returns nil (502/503/network) -> direct fallback succeeds.
        let fallbackSuccess = await LiveWebArticleExtractor.runAdmittedExtractionPipeline(
            url: publicURL,
            requireAdmission: { "lease-1" },
            hasAdmission: { _ in true },
            extractViaEdge: { _, _ in nil },
            extractDirect: { _, _ in .success(directArticle) }
        )
        XCTAssertEqual(fallbackSuccess, .success(directArticle))

        // 4. Admitted session where Edge returns fetch_failed on public URL (e.g. datacenter IP blocked) -> direct fallback succeeds.
        let edgeFetchFailed = ExtractedWebArticle(
            title: "Blocked on Edge",
            authors: [],
            summary: "",
            heroImageURL: nil,
            blocks: [],
            estimatedReadingMinutes: 0,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .fetchFailed,
            fallbackReason: "http_403"
        )
        XCTAssertTrue(LiveWebArticleExtractor.shouldFallbackToDirectFetch(afterEdgeResult: edgeFetchFailed, url: publicURL))
        let recoveredFromEdgeBlock = await LiveWebArticleExtractor.runAdmittedExtractionPipeline(
            url: publicURL,
            requireAdmission: { "lease-1" },
            hasAdmission: { _ in true },
            extractViaEdge: { _, _ in edgeFetchFailed },
            extractDirect: { _, _ in .success(directArticle) }
        )
        XCTAssertEqual(recoveredFromEdgeBlock, .success(directArticle))

        // 5. Paywall handoff & Apple News wrapper fetch_failed NEVER trigger direct fallback.
        let paywallPreview = ExtractedWebArticle(
            title: "WSJ Story",
            authors: ["The Wall Street Journal"],
            summary: "",
            heroImageURL: nil,
            blocks: [],
            estimatedReadingMinutes: 0,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .paywallPreview,
            paywallPolicy: "allowlist_handoff"
        )
        XCTAssertFalse(LiveWebArticleExtractor.shouldFallbackToDirectFetch(afterEdgeResult: paywallPreview, url: paywallURL))
        XCTAssertFalse(LiveWebArticleExtractor.shouldFallbackToDirectFetch(afterEdgeResult: edgeFetchFailed, url: wrapperURL))
        XCTAssertFalse(LiveWebArticleExtractor.shouldFallbackToDirectFetch(afterEdgeResult: edgeFetchFailed, url: paywallURL))

        // 6. Upstream publisher HTTP 401 during admitted direct fetch surfaces authentic .httpStatus(401).
        let publisher401 = await LiveWebArticleExtractor.runAdmittedExtractionPipeline(
            url: publicURL,
            requireAdmission: { "lease-1" },
            hasAdmission: { _ in true },
            extractViaEdge: { _, _ in nil },
            extractDirect: { _, _ in .failure(.httpStatus(401)) }
        )
        XCTAssertEqual(publisher401, .failure(.httpStatus(401)))
    }
}
