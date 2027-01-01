import MarkdownUI
import ReaderPodCore
@testable import ReaderPod
import SwiftUI
import UIKit
import XCTest

/// Uber-style deterministic Core UI Snapshot & Contract Regression Test Suite.
///
/// Renders critical SwiftUI components at iPhone 16 Pro width (`393pt`) via `UIHostingController`,
/// verifying non-empty dimensions, non-blank pixel variance (proving views never collapse or render blank),
/// and perceptual pixel diff (`<= 1%`) against golden PNGs in `ios/Tests/__Snapshots__/`.
///
/// Run with `RECORD_SNAPSHOTS=1` to record or intentionally update reference snapshots.
@MainActor
final class ReaderPodSnapshotTests: XCTestCase {
    private let iPhone16ProWidth: CGFloat = 393
    private let iPhone16ProHeight: CGFloat = 852
    private let iPadWidth: CGFloat = 820
    private let iPadHeight: CGFloat = 1180
    private let snapshotScale: CGFloat = 2.0
    private let maxAllowedPixelDiffRatio: Double = 0.01

    private struct SnapshotTraitConfiguration {
        let suffix: String
        let size: CGSize
        let colorScheme: ColorScheme
        let dynamicTypeSize: DynamicTypeSize
        let uiContentSizeCategory: UIContentSizeCategory
        let horizontalSizeClass: UserInterfaceSizeClass
        let uiHorizontalSizeClass: UIUserInterfaceSizeClass

        var readerTheme: ReaderPod.ReaderTheme {
            colorScheme == .dark ? .dark : .paper
        }
    }

    private var defaultIPhoneLightTrait: SnapshotTraitConfiguration {
        SnapshotTraitConfiguration(
            suffix: "iPhone_Light_Default",
            size: CGSize(width: iPhone16ProWidth, height: iPhone16ProHeight),
            colorScheme: .light,
            dynamicTypeSize: .large,
            uiContentSizeCategory: .large,
            horizontalSizeClass: .compact,
            uiHorizontalSizeClass: .compact
        )
    }

    private var multiTraitMatrix: [SnapshotTraitConfiguration] {
        [
            defaultIPhoneLightTrait,
            SnapshotTraitConfiguration(
                suffix: "iPhone_Dark_Default",
                size: CGSize(width: iPhone16ProWidth, height: iPhone16ProHeight),
                colorScheme: .dark,
                dynamicTypeSize: .large,
                uiContentSizeCategory: .large,
                horizontalSizeClass: .compact,
                uiHorizontalSizeClass: .compact
            ),
            SnapshotTraitConfiguration(
                suffix: "iPhone_Light_AX3",
                size: CGSize(width: iPhone16ProWidth, height: iPhone16ProHeight),
                colorScheme: .light,
                dynamicTypeSize: .accessibility3,
                uiContentSizeCategory: .accessibilityExtraExtraExtraLarge,
                horizontalSizeClass: .compact,
                uiHorizontalSizeClass: .compact
            ),
            SnapshotTraitConfiguration(
                suffix: "iPad_Light_Default",
                size: CGSize(width: iPadWidth, height: iPadHeight),
                colorScheme: .light,
                dynamicTypeSize: .large,
                uiContentSizeCategory: .large,
                horizontalSizeClass: .regular,
                uiHorizontalSizeClass: .regular
            ),
            SnapshotTraitConfiguration(
                suffix: "iPad_Dark_AX3",
                size: CGSize(width: iPadWidth, height: iPadHeight),
                colorScheme: .dark,
                dynamicTypeSize: .accessibility3,
                uiContentSizeCategory: .accessibilityExtraExtraExtraLarge,
                horizontalSizeClass: .regular,
                uiHorizontalSizeClass: .regular
            )
        ]
    }

    // MARK: - 1. PaywallPreviewHandoffSection (03G.01)

    func testPaywallPreviewHandoffSectionSnapshot() throws {
        let previewBlocks = [
            ContentBlock(
                locatorID: "p-1",
                position: 0,
                blockType: "paragraph",
                plainText: "Across the Mediterranean and the American Southwest, urban planners are redesigning shaded corridors and reflective streets to keep neighborhoods livable during multi-week heat domes."
            ),
            ContentBlock(
                locatorID: "p-2",
                position: 1,
                blockType: "paragraph",
                plainText: "Early pilot blocks recorded surface temperatures up to twelve degrees cooler at dusk, reshaping how municipal bond budgets prioritize tree canopy alongside transit."
            )
        ]

        let item = makeSampleLibraryItem(
            id: "snap-paywall-preview",
            canonicalURL: "https://www.nytimes.com/2026/01/15/climate/cities-extreme-heat.html",
            sourceDomain: "www.nytimes.com",
            title: "How Cities Rebuild After Extreme Heat",
            authors: ["Jane Doe"],
            accessState: .paywallPreview,
            blocks: previewBlocks
        )

        var appearance = ReaderAppearanceSettings()
        appearance.theme = .paper
        appearance.fontSize = 18

        let view = PaywallPreviewHandoffSection(
            item: item,
            previewBlocks: previewBlocks,
            appearance: appearance,
            theme: .paper,
            onOpenOriginal: {},
            onArchive: {},
            onRemoveFromQueue: {}
        )
        .padding(.horizontal, 20)
        .padding(.vertical, 24)
        .background(Color(uiColor: .systemBackground))

        let image = try renderAndAssertSnapshot(
            view,
            named: "03G01_PaywallPreviewHandoffSection",
            minHeight: 280
        )
        XCTAssertGreaterThanOrEqual(image.size.height, 280)
    }

    // MARK: - 2. PaywallDirectHandoffView (03G.02)

    func testPaywallDirectHandoffViewSnapshot() throws {
        let item = makeSampleLibraryItem(
            id: "snap-paywall-direct",
            canonicalURL: "https://www.wsj.com/tech/global-semiconductor-supply-chain",
            sourceDomain: "www.wsj.com",
            title: "Inside the Global Semiconductor Supply Chain",
            authors: ["Alex Smith"],
            accessState: .paywallPreview,
            blocks: []
        )

        let view = PaywallDirectHandoffView(
            item: item,
            theme: .paper,
            onOpenOriginal: {},
            onKeepInQueue: {}
        )
        .padding(.horizontal, 20)
        .padding(.vertical, 24)
        .background(Color(uiColor: .systemBackground))

        let image = try renderAndAssertSnapshot(
            view,
            named: "03G02_PaywallDirectHandoffView",
            minHeight: 280
        )
        XCTAssertGreaterThanOrEqual(image.size.height, 280)
    }

    // MARK: - 3. ArticleHeroBannerView + FixedAspectImage Cached Immediate Render

    func testArticleHeroBannerCachedImageRendersImmediatelySnapshot() throws {
        let heroURL = try XCTUnwrap(URL(string: "https://cdn.readerpod.test/snapshots/hero-harbor.png"))
        let syntheticHero = makeDeterministicHeroImage(size: CGSize(width: 600, height: 360))
        RemoteImageCache.shared.seedMemoryCache(syntheticHero, for: heroURL)

        XCTAssertNotNil(
            RemoteImageCache.shared.cachedImage(for: heroURL),
            "Seeded image must be synchronously available in RemoteImageCache for Frame-0 rendering."
        )

        let view = ArticleHeroBannerView(
            url: heroURL,
            caption: "Archival photograph of the harbor at dawn.",
            theme: .paper,
            horizontalPadding: 20
        )
        .padding(.vertical, 16)
        .background(Color(uiColor: .systemBackground))

        let image = try renderAndAssertSnapshot(
            view,
            named: "03A_ArticleHeroBannerCached",
            minHeight: 240
        )

        // Verify the hero banner region (top 230pt) rendered the colorful synthetic image,
        // NOT a blank or solid-gray placeholder.
        let cgImage = try XCTUnwrap(image.cgImage)
        let heroRegionVariance = try computePixelLuminanceStdDev(
            in: cgImage,
            cropRect: CGRect(
                x: 0,
                y: Int(16 * snapshotScale),
                width: cgImage.width,
                height: min(cgImage.height - Int(16 * snapshotScale), Int(220 * snapshotScale))
            )
        )
        XCTAssertGreaterThan(
            heroRegionVariance,
            18.0,
            "Hero image region must display cached pixel variance immediately with zero placeholder collapse."
        )
    }

