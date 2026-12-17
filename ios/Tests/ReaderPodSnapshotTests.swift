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

    @MainActor
    func testSavedSingleBlockSurvivesOriginRefusalWithoutLibraryReadTransport() async throws {
        let body = [ContentBlock(
            locatorID: "saved-edition", position: 0, blockType: "paragraph",
            plainText: "A complete short article already saved in the Library."
        )]
        var item = makeSampleLibraryItem(
            id: "saved-short-edition",
            canonicalURL: "https://example.com/saved-short-edition",
            sourceDomain: "example.com", title: "Saved short edition", authors: ["Example Author"],
            accessState: .publicFull, blocks: body
        )
        item.bodyCompleteness = .full
        item.importStatus = "ready"
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(), seedItems: [item], apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        XCTAssertTrue(try XCTUnwrap(store.item(for: item.id)).hasVerifiedSavedWebBody)
        await store.markExtractionFailed(
            targetID: item.id, fallbackLocalID: item.id, error: .publisherRestricted, showBanner: false
        )
        let saved = try XCTUnwrap(store.item(for: item.id))
        XCTAssertEqual(saved.importStatus, "ready")
        XCTAssertEqual(saved.readerPresentationAccess, .publicFull)
        XCTAssertEqual(saved.contentVersion, item.contentVersion)
        XCTAssertEqual(saved.blocks, body)

        item.bodyCompleteness = .partial
        let partialStore = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(), seedItems: [item], apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        await partialStore.markExtractionFailed(
            targetID: item.id, fallbackLocalID: item.id, error: .publisherRestricted, showBanner: false
        )
        let restricted = try XCTUnwrap(partialStore.item(for: item.id))
        XCTAssertTrue(restricted.suppressesReaderBody)
        XCTAssertEqual(restricted.fallbackReason, "publisher_restricted")
    }

    @MainActor
    func testPreviouslyHeldEditionNeedsApprovedRemovalAndSameOwnerSavedBodyWithoutOriginRetry() async throws {
        let oldBlocks = [ContentBlock(
            locatorID: "old-view-block", position: 0, blockType: "paragraph",
            plainText: "The text hidden while the owner hold was active."
        )]
        let savedBlocks = [ContentBlock(
            locatorID: "backend-verified-edition", position: 0, blockType: "paragraph",
            plainText: "The already saved complete edition from the authenticated Library."
        )]
        var item = makeSampleLibraryItem(
            id: "held-saved-item", canonicalURL: "https://author.fixture.example/held",
            sourceDomain: "author.fixture.example", title: "Held saved edition", authors: [],
            accessState: .paywallPreview, blocks: oldBlocks
        )
        item.importStatus = "ready"
        item.bodyCompleteness = .full
        item.fallbackReason = "owner_paywall_policy"
        item.ownerPaywallConfirmedInSession = true
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(), seedItems: [item], apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        func owned(_ decision: String, itemID: String? = nil, status: ImportStatus = .ready) -> LibraryItemDTO {
            LibraryItemDTO(id: itemID ?? item.id, articleID: item.articleID, state: .queue,
                importStatus: status, article: ArticleSummaryDTO(
                    id: item.articleID, sourceType: .web, canonicalURL: item.canonicalURL, sourceDomain: item.sourceDomain,
                    title: item.title, accessState: .publicFull, ownerPaywallDecision: decision,
                    contentVersion: item.contentVersion
                ))
        }
        func content(version: Int? = nil, decision: String = "not_listed") -> ArticleContentPayload {
            ArticleContentPayload(articleID: item.articleID, contentVersion: version ?? item.contentVersion,
                ownerPaywallDecision: decision, detectedLanguage: "en", blocks: savedBlocks)
        }
        let noOriginRetry: @MainActor () async throws -> LibraryItemDTO = {
            XCTFail("Do not run an import for an unverified or already complete same-owner edition")
            return owned("not_listed")
        }

        await store.markExtractionFailed(
            targetID: item.id, fallbackLocalID: item.id, error: .publisherRestricted, showBanner: false
        )
        XCTAssertTrue(try XCTUnwrap(store.item(for: item.id)).needsConfirmedOwnerPaywallRemoval,
                      "A late publisher refusal is not a current owner decision")

        await store.restorePreviouslyHeldEdition(
            item, sessionIsCurrent: { true }, loadOwnedItem: { owned("unknown") },
            retryOwnedImport: noOriginRetry,
            loadOwnedContent: { XCTFail("Unknown does not authorize an owned-body read"); return content() }
        )
        var pending = try XCTUnwrap(store.item(for: item.id))
        XCTAssertFalse(pending.hasOwnerPaywallBadge)
        XCTAssertTrue(pending.needsConfirmedOwnerPaywallRemoval)
        XCTAssertTrue(pending.suppressesReaderBody)
        XCTAssertEqual(pending.blocks, oldBlocks, "Suppressing an old edition does not rewrite it")

        await store.restorePreviouslyHeldEdition(
            pending, sessionIsCurrent: { true }, loadOwnedItem: { owned("not_listed", itemID: "different-item") },
            retryOwnedImport: noOriginRetry,
            loadOwnedContent: { XCTFail("A foreign Library record does not authorize any body read"); return content() }
        )
        var sameSession = true
        await store.restorePreviouslyHeldEdition(
            pending, sessionIsCurrent: { sameSession },
            loadOwnedItem: { sameSession = false; return owned("not_listed") },
            retryOwnedImport: noOriginRetry,
            loadOwnedContent: { XCTFail("Changing accounts invalidates an in-flight read"); return content() }
        )

        await store.restorePreviouslyHeldEdition(
            pending, sessionIsCurrent: { true }, loadOwnedItem: { owned("not_listed") },
            retryOwnedImport: noOriginRetry,
            loadOwnedContent: { content(version: item.contentVersion + 1) }
        )
        await store.restorePreviouslyHeldEdition(
            pending, sessionIsCurrent: { true }, loadOwnedItem: { owned("not_listed") },
            retryOwnedImport: noOriginRetry,
            loadOwnedContent: { content(decision: "unknown") }
        )
        pending = try XCTUnwrap(store.item(for: item.id))
        XCTAssertTrue(pending.needsConfirmedOwnerPaywallRemoval)
        XCTAssertTrue(pending.suppressesReaderBody)

        // A legacy v1 cache key can have the same ID/version and block count
        // while carrying a different (previously held) payload.
        ArticleDocumentProjectionCache.shared.projectAndCache(
            payload: ArticleContentPayload(articleID: item.articleID, contentVersion: item.contentVersion,
                detectedLanguage: "en", blocks: oldBlocks),
            preferMarkdown: LiveServicesManager.isFeatureEnabled(.markdownFirstReader)
        )
        var ownedBodyReads = 0
        await store.restorePreviouslyHeldEdition(
            pending, sessionIsCurrent: { true }, loadOwnedItem: { owned("not_listed") },
            retryOwnedImport: noOriginRetry,
            loadOwnedContent: { ownedBodyReads += 1; return content() }
        )
        XCTAssertEqual(ownedBodyReads, 1)
        let restored = try XCTUnwrap(store.item(for: item.id))
        XCTAssertEqual(restored.blocks, savedBlocks)
        XCTAssertEqual(restored.contentVersion, item.contentVersion)
        XCTAssertTrue(restored.hasVerifiedSavedWebBody)
        XCTAssertFalse(restored.needsConfirmedOwnerPaywallRemoval)
        XCTAssertFalse(restored.hasOwnerPaywallBadge)

        let neverHadBody = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(), seedItems: [item], apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        var ordinaryRetries = 0
        await neverHadBody.restorePreviouslyHeldEdition(
            item, sessionIsCurrent: { true }, loadOwnedItem: { owned("not_listed", status: .fallback) },
            retryOwnedImport: { ordinaryRetries += 1; return owned("not_listed") },
            loadOwnedContent: { content() }
        )
        XCTAssertEqual(ordinaryRetries, 1, "Only an approved removal permits the existing acquisition path")
        XCTAssertTrue(try XCTUnwrap(neverHadBody.item(for: item.id)).hasVerifiedSavedWebBody)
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

    // MARK: - 4. FolioMarkdownNormalizer + MarkdownUI CJK Bold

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
        trait: SnapshotTraitConfiguration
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

    func testColdLibraryHydrationDoesNotUseWithheldBodyAsSummary() {
        let prose = [ContentBlock(locatorID: "saved", position: 0, blockType: "paragraph", plainText: "Previously saved prose.")]
        func hydrate(_ access: AccessState, reason: String?) -> LibraryItemViewModel {
            var record = LocalLibraryRecord(
                id: "local-preview", articleID: "saved-preview", canonicalURL: "https://example.org/article",
                sourceDomain: "example.org", title: "Stored article", accessState: access.rawValue, importStatus: "ready"
            )
            record.fallbackReason = reason
            return LibraryItemViewModel(from: record, blocks: prose, transcriptSegments: [])
        }

        for item in [hydrate(.paywallPreview, reason: nil), hydrate(.fetchFailed, reason: "publisher_restricted")] {
            XCTAssertTrue(item.suppressesReaderBody)
            XCTAssertTrue(item.summary.isEmpty)
            XCTAssertEqual(item.blocks, prose, "Withholding presentation must not delete held bytes")
            XCTAssertFalse(item.hasOwnerPaywallBadge)
        }
        let publicCopy = hydrate(.publicFull, reason: nil)
        XCTAssertFalse(publicCopy.suppressesReaderBody)
        XCTAssertEqual(publicCopy.summary, "Previously saved prose.")
    }

    func testLocalArticleAccessWallIgnoresOnlyUnrelatedSiteChrome() {
        let account = #"<form><input type="password"></form>"#
        let prose = "A public report documents the recent community grant and new library opening hours."
        let article = "<article><p>\(prose)</p><p>More reporting appears in the original article.</p></article>"
        XCTAssertFalse(LiveWebArticleExtractor.containsPublisherAccessWall("<header>\(account)</header>\(article)"))
        XCTAssertFalse(LiveWebArticleExtractor.containsPublisherAccessWall("<dialog>\(account)</dialog>\(article)"))
        XCTAssertTrue(LiveWebArticleExtractor.containsPublisherAccessWall("<dialog open>\(account)</dialog>\(article)"))
        XCTAssertTrue(LiveWebArticleExtractor.containsPublisherAccessWall("<main>\(account)</main>"))
        XCTAssertTrue(LiveWebArticleExtractor.containsPublisherAccessWall("<article><p>\(prose)</p>\(account)</article>"))
        XCTAssertTrue(LiveWebArticleExtractor.containsPublisherAccessWall(#"<article data-paywall="true"><p>Unavailable.</p></article>"#))
        XCTAssertTrue(LiveWebArticleExtractor.containsPublisherAccessWall("<header>\(account)</header><article><p>Sign in to continue reading</p></article>"))
    }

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

        XCTAssertFalse(legacyAppleNewsWSJ.hasOwnerPaywallBadge)
        XCTAssertEqual(legacyAppleNewsWSJ.readerPresentationAccess, .fetchFailed)
        var ownerHeld = legacyAppleNewsWSJ
        ownerHeld.canonicalURL = "https://www.ft.com/content/synthetic-owner-hold"
        ownerHeld.sourceDomain = "ft.com"
        ownerHeld.fallbackReason = "owner_paywall_policy"
        XCTAssertFalse(ownerHeld.hasOwnerPaywallBadge, "A disk marker is not a current policy decision")
        ownerHeld.ownerPaywallConfirmedInSession = true
        XCTAssertTrue(ownerHeld.hasOwnerPaywallBadge)
        XCTAssertEqual(ownerHeld.readerPresentationAccess, .paywallPreview)
        ownerHeld.accessState = .publicFull
        XCTAssertFalse(ownerHeld.hasOwnerPaywallBadge)
        XCTAssertEqual(ownerHeld.readerPresentationAccess, .publicFull)
        XCTAssertFalse(ownerHeld.hasReadableAuthorizedWebBody([]))
        ownerHeld.bodyCompleteness = .summaryOnly
        let prose = [ContentBlock(
            locatorID: "body", position: 0, blockType: "paragraph", plainText: "Synthetic readable article prose."
        )]
        XCTAssertFalse(ownerHeld.hasReadableAuthorizedWebBody(prose))
        ownerHeld.bodyCompleteness = .full
        XCTAssertTrue(ownerHeld.hasReadableAuthorizedWebBody(prose))
        ownerHeld.accessState = .paywallPreview
        XCTAssertFalse(ownerHeld.hasReadableAuthorizedWebBody(prose))

        var sameBody = ownerHeld
        sameBody.accessState = .publicFull
        sameBody.ownerPaywallConfirmedInSession = false
        sameBody.fallbackReason = nil
        sameBody.blocks = prose
        sameBody.importStatus = "ready"
        XCTAssertTrue(sameBody.hasVerifiedSavedWebBody, "One complete prose block needs no source re-extraction")
        var notComplete = sameBody
        notComplete.bodyCompleteness = .partial
        XCTAssertFalse(notComplete.hasVerifiedSavedWebBody)
        notComplete = sameBody
        notComplete.recordVerifiedPublisherRestriction()
        XCTAssertFalse(notComplete.hasVerifiedSavedWebBody, "Retained bytes alone do not authorize reading")
        var neutral = sameBody
        neutral.accessState = .fetchFailed
        neutral.fallbackReason = "article_public_access_unverified"
        neutral.blocks = []
        neutral.bodyCompleteness = .empty
        neutral.importStatus = "failed"
        var merged = neutral
        merged.preserveReadableWebEdition(from: sameBody, in: neutral)
        XCTAssertEqual(merged.blocks, prose)
        XCTAssertEqual(merged.accessState, .publicFull)
        XCTAssertEqual(merged.bodyCompleteness, .full)
        XCTAssertEqual(merged.importStatus, "ready")
        XCTAssertFalse(merged.suppressesReaderBody)
        merged.recordVerifiedPublisherRestriction()
        XCTAssertTrue(merged.suppressesReaderBody)
        XCTAssertFalse(merged.hasOwnerPaywallBadge)
        XCTAssertEqual(merged.fallbackReason, "publisher_restricted")
        XCTAssertEqual(merged.blocks, prose, "Denial changes visibility, not the persisted edition")
        var ownerHold = ownerHeld
        ownerHold.blocks = prose
        ownerHold.bodyCompleteness = .partial
        XCTAssertTrue(ownerHold.hasOwnerPaywallBadge)
        XCTAssertTrue(ownerHold.suppressesReaderBody, "Retained prose is not an authorized preview")
        ownerHold.clearOwnerBadgeAfterIncompleteRecheck()
        XCTAssertFalse(ownerHold.hasOwnerPaywallBadge)
        XCTAssertTrue(ownerHold.suppressesReaderBody, "An incomplete recheck does not reauthorize the saved body")
        XCTAssertEqual(ownerHold.blocks, prose)

        var authorizedSaved = sameBody
        authorizedSaved.accessState = .authorizedFull
        var currentAuthorization = neutral
        currentAuthorization.accessState = .authorizedFull
        currentAuthorization.fallbackReason = nil
        var retainedAuthorization = currentAuthorization
        retainedAuthorization.preserveReadableWebEdition(from: authorizedSaved, in: currentAuthorization)
        XCTAssertEqual(retainedAuthorization.blocks, prose)
        var noAuthorization = neutral
        noAuthorization.preserveReadableWebEdition(from: authorizedSaved, in: neutral)
        XCTAssertEqual(noAuthorization, neutral, "Unverified public access must not reopen an authorized copy")

        var denied = neutral
        denied.fallbackReason = "publisher_restricted"
        var newEdition = neutral
        newEdition.contentVersion += 1
        for remote in [denied, newEdition, ownerHeld] {
            merged = remote
            merged.preserveReadableWebEdition(from: sameBody, in: remote)
            XCTAssertEqual(merged, remote)
        }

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

    func testCompactSourceLabelKeepsPublisherVisibleBesideIndividualAuthor() {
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
            "The Pragmatic Engineer · Gergely Orosz"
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
final class ReaderTranslationTriggerBoundaryTests: XCTestCase {
    func testTranslationGenerationRequiresExplicitApprovalEvenInTranslatedDisplayMode() {
        XCTAssertFalse(
            ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                translationGenerationApproved: false,
                languageMode: .fullTranslation,
                needsTranslation: true
            ),
            "Cache-displayed translation mode must never start network generation on open/refresh/sync."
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
            "After an explicit Translate action, lazy continuation in the same translation session remains allowed."
        )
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

    func testAutomaticTranslationModeRequiresCompleteCachedTitleAndEveryBlock() {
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
            "A fully cached/offline translation may be shown automatically without any network generation."
        )
        XCTAssertFalse(
            ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: "article-cache-miss-title",
                title: "A title with no cached translation",
                blocks: blocks,
                targetLanguage: .zhHans
            ),
            "A missing title translation must keep automatic mode in original instead of triggering generation on open."
        )
    }

    func testAutomaticTranslationModeRejectsAnyUncachedBodyBlock() {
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
            "Even one uncached body block must prevent open-triggered automatic translation display."
        )
    }
}