    func testPortraitAndPanoramicArtworkFillTheHeroWithoutPaintingIntoItsMargins() throws {
        let margin: CGFloat = 20
        for size in [CGSize(width: 180, height: 600), CGSize(width: 900, height: 160)] {
            let url = try XCTUnwrap(URL(string: "https://cdn.readerpod.test/hero-\(Int(size.width)).png"))
            RemoteImageCache.shared.seedMemoryCache(makeDeterministicHeroImage(size: size), for: url)
            for trait in multiTraitMatrix {
                let banner = ArticleHeroBannerView(url: url, caption: nil, theme: trait.readerTheme, horizontalPadding: margin)
                    .padding(margin)
                    .background(Color.black)
                    .frame(width: trait.size.width)
                    .environment(\.colorScheme, trait.colorScheme)
                    .environment(\.dynamicTypeSize, trait.dynamicTypeSize)
                    .environment(\.horizontalSizeClass, trait.horizontalSizeClass)
                let renderer = ImageRenderer(content: banner)
                renderer.scale = snapshotScale
                let pixels = try XCTUnwrap(renderer.cgImage)
                let bytes = try rgbaBytes(for: pixels)
                let middleX = pixels.width / 2
                let middleY = pixels.height / 2
                let inset = Int(margin * snapshotScale)
                let context = "\(size) at \(trait.suffix)"
                let attachment = XCTAttachment(image: UIImage(cgImage: pixels))
                attachment.name = "hero_\(Int(size.width))_\(trait.suffix)"
                attachment.lifetime = .keepAlways
                add(attachment)
                guard min(middleX, middleY) > inset * 2 else {
                    return XCTFail("Hero collapsed at \(context)")
                }
                // Probe both axes away from rounded corners. The synthetic photograph has no black pixels.
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let edge = dx == 0 ? middleY : middleX
                    for distance in [inset / 2, inset + inset / 2] {
                        let x = middleX + dx * (edge - distance)
                        let y = middleY + dy * (edge - distance)
                        let offset = (y * pixels.width + x) * 4
                        let rgb = bytes[offset..<(offset + 3)]
                        XCTAssertEqual(rgb.contains { $0 > 5 }, distance > inset, "\(context), pixel \(x),\(y)")
                    }
                }
            }
        }
    }

    // MARK: - 4. FolioMarkdownNormalizer + MarkdownUI CJK Bold

    func testFolioPreservesLiteralLocatorExamplesBesideChineseEmphasis() throws {
        // ADR-0107 moves marker validation upstream. Quoted documentation must survive client rendering.
        for token in ["blk_v1_00025_b494f877", "seg_v1_00002_abcd1234", "BLK_V2_43"] {
            for literal in [token, "(\(token))", "\u{60}\(token)\u{60}"] {
                let markdown = "示例 **「标识符」** \(literal) 仅用于文档。"
                let normalized = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(markdown)
                let rendered = try AttributedString(markdown: normalized)
                let text = String(rendered.characters).replacingOccurrences(of: "\u{200B}", with: "")
                let example = literal.replacingOccurrences(of: "\u{60}", with: "")
                XCTAssertEqual(text, "示例 「标识符」 \(example) 仅用于文档。")
            }
        }
    }

    func testFolioMarkdownNormalizerCJKBoldSnapshot() throws {
        let raw = "让**“Roof Koreans”**成为洛杉矶历史记忆中的关键符号，同时**「城堡法」**也引发讨论。"
        let normalized = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(raw)

        XCTAssertTrue(
            normalized.contains("\u{200B}"),
            "FolioMarkdownNormalizer must insert zero-width space around punctuation inside CJK bold delimiters."
        )

        // Verify CommonMark parser produces clean bold text with ZERO raw `**` tokens.
        let attributed = try AttributedString(
            markdown: normalized,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        )
        let plainRendered = String(attributed.characters).replacingOccurrences(of: "\u{200B}", with: "")
        XCTAssertFalse(
            plainRendered.contains("**"),
            "Rendered CJK bold text must contain zero raw '**' markers; got: \(plainRendered)"
        )
        XCTAssertTrue(
            plainRendered.contains("让“Roof Koreans”成为"),
            "Rendered CJK bold text must preserve the exact phrase; got: \(plainRendered)"
        )

        let view = VStack(alignment: .leading, spacing: 12) {
            Markdown(normalized)
                .markdownTextStyle(\.text) {
                    FontSize(18)
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(Color(uiColor: .systemBackground))

        _ = try renderAndAssertSnapshot(
            view,
            named: "03A_CJKBoldMarkdownUI",
            minHeight: 72
        )
    }

    // MARK: - 5. P1-1 Multi-Trait Matrix (Light + Dark + AX3 + iPhone 393x852 + iPad 820x1180)

    func testPaywallPreviewHandoffSectionMultiTraitMatrix() throws {
        let previewBlocks = [
            ContentBlock(
                locatorID: "p-1",
                position: 0,
                blockType: "paragraph",
                plainText: "Across the Mediterranean and the American Southwest, urban planners are redesigning shaded corridors and reflective streets to keep neighborhoods livable during multi-week heat domes."
            ),
            ContentBlock(
                locatorID: "p-2",
                position: 1,
                blockType: "paragraph",
                plainText: "Early pilot blocks recorded surface temperatures up to twelve degrees cooler at dusk, reshaping how municipal bond budgets prioritize tree canopy alongside transit."
            )
        ]

        let item = makeSampleLibraryItem(
            id: "snap-paywall-preview-matrix",
            canonicalURL: "https://www.nytimes.com/2026/01/15/climate/cities-extreme-heat.html",
            sourceDomain: "www.nytimes.com",
            title: "How Cities Rebuild After Extreme Heat",
            authors: ["Jane Doe"],
            accessState: .paywallPreview,
            blocks: previewBlocks
        )

        for trait in multiTraitMatrix {
            var appearance = ReaderAppearanceSettings()
            appearance.theme = trait.readerTheme
            appearance.fontSize = 18

            let view = PaywallPreviewHandoffSection(
                item: item,
                previewBlocks: previewBlocks,
                appearance: appearance,
                theme: trait.readerTheme,
                onOpenOriginal: {},
                onArchive: {},
                onRemoveFromQueue: {}
            )
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
            .background(Color(uiColor: .systemBackground))

            let image = try renderAndAssertSnapshot(
                view,
                named: "Matrix_PaywallPreviewHandoffSection_\(trait.suffix)",
                minHeight: 280,
                trait: trait
            )
            XCTAssertGreaterThanOrEqual(image.size.height, 280)
        }
    }

    func testPaywallDirectHandoffViewMultiTraitMatrix() throws {
        let item = makeSampleLibraryItem(
            id: "snap-paywall-direct-matrix",
            canonicalURL: "https://www.wsj.com/tech/global-semiconductor-supply-chain",
            sourceDomain: "www.wsj.com",
            title: "Inside the Global Semiconductor Supply Chain",
            authors: ["Alex Smith"],
            accessState: .paywallPreview,
            blocks: []
        )

        for trait in multiTraitMatrix {
            let view = PaywallDirectHandoffView(
                item: item,
                theme: trait.readerTheme,
                onOpenOriginal: {},
                onKeepInQueue: {}
            )
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
            .background(Color(uiColor: .systemBackground))

            let image = try renderAndAssertSnapshot(
                view,
                named: "Matrix_PaywallDirectHandoffView_\(trait.suffix)",
                minHeight: 280,
                trait: trait
            )
            XCTAssertGreaterThanOrEqual(image.size.height, 280)
        }
    }

    func testArticleHeroBannerViewMultiTraitMatrix() throws {
        let heroURL = try XCTUnwrap(URL(string: "https://cdn.readerpod.test/snapshots/hero-harbor-matrix.png"))
        let syntheticHero = makeDeterministicHeroImage(size: CGSize(width: 820, height: 460))
        RemoteImageCache.shared.seedMemoryCache(syntheticHero, for: heroURL)

        for trait in multiTraitMatrix {
            let view = ArticleHeroBannerView(
                url: heroURL,
                caption: "Archival photograph of the harbor at dawn.",
                theme: trait.readerTheme,
                horizontalPadding: 20
            )
            .padding(.vertical, 16)
            .background(Color(uiColor: .systemBackground))

            let image = try renderAndAssertSnapshot(
                view,
                named: "Matrix_ArticleHeroBannerView_\(trait.suffix)",
                minHeight: 240,
                trait: trait
            )
            XCTAssertGreaterThanOrEqual(image.size.height, 240)
        }
    }

    func testFolioSheetViewCJKMarkdownMultiTraitMatrix() throws {
        let blocks = [
            ContentBlock(
                locatorID: "p-1",
                position: 0,
                blockType: "paragraph",
                plainText: "In 1992, shopkeepers in Los Angeles became an enduring historical symbol while debates over self-defense statutes reshaped urban policy."
            )
        ]
        let item = makeSampleLibraryItem(
            id: "snap-folio-cjk-matrix",
            canonicalURL: "https://example.com/essays/la-history-cjk",
            sourceDomain: "example.com",
            title: "洛杉矶历史记忆与城市治理",
            authors: ["Jane Doe"],
            accessState: .publicFull,
            blocks: blocks
        )

        let database = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(
            database: database,
            seedItems: [item],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.languagePreferences.preferredReadLanguage = .zhHans

        let rawCJKSummary = "这篇文章梳理了**“Roof Koreans”**成为历史记忆关键符号的背景，并讨论**「城堡法」**在现代城市治理中的争议。"
        let normalizedSummary = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(rawCJKSummary)
        ArticleAISummaryCache.shared.set(
            ArticleAISummaryCache.CachedSummary(
                text: normalizedSummary,
                updatedAt: Date(timeIntervalSince1970: 1_735_689_600)
            ),
            for: item,
            language: .zhHans
        )

        for trait in multiTraitMatrix {
            let view = FolioSheetView(
                item: item,
                store: store,
                selectedBlock: blocks.first,
                initialPrompt: nil,
                onJumpToLocator: { _ in }
            )

            let image = try renderAndAssertSnapshot(
                view,
                named: "Matrix_FolioSheetView_CJK_\(trait.suffix)",
                minHeight: 420,
                trait: trait
            )
            XCTAssertGreaterThanOrEqual(image.size.height, 420)
        }
    }

    /// Real shipping SwiftUI views, no live account or purchase. The existing iOS
    /// test bundle stores the images for independent review with the exact build.
    func testOnboardingAndSubscriptionLegibilityAtPhoneSizes() throws {
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), seedItems: [], apiBaseURL: nil)
        #if DEBUG
        store.isDebugProOverrideEnabled = true // Visual fixture for the Active badge, not purchase verification.
        #endif
        let darkAX3 = SnapshotTraitConfiguration(
            suffix: "iPhone_Dark_IncreasedContrast_AX3", size: defaultIPhoneLightTrait.size,
            colorScheme: .dark, dynamicTypeSize: .accessibility3, uiContentSizeCategory: .accessibilityExtraLarge,
            horizontalSizeClass: .compact, uiHorizontalSizeClass: .compact
        )
        for trait in [defaultIPhoneLightTrait, darkAX3] {
            func capture<V: View>(_ view: V, _ name: String) throws {
                let image = try renderSwiftUIView(
                    view, minHeight: trait.size.height, trait: trait,
                    contrast: trait.colorScheme == .dark ? .high : .normal
                )
                let pixels = try XCTUnwrap(image.cgImage)
                XCTAssertGreaterThan(try computePixelLuminanceStdDev(in: pixels), 4, "Empty \(name) surface")
                let attachment = XCTAttachment(image: image)
                attachment.name = "\(name)_\(trait.suffix)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            for (step, name) in [(OnboardingFlowStep.signIn, "SignIn"), (.pickTopics, "Topics"), (.saveFromAnyApp, "Share")] {
                try capture(OnboardingPostCarouselFlow(
                    mode: .getStarted, initialStep: step,
                    onDismissToCarousel: {}, onComplete: {}, onExplorePro: {}
                ), name)
            }
            try capture(NavigationStack { SubscriptionStatusView(store: store) }, "Subscription")
        }
    }

    // Real shipping views in a native test host. The synthetic HTTP transport is
    // scoped to this HN store; Folio views exercise their real offline entry.
    // iPad-sized traits here are not an actual iPad simulator run.
    func testReaderAIRefusalSurfacesNativeTraitAttachments() async throws {
        let base = try XCTUnwrap(URL(string: "https://readerpod.invalid/v1"))
        let hnStore = HackerNewsDiscussionStore {
            ReaderPodAPIClient(
                baseURL: base,
                tokenProvider: StaticAuthTokenProvider(token: "visual-fixture"),
                transport: ReaderAIVisualRefusalTransport(),
                requireAuthToken: true
            )
        }
        let timestamp = Date(timeIntervalSince1970: 1_735_689_600)
        hnStore.story = HNStoryDTO(
            id: 9903491, title: "Reader discussion", url: nil,
            hnURL: "https://news.ycombinator.com/item?id=9903491",
            author: "fixture", points: 12, numComments: 1, createdAt: timestamp
        )
        hnStore.comments = [HNCommentDTO(
            id: 9903492, parentID: nil, author: "fixture",
            text: "The original comment remains readable after the translation request is declined.",
            createdAt: timestamp, depth: 0, childrenCount: 0
        )]
        await hnStore.loadDigestIfNeeded(targetLang: SupportedLanguage.zhHans.rawValue, isOffline: false)
        await hnStore.setCommentLanguageMode(.bilingual, targetLang: SupportedLanguage.zhHans.rawValue, isOffline: false)
        XCTAssertEqual(hnStore.digestErrorMessage, String(localized: "Monthly Folio limit reached"))
        XCTAssertEqual(hnStore.translationErrorMessage, String(localized: "Monthly translation limit reached"))
        XCTAssertNil(hnStore.digestFailure?.recoveryAction(at: Date(), isOffline: false))
        XCTAssertNil(hnStore.translationFailure?.recoveryAction(at: Date(), isOffline: false))
        XCTAssertEqual(hnStore.comments.count, 1)

        for trait in multiTraitMatrix {
            var appearance = ReaderAppearanceSettings()
            appearance.theme = trait.readerTheme
            for (tab, name) in [
                (HackerNewsDiscussionStore.DiscussionTab.digest, "HN_Digest_MonthlyRefusal"),
                (.comments, "HN_Comments_MonthlyRefusal")
            ] {
                hnStore.activeTab = tab
                try captureReaderAIView(
                    HackerNewsDiscussionView(
                        hnStore: hnStore, targetLanguage: .zhHans, appearance: appearance,
                        isOffline: false, onOpenHNURL: { _ in XCTFail("Unexpected external navigation") },
                        onViewPlans: { _ in XCTFail("Unexpected upgrade") }
                    ),
                    name: name, trait: trait, minHeight: trait.size.height
                )
            }

            // No API credentials, no live request and no injected private @State.
            // Each fixture article is unique to avoid the production summary cache.
            let item = makeSampleLibraryItem(
                id: "snap-ai-offline-\(UUID().uuidString)",
                canonicalURL: "https://example.com/fixture/reader-ai-offline",
                sourceDomain: "example.com", title: "A long-form reading fixture",
                authors: ["Fixture"], accessState: .publicFull,
                blocks: [ContentBlock(locatorID: "p-1", position: 0, blockType: "paragraph",
                                      plainText: "Reading takes time, attention and a reliable way to return to a useful passage.")]
            )
            let store = ReaderPodAppStore(
                database: try ReaderPodDatabase.inMemory(), seedItems: [item],
                apiBaseURL: nil, overrideOnboardingCompleted: true
            )
            store.appearance = appearance
            store.isOfflineMode = true
            if trait.suffix == defaultIPhoneLightTrait.suffix {
                // Opening without a failed question still presents the existing
                // contextual offline prompt. No request or private state injection.
                try captureReaderAIView(
                    FolioSheetView(item: item, store: store, onJumpToLocator: { _ in }),
                    name: "Folio_Question_Offline_NoPrompt", trait: trait, minHeight: trait.size.height
                )
            }
            try captureReaderAIView(
                FolioSheetView(item: item, store: store,
                               initialPrompt: "What is the main idea?", onJumpToLocator: { _ in }),
                name: "Folio_Question_Offline", trait: trait, minHeight: trait.size.height
            )
            try captureReaderAIView(
                InlineArticleSummaryCard(item: item, store: store, onCollapse: {})
                    .padding(20).background(Color(uiColor: .systemBackground)),
                name: "Folio_InlineSummary_Offline", trait: trait, minHeight: 180
            )
        }
    }

    func testReaderAISharedRecoveryButtonNativeAttachments() throws {
        let paidLimit = FolioError.fromQuota(.quotaExceeded(
            currentTier: .pro, recommendedUpgradeTier: nil, resetAt: nil,
            retryAfterSeconds: nil, code: "FOLIO_LIMIT_EXCEEDED", serverMessage: nil
        ))
        let explicitTier = FolioError.fromQuota(.tierRequired(
            requiredTier: .plus, currentTier: .free, code: "TIER_REQUIRED", serverMessage: nil
        ))
        let cases: [(FolioError, ReaderTranslationFailureNotice.Action?)] = [
            (paidLimit, nil), (.requestDeclined, nil), (.offline, nil),
            (explicitTier, .viewPlans(.plus)), (.signInRequired(sessionExpired: true), .signIn(again: true)),
            (.accountVerificationUnavailable, .retry)
        ]
        for (failure, action) in cases {
            XCTAssertEqual(failure.recoveryAction(at: Date(), isOffline: false), action)
            XCTAssertNil(failure.recoveryAction(at: Date(), isOffline: true))
        }

        // Actual shared action component, not a replica of a notice/surface.
        for trait in multiTraitMatrix {
            try captureReaderAIView(
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(cases.enumerated()), id: \.offset) { entry in
                        ReaderAIRecoveryButton(
                            failure: entry.element.0, isOffline: false,
                            color: trait.colorScheme == .dark ? .white : .blue,
                            identifier: "visual-action-\(entry.offset)",
                            onAction: { _ in XCTFail("Snapshot must not invoke recovery") }
                        )
                    }
                }
                .padding(20)
                .background(Color(uiColor: .systemBackground)),
                name: "ReaderAI_ActualRecoveryButtons", trait: trait, minHeight: 220
            )
        }
    }

    private func captureReaderAIView<V: View>(
        _ view: V, name: String, trait: SnapshotTraitConfiguration, minHeight: CGFloat
    ) throws {
        let image = try renderAndAssertSnapshot(
            view, named: "ReaderAI_\(name)_\(trait.suffix)", minHeight: minHeight, trait: trait
        )
        let attachment = XCTAttachment(image: image)
        attachment.name = "ReaderAI_\(name)_\(trait.suffix)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private struct ReaderAIVisualRefusalTransport: HTTPTransport, Sendable {
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "readerpod.invalid")
            let reason: String
            if url.path.hasSuffix("/hn/digest") {
                reason = "FOLIO_LIMIT_EXCEEDED"
            } else if url.path.hasSuffix("/hn/translate-comments") {
                reason = "TRANSLATION_LIMIT_EXCEEDED"
            } else {
                throw URLError(.unsupportedURL)
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "code": "QUOTA_EXCEEDED", "reason": reason,
                "current_tier": "pro", "message": "opaque diagnostic must not appear"
            ])
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: 402, httpVersion: nil, headerFields: nil
            ))
            return (data, response)
        }
    }

    // MARK: - Snapshot Harness

    @discardableResult
    private func renderAndAssertSnapshot<V: View>(
        _ view: V,
        named name: String,
        minHeight: CGFloat,
        colorScheme: ColorScheme = .light,
        trait: SnapshotTraitConfiguration? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> UIImage {
        let resolvedTrait = trait ?? SnapshotTraitConfiguration(
            suffix: "default",
            size: CGSize(width: iPhone16ProWidth, height: iPhone16ProHeight),
            colorScheme: colorScheme,
            dynamicTypeSize: .large,
            uiContentSizeCategory: .large,
            horizontalSizeClass: .compact,
            uiHorizontalSizeClass: .compact
        )
        let image = try renderSwiftUIView(view, minHeight: minHeight, trait: resolvedTrait)
        let cgImage = try XCTUnwrap(image.cgImage, "Rendered snapshot CGImage must not be nil.", file: file, line: line)

        let expectedPixelWidth = Int(resolvedTrait.size.width * snapshotScale)
        XCTAssertEqual(
            cgImage.width,
            expectedPixelWidth,
            "Snapshot width must match target width (\(expectedPixelWidth)px @2x).",
            file: file,
            line: line
        )
        XCTAssertGreaterThanOrEqual(
            cgImage.height,
            Int(minHeight * snapshotScale),
            "Snapshot height collapsed below minimum threshold.",
            file: file,
            line: line
        )

        let stdDev = try computePixelLuminanceStdDev(in: cgImage)
        XCTAssertGreaterThan(
            stdDev,
            4.0,
            "Rendered snapshot appears blank or flat (luminance stdDev=\(stdDev)).",
            file: file,
            line: line
        )

        let snapshotURL = snapshotFileURL(named: name, testFile: file)
        let shouldRecord = ProcessInfo.processInfo.environment["RECORD_SNAPSHOTS"] == "1"

        if shouldRecord {
            try FileManager.default.createDirectory(
                at: snapshotURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let pngData = try XCTUnwrap(image.pngData(), "Failed to encode snapshot PNG.", file: file, line: line)
            try pngData.write(to: snapshotURL, options: .atomic)
            return image
        }

        if FileManager.default.fileExists(atPath: snapshotURL.path) {
            let referenceData = try Data(contentsOf: snapshotURL)
            let referenceImage = try XCTUnwrap(UIImage(data: referenceData), "Failed to decode reference snapshot PNG.", file: file, line: line)
            let referenceCG = try XCTUnwrap(referenceImage.cgImage, "Reference snapshot CGImage nil.", file: file, line: line)

            let diffRatio = try computePerceptualDiffRatio(actual: cgImage, reference: referenceCG)
            XCTAssertLessThanOrEqual(
                diffRatio,
                maxAllowedPixelDiffRatio,
                "Snapshot '\(name)' drifted by \(String(format: "%.2f", diffRatio * 100))% (max allowed: \(String(format: "%.2f", maxAllowedPixelDiffRatio * 100))%). Re-run with RECORD_SNAPSHOTS=1 if intentional.",
                file: file,
                line: line
            )
        }

        return image
    }

    private func renderSwiftUIView<V: View>(
        _ view: V,
        minHeight: CGFloat,
        trait: SnapshotTraitConfiguration,
        contrast: UIAccessibilityContrast = .normal
    ) throws -> UIImage {
        let width = trait.size.width
        let hosting = UIHostingController(
            rootView: view
                .frame(width: width)
                .environment(\.colorScheme, trait.colorScheme)
                .environment(\.dynamicTypeSize, trait.dynamicTypeSize)
                .environment(\.horizontalSizeClass, trait.horizontalSizeClass)
        )
        hosting.overrideUserInterfaceStyle = trait.colorScheme == .dark ? .dark : .light
        hosting.traitOverrides.preferredContentSizeCategory = trait.uiContentSizeCategory
        hosting.traitOverrides.horizontalSizeClass = trait.uiHorizontalSizeClass
        hosting.traitOverrides.accessibilityContrast = contrast
        hosting.view.backgroundColor = .systemBackground

        let measured = hosting.sizeThatFits(
            in: CGSize(width: width, height: .greatestFiniteMagnitude)
        )
        let targetHeight = min(trait.size.height, max(minHeight, ceil(measured.height)))
        let targetSize = CGSize(width: width, height: targetHeight)

        let window = UIWindow(frame: CGRect(origin: .zero, size: targetSize))
        window.overrideUserInterfaceStyle = trait.colorScheme == .dark ? .dark : .light
        window.traitOverrides.preferredContentSizeCategory = trait.uiContentSizeCategory
        window.traitOverrides.horizontalSizeClass = trait.uiHorizontalSizeClass
        window.traitOverrides.accessibilityContrast = contrast
        window.rootViewController = hosting
        window.makeKeyAndVisible()

        hosting.view.frame = CGRect(origin: .zero, size: targetSize)
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let format = UIGraphicsImageRendererFormat()
        format.scale = snapshotScale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let image = renderer.image { _ in
            hosting.view.drawHierarchy(in: hosting.view.bounds, afterScreenUpdates: true)
        }

        window.isHidden = true
        window.rootViewController = nil
        return image
    }

    private func snapshotFileURL(named name: String, testFile: StaticString) -> URL {
        let testFileURL = URL(fileURLWithPath: "\(testFile)")
        return testFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("__Snapshots__", isDirectory: true)
            .appendingPathComponent("\(name).png")
    }

    private func makeDeterministicHeroImage(size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let cg = context.cgContext
            let colors = [
                UIColor(red: 0.12, green: 0.28, blue: 0.48, alpha: 1.0).cgColor,
                UIColor(red: 0.85, green: 0.45, blue: 0.24, alpha: 1.0).cgColor,
                UIColor(red: 0.96, green: 0.84, blue: 0.56, alpha: 1.0).cgColor
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0.0, 0.55, 1.0]
            ) {
                cg.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: size.width, y: size.height),
                    options: []
                )
            }
            UIColor(red: 0.08, green: 0.14, blue: 0.22, alpha: 0.85).setFill()
            cg.fill(CGRect(x: 0, y: size.height * 0.65, width: size.width, height: size.height * 0.35))
            UIColor.white.withAlphaComponent(0.9).setFill()
            cg.fillEllipse(in: CGRect(x: size.width * 0.65, y: size.height * 0.18, width: 64, height: 64))
        }
    }

    func testPlayingArticleArtworkPrefersTheDiscoverCoverOverAnInlineImage() throws {
        let cover = try XCTUnwrap(URL(string: "https://example.com/bridge-cover.jpg"))
        let inline = "https://example.com/other-picture.jpg"
        var item = makeSampleLibraryItem(
            id: "playing-bridge", canonicalURL: "https://example.com/bridge",
            sourceDomain: "example.com", title: "Bridge essay",
            authors: ["Example Writer"], accessState: .publicFull,
            blocks: [ContentBlock(locatorID: "image-1", position: 0, blockType: "image", plainText: "", mediaRef: inline)]
        )
        item.discoveryCoverURL = cover
        XCTAssertEqual(ArticleEditorialMetadata.heroImageURL(for: item), cover)
        item.discoveryCoverURL = nil
        XCTAssertEqual(ArticleEditorialMetadata.heroImageURL(for: item)?.absoluteString, inline)
    }

    private func makeSampleLibraryItem(
        id: String,
        canonicalURL: String,
        sourceDomain: String,
        title: String,
        authors: [String],
        accessState: AccessState,
        blocks: [ContentBlock]
    ) -> LibraryItemViewModel {
        let fixedDate = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01T00:00:00Z
        return LibraryItemViewModel(
            id: id,
            articleID: "article-\(id)",
            sourceType: .web,
            canonicalURL: canonicalURL,
            sourceDomain: sourceDomain,
            title: title,
            authors: authors,
            summary: blocks.first?.plainText ?? "",
            state: .queue,
            queueOrder: 1.0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: accessState,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 6,
            publishedAt: fixedDate,
            savedAt: fixedDate,
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
    }

    private func rgbaBytes(for cgImage: CGImage) throws -> [UInt8] {
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: &buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw NSError(domain: "ReaderPodSnapshotTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to create RGBA CGContext."])
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    private func computePixelLuminanceStdDev(in cgImage: CGImage, cropRect: CGRect? = nil) throws -> Double {
        let targetImage: CGImage
        if let cropRect, let cropped = cgImage.cropping(to: cropRect) {
            targetImage = cropped
        } else {
            targetImage = cgImage
        }

        let bytes = try rgbaBytes(for: targetImage)
        let pixelCount = targetImage.width * targetImage.height
        guard pixelCount > 0 else { return 0 }

        var sum: Double = 0
        var sumSquares: Double = 0
        let stride = 4
        var idx = 0
        while idx + 2 < bytes.count {
            let r = Double(bytes[idx])
            let g = Double(bytes[idx + 1])
            let b = Double(bytes[idx + 2])
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            sum += luma
            sumSquares += luma * luma
            idx += stride
        }

        let mean = sum / Double(pixelCount)
        let variance = max(0, (sumSquares / Double(pixelCount)) - (mean * mean))
        return sqrt(variance)
    }

    private func computePerceptualDiffRatio(actual: CGImage, reference: CGImage) throws -> Double {
        guard actual.width == reference.width, actual.height == reference.height else {
            return 1.0
        }
        let actualBytes = try rgbaBytes(for: actual)
        let refBytes = try rgbaBytes(for: reference)
        let totalPixels = actual.width * actual.height
        guard totalPixels > 0 else { return 0 }

        let channelThreshold: Int = 8
        var diffPixels = 0
        var idx = 0
        while idx + 2 < actualBytes.count {
            let dr = abs(Int(actualBytes[idx]) - Int(refBytes[idx]))
            let dg = abs(Int(actualBytes[idx + 1]) - Int(refBytes[idx + 1]))
            let db = abs(Int(actualBytes[idx + 2]) - Int(refBytes[idx + 2]))
            if max(dr, max(dg, db)) > channelThreshold {
                diffPixels += 1
            }
            idx += 4
        }
        return Double(diffPixels) / Double(totalPixels)
    }

    // MARK: - Table Block Skip & Indexed Annotation Count Regressions

    func testProAutomaticNarrationUsesFirstPremiumInEachSupportedLanguage() throws {
        let suite = "voice-defaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let languageDefaults = [
            "en": "fish_en_aria", "zh-Hans": "fish_yutong", "ja": "fish_ja_yuki",
            "ko": "fish_ko_jihoon", "es": "fish_es_mateo", "fr": "fish_fr_claire"
        ]
        for (language, expected) in languageDefaults {
            let pro = try TTSVoiceCatalog.playbackVoice(
                forLanguageCode: language, accountID: "pro-a", frontierAllowed: true,
                prefersFrontierByDefault: true, defaults: defaults
            ).get()
            XCTAssertEqual(pro.id, expected)
            XCTAssertTrue(pro.supports(languageCode: language))

            for canChooseFrontier in [false, true] {
                // Free/Plus and ReaderPod's built-in trial get a Standard default.
                // A verified Pro introduction uses the Pro branch above, not this built-in trial.
                let standard = try TTSVoiceCatalog.playbackVoice(
                    forLanguageCode: language, accountID: "a", frontierAllowed: canChooseFrontier,
                    prefersFrontierByDefault: false, defaults: defaults
                ).get()
                XCTAssertEqual(standard.provider, .edgeTTS)
            }
        }
        let unavailable = TTSVoiceCatalog.playbackVoice(
            forLanguageCode: "zxx", accountID: "pro-a", frontierAllowed: true,
            prefersFrontierByDefault: true, defaults: defaults
        )
        guard case .failure(.unavailable) = unavailable else {
            return XCTFail("A missing Pro language must not synthesize with a silent Standard fallback.")
        }
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true, "Automatic selections must not write preferences")
    }

    func testTranslatedNarrationUsesItsActualLanguageAndRestoresEnglishPreference() throws {
        let suite = "voice-translation-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let autoDetectKey = "readerpod.customize.ttsAutoDetect"
        let previousAutoDetect = UserDefaults.standard.object(forKey: autoDetectKey)
        UserDefaults.standard.set(true, forKey: autoDetectKey)
        defer { UserDefaults.standard.set(previousAutoDetect, forKey: autoDetectKey) }

        let text = "Readers increasingly prefer quiet vertical queues over algorithmic feeds."
        let translatedBlock = ContentBlock(locatorID: "p1", position: 0, blockType: "paragraph", plainText: text)
        let missingTranslation = ContentBlock(
            locatorID: "p2", position: 1, blockType: "paragraph", plainText: "The article contains another paragraph."
        )
        let controller = AudioPlayerController()
        defer { controller.stop() }
        controller.activeItem = makeSampleLibraryItem(
            id: "voice-translation-fixture",
            canonicalURL: "https://example.com/voice-translation-fixture",
            sourceDomain: "example.com",
            title: "How readers choose their queues",
            authors: [],
            accessState: .publicFull,
            blocks: [translatedBlock, missingTranslation]
        )

        let nova = try XCTUnwrap(TTSVoiceCatalog.voices(forLanguageCode: "en").first(where: { $0.id == "fish_en_nova" }))
        TTSVoiceCatalog.setExplicitVoice(nova, forLanguageCode: "en", accountID: "a", defaults: defaults)
        func selectedVoice(for language: String, canChooseFrontier: Bool = true, proDefault: Bool = true) throws -> TTSVoiceOption {
            try TTSVoiceCatalog.playbackVoice(
                forLanguageCode: language, accountID: "a", frontierAllowed: canChooseFrontier,
                prefersFrontierByDefault: proDefault, defaults: defaults
            ).get()
        }

        XCTAssertEqual(try selectedVoice(for: controller.speechInput(for: translatedBlock).language).id, nova.id)
        controller.syncReadingLanguage(isTranslated: true, targetLanguage: .zhHans)
        let chinese = controller.speechInput(for: translatedBlock)
        XCTAssertEqual(chinese.mode, .translated)
        XCTAssertNotEqual(chinese.text, text)
        XCTAssertEqual(try selectedVoice(for: chinese.language).id, "fish_yutong")
        let pending = controller.speechInput(for: missingTranslation)
        XCTAssertEqual(pending.mode, .original)
        XCTAssertEqual(pending.language, "en")
        XCTAssertEqual(try selectedVoice(for: pending.language).id, nova.id)

        controller.syncReadingLanguage(isTranslated: false, targetLanguage: .zhHans)
        XCTAssertEqual(try selectedVoice(for: controller.speechInput(for: translatedBlock).language).id, nova.id)
        XCTAssertEqual(try selectedVoice(for: "en", proDefault: false).id, nova.id, "Built-in trial may explicitly choose Pro")
        XCTAssertEqual(try selectedVoice(for: "en", canChooseFrontier: false, proDefault: false).provider, .edgeTTS)

    }

    func testOldAutomaticEdgeDoesNotOverrideProAndDeliberateChoiceIsPrivateToAnAccount() throws {
        let suite = "voice-preference-provenance-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacyValues = ["readerpod.audio.voice": "Aria", "readerpod.audio.defaultVoice.en": "edge_en_aria",
                            "readerpod.audio.defaultVoice.zh-Hans": "edge_zh_xiaoxiao"]
        for (key, value) in legacyValues { defaults.set(value, forKey: key) }
        func resolve(
            _ language: String, _ account: String?, pro: Bool = true, mayChoosePro: Bool = true
        ) throws -> TTSVoiceOption {
            try TTSVoiceCatalog.playbackVoice(forLanguageCode: language, accountID: account, frontierAllowed: mayChoosePro,
                                              prefersFrontierByDefault: pro, defaults: defaults).get()
        }
        XCTAssertEqual(try resolve("en", "a").id, "fish_en_aria")
        XCTAssertEqual(try resolve("zh-Hans", "a").id, "fish_yutong")
        XCTAssertNil(defaults.data(forKey: TTSVoiceCatalog.explicitVoicePreferencesKey))

        let catalog = TTSVoiceCatalog.voices(forLanguageCode: "en")
        let standard = try XCTUnwrap(catalog.first(where: { $0.id == "edge_en_guy" }))
        let nova = try XCTUnwrap(catalog.first(where: { $0.id == "fish_en_nova" }))
        TTSVoiceCatalog.setExplicitVoice(standard, forLanguageCode: "en", accountID: "a", defaults: defaults)
        TTSVoiceCatalog.setExplicitVoice(nova, forLanguageCode: "en", accountID: "b", defaults: defaults)
        XCTAssertEqual(try resolve("en", "a").id, standard.id)
        XCTAssertEqual(try resolve("zh-Hans", "a").id, "fish_yutong")
        XCTAssertEqual(try resolve("en", "b", pro: false).id, nova.id, "B explicitly chose Pro during B's built-in trial")
        XCTAssertEqual(try resolve("en", "c", pro: false).provider, .edgeTTS, "Another trial account has no deliberate choice")
        XCTAssertEqual(try resolve("en", nil, pro: false).provider, .edgeTTS)
        XCTAssertEqual(try resolve("en", "b", pro: false, mayChoosePro: false).provider, .edgeTTS)
        for (key, value) in legacyValues { XCTAssertEqual(defaults.string(forKey: key), value) }
    }

    #if DEBUG
    func testBilingualReaderSampleOpensWithoutAPrivateFileOrRefetch() throws {
        let article = try XCTUnwrap(ReaderPodApp.bilingualAcceptanceArticle())
        XCTAssertEqual(article.sourceType, .web)
        XCTAssertNotEqual(article.savedVia, .fileImport)
        let blocks = ArticleReaderView.computeDisplayBlocks(for: article)
        let paragraphs = blocks.filter { $0.blockType == "paragraph" }
        let action = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: article.accessState,
            bodyCompleteness: article.bodyCompleteness,
            importStatus: article.importStatus,
            proseBlockCount: paragraphs.count,
            isTranscriptOrMedia: article.isTranscriptItem
        )
        XCTAssertEqual(action, .renderCachedFull)
        XCTAssertTrue(ArticleReaderView.canRunFullArticleFeatures(for: article, blocks: blocks))
        XCTAssertFalse(paragraphs.isEmpty)
        for block in paragraphs {
            let translation = ArticleTranslationHelper.translatedText(for: block, targetLanguage: .zhHans)
            XCTAssertFalse(translation.isEmpty)
            XCTAssertNotEqual(translation, block.plainText)
        }
    }
    #endif

    func testAudioControlsRejectRepeatAfterKnownVoiceRefusal() {
        let controller = AudioPlayerController()
        controller.activeItem = makeSampleLibraryItem(
            id: "voice-refusal-controls",
            canonicalURL: "https://example.com/voice-refusal-controls",
            sourceDomain: "example.com",
            title: "ReaderPod audio controls",
            authors: ["ReaderPod"],
            accessState: .publicFull,
            blocks: []
        )
        defer { controller.stop() }

        let refusal = AudioPlaybackFailure.admission(
            .tierRequired(requiredTier: .pro, currentTier: .plus, code: "TIER_REQUIRED", serverMessage: nil)
        )
        controller.finishCloudTTSFailure(refusal)
        XCTAssertEqual(controller.playbackFailure?.compactMessage, "ReaderPod Pro required")
        XCTAssertFalse(controller.playbackFailure?.canRetry ?? true)

        // Exercise both user actions wired into the mini and full player.
        controller.retryPlayback()
        controller.togglePlayPause()
        XCTAssertEqual(controller.playbackFailure, refusal)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertFalse(controller.isBuffering)

        controller.finishCloudTTSFailure(.retryable("The connection was interrupted."))
        XCTAssertTrue(controller.playbackFailure?.canRetry ?? false)
        controller.retryPlayback()
        XCTAssertNil(controller.playbackFailure)
    }

    func testSeekingOldArticleSpeechDropsPlaybackBeforeReusingAudio() {
        let controller = AudioPlayerController()
        defer { controller.stop() }
        controller.activeItem = makeSampleLibraryItem(
            id: "old-article-speech",
            canonicalURL: "https://example.com/old-article-speech",
            sourceDomain: "example.com",
            title: "Audio from the previous session",
            authors: [],
            accessState: .publicFull,
            blocks: [ContentBlock(locatorID: "p1", position: 0, blockType: "paragraph", plainText: "Old narration.")]
        )
        controller.articleSpeechLease = .init(subject: "fixture-previous-owner", session: "fixture-old-session", generation: 0)
        controller.isPlaying = true
        controller.elapsedSeconds = 2
        controller.totalSeconds = 4

        controller.seek(to: 3)

        XCTAssertNil(controller.activeItem)
        XCTAssertNil(controller.articleSpeechLease)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.elapsedSeconds, 0)
    }

    func testTableBlocksAreSkippedByTTSAndTranslationAndLanguageDetection() {
        let proseBlock = ContentBlock(
            locatorID: "blk_prose_1",
            position: 0,
            blockType: "paragraph",
            plainText: "Apple Silicon unified memory reduces copy overhead between CPU and GPU."
        )
        let tableBlock = ContentBlock(
            locatorID: "blk_table_1",
            position: 1,
            blockType: "table",
            plainText: "| 模型名称 | 吞吐性能 | 平均延迟 | 综合评分 |\n| --- | ---: | ---: | ---: |\n| 统一内存架构方案一 | 每秒处理两百个样本 | 十四毫秒 | 非常优秀 |\n| 统一内存架构方案二 | 每秒处理三百个样本 | 九毫秒 | 极其出色 |"
        )
        let blocks = [proseBlock, tableBlock]

        // 1. TTS spokenBlocks must exclude table blocks so pipe markup is never read aloud.
        let spoken = AudioPlayerController.filterSpokenBlocks(blocks)
        XCTAssertEqual(spoken.map(\.locatorID), ["blk_prose_1"])

        // 2. Translation eligibility & passthrough helpers must skip table blocks.
        XCTAssertTrue(LiveTranslationCache.isTranslatableBlock(proseBlock))
        XCTAssertFalse(LiveTranslationCache.isTranslatableBlock(tableBlock))
        XCTAssertNil(LiveTranslationCache.shared.translatedText(for: tableBlock, targetLanguage: .zhHans))
        XCTAssertNil(LiveTranslationCache.shared.committedTranslatedText(for: tableBlock, targetLanguage: .zhHans))
        XCTAssertEqual(
            ArticleTranslationHelper.translatedText(for: tableBlock, targetLanguage: .zhHans),
            tableBlock.plainText
        )

        // 3. Offline language detection must ignore table blocks when sampling prose.
        let detected = LanguagePreferences.detectArticleLanguage(
            title: "",
            blocks: [tableBlock, proseBlock]
        )
        XCTAssertEqual(detected, "en")
    }

    func testStoreAnnotationCountIndexMatchesItemAndArticleIDs() throws {
        let item = makeSampleLibraryItem(
            id: "item-indexed-count-1",
            canonicalURL: "https://example.com/indexed-annotations",
            sourceDomain: "example.com",
            title: "Indexed Annotation Count Test",
            authors: ["Alex"],
            accessState: .publicFull,
            blocks: [
                ContentBlock(
                    locatorID: "blk_1",
                    position: 0,
                    blockType: "paragraph",
                    plainText: "Testing O(1) annotation counts for Queue and Archive rows."
                )
            ]
        )
        // Warm up UserDefaults seed version like an earlier test in the same process would,
        // proving explicit `seedItems` are never silently dropped on subsequent in-memory stores.
        _ = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(),
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        let database = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(
            database: database,
            seedItems: [item],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        XCTAssertEqual(store.items.count, 1)
        store.annotations = [
            ReaderAnnotation(
                id: "ann-by-item",
                itemID: item.id,
                articleID: item.articleID,
                articleTitle: item.title,
                sourceDomain: item.sourceDomain,
                locatorID: "blk_1",
                quotedText: "Testing O(1)"
            ),
            ReaderAnnotation(
                id: "ann-by-article",
                itemID: "legacy-other-item-id",
                articleID: item.articleID,
                articleTitle: item.title,
                sourceDomain: item.sourceDomain,
                locatorID: "blk_1",
                quotedText: "Queue and Archive"
            )
        ]

        XCTAssertEqual(store.annotationCount(for: item.id), 2)
        XCTAssertEqual(store.annotationCount(for: "non-existent-item"), 0)
    }

    // MARK: - Paywall HIG, Publisher Identity & Preview Contract Regressions

    func testAppleNewsWSJResolvesRealPublisherAndFiltersInterstitialBoilerplate() throws {
        let legacyAppleNewsWSJ = LibraryItemViewModel(
            id: "legacy-apple-news-wsj",
            articleID: "article-legacy-apple-news-wsj",
            sourceType: .web,
            canonicalURL: "https://apple.news/A_wsj_test_story",
            sourceDomain: "apple.news",
            title: "Analysis | OpenAI and Anthropic Are Threatened by a Mass Shift to Cheap Chinese Models",
            authors: ["The Wall Street Journal"],
            summary: "Subscriber-only article on wsj.com. Continue in Safari with your subscription.",
            state: .queue,
            queueOrder: 1.0,
            isPinned: false,
            isFavorite: false,
            tags: ["ai"],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: "paywall_allowlist_handoff",
            importStatus: "ready",
            estimatedMinutes: 3,
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            savedAt: Date(timeIntervalSince1970: 1_796_800_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(locatorID: "blk_0", position: 0, blockType: "paragraph", plainText: "Apple News"),
                ContentBlock(locatorID: "blk_1", position: 1, blockType: "paragraph", plainText: "Opening story...")
            ],
            transcriptMetadata: nil,
            transcriptSegments: []
        )

        XCTAssertEqual(legacyAppleNewsWSJ.effectivePublisherDomain, "wsj.com")
        XCTAssertEqual(legacyAppleNewsWSJ.effectivePublisherDisplayName, "The Wall Street Journal")
        XCTAssertEqual(legacyAppleNewsWSJ.effectiveBylineDisplay, "The Wall Street Journal")
        XCTAssertFalse(legacyAppleNewsWSJ.shouldDisplayReadingTime)
        XCTAssertEqual(ArticlePublicationMastheadView.resolvedTitle(for: legacyAppleNewsWSJ), "The Wall Street Journal")
        XCTAssertEqual(ArticleEditorialMetadata.displayExcerpt(for: legacyAppleNewsWSJ), "")
        XCTAssertTrue(LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate("Apple News"))
        XCTAssertTrue(LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate("Opening story..."))
        XCTAssertTrue(LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate("Subscriber-only article on wsj.com. Continue in Safari with your subscription."))

        let emptyAuthorAppleNews = LibraryItemViewModel(
            id: "empty-author-apple-news",
            articleID: "article-empty-author-apple-news",
            sourceType: .web,
            canonicalURL: "https://www.wsj.com/tech/ai/test-story",
            sourceDomain: "apple.news",
            title: "Test Story",
            authors: ["Apple News"],
            summary: "",
            state: .queue,
            queueOrder: 1.0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 1,
            publishedAt: nil,
            savedAt: Date(timeIntervalSince1970: 1_796_800_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        XCTAssertEqual(emptyAuthorAppleNews.effectiveBylineDisplay, "The Wall Street Journal")
        XCTAssertFalse(emptyAuthorAppleNews.shouldDisplayReadingTime)

        let wsjURL = try XCTUnwrap(URL(string: "https://www.wsj.com/tech/ai/openai-anthropic-china-ai-model-competition-7ae7665b"))
        let fallbackTitle = LiveWebArticleExtractor.cleanFallbackTitle(for: wsjURL)
        XCTAssertFalse(fallbackTitle.localizedCaseInsensitiveContains("7ae7665b"))
        XCTAssertTrue(LiveWebArticleExtractor.hasOpaqueTrailingSlugHash("Openai Anthropic China Ai Model Competition 7Ae7665B"))
        XCTAssertFalse(LiveWebArticleExtractor.hasOpaqueTrailingSlugHash("OpenAI and Anthropic Are Threatened"))
    }

    func testPublicationBylineKeepsSquareBrandBadgeWhilePersonalAuthorsStayCircular() {
        let wsjWithoutHero = LibraryItemViewModel(
            id: "wsj-no-hero",
            articleID: "article-wsj-no-hero",
            sourceType: .web,
            canonicalURL: "https://www.wsj.com/tech/ai/enterprise-ai-shift",
            sourceDomain: "wsj.com",
            title: "Why Enterprise AI Budgets Are Shifting Toward Open-Weight Models",
            authors: ["The Wall Street Journal"],
            summary: "",
            state: .queue,
            queueOrder: 2.0,
            isPinned: false,
            isFavorite: false,
            tags: ["ai"],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: "paywall_allowlist_handoff",
            importStatus: "ready",
            estimatedMinutes: 1,
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            savedAt: Date(timeIntervalSince1970: 1_796_800_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorAvatarURL: "https://s.wsj.net/media/wsj_square_logo.png"
        )
        let wsjArtwork = ArticleEditorialMetadata.rowArtwork(for: wsjWithoutHero)
        XCTAssertNil(wsjArtwork.url, "Publication byline must fall through to square SourceFaviconView brand badge.")
        XCTAssertFalse(wsjArtwork.isCircular, "Publication logo must never be clipped into a circular portrait.")

        let personalWriter = LibraryItemViewModel(
            id: "pg-essay",
            articleID: "article-pg-essay",
            sourceType: .web,
            canonicalURL: "https://paulgraham.com/think.html",
            sourceDomain: "paulgraham.com",
            title: "How to Think for Yourself",
            authors: ["Paul Graham"],
            summary: "",
            state: .queue,
            queueOrder: 3.0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 17,
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            savedAt: Date(timeIntervalSince1970: 1_796_800_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorAvatarURL: "https://upload.wikimedia.org/wikipedia/commons/e/e3/Paul_Graham_2014.jpg"
        )
        let pgArtwork = ArticleEditorialMetadata.rowArtwork(for: personalWriter)
        XCTAssertNotNil(pgArtwork.url)
        XCTAssertTrue(pgArtwork.isCircular, "Personal author portrait must remain circular.")
    }

    func testDiscoverSixteenByNineGridPairsInTwoColumnsWhileUltrawidePromotes() throws {
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(),
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.discoverAdmissionOverride = { false }
        store.isDebugProOverrideEnabled = true
        store.applyPaidSubscriptionTier(.pro)
        store.dismissedDiscoverTargets = []

        let yaleCoverURL = try XCTUnwrap(URL(string: "https://cdn.readerpod.test/yale-e360-16x9.png"))
        let yaleIconURL = try XCTUnwrap(URL(string: "https://cdn.readerpod.test/yale-e360-icon.png"))
        let bloombergCoverURL = try XCTUnwrap(URL(string: "https://cdn.readerpod.test/bloomberg-16x9.png"))
        let economistBannerURL = try XCTUnwrap(URL(string: "https://cdn.readerpod.test/economist-2to1.png"))
        RemoteImageCache.shared.seedMemoryCache(makeDeterministicHeroImage(size: CGSize(width: 640, height: 360)), for: yaleCoverURL)
        RemoteImageCache.shared.seedMemoryCache(makeDeterministicHeroImage(size: CGSize(width: 64, height: 64)), for: yaleIconURL)
        RemoteImageCache.shared.seedMemoryCache(makeDeterministicHeroImage(size: CGSize(width: 640, height: 360)), for: bloombergCoverURL)
        RemoteImageCache.shared.seedMemoryCache(makeDeterministicHeroImage(size: CGSize(width: 800, height: 400)), for: economistBannerURL)

        let yaleCard = DiscoverCardItem(
            id: "grid-yale-16x9",
            articleID: "art-grid-yale-16x9",
            canonicalURL: "https://e360.yale.edu/features/grid-storage-breakthrough",
            sourceName: "Yale E360",
            sourceDomain: "e360.yale.edu",
            authors: ["Fred Pearce"],
            title: "How Grid-Scale Batteries Are Reshaping Power Networks",
            summary: "Long-duration storage is rapidly replacing peaking fossil plants across major grids.",
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: 12,
            coverImageURL: yaleCoverURL.absoluteString,
            coverImageWidth: 1600,
            coverImageHeight: 900,
            coverImageAspectRatio: 16.0 / 9.0,
            editorialTone: .sage,
            topics: ["climate"],
            reasonKind: .editorialPick,
            reasonLabel: "Deep Reads",
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            blocks: [],
            publisherIconURL: yaleIconURL.absoluteString
        )
        let bloombergCard = DiscoverCardItem(
            id: "grid-bloomberg-16x9",
            articleID: "art-grid-bloomberg-16x9",
            canonicalURL: "https://www.bloomberg.com/news/articles/2026-12-23/semiconductor-fabs",
            sourceName: "Bloomberg",
            sourceDomain: "bloomberg.com",
            authors: ["Ian King"],
            title: "Inside the Race to Build Next-Generation Chip Fabs",
            summary: "Public filings reveal accelerating capital investment in advanced lithography.",
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: 11,
            coverImageURL: bloombergCoverURL.absoluteString,
            coverImageWidth: 1600,
            coverImageHeight: 900,
            coverImageAspectRatio: 16.0 / 9.0,
            editorialTone: .navy,
            topics: ["tech"],
            reasonKind: .editorialPick,
            reasonLabel: "Deep Reads",
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            blocks: []
        )
        let economistWideCard = DiscoverCardItem(
            id: "grid-economist-wide",
            articleID: "art-grid-economist-wide",
            canonicalURL: "https://www.economist.com/science-and-technology/2026/12/23/fusion-magnets",
            sourceName: "The Economist",
            sourceDomain: "economist.com",
            authors: ["Science Desk"],
            title: "High-Temperature Superconductors Enter Industrial Scale",
            summary: "Ultrawide editorial feature banner demonstrating >= 1.9 full-width promotion.",
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: 10,
            coverImageURL: economistBannerURL.absoluteString,
            coverImageWidth: 1600,
            coverImageHeight: 800,
            coverImageAspectRatio: 2.0,
            editorialTone: .slate,
            topics: ["science"],
            reasonKind: .editorialPick,
            reasonLabel: "Deep Reads",
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            blocks: []
        )

        XCTAssertFalse(yaleCard.isWideBannerArtwork)
        XCTAssertFalse(bloombergCard.isWideBannerArtwork)
        XCTAssertTrue(economistWideCard.isWideBannerArtwork)

        let plannedRows = DiscoverAdaptiveLayoutPlanner.planRows(
            cards: [yaleCard, bloombergCard, economistWideCard],
            sectionSlug: "deep_reads",
            isRegularWidth: false
        )
        XCTAssertEqual(plannedRows.count, 2)
        if case .editorialPair(let left, let right, _) = plannedRows[0] {
            XCTAssertEqual(left.id, yaleCard.id)
            XCTAssertEqual(right.id, bloombergCard.id)
        } else {
            XCTFail("Expected 16:9 cards to pair in a 2-column .editorialPair row")
        }
        if case .wideFeature(let wide, _, let isLead) = plannedRows[1] {
            XCTAssertEqual(wide.id, economistWideCard.id)
            XCTAssertFalse(isLead)
        } else {
            XCTFail("Expected 2.0 ultrawide banner to promote into .wideFeature")
        }

        store.liveDiscoverSections = [
            LiveDiscoverSectionModel(
                slug: "deep_reads",
                title: "Deep Reads",
                subtitle: "Long-form essays",
                isPersonalized: false,
                hasMore: false,
                items: [yaleCard, bloombergCard, economistWideCard]
            )
        ]

        for trait in multiTraitMatrix {
            let rendered = try renderSwiftUIView(
                NavigationStack {
                    DiscoverView(store: store)
                },
                minHeight: trait.size.height,
                trait: trait
            )
            let cgImage = try XCTUnwrap(rendered.cgImage)
            let variance = try computePixelLuminanceStdDev(
                in: cgImage,
                cropRect: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
            )
            XCTAssertGreaterThan(variance, 10.0, "Discover 2-column grid must render visible content at \(trait.suffix)")
            let attachment = XCTAttachment(image: rendered)
            attachment.name = "discover_2col_16x9_\(trait.suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

final class DiscoverBylineSemanticsTests: XCTestCase {
    func testUnknownBylineDoesNotBecomeMutableAuthor() {
        let card = LiveDiscoverCard(
            catalogItemID: "catalog-hn-1",
            articleID: "article-hn-1",
            canonicalURL: "https://www.bbc.com/news/articles/example",
            title: "Recovered original article",
            summary: "",
            authors: [],
            sourceName: "Hacker News",
            sourceDomain: "bbc.com",
            topics: ["tech"],
            publishedAt: "2026-12-10T00:00:00Z"
        )

        let item = card.toDiscoverCardItem(index: 0)

        XCTAssertTrue(item.authors.isEmpty, "unknown authorship must stay empty instead of using the discovery channel as a mutable author")
        XCTAssertEqual(item.primaryAuthor, "Hacker News", "presentation may still use the source label as display fallback")
    }

    func testCompactSourceLabelUsesPublisherRatherThanIndividualAuthor() {
        let card = LiveDiscoverCard(
            catalogItemID: "catalog-pragmatic-1",
            articleID: "article-pragmatic-1",
            canonicalURL: "https://newsletter.pragmaticengineer.com/p/building-a-bare-metal-cloud-provider",
            title: "Building a bare-metal cloud provider with 48 people",
            summary: "",
            authors: ["Gergely Orosz"],
            sourceName: "The Pragmatic Engineer",
            sourceDomain: "newsletter.pragmaticengineer.com",
            publisherSiteName: "The Pragmatic Engineer"
        ).toDiscoverCardItem(index: 0)

        XCTAssertEqual(
            DiscoverEditorialCardView.compactSourceLabel(for: card),
            "The Pragmatic Engineer"
        )
    }

    func testCompactSourceLabelDoesNotDuplicateSourceFallbackWhenAuthorUnknown() {
        let card = LiveDiscoverCard(
            catalogItemID: "catalog-hn-2",
            articleID: "article-hn-2",
            canonicalURL: "https://example.com/story",
            title: "Unknown author story",
            summary: "",
            authors: [],
            sourceName: "Hacker News",
            sourceDomain: "example.com"
        ).toDiscoverCardItem(index: 0)

        XCTAssertEqual(DiscoverEditorialCardView.compactSourceLabel(for: card), "Hacker News")
    }
}

@MainActor
final class DiscoverPublicationTimeTests: XCTestCase {
    private func decodeCard(publication: Any? = nil) throws -> LiveDiscoverCard {
        var payload: [String: Any] = [
            "id": "fixture-story", "url": "https://writer.example/story", "title": "Fixture"
        ]
        payload["published_at"] = publication
        return try JSONDecoder().decode(
            LiveDiscoverCard.self, from: JSONSerialization.data(withJSONObject: payload)
        )
    }

    func testUnknownPublicationDateIsNotMadeUpInDiscoverOrReaderPreview() throws {
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        for publication: Any? in [nil, NSNull(), "", "not a date"] {
            let card = try decodeCard(publication: publication)
            XCTAssertNil(card.publishedAt)
            let restored = try JSONDecoder().decode(LiveDiscoverCard.self, from: JSONEncoder().encode(card))
            XCTAssertNil(restored.publishedAt)
            let item = restored.toDiscoverCardItem(index: 0)
            XCTAssertEqual(item.publishedAt, .distantPast)
            XCTAssertNil(store.makePreviewItem(from: item).publishedAt)
        }
    }

    func testValidSourceTimestampsRoundTripWithAndWithoutFractionalSeconds() throws {
        for (timestamp, fractionalSeconds) in [
            ("2020-01-01T00:00:00Z", 0.0), ("2020-01-01T00:00:00.125Z", 0.125)
        ] {
            let expected = Date(timeIntervalSince1970: 1_577_836_800 + fractionalSeconds)
            let card = try decodeCard(publication: timestamp)
            let restored = try JSONDecoder().decode(LiveDiscoverCard.self, from: JSONEncoder().encode(card))
            XCTAssertEqual(restored.publishedAt, expected)
            XCTAssertEqual(restored.toDiscoverCardItem(index: 0).publishedAt, expected)
        }
    }
}

@MainActor
final class ReaderTranslationTriggerBoundaryTests: XCTestCase {
    private func withIsolatedTranslationDefaults(_ body: () -> Void) {
        let defaults = UserDefaults.standard
        let savedPreferredLayout = defaults.string(forKey: ReaderTranslationPolicy.preferredLayoutDefaultsKey)
        let savedDisabledLanguages = defaults.stringArray(forKey: ReaderTranslationPolicy.disabledAutoTranslateLanguagesKey)
        let savedEnabledLanguages = defaults.stringArray(forKey: ReaderTranslationPolicy.enabledAutoTranslateLanguagesKey)
        ReaderTranslationPolicy.clearPerLanguageOverrides()
        ReaderTranslationPolicy.setPreferredTranslationLayout(.bilingual)
        defer {
            ReaderTranslationPolicy.clearPerLanguageOverrides()
            if let savedPreferredLayout {
                defaults.set(savedPreferredLayout, forKey: ReaderTranslationPolicy.preferredLayoutDefaultsKey)
            } else {
                defaults.removeObject(forKey: ReaderTranslationPolicy.preferredLayoutDefaultsKey)
            }
            if let savedDisabledLanguages {
                defaults.set(savedDisabledLanguages, forKey: ReaderTranslationPolicy.disabledAutoTranslateLanguagesKey)
            } else {
                defaults.removeObject(forKey: ReaderTranslationPolicy.disabledAutoTranslateLanguagesKey)
            }
            if let savedEnabledLanguages {
                defaults.set(savedEnabledLanguages, forKey: ReaderTranslationPolicy.enabledAutoTranslateLanguagesKey)
            } else {
                defaults.removeObject(forKey: ReaderTranslationPolicy.enabledAutoTranslateLanguagesKey)
            }
        }
        body()
    }

    func testTranslationGenerationRequiresExplicitApprovalEvenInTranslatedDisplayMode() {
        XCTAssertFalse(
            ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                translationGenerationApproved: false,
                languageMode: .fullTranslation,
                needsTranslation: true
            ),
            "Unapproved translated display mode must never start network generation on refresh/sync."
        )
        XCTAssertFalse(
            ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                translationGenerationApproved: true,
                languageMode: .original,
                needsTranslation: true
            )
        )
        XCTAssertFalse(
            ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                translationGenerationApproved: true,
                languageMode: .bilingual,
                needsTranslation: false
            )
        )
        XCTAssertTrue(
            ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                translationGenerationApproved: true,
                languageMode: .bilingual,
                needsTranslation: true
            ),
            "After explicit Translate or foreground opt-in Auto-Translate, lazy continuation in the same translation session remains allowed."
        )
    }

    func testDefaultAutoTranslateOffNeverGeneratesOnArticleOpen() {
        withIsolatedTranslationDefaults {
            XCTAssertFalse(
                LanguageAudioPreferences().autoTranslateArticles,
                "Auto-Translate must remain OFF by default so new users never incur implicit translation calls."
            )
            let decision = ReaderTranslationPolicy.resolveInitialOpenDecision(
                articleLanguage: "en",
                targetLanguage: .zhHans,
                globalAutoTranslate: false,
                currentMode: .original,
                hasUserDisabledTranslation: false,
                canRunFullArticleFeatures: true,
                hasPlaceholderOnlyBlocks: false
            )
            XCTAssertEqual(decision, .init(displayMode: .original, authorizesTranslationGeneration: false))
            XCTAssertFalse(
                ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                    translationGenerationApproved: decision.authorizesTranslationGeneration,
                    languageMode: decision.displayMode,
                    needsTranslation: true
                )
            )
        }
    }

    func testExplicitGlobalAutoTranslateEntersPreferredLayoutAndAuthorizesForegroundGeneration() {
        withIsolatedTranslationDefaults {
            for preferredLayout in [ReaderLanguageMode.bilingual, .fullTranslation] {
                ReaderTranslationPolicy.setPreferredTranslationLayout(preferredLayout)
                let decision = ReaderTranslationPolicy.resolveInitialOpenDecision(
                    articleLanguage: "en",
                    targetLanguage: .zhHans,
                    globalAutoTranslate: true,
                    currentMode: .original,
                    hasUserDisabledTranslation: false,
                    canRunFullArticleFeatures: true,
                    hasPlaceholderOnlyBlocks: false
                )
                XCTAssertEqual(
                    decision,
                    .init(displayMode: preferredLayout, authorizesTranslationGeneration: true),
                    "Explicit global Auto-Translate opt-in must enter \(preferredLayout.rawValue) and authorize foreground translation on foreign prose open."
                )
                XCTAssertTrue(
                    ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                        translationGenerationApproved: decision.authorizesTranslationGeneration,
                        languageMode: decision.displayMode,
                        needsTranslation: true
                    )
                )
            }
        }
    }

    func testPerLanguageOptInAuthorizesOnlySelectedSourceLanguageWhenGlobalIsOff() {
        withIsolatedTranslationDefaults {
            ReaderTranslationPolicy.setPreferredTranslationLayout(.fullTranslation)
            ReaderTranslationPolicy.setAutoTranslate(true, for: "en")

            let englishDecision = ReaderTranslationPolicy.resolveInitialOpenDecision(
                articleLanguage: "en",
                targetLanguage: .zhHans,
                globalAutoTranslate: false,
                currentMode: .original,
                hasUserDisabledTranslation: false,
                canRunFullArticleFeatures: true,
                hasPlaceholderOnlyBlocks: false
            )
            XCTAssertEqual(
                englishDecision,
                .init(displayMode: .fullTranslation, authorizesTranslationGeneration: true)
            )

            let frenchDecision = ReaderTranslationPolicy.resolveInitialOpenDecision(
                articleLanguage: "fr",
                targetLanguage: .zhHans,
                globalAutoTranslate: false,
                currentMode: .original,
                hasUserDisabledTranslation: false,
                canRunFullArticleFeatures: true,
                hasPlaceholderOnlyBlocks: false
            )
            XCTAssertEqual(
                frenchDecision,
                .init(displayMode: .original, authorizesTranslationGeneration: false)
            )
        }
    }

    func testPerLanguageDisableOverrideBlocksAutoTranslateEvenWhenGlobalIsOn() {
        withIsolatedTranslationDefaults {
            ReaderTranslationPolicy.setPreferredTranslationLayout(.bilingual)
            ReaderTranslationPolicy.setAutoTranslate(false, for: "en")

            let englishDecision = ReaderTranslationPolicy.resolveInitialOpenDecision(
                articleLanguage: "en",
                targetLanguage: .zhHans,
                globalAutoTranslate: true,
                currentMode: .original,
                hasUserDisabledTranslation: false,
                canRunFullArticleFeatures: true,
                hasPlaceholderOnlyBlocks: false
            )
            XCTAssertEqual(
                englishDecision,
                .init(displayMode: .original, authorizesTranslationGeneration: false),
                "Explicit per-language opt-out must override global Auto-Translate."
            )

            let japaneseDecision = ReaderTranslationPolicy.resolveInitialOpenDecision(
                articleLanguage: "ja",
                targetLanguage: .zhHans,
                globalAutoTranslate: true,
                currentMode: .original,
                hasUserDisabledTranslation: false,
                canRunFullArticleFeatures: true,
                hasPlaceholderOnlyBlocks: false
            )
            XCTAssertEqual(
                japaneseDecision,
                .init(displayMode: .bilingual, authorizesTranslationGeneration: true)
            )
        }
    }

    func testSameLanguageUserDisablePaywallAndPlaceholderBlocksNeverAuthorizeAutoTranslate() {
        withIsolatedTranslationDefaults {
            // 1. Same-language article
            XCTAssertEqual(
                ReaderTranslationPolicy.resolveInitialOpenDecision(
                    articleLanguage: "zh-Hans",
                    targetLanguage: .zhHans,
                    globalAutoTranslate: true,
                    currentMode: .original,
                    hasUserDisabledTranslation: false,
                    canRunFullArticleFeatures: true,
                    hasPlaceholderOnlyBlocks: false
                ),
                .init(displayMode: .original, authorizesTranslationGeneration: false)
            )

            // 2. User manually disabled translation on this article
            XCTAssertEqual(
                ReaderTranslationPolicy.resolveInitialOpenDecision(
                    articleLanguage: "en",
                    targetLanguage: .zhHans,
                    globalAutoTranslate: true,
                    currentMode: .original,
                    hasUserDisabledTranslation: true,
                    canRunFullArticleFeatures: true,
                    hasPlaceholderOnlyBlocks: false
                ),
                .init(displayMode: .original, authorizesTranslationGeneration: false)
            )

            // 3. Paywall preview / non-prose article
            XCTAssertEqual(
                ReaderTranslationPolicy.resolveInitialOpenDecision(
                    articleLanguage: "en",
                    targetLanguage: .zhHans,
                    globalAutoTranslate: true,
                    currentMode: .original,
                    hasUserDisabledTranslation: false,
                    canRunFullArticleFeatures: false,
                    hasPlaceholderOnlyBlocks: false
                ),
                .init(displayMode: .original, authorizesTranslationGeneration: false)
            )

            // 4. Placeholder-only blocks (queued/failed/summary stub)
            XCTAssertEqual(
                ReaderTranslationPolicy.resolveInitialOpenDecision(
                    articleLanguage: "en",
                    targetLanguage: .zhHans,
                    globalAutoTranslate: true,
                    currentMode: .original,
                    hasUserDisabledTranslation: false,
                    canRunFullArticleFeatures: true,
                    hasPlaceholderOnlyBlocks: true
                ),
                .init(displayMode: .original, authorizesTranslationGeneration: false)
            )

            // 5. Undetermined language fails closed
            XCTAssertEqual(
                ReaderTranslationPolicy.resolveInitialOpenDecision(
                    articleLanguage: "und",
                    targetLanguage: .zhHans,
                    globalAutoTranslate: true,
                    currentMode: .original,
                    hasUserDisabledTranslation: false,
                    canRunFullArticleFeatures: true,
                    hasPlaceholderOnlyBlocks: false
                ),
                .init(displayMode: .original, authorizesTranslationGeneration: false)
            )

            // 6. Existing translated display mode (e.g. cached fixture) does not spuriously authorize network generation
            XCTAssertEqual(
                ReaderTranslationPolicy.resolveInitialOpenDecision(
                    articleLanguage: "en",
                    targetLanguage: .zhHans,
                    globalAutoTranslate: false,
                    currentMode: .bilingual,
                    hasUserDisabledTranslation: false,
                    canRunFullArticleFeatures: true,
                    hasPlaceholderOnlyBlocks: false
                ),
                .init(displayMode: .bilingual, authorizesTranslationGeneration: false)
            )
        }
    }

    func testCacheOnlyTargetLanguageChangeFallsBackToOriginalWhenUncached() {
        XCTAssertEqual(
            ReaderTranslationPolicy.cacheOnlyDisplayModeAfterTargetLanguageChange(
                currentMode: .fullTranslation,
                needsTranslation: true,
                hasCompleteCachedTranslation: false
            ),
            .original,
            "A preference/sync target-language change must not leave uncached original text inside translated layout."
        )
        XCTAssertEqual(
            ReaderTranslationPolicy.cacheOnlyDisplayModeAfterTargetLanguageChange(
                currentMode: .bilingual,
                needsTranslation: true,
                hasCompleteCachedTranslation: true
            ),
            .bilingual,
            "A complete saved translation may continue to be displayed after the target changes."
        )
        XCTAssertEqual(
            ReaderTranslationPolicy.cacheOnlyDisplayModeAfterTargetLanguageChange(
                currentMode: .fullTranslation,
                needsTranslation: false,
                hasCompleteCachedTranslation: true
            ),
            .original
        )
    }

    func testCacheCompletenessCheckRequiresCachedTitleAndEveryBlock() {
        let blocks = [
            ContentBlock(
                locatorID: "blk_test_cached_1",
                position: 0,
                blockType: "paragraph",
                plainText: "The four steps are simple: choose a field, learn enough to get to the frontier, notice gaps, and explore promising ones."
            ),
            ContentBlock(
                locatorID: "blk_test_cached_2",
                position: 1,
                blockType: "paragraph",
                plainText: "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to."
            ),
        ]

        XCTAssertTrue(
            ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: "article-cache-complete",
                title: "How to Do Great Work",
                blocks: blocks,
                targetLanguage: .zhHans
            ),
            "A fully cached/offline translation satisfies cache-only display after an external target-language sync."
        )
        XCTAssertFalse(
            ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: "article-cache-miss-title",
                title: "A title with no cached translation",
                blocks: blocks,
                targetLanguage: .zhHans
            ),
            "A missing title translation fails closed for cache-only display."
        )
    }

    func testCacheCompletenessCheckRejectsAnyUncachedBodyBlock() {
        let blocks = [
            ContentBlock(
                locatorID: "blk_test_cached_3",
                position: 0,
                blockType: "paragraph",
                plainText: "The four steps are simple: choose a field, learn enough to get to the frontier, notice gaps, and explore promising ones."
            ),
            ContentBlock(
                locatorID: "blk_test_uncached_4",
                position: 1,
                blockType: "paragraph",
                plainText: "This paragraph has no authorized cached translation."
            ),
        ]

        XCTAssertFalse(
            ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: "article-cache-miss-block",
                title: "How to Do Great Work",
                blocks: blocks,
                targetLanguage: .zhHans
            ),
            "Even one uncached body block fails closed for cache-only display."
        )
    }
}

@MainActor
final class AccountErasureAcknowledgementTests: XCTestCase {
    func testOnlyTheCompletedServerDeletionEndsTheSession() {
        for (payload, confirmed) in [
            (#"{"status":"completed","receipt":{"clerk_deleted":true}}"#, true),
            (#"{"status":"pending","receipt":{"clerk_deleted":true}}"#, false),
            (#"{"status":"completed","receipt":{"clerk_deleted":false}}"#, false),
            (#"{"status":"completed","receipt":null}"#, false),
            ("{}", false)
        ] {
            XCTAssertEqual(LiveServicesManager.ErasureConfirmation.confirmsDeletion(Data(payload.utf8)), confirmed)
        }
    }
}

extension ReaderPodSnapshotTests {
    private func historyItem(_ index: Int, host: String = "history.example", suffix: String = "") -> LibraryItemViewModel {
        let paragraphs = (0...index).map { position in
            ContentBlock(locatorID: "p-\(position)", position: position, blockType: "paragraph",
                         plainText: "The library keeps the most complete copy of this article. Paragraph \(position).")
        }
        return makeSampleLibraryItem(
            id: "historical-\(host)-\(index)", canonicalURL: "https://\(host)/article\(suffix)",
            sourceDomain: host, title: "Library copy \(index)", authors: ["Alice"], accessState: .publicFull,
            blocks: paragraphs
        )
    }

    func testTrackingVariantsMergeWithoutLosingUserStateAcrossRefreshOrders() throws {
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        let variants = ["/", "?UTM_campaign=share", "?gclid=4", "?ref=home", "?fbclid=5", ""]
        let copies = variants.enumerated().map { index, suffix in
            var item = historyItem(index, suffix: suffix)
            item.isFavorite = index == 0
            item.isPinned = index == 1
            item.note = index == 2 ? "Saved note" : ""
            item.tags = ["shared", "tag-\(index)"]
            item.progressRatio = index == 3 ? 0.8 : 0.2
            return item
        }
        let winner = try XCTUnwrap(copies.last)
        let unrelated = historyItem(0, host: "another.example")
        for rotation in copies.indices {
            let rotated = Array(copies.dropFirst(rotation)) + Array(copies.prefix(rotation))
            for order in [rotated, Array(rotated.reversed())] {
                store.items = [unrelated] + order
                store.selectedArticleID = order.first?.id
                store.deduplicateLibraryItems()
                XCTAssertEqual(store.items.map(\.id), [unrelated.id, winner.id])
                let merged = try XCTUnwrap(store.items.last)
                XCTAssertEqual(merged.blocks, winner.blocks)
                XCTAssertEqual(store.selectedArticleID, winner.id)
                XCTAssertTrue(merged.isFavorite && merged.isPinned)
                XCTAssertEqual(merged.progressRatio, 0.8)
                XCTAssertEqual(merged.note, "Saved note")
                XCTAssertEqual(Set(merged.tags), Set(copies.flatMap(\.tags)))
                XCTAssertEqual(merged.tags.count, variants.count + 1)
                let previous = store.items
                store.deduplicateLibraryItems()
                XCTAssertEqual(store.items, previous)
            }
        }
    }

    func testQueueActionsApplyToExactlyTheSelectionAndManualOrderSurvives() throws {
        let key = "readerpod.queue.hasManualOrder"
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        let originals = (0..<5).map { historyItem($0, suffix: "?edition=\($0)") }
        let ids = originals.map(\.id)
        for mask in 0..<(1 << ids.count) {
            let selected = Set(ids.indices.filter { mask & (1 << $0) != 0 }.map { ids[$0] })
            store.items = originals
            for id in selected { store.toggleFavorite(id) }
            store.bulkArchive(selected)
            XCTAssertEqual(Set(store.items.filter(\.isFavorite).map(\.id)), selected)
            XCTAssertEqual(Set(store.items.filter { $0.state == .archive }.map(\.id)), selected)
            store.bulkMoveToQueue(selected)
            for id in selected { store.toggleFavorite(id) }
            XCTAssertTrue(store.items.allSatisfy { $0.state == .queue && !$0.isFavorite })
            let start = mask % ids.count
            store.reorderQueueItems(visibleIDs: ids, from: IndexSet(integer: start), to: ids.count)
            let expected = ids.filter { $0 != ids[start] } + [ids[start]]
            XCTAssertTrue(UserDefaults.standard.bool(forKey: key))
            XCTAssertEqual(store.items.sorted { $0.queueOrder < $1.queueOrder }.map(\.id), expected)
        }
    }

    func testPaywallHandoffPreservesTheExactAppleNewsLinkAndSeparatePublisher() {
        let publisher = "https://history.example/article?id=7"
        let webOnly = [publisher, "https://notapple.news/story", "https://apple.news.example/story"]
        for wrapper in ["apple.news", "WWW.APPLE.NEWS", "edition.apple.news"] {
            let story = "https://\(wrapper)/A_Story-7?edition=2#section"
            let alternate = "https://apple.news/B_other"
            var item = historyItem(1)
            item.accessState = .paywallPreview
            item.originalURL = story
            item.sourceDomain = wrapper
            item.canonicalURL = publisher
            XCTAssertEqual(item.appleNewsURL?.absoluteString, story)
            XCTAssertEqual(item.effectivePublisherDomain, "history.example")
            item.canonicalURL = alternate
            XCTAssertEqual(item.appleNewsURL?.absoluteString, story, "Keep the link that was actually shared")
            for original in webOnly + [""] {
                item.originalURL = original.isEmpty ? nil : original
                item.canonicalURL = story
                XCTAssertEqual(item.appleNewsURL?.absoluteString, story)
                for canonical in webOnly {
                    item.canonicalURL = canonical
                    XCTAssertNil(item.appleNewsURL, "A wrapper hint alone cannot supply an Apple News destination")
                }
            }
        }
    }

    func testWebBodyVersionAndPreviewAreScopedToTheSavedArticle() {
        let previous = historyItem(5)
        for access in AccessState.allCases {
            for source in SavedVia.allCases {
                for index in [0, 5] {
                    var incoming = historyItem(index)
                    incoming.savedVia = source
                    incoming.accessState = access
                    var prior = previous
                    prior.bodyCompleteness = .full
                    prior.contentVersion = 42
                    incoming.keepPreviousWebBody(prior)
                    let matches = index == 5 && source == .manual && access == .publicFull
                    XCTAssertEqual(incoming.blocks, matches ? previous.blocks : [])
                    XCTAssertEqual(incoming.bodyCompleteness, matches ? .full : .unknown)
                    XCTAssertEqual(incoming.contentVersion, matches ? 42 : 1)
                }
            }
            for wrapper in ["apple.news", "www.apple.news"] {
                var item = historyItem(1)
                item.sourceDomain = wrapper
                item.accessState = access
                item.originalURL = "https://\(wrapper)/handoff"
                item.discoveryCoverURL = URL(string: "https://cdn.example/\(access.rawValue).jpg")
                XCTAssertEqual(item.effectivePublisherDomain, "history.example")
                XCTAssertEqual(item.appleNewsURL?.host, wrapper)
                XCTAssertEqual(ArticleEditorialMetadata.heroImageURL(for: item), item.discoveryCoverURL)
            }
        }
    }

    func testTableCountAndPositionCannotChangeSpokenProseOrLanguage() {
        let prose = historyItem(2).blocks
        let language = LanguagePreferences.detectArticleLanguage(title: "", blocks: prose)
        XCTAssertEqual(language, "en")
        for count in 1...9 {
            let tables = (0..<count).map { index in
                ContentBlock(locatorID: "t-\(index)", position: index, blockType: "table",
                             plainText: String(repeating: "| 城市名称 | 样本数量 | 统计结果 |\n", count: 32))
            }
            for start in 0...prose.count {
                var blocks = prose
                blocks.insert(contentsOf: tables, at: start)
                XCTAssertEqual(AudioPlayerController.filterSpokenBlocks(blocks), prose)
                XCTAssertEqual(LanguagePreferences.detectArticleLanguage(title: "", blocks: blocks), language)
            }
            for table in tables {
                XCTAssertFalse(LiveTranslationCache.isTranslatableBlock(table))
                XCTAssertEqual(ArticleTranslationHelper.translatedText(for: table, targetLanguage: .zhHans), table.plainText)
            }
        }
    }
}

extension ReaderTranslationTriggerBoundaryTests {
    func testOpenRequiresOptInDifferentLanguagesAndCompleteReadableContentTogether() {
        withIsolatedTranslationDefaults {
            for layout in [ReaderLanguageMode.bilingual, .fullTranslation] {
                ReaderTranslationPolicy.setPreferredTranslationLayout(layout)
                for preference in [nil, true, false] as [Bool?] {
                    ReaderTranslationPolicy.clearPerLanguageOverrides()
                    if let preference { ReaderTranslationPolicy.setAutoTranslate(preference, for: "en") }
                    for mask in 0..<32 {
                        let global = mask & 1 != 0
                        let userDisabled = mask & 2 != 0
                        let complete = mask & 4 != 0
                        let placeholder = mask & 8 != 0
                        let sameLanguage = mask & 16 != 0
                        let decision = ReaderTranslationPolicy.resolveInitialOpenDecision(
                            articleLanguage: sameLanguage ? "zh-Hans" : "en", targetLanguage: .zhHans,
                            globalAutoTranslate: global, currentMode: .original,
                            hasUserDisabledTranslation: userDisabled, canRunFullArticleFeatures: complete,
                            hasPlaceholderOnlyBlocks: placeholder
                        )
                        let expected = (preference ?? global) && !sameLanguage && !userDisabled && complete && !placeholder
                        XCTAssertEqual(decision.authorizesTranslationGeneration, expected, "mask \(mask)")
                        XCTAssertEqual(decision.displayMode, expected ? layout : .original)
                        for mode in ReaderLanguageMode.allCases {
                            let allowed = ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                                translationGenerationApproved: decision.authorizesTranslationGeneration,
                                languageMode: mode, needsTranslation: !sameLanguage
                            )
                            XCTAssertEqual(allowed, expected && mode != .original)
                        }
                    }
                }
            }
        }
    }
}

extension AccountErasureAcknowledgementTests {
    func testOnlyBothCompletedAndDeletedCanClearTheDevice() throws {
        for status in ["", "completed", "pending", "failed", "complete", "COMPLETED"] {
            for deleted: Any in [true, false, "true", NSNull(), 1] as [Any] {
                let record: [String: Any] = ["status": status, "receipt": ["clerk_deleted": deleted]]
                let data = try JSONSerialization.data(withJSONObject: record)
                let confirmed = LiveServicesManager.ErasureConfirmation.confirmsDeletion(data)
                XCTAssertEqual(confirmed, status == "completed" && (deleted as? Bool) == true)
            }
        }
    }
}

extension DiscoverPublicationTimeTests {
    func testAdaptiveLayoutsRetainEveryItemAndUseStableRowIdentities() throws {
        let ratios = [0.5, 0.91, 1.0, 1.4, 1.778, 1.89, 1.9, 2.5, 4.0]
        let cards = try (0..<32).map { index -> DiscoverCardItem in
            let record: [String: Any] = [
                "id": "story-\(index)",
                "url": "https://journal.example/story-\(index)",
                "title": "Editorial story \(index)",
                "cover_image_url": "https://cdn.journal.example/covers/\(index).jpg",
                "cover_image_aspect_ratio": ratios[index % ratios.count]
            ]
            let data = try JSONSerialization.data(withJSONObject: record)
            return try JSONDecoder().decode(LiveDiscoverCard.self, from: data).toDiscoverCardItem(index: index)
        }
        for width in [true, false] {
            for section in ["top_picks", "latest"] {
                for count in 0...cards.count {
                    let input = Array(cards.suffix(count))
                    let rows = DiscoverAdaptiveLayoutPlanner.planRows(cards: input, sectionSlug: section, isRegularWidth: width)
                    let repeated = DiscoverAdaptiveLayoutPlanner.planRows(cards: input, sectionSlug: section, isRegularWidth: width)
                    XCTAssertEqual(rows.map(\.id), repeated.map(\.id))
                    XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
                    var ids: [String] = []
                    var heroes = 0
                    for row in rows {
                        switch row {
                        case .wideFeature(let card, let aspect, let isLead):
                            ids.append(card.id)
                            XCTAssertTrue((1.45...2.5).contains(aspect))
                            if isLead {
                                heroes += 1
                                XCTAssertEqual(ids.count, 1)
                                XCTAssertTrue(input.prefix(3).contains { $0.id == card.id })
                            }
                        case .editorialPair(let left, let right, let aspect):
                            ids += [left.id, right.id]
                            XCTAssertFalse(left.isWideBannerArtwork || right.isWideBannerArtwork)
                            XCTAssertTrue((0.85...1.28).contains(aspect))
                        case .editorialTrio(let first, let second, let third, let aspect):
                            XCTAssertTrue(width)
                            let group = [first, second, third]
                            ids += group.map(\.id)
                            XCTAssertFalse(group.contains(where: \.isWideBannerArtwork))
                            XCTAssertTrue((0.85...1.28).contains(aspect))
                        case .editorialText(let card):
                            ids.append(card.id)
                            XCTAssertFalse(card.hasValidCoverImageURL)
                        }
                    }
                    XCTAssertEqual(heroes, section == "top_picks" && count > 0 ? 1 : 0)
                    XCTAssertEqual(ids.sorted(), input.map(\.id).sorted())
                }
            }
        }
    }

    func testDatesAndReadingLengthsStayUnknownUntilThePublisherProvidesThem() throws {
        for year in stride(from: 1990, through: 2026, by: 3) {
            for minutes in [-1, 0, 1, 4, 5, 6, 60] {
                let published = "\(year)-06-01T12:00:00Z"
                let data = try JSONSerialization.data(withJSONObject: [
                    "id": "story-\(year)", "url": "https://journal.example/\(year)",
                    "title": "Story", "published_at": published, "reading_time_minutes": minutes
                ] as [String: Any])
                let card = try JSONDecoder().decode(LiveDiscoverCard.self, from: data)
                let restored = try JSONDecoder().decode(LiveDiscoverCard.self, from: JSONEncoder().encode(card))
                let item = restored.toDiscoverCardItem(index: 0)
                XCTAssertEqual(item.readingTimeMinutes, max(0, minutes))
                XCTAssertEqual(item.qualifiesForFiveMinuteReads, (1...5).contains(minutes))
                XCTAssertEqual(item.publishedAt, ISO8601DateFormatter().date(from: published))
            }
            let missing = try decodeCard(publication: "not-a-date-\(year)").toDiscoverCardItem(index: 0)
            XCTAssertEqual(missing.readingTimeMinutes, 0)
            XCTAssertFalse(missing.qualifiesForFiveMinuteReads)
            XCTAssertEqual(missing.publishedAt, .distantPast)
        }
    }
}

extension ReaderPodSnapshotTests {
    func testQueueAndSearchRenderColdAndReadyRowsAtEverySupportedTrait() throws {
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        let item = historyItem(1)
        for trait in multiTraitMatrix {
            func render<V: View>(_ view: V, name: String) throws {
                let image = try renderSwiftUIView(view, minHeight: 320, trait: trait)
                let pixels = try XCTUnwrap(image.cgImage)
                XCTAssertEqual(image.size.width, trait.size.width, accuracy: 1)
                XCTAssertGreaterThan(try computePixelLuminanceStdDev(in: pixels), 1, "\(name) \(trait.suffix)")
            }
            try render(LibraryLoadingRows(label: "Loading Queue") {
                LibraryRowView(item: $0, previewStyle: store.previewStyle)
            }, name: "Queue loading")
            try render(LibraryRowView(item: item, previewStyle: store.previewStyle), name: "Queue")
            try render(LibrarySearchLoadingResults {
                SearchResultRowView(item: $0, query: "")
            }.frame(height: 320), name: "Search loading")
            try render(SearchResultRowView(item: item, query: "Library"), name: "Search results")
        }
    }
}

extension ReaderPodSnapshotTests {
    func testMixedScriptAppearancePreservesCharactersAndUsesLegibleSizes() {
        let passages = ["History 历史", "Café\u{301} 你好 👩🏽‍💻", "https://journal.example/日本語", "0123 简体 繁體"]
        var previousChineseLineHeight: Double = 0
        var previousParagraphSpacing: CGFloat = 0

        let defaultSettings = ReaderAppearanceSettings()
        let defaultCJKMetrics = ReaderTypographyMetrics.lineMetrics(
            fontSize: defaultSettings.fontSize,
            userLineSpacing: defaultSettings.lineSpacing,
            isCJKDominant: true,
            intrinsicLineHeight: Double(defaultSettings.opticalChineseBodySize) * 1.44
        )
        let defaultCJKRatio = defaultCJKMetrics.targetLineHeight / Double(defaultSettings.opticalChineseBodySize)
        XCTAssertGreaterThanOrEqual(defaultCJKRatio, 1.55)
        XCTAssertLessThanOrEqual(defaultCJKRatio, 1.75)

        // Keep spacing fixed. The additional gap can shrink as a font grows, even
        // when each line has more room. Small sizes can share a minimum height.
        for size in stride(from: 12.0, through: 36.0, by: 1.5) {
            var settings = ReaderAppearanceSettings()
            settings.fontSize = size
            let cjkIntrinsic = Double(settings.opticalChineseBodySize) * 1.44
            let cjkMetrics = ReaderTypographyMetrics.lineMetrics(
                fontSize: settings.fontSize,
                userLineSpacing: settings.lineSpacing,
                isCJKDominant: true,
                intrinsicLineHeight: cjkIntrinsic
            )
            let cjkParagraphGap = settings.paragraphSpacing(isCJKDominant: true)

            XCTAssertGreaterThanOrEqual(settings.opticalChineseBodySize, 13.5)
            XCTAssertGreaterThan(settings.opticalChineseLineSpacing, 0)
            XCTAssertGreaterThanOrEqual(cjkMetrics.targetLineHeight, previousChineseLineHeight)
            XCTAssertGreaterThanOrEqual(cjkMetrics.targetLineHeight, cjkIntrinsic)
            XCTAssertGreaterThanOrEqual(cjkParagraphGap, 24.0)
            XCTAssertGreaterThanOrEqual(Double(cjkParagraphGap), cjkMetrics.estimatedInterLineGap * 1.75)
            if size > 14.0 {
                XCTAssertGreaterThan(cjkParagraphGap, previousParagraphSpacing)
            }
            previousChineseLineHeight = cjkMetrics.targetLineHeight
            previousParagraphSpacing = cjkParagraphGap

            for passage in passages {
                var text = AttributedString(passage)
                settings.applyPairedBodyFonts(to: &text, sourceText: passage)
                XCTAssertEqual(String(text.characters), passage)
                settings.applyPairedTranslationFonts(to: &text, sourceText: passage)
                XCTAssertEqual(String(text.characters), passage)
                for run in text.runs {
                    let font: Font? = run.font
                    XCTAssertNotNil(font)
                }
            }
        }
    }

    func testLineSpacingRespondsIndependentlyAtEveryReaderTextSize() {
        // Moving both controls together can hide a disconnected spacing control.
        for size in 14...28 {
            let steps = (2...16).map { spacing in
                var settings = ReaderAppearanceSettings()
                settings.fontSize = Double(size)
                settings.lineSpacing = Double(spacing)
                return settings
            }
            func check(_ surface: String, _ measure: (ReaderAppearanceSettings) -> CGFloat) {
                let values = steps.map(measure)
                let context = "\(surface) at \(size)pt"
                XCTAssertTrue(values.allSatisfy { $0.isFinite && $0 >= 0 }, context)
                for index in values.indices.dropFirst() {
                    XCTAssertGreaterThanOrEqual(
                        values[index], values[index - 1], "\(context), spacing \(steps[index].lineSpacing)"
                    )
                }
                XCTAssertGreaterThan(values[values.count - 1], values[0], context)
            }
            XCTAssertEqual(Set(steps.map(\.opticalChineseBodySize)).count, 1)
            check("Bilingual translation") { $0.opticalChineseLineSpacing }
            check("Chinese preview") { $0.effectiveSwiftUILineSpacing(for: "阅读与写作") }
            check("Latin preview") { $0.effectiveSwiftUILineSpacing(for: "Reading and writing") }
            check("Chinese paragraphs") { $0.paragraphSpacing(isCJKDominant: true) }
            check("Latin paragraphs") { $0.paragraphSpacing(isCJKDominant: false) }
        }
    }

    func testWiderLineSpacingGivesWrappedProseAndBilingualHeadingsMoreRoom() {
        let text = String(repeating: "清晨穿过竹林，远处的风拂过山谷。", count: 5)
        func height(size: Double, spacing: Double, bilingual: Bool) -> CGFloat {
            var settings = ReaderAppearanceSettings()
            settings.fontSize = size
            settings.lineSpacing = spacing
            let block = ContentBlock(
                locatorID: "spacing", position: 0, blockType: bilingual ? "heading" : "paragraph",
                plainText: bilingual ? "Morning" : text
            )
            // A fixed spoken translation exercises the actual bilingual view without a live cache or network.
            let tick = AudioPlaybackTickState()
            tick.spokenTrack = .translation
            tick.spokenText = text
            let view = ReaderContentBlockView(
                block: block, languageMode: bilingual ? .bilingual : .original, targetLanguage: .zhHans,
                appearance: settings, annotation: nil, isAudioPlayingBlock: bilingual, isPlayingAudio: bilingual,
                audioTickState: bilingual ? tick : nil, isCenteredAudioPreview: false, isCitationFlash: false,
                onQuickHighlight: { _, _, _ in }, onEditNote: { _, _ in }, onCopyText: {}, onAskFolio: { _ in },
                onRemoveHighlight: {}, onListenFromHere: {}
            )
            let host = UIHostingController(rootView: view.environment(\.dynamicTypeSize, .large))
            host.view.frame = CGRect(x: 0, y: 0, width: 280, height: 900)
            host.view.layoutIfNeeded()
            return host.sizeThatFits(in: CGSize(width: 280, height: UIView.layoutFittingExpandedSize.height)).height
        }
        for size in [14.0, 19.0, 28.0] {
            for bilingual in [false, true] {
                let context = "\(bilingual ? "Bilingual heading" : "Paragraph") at \(size)pt"
                let compact = height(size: size, spacing: 2, bilingual: bilingual)
                let normal = height(size: size, spacing: 8, bilingual: bilingual)
                let spacious = height(size: size, spacing: 16, bilingual: bilingual)
                XCTAssertGreaterThan(compact, 0, context)
                XCTAssertGreaterThan(normal, compact, context)
                XCTAssertGreaterThan(spacious, normal, context)
            }
        }
    }

    func testVisibleImportAndAppearanceSheetsAndPaywallTilesAcrossTraits() throws {
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        for trait in multiTraitMatrix {
            func check<V: View>(_ view: V, _ name: String) throws {
                let image = try renderSwiftUIView(view, minHeight: 280, trait: trait)
                let pixels = try XCTUnwrap(image.cgImage)
                XCTAssertGreaterThan(try computePixelLuminanceStdDev(in: pixels), 1, "\(name) \(trait.suffix)")
            }
            var settings = ReaderAppearanceSettings()
            settings.theme = trait.readerTheme
            try check(AppearanceSheetView(
                settings: .constant(settings), includesChineseScript: trait.dynamicTypeSize.isAccessibilitySize
            ).frame(height: 600), "Appearance")
            try check(ImportLibrarySheet(store: store).frame(height: 600), "Import")
            let animated = !trait.dynamicTypeSize.isAccessibilitySize
            let pricing = VStack {
                ContinuousPressMarquee(wordmarks: [("WordmarkWSJ", 17), ("WordmarkNYT", 21)], isAnimated: animated)
                ForEach([false, true], id: \.self) { selected in
                    PaywallPlanTileContentView(
                        title: selected ? "Monthly" : "Yearly", headlinePrice: selected ? "€4,99" : "¥328",
                        periodSuffix: selected ? "/mo" : "/yr", subCaption: "Store price",
                        savingsBadge: selected ? nil : "Save 15%", isSelected: selected
                    )
                    .padding()
                    .background(selected ? Color.black : Color.white)
                }
            }
            try check(pricing, "Subscription prices")
        }
    }
}

extension ReaderPodSnapshotTests {
    func testEditorialLabelsDistinguishPastYearsAndUseCalendarDatesOutsideTheWeek() throws {
        let calendar = Calendar.current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12)))
        var labels = Set<String>()
        for years in [-40, -12, -2, -1, 0, 1, 5] {
            let date = try XCTUnwrap(calendar.date(byAdding: .year, value: years, to: now))
            let label = EditorialDateFormatter.calendarDateLabel(for: date, now: now)
            XCTAssertTrue(labels.insert(label).inserted)
            if years != 0 {
                XCTAssertEqual(label, date.formatted(.dateTime.month(.abbreviated).day().year()))
                XCTAssertEqual(EditorialDateFormatter.inboxBucketLabel(for: date, now: now), label)
                XCTAssertEqual(EditorialDateFormatter.shortLabel(for: date, now: now), label)
            } else {
                XCTAssertEqual(label, date.formatted(.dateTime.month(.abbreviated).day()))
            }
        }
    }

    func testDiscoverGridTileOmitsInlineMoreOptionsAndRendersCompactlyAcrossTraits() throws {
        XCTAssertFalse(DiscoverEditorialCardView.showsInlineMoreOptionsButton(for: .gridTile(aspectRatio: 1.0)))
        XCTAssertTrue(DiscoverEditorialCardView.showsInlineMoreOptionsButton(for: .wideFeature(aspectRatio: 1.8, isLeadHero: true)))
        XCTAssertTrue(DiscoverEditorialCardView.showsInlineMoreOptionsButton(for: .editorialText))
        XCTAssertEqual(
            DiscoverEditorialCardView.headlineToMetadataSpacing(for: .gridTile(aspectRatio: 1.0)),
            DesignTokens.Spacing.xs
        )
        XCTAssertEqual(
            DiscoverEditorialCardView.headlineToMetadataSpacing(for: .wideFeature(aspectRatio: 1.8, isLeadHero: false)),
            DesignTokens.Spacing.sm
        )

        let cardWithAuthor = LiveDiscoverCard(
            catalogItemID: "guardian-1",
            articleID: "art-guardian-1",
            canonicalURL: "https://www.theguardian.com/world/2026/story",
            title: "Short Headline",
            summary: "Compact summary for hero test.",
            authors: ["Jane Reporter"],
            sourceName: "The Guardian",
            sourceDomain: "theguardian.com",
            coverImageURL: "https://cdn.example.invalid/cover.jpg",
            readingTimeMinutes: 7,
            publisherSiteName: "The Guardian"
        ).toDiscoverCardItem(index: 0)

        XCTAssertEqual(
            DiscoverEditorialCardView.gridTileAccessibilityActionTitles(for: cardWithAuthor, isSaved: false, hasLikeAction: true),
            [
                String(localized: "Save to Queue"),
                String(localized: "Recommend More Like This"),
                String(localized: "Browse Similar Articles"),
                String(localized: "Hide This Article"),
                String(localized: "Less from Jane Reporter"),
                String(localized: "Less from theguardian.com")
            ]
        )

        let cardWithoutAuthor = LiveDiscoverCard(
            catalogItemID: "anon-1",
            articleID: "art-anon-1",
            canonicalURL: "https://example.org/story",
            title: "Short Headline",
            summary: "",
            authors: [],
            sourceName: "Example Journal",
            sourceDomain: "example.org",
            coverImageURL: "https://cdn.example.invalid/cover-2.jpg",
            readingTimeMinutes: 4
        ).toDiscoverCardItem(index: 1)

        XCTAssertEqual(
            DiscoverEditorialCardView.gridTileAccessibilityActionTitles(for: cardWithoutAuthor, isSaved: true, hasLikeAction: false),
            [
                String(localized: "Remove from Queue"),
                String(localized: "Browse Similar Articles"),
                String(localized: "Hide This Article"),
                String(localized: "Less from example.org")
            ]
        )

        // At iPhone 2-up column width (173pt) with a 1:1 square cover (173pt) and 1-line headline,
        // removing the 44pt inline `···` button eliminates ~28pt of vertical dead air (~221pt vs ~253pt before).
        let columnWidth: CGFloat = 173
        let gridTile = DiscoverEditorialCardView(
            card: cardWithAuthor,
            style: .gridTile(aspectRatio: 1.0),
            isSaved: false,
            onOpen: {},
            onSave: {},
            onLike: {},
            onShowSimilar: {},
            onNotInterested: { _ in },
            isLoading: true
        )
        let host = UIHostingController(rootView: gridTile.environment(\.dynamicTypeSize, .large))
        host.view.frame = CGRect(x: 0, y: 0, width: columnWidth, height: 600)
        host.view.layoutIfNeeded()
        let measuredHeight = host.sizeThatFits(in: CGSize(width: columnWidth, height: UIView.layoutFittingExpandedSize.height)).height
        XCTAssertGreaterThan(measuredHeight, columnWidth + 32, "gridTile must include artwork, headline, and metadata")
        XCTAssertLessThan(
            measuredHeight,
            columnWidth + 62,
            "gridTile metadata row must stay compact (~16pt) without a 44pt inline ellipsis button (measured \(measuredHeight)pt)"
        )

        // Verify 2-column gridTile pair renders non-blank across all supported light/dark/AX3/iPad traits.
        let pairRow = HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
            DiscoverEditorialCardView(
                card: cardWithAuthor,
                style: .gridTile(aspectRatio: 1.0),
                isSaved: false,
                onOpen: {},
                onSave: {},
                onLike: {},
                onShowSimilar: {},
                onNotInterested: { _ in },
                isLoading: true
            )
            DiscoverEditorialCardView(
                card: cardWithoutAuthor,
                style: .gridTile(aspectRatio: 1.0),
                isSaved: true,
                onOpen: {},
                onSave: {},
                onLike: nil,
                onShowSimilar: {},
                onNotInterested: { _ in },
                isLoading: true
            )
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        for trait in multiTraitMatrix {
            let image = try renderSwiftUIView(pairRow, minHeight: 260, trait: trait)
            let pixels = try XCTUnwrap(image.cgImage)
            XCTAssertEqual(image.size.width, trait.size.width, accuracy: 1)
            XCTAssertGreaterThan(try computePixelLuminanceStdDev(in: pixels), 1, "Discover gridTile pair \(trait.suffix)")
        }
    }
}
