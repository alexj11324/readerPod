import AVFoundation
import Foundation
import ReaderPodCore
import SwiftUI
import Testing
#if canImport(UIKit)
import UIKit
#endif
@testable import ReaderPod

#if canImport(UIKit)
@Suite("Reader UICollectionView engine: layout math, atomic offset compensation & cell reuse")
@MainActor
struct ReaderCollectionEngineTests {

    @Test("ReaderArticleCollectionLayout computes exact centered single-column frames, full-bleed masthead, and zero-height skips")
    func layoutComputesExactSingleColumnFrames() throws {
        let layout = ReaderArticleCollectionLayout()
        let items: [ReaderCollectionLayoutItem] = [
            ReaderCollectionLayoutItem(id: "__reader_masthead", isFullBleed: true),
            ReaderCollectionLayoutItem(id: "__reader_header"),
            ReaderCollectionLayoutItem(id: "blk_0", extraTopSpacing: 4, extraBottomSpacing: 6),
            ReaderCollectionLayoutItem(id: "blk_cover"),
            ReaderCollectionLayoutItem(id: "blk_1", extraTopSpacing: 2, extraBottomSpacing: 0)
        ]
        let heights: [CGFloat] = [68, 180, 90, 0, 110]
        let viewportWidth: CGFloat = 1024 // iPad width -> must clamp to maxColumnWidth (740)
        let hPad: CGFloat = 24
        let baseSpacing: CGFloat = 12

        layout.configure(
            items: items,
            heights: heights,
            horizontalPadding: hPad,
            stackBaseSpacing: baseSpacing,
            viewportWidth: viewportWidth
        )

        let expectedColOuterX = (viewportWidth - 740) * 0.5
        let expectedContentX = expectedColOuterX + hPad
        let expectedContentWidth = 740 - (hPad * 2)

        let mastheadFrame = try #require(layout.frame(forItemID: "__reader_masthead"))
        #expect(mastheadFrame == CGRect(x: 0, y: 0, width: viewportWidth, height: 68))

        let headerFrame = try #require(layout.frame(forItemID: "__reader_header"))
        let expectedHeaderY = 68 + layout.topPadding
        #expect(headerFrame == CGRect(x: expectedContentX, y: expectedHeaderY, width: expectedContentWidth, height: 180))

        let blk0Frame = try #require(layout.frame(forItemID: "blk_0"))
        let expectedBlk0Y = headerFrame.maxY + baseSpacing + 4
        #expect(blk0Frame == CGRect(x: expectedContentX, y: expectedBlk0Y, width: expectedContentWidth, height: 90))

        // Zero-height cover item must be hidden and contribute 0pt spacing between blk_0 and blk_1.
        let coverAttrs = try #require(layout.layoutAttributesForItem(at: IndexPath(item: 3, section: 0)))
        #expect(coverAttrs.isHidden)

        let blk1Frame = try #require(layout.frame(forItemID: "blk_1"))
        let expectedBlk1Y = blk0Frame.maxY + 6 + baseSpacing + 2
        #expect(blk1Frame == CGRect(x: expectedContentX, y: expectedBlk1Y, width: expectedContentWidth, height: 110))

        #expect(layout.collectionViewContentSize.width == viewportWidth)
        #expect(layout.collectionViewContentSize.height == blk1Frame.maxY + layout.bottomPadding)
    }

    @Test("ReaderArticleCollectionLayout computes exact Frame-0 reopen offset and pixel-exact mode-switch anchor preservation")
    func layoutFrameZeroReopenAndPixelAnchorPreservation() throws {
        let layout = ReaderArticleCollectionLayout()
        let items = (0..<40).map { ReaderCollectionLayoutItem(id: "blk_\($0)") }
        let originalHeights = Array(repeating: CGFloat(84), count: 40)
        layout.configure(
            items: items,
            heights: originalHeights,
            horizontalPadding: 20,
            stackBaseSpacing: 14,
            viewportWidth: 393
        )

        let insets = UIEdgeInsets(top: 108, left: 0, bottom: 34, right: 0)
        let viewportHeight: CGFloat = 852
        let reopenY = try #require(
            layout.targetContentOffsetY(
                forCenteringItemID: "blk_20",
                viewportHeight: viewportHeight,
                contentInset: insets,
                alignment: .center
            )
        )
        let blk20FrameBefore = try #require(layout.frame(forItemID: "blk_20"))
        let visibleHeight = viewportHeight - insets.top - insets.bottom
        let expectedVisibleMidY = insets.top + visibleHeight * 0.5
        #expect(abs((blk20FrameBefore.midY - reopenY) - expectedVisibleMidY) < 0.5)

        // Capture exact pixel anchor for blk_20 before switching to Bilingual (2.2x taller blocks above it).
        let anchor = try #require(
            layout.capturePixelAnchor(
                contentOffsetY: reopenY,
                viewportHeight: viewportHeight,
                topInset: insets.top,
                bottomInset: insets.bottom,
                preferredItemID: "blk_20"
            )
        )

        let bilingualHeights = Array(repeating: CGFloat(196), count: 40)
        layout.configure(
            items: items,
            heights: bilingualHeights,
            horizontalPadding: 20,
            stackBaseSpacing: 16,
            viewportWidth: 393
        )
        let preservedY = try #require(
            layout.targetContentOffsetY(
                forPreservingAnchor: anchor,
                viewportHeight: viewportHeight,
                contentInset: insets
            )
        )
        let blk20FrameAfter = try #require(layout.frame(forItemID: "blk_20"))
        let screenMinYBefore = blk20FrameBefore.minY - (reopenY + insets.top)
        let screenMinYAfter = blk20FrameAfter.minY - (preservedY + insets.top)
        #expect(abs(screenMinYAfter - screenMinYBefore) < 0.01, "Mode switch must preserve exact 0.0pt visual pixel Y")
    }

    @Test("ReaderArticleCollectionLayout computes atomic above-viewport contentOffsetAdjustment and ignores in/below-viewport changes")
    func layoutAtomicAboveViewportOffsetCompensation() throws {
        let layout = ReaderArticleCollectionLayout()
        let items = (0..<20).map { ReaderCollectionLayoutItem(id: "blk_\($0)") }
        let heights = Array(repeating: CGFloat(100), count: 20)
        layout.configure(
            items: items,
            heights: heights,
            horizontalPadding: 20,
            stackBaseSpacing: 12,
            viewportWidth: 393
        )

        let topInset: CGFloat = 100
        let currentOffsetY: CGFloat = 900 // visibleTopY = 1000 -> items 0..7 are strictly above viewport

        // Item 2 strictly above viewport grows by +140pt -> exact +140pt contentOffsetAdjustment.
        let aboveDelta = layout.aboveViewportContentOffsetDelta(
            forItemAt: 2,
            newHeight: 240,
            contentOffsetY: currentOffsetY,
            topInset: topInset
        )
        #expect(abs(aboveDelta - 140) < 0.01)

        // Item 2 shrinking above viewport is clamped so contentOffset never underflows past -topInset.
        let clampedShrinkDelta = layout.aboveViewportContentOffsetDelta(
            forItemAt: 0,
            newHeight: 10,
            contentOffsetY: -60,
            topInset: 100
        )
        #expect(clampedShrinkDelta >= -40)

        // Item 12 inside/below viewport growing by +180pt -> 0pt contentOffsetAdjustment.
        let belowDelta = layout.aboveViewportContentOffsetDelta(
            forItemAt: 12,
            newHeight: 280,
            contentOffsetY: currentOffsetY,
            topInset: topInset
        )
        #expect(belowDelta == 0)
    }

    @Test("ReaderParagraphCollectionCell reuses single primary and single lazy bilingual UITextView across 50 prose blocks with zero reallocation")
    func paragraphCellReusesTextViewsWithoutReallocation() throws {
        let appearance = ReaderAppearanceSettings()
        let styleContext = ReaderParagraphStyleContext(appearance: appearance, systemColorScheme: .light)
        let cell = ReaderParagraphCollectionCell(frame: CGRect(x: 0, y: 0, width: 353, height: 100))
        let originalPrimaryID = ObjectIdentifier(cell.primaryTextViewForTesting)
        #expect(cell.primaryTextViewCreationCount == 1)
        #expect(cell.secondaryTextViewCreationCount == 0)

        let noopActions = ReaderParagraphCollectionCell.Actions(
            onQuickHighlight: { _, _, _ in },
            onEditNote: { _, _ in },
            onCopyText: {},
            onAskFolio: { _ in },
            onRemoveHighlight: {},
            onChangeHighlightColor: { _, _ in },
            onChangeHighlightStyle: { _, _ in },
            onRemoveSpecificHighlight: { _ in },
            onListenFromHere: {},
            onOpenLink: { _ in },
            onMeasuredHeightChanged: { _, _ in }
        )

        var firstSecondaryID: ObjectIdentifier?
        for idx in 0..<50 {
            if idx > 0 {
                cell.prepareForReuse()
            }
            let blockType = idx.isMultiple(of: 7) ? "blockquote" : (idx.isMultiple(of: 5) ? "list_item" : "paragraph")
            let locator = "blk_reuse_\(idx)"
            let block = ContentBlock(
                locatorID: locator,
                position: idx,
                blockType: blockType,
                level: blockType == "list_item" ? 2 : nil,
                plainText: "Reusable TextKit 2 paragraph \(idx) demonstrating locked 120Hz scrolling with zero UITextView churn."
            )
            let isBilingual = idx >= 10
            if isBilingual {
                LiveTranslationCache.shared.commitTranslationForTesting(
                    locatorID: locator,
                    text: "可复用双语段落 \(idx)，在 120Hz 快速滚动中绝不销毁或重建 UITextView。",
                    targetLanguage: .zhHans,
                    articleID: "art-reuse-test"
                )
            }
            let noteAnn: [ReaderAnnotation] = idx == 15 ? [
                ReaderAnnotation(
                    itemID: "item-reuse",
                    articleID: "art-reuse-test",
                    articleTitle: "Reuse Test",
                    sourceDomain: "readerpod.app",
                    locatorID: locator,
                    quotedText: "Reusable TextKit 2",
                    track: .original,
                    presentationStyle: .highlight,
                    noteBody: "Important note",
                    color: .blue
                )
            ] : []

            cell.configure(
                with: ReaderParagraphCollectionCell.Configuration(
                    block: block,
                    languageMode: isBilingual ? .bilingual : .original,
                    targetLanguage: .zhHans,
                    articleDetectedLanguage: "en",
                    contentVersion: 1,
                    locatorAliases: nil,
                    appearance: appearance,
                    styleContext: styleContext,
                    isDarkSurface: false,
                    isDarkSystemColorScheme: false,
                    paragraphAnnotations: noteAnn,
                    isAudioPlayingBlock: false,
                    isPlayingAudio: idx == 25,
                    audioTickState: nil,
                    isCenteredAudioPreview: idx == 25,
                    followsSpokenLine: false,
                    originalSearchMatchRanges: [],
                    activeOriginalSearchMatchRange: nil,
                    translationSearchMatchRanges: [],
                    activeTranslationSearchMatchRange: nil,
                    isCitationFlash: false,
                    columnWidth: 353,
                    actions: noopActions
                )
            )
            cell.layoutIfNeeded()

            // Primary UITextView identity must NEVER change across all 50 reuses.
            #expect(ObjectIdentifier(cell.primaryTextViewForTesting) == originalPrimaryID)
            #expect(cell.primaryTextViewCreationCount == 1)

            if isBilingual {
                let sec = try #require(cell.secondaryTextViewForTesting)
                if let expectedSecID = firstSecondaryID {
                    #expect(ObjectIdentifier(sec) == expectedSecID)
                } else {
                    firstSecondaryID = ObjectIdentifier(sec)
                }
                #expect(cell.secondaryTextViewCreationCount == 1)
                #expect(!sec.isHidden)
            } else {
                #expect(cell.secondaryTextViewCreationCount == 0)
            }

            if idx == 15 {
                let pin = try #require(cell.notePinButtonForTesting)
                #expect(!pin.isHidden)
                #expect(pin.accessibilityIdentifier == "reader_block_note_pin_blk_reuse_15")
                // Overhanging note pin (+14pt right of cell bounds) must remain hittable.
                let overhangPoint = CGPoint(x: cell.bounds.width + 6, y: 12)
                #expect(cell.point(inside: overhangPoint, with: nil))
            }

            if idx == 25 {
                let playButton = try #require(cell.playFromHereButtonForTesting)
                #expect(!playButton.isHidden)
                // Overhanging "Play from here" pill (y = -26 above cell bounds) must remain hittable.
                let overhangPoint = CGPoint(x: cell.bounds.width - 30, y: -12)
                #expect(cell.point(inside: overhangPoint, with: nil))
            }
        }
    }

    private func makeRestoredReader(
        db: ReaderPodDatabase, index: Int, width: CGFloat,
        seed: LibraryItemViewModel = ReaderContinuityAcceptanceSeed.makeSeedItem(),
        languageMode: ReaderLanguageMode = .bilingual,
        heroURL: URL? = nil,
        audioTick: AudioPlaybackTickState? = nil,
        onOpenNextArticle: @escaping () -> Void = {},
        onFlush: @escaping (String?) -> Void = { _ in }
    ) -> (ReaderArticleCollectionViewController, ReaderArticleCollectionCoordinator) {
        let store = ReaderPodAppStore(
            database: db,
            seedItems: [seed],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        for idx in 0..<seed.blocks.count {
            LiveTranslationCache.shared.commitTranslationForTesting(
                locatorID: seed.blocks[idx].locatorID,
                text: "[Z\(String(format: "%02d", idx))] 双语测试段落内容，用于验证 UICollectionView 精准复原和上方高度变化原子补偿。",
                targetLanguage: .zhHans,
                articleID: seed.articleID
            )
        }

        let targetLocator = seed.blocks[index].locatorID
        let layout = ReaderArticleCollectionLayout()
        let scrollMetrics = ReaderScrollMetrics()
        let bottomPillState = ReaderBottomPillState()
        let audioFollowState = ReaderAudioFollowOverlayState()
        let appearance = store.appearance
        let stackBase = CGFloat(ReaderTypographyMetrics.listItemSpacing(fontSize: appearance.fontSize))
        let spacingMap = ReaderTypographyMetrics.blockSpacingMap(
            blocks: seed.blocks.map { ($0.locatorID, $0.blockType) },
            fontSize: appearance.fontSize,
            userLineSpacing: appearance.lineSpacing,
            isCJKDominant: languageMode != .original,
            isBilingual: languageMode == .bilingual,
            stackBaseSpacing: Double(stackBase)
        )

        let snapshot = ReaderArticleCollectionSnapshot(
            item: seed,
            store: store,
            blocks: seed.blocks,
            previewTextBlocks: seed.blocks,
            languageMode: languageMode,
            targetLanguage: .zhHans,
            detectedArticleLanguage: "en",
            articleContentVersion: 1,
            locatorAliases: nil,
            annotationsByLocator: [:],
            annotationsRevision: 0,
            appearance: appearance,
            appearanceLayoutKey: "default",
            systemColorScheme: .light,
            effectiveThemeColorScheme: .light,
            mastheadDomain: "readerpod.app",
            mastheadTitle: "ReaderPod",
            showBrandMasthead: heroURL != nil,
            isAwaitingExtraction: false,
            isPaywallHandoff: false,
            isSummaryExpanded: false,
            heroVideo: nil,
            heroBannerURL: heroURL,
            articleRefererURL: nil,
            heroLoadFailed: false,
            showsTranslationBanner: false,
            showsAccessBanner: false,
            isActivelyTranslating: false,
            isAudioActiveOnThisArticle: audioTick != nil,
            isPlayingAudio: audioTick != nil,
            resolvedAudioLocator: audioTick == nil ? nil : targetLocator,
            audioTickState: audioTick,
            followsAudioPlayback: false,
            findController: ReaderDocumentFindController(),
            findHighlightSignature: "hidden",
            citationFlashLocatorID: nil,
            isDeviceOffline: false,
            safeAreaInsets: EdgeInsets(top: 108, leading: 0, bottom: 34, trailing: 0),
            hideTopScrollEdge: false,
            isReaderForegroundVisible: true,
            mediaZoomNamespace: nil,
            resolvedAuthorProfile: nil,
            resolvedAuthorID: nil,
            resolvedAuthorAvatarURL: nil,
            authorAvatarRefreshToken: 0,
            formattedPublishDate: "Dec 21",
            initialRestoreLocatorID: targetLocator,
            stackBaseSpacing: stackBase,
            blockSpacingByID: spacingMap
        )
        let callbacks = ReaderArticleCollectionCallbacks(
            onSurfacePolarityChanged: { _ in },
            onSiteNameResolved: { _ in },
            onTapAuthor: {},
            onToggleSummary: {},
            onCollapseSummary: {},
            onToggleTranslate: {},
            onPlayVideo: { _ in },
            onHeroImageLoadFailed: {},
            onOpenFullScreenImage: { _ in },
            onRetryTranslation: {},
            onOpenOriginal: {},
            onRetryExtraction: {},
            onArchive: {},
            onDelete: {},
            onOpenLink: { _ in },
            onQuickHighlight: { _, _, _, _ in },
            onEditNote: { _, _, _ in },
            onCopyText: { _ in },
            onAskFolio: { _, _ in },
            onRemoveHighlight: { _ in },
            onChangeHighlightColor: { _, _ in },
            onChangeHighlightStyle: { _, _ in },
            onRemoveSpecificHighlight: { _ in },
            onListenFromHere: { _ in },
            onActiveDisplayText: { $0.plainText },
            onScrolledPastMastheadChanged: { _ in },
            onVisibleTopBlockChangedForTranslation: { _ in },
            onSyncAudioFollowOverlay: {},
            onUserStartedScrollingDuringAudio: {},
            onPrefetchImages: {},
            onFlushReadingProgress: { _ in onFlush(scrollMetrics.pendingProgressBlock?.locatorID) },
            onOpenNextArticle: onOpenNextArticle
        )

        let coordinator = ReaderArticleCollectionCoordinator(
            layout: layout,
            snapshot: snapshot,
            callbacks: callbacks,
            scrollMetrics: scrollMetrics,
            bottomPillState: bottomPillState,
            audioFollowOverlayState: audioFollowState
        )
        let vc = ReaderArticleCollectionViewController(layout: layout)
        vc.coordinator = coordinator
        vc.view.frame = CGRect(x: 0, y: 0, width: width, height: 852)
        vc.loadViewIfNeeded()
        vc.view.layoutIfNeeded()
        // Mirror UIKit representable lifecycle: attach runs with non-zero view bounds before
        // initial viewDidLayoutSubviews (previousWidth == 0) and safeAreaInsets delivery.
        coordinator.attach(to: vc.collectionView)
        vc.viewDidLayoutSubviews()
        vc.updateSafeAreaInsets(EdgeInsets(top: 108, leading: 0, bottom: 34, trailing: 0))
        vc.collectionView.layoutIfNeeded()
        return (vc, coordinator)
    }

    private final class ReaderTestHost: UIViewController {
        var onAppear: (() -> Void)?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            onAppear?()
            onAppear = nil
        }
    }

    @Test("Pulling past the top clips the hero at the window edge without resizing it or moving the header")
    func hostedHeroKeepsItsWidthAndPositionDuringTopBounce() async throws {
        try await checkHostedBounce(viewport: CGSize(width: 402, height: 874))
        try await checkHostedBounce(viewport: CGSize(width: 834, height: 1194))
    }

    private func paintedPixelsPerRow(
        in view: UIView, region: CGRect, matching: (UInt8, UInt8, UInt8) -> Bool
    ) throws -> [Int] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: region, format: format).image { _ in
            _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let raster = try #require(image.cgImage)
        let strideBytes = raster.width * 4
        var pixels = [UInt8](repeating: 0, count: strideBytes * raster.height)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: raster.width, height: raster.height,
                bitsPerComponent: 8, bytesPerRow: strideBytes, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(raster, in: CGRect(x: 0, y: 0, width: raster.width, height: raster.height))
        }
        return (0..<raster.height).map { row in
            stride(from: row * strideBytes, to: (row + 1) * strideBytes, by: 4).count { i in
                pixels[i + 3] > 128 && matching(pixels[i], pixels[i + 1], pixels[i + 2])
            }
        }
    }

    private func checkHostedBounce(viewport: CGSize) async throws {
        let url = try #require(URL(string: "https://cdn.readerpod.test/reader-bounce.png"))
        let size = CGSize(width: 300, height: 200)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.magenta.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        RemoteImageCache.shared.seedMemoryCache(image, for: url)
        var seed = ReaderContinuityAcceptanceSeed.makeSeedItem()
        seed.sourceType = .xArticle
        seed.authorAvatarURL = url.absoluteString
        seed.title = "What a Long Voyage Can Teach Us About Returning Home"
        seed.blocks[0] = ContentBlock(
            locatorID: "heading-after-hero", position: 0, blockType: "heading", level: 2,
            plainText: "In the last light before we turned for home, the tall ships disappeared behind the harbor wall and the last ferry left the pier."
        )
        let (vc, coordinator) = makeRestoredReader(
            db: try .inMemory(), index: 0, width: viewport.width, seed: seed, languageMode: .original, heroURL: url
        )
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try #require(scenes.first { $0.keyWindow != nil })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: viewport)
        let parent = ReaderTestHost()
        window.rootViewController = parent
        await withCheckedContinuation { continuation in
            parent.onAppear = { continuation.resume() }
            window.isHidden = false
        }
        defer { window.isHidden = true }
        #expect(!window.isKeyWindow)
        parent.addChild(vc)
        vc.view.frame = CGRect(origin: .zero, size: viewport)
        parent.view.addSubview(vc.view)
        vc.didMove(toParent: parent)
        defer {
            vc.willMove(toParent: nil)
            vc.view.removeFromSuperview()
            vc.removeFromParent()
        }
        let cv = vc.collectionView
        vc.updateSafeAreaInsets(EdgeInsets(top: 116, leading: 0, bottom: 34, trailing: 0))
        vc.additionalSafeAreaInsets = UIEdgeInsets(
            top: max(0, cv.contentInset.top - vc.view.safeAreaInsets.top), left: 0,
            bottom: max(0, cv.contentInset.bottom - vc.view.safeAreaInsets.bottom), right: 0
        )
        let item = try #require(coordinator.layout.index(forItemID: ReaderCollectionItem.hero.id))
        let path = IndexPath(item: item, section: 0)
        let headingPath = IndexPath(item: item + 1, section: 0)
        coordinator.scrollViewWillBeginDragging(cv)
        let top = -cv.adjustedContentInset.top
        cv.setContentOffset(CGPoint(x: 0, y: top), animated: false)
        vc.view.layoutIfNeeded()
        try #require(abs(cv.bounds.width - viewport.width) < 0.5)
        try #require(cv.safeAreaInsets.bottom > 0)
        let hero = try #require(cv.cellForItem(at: path) as? ReaderHostedSwiftUICell)
        let start = hero.convert(hero.bounds, to: vc.view)
        let heading = try #require(cv.cellForItem(at: headingPath) as? ReaderHostedSwiftUICell)
        let headingStart = heading.convert(heading.bounds, to: vc.view)
        try #require(headingStart.minY >= start.maxY && headingStart.height > 44)

        func headingInk(_ cell: UIView) throws -> ClosedRange<Int> {
            let rows = try paintedPixelsPerRow(in: cell, region: cell.bounds) { max($0, $1, $2) < 128 }
            let first = try #require(rows.firstIndex { $0 > 1 })
            let last = try #require(rows.lastIndex { $0 > 1 })
            return first...last
        }
        func checkedCell(at path: IndexPath, from original: CGRect, pull: CGFloat) throws -> ReaderHostedSwiftUICell {
            let cell = try #require(cv.cellForItem(at: path) as? ReaderHostedSwiftUICell)
            let frame = cell.convert(cell.bounds, to: vc.view)
            let attrs = try #require(coordinator.layout.layoutAttributesForItem(at: path))
            let fit = cell.preferredLayoutAttributesFitting(attrs)
            #expect(abs(fit.size.height - original.height) < 0.5)
            #expect(abs(frame.minY - original.minY - pull) < 0.5)
            #expect(abs(frame.height - original.height) < 0.5)
            #expect(abs(frame.width - original.width) < 0.5)
            return cell
        }

        let originalInk = try headingInk(heading)
        let safeBottom = viewport.height - cv.safeAreaInsets.bottom
        func crossesBottomEdge(_ cell: UIView) -> Bool {
            let frame = cell.convert(cell.bounds, to: vc.view)
            return frame.minY < safeBottom && frame.maxY > safeBottom
        }
        let headingPull = max(0, round(safeBottom - headingStart.maxY + 18))
        let heroPull = max(0, round(safeBottom - start.maxY + 18))
        let deepPull = round(viewport.height - start.maxY + start.height * 0.4)
        try #require(deepPull > 0)
        var crossedHero = false
        var crossedHeading = false
        for pull in [0, headingPull, heroPull, deepPull, heroPull, headingPull, 0] {
            cv.setContentOffset(CGPoint(x: 0, y: top - pull), animated: false)
            vc.view.layoutIfNeeded()
            #expect(abs(cv.contentOffset.y - (top - pull)) < 0.5)
            let live = try checkedCell(at: path, from: start, pull: pull)
            crossedHero = crossedHero || crossesBottomEdge(live)
            if headingStart.minY + pull < viewport.height - 1 {
                let subtitle = try checkedCell(at: headingPath, from: headingStart, pull: pull)
                #expect(subtitle.frame.minY >= live.frame.maxY)
                if headingStart.maxY + pull <= viewport.height {
                    crossedHeading = crossedHeading || crossesBottomEdge(subtitle)
                    let ink = try headingInk(subtitle)
                    // Allow one raster row of antialiasing, never a lost line or a shifted heading.
                    #expect(abs(ink.lowerBound - originalInk.lowerBound) <= 1)
                    #expect(abs(ink.upperBound - originalInk.upperBound) <= 1)
                }
            }

            // A full-width cell can still contain a shrunken aspect-fit image.
            let strip = CGRect(x: 0, y: 32, width: live.bounds.width, height: 1)
            let painted = try paintedPixelsPerRow(in: live, region: strip) {
                $0 > 200 && $1 < 50 && $2 > 200
            }
            let width = try #require(painted.first)
            #expect(CGFloat(width) >= start.width - 4, "Only the hairline border may cover the cached image")
        }
        #expect(crossedHero && crossedHeading, "Both hosted rows must pass through the bottom safe area")
    }

    @Test("Reversing onto a prepared paragraph restores live translation, spoken ink and measured height")
    func preparedParagraphResumesLiveUpdatesAfterScrollReversal() async throws {
        var seed = ReaderContinuityAcceptanceSeed.makeSeedItem()
        let index = 20
        let block = ContentBlock(
            locatorID: "reversal-paragraph", position: index, blockType: "paragraph",
            plainText: "Careful readers often return to the sentence they just passed."
        )
        seed.blocks[index] = block
        let tick = AudioPlaybackTickState()
        tick.spokenText = block.plainText
        let (vc, coordinator) = makeRestoredReader(
            db: try .inMemory(), index: index, width: 393, seed: seed, audioTick: tick
        )
        let cv = vc.collectionView
        let item = try #require(coordinator.layout.index(forItemID: block.locatorID))
        let path = IndexPath(item: item, section: 0)
        let cell = try #require(cv.cellForItem(at: path) as? ReaderParagraphCollectionCell)
        let translation = try #require(cell.secondaryTextViewForTesting)
        let original = cell.primaryTextViewForTesting
        let top = cell.convert(cell.bounds, to: vc.view).minY

        // UIKit can return a prepared cell to display without a dequeue or prepareForReuse.
        cv.delegate?.collectionView?(cv, didEndDisplaying: cell, forItemAt: path)
        for (step, count) in [6, 1, 4].enumerated() {
            let text = String(repeating: "读者常会回到刚刚读过的句子。", count: count)
            LiveTranslationCache.shared.commitTranslationForTesting(
                locatorID: block.locatorID, text: text, targetLanguage: .zhHans, articleID: seed.articleID
            )
            if step == 0 {
                cv.delegate?.collectionView?(cv, willDisplay: cell, forItemAt: path)
                #expect(translation.text == text, "The first frame back must include the translation received offscreen")
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            cv.layoutIfNeeded()
            #expect(translation.text == text)
            #expect(abs(cell.bounds.height - translation.frame.maxY) < 1)
            #expect(abs(cell.convert(cell.bounds, to: vc.view).minY - top) < 0.5)
        }

        tick.activeSpokenRange = NSRange(location: 0, length: 7)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let ink = try #require(original.attributedText)
        #expect(ink.string == block.plainText)
        let spoken = try #require(ink.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
        let upcoming = try #require(ink.attribute(.foregroundColor, at: ink.length - 1, effectiveRange: nil) as? UIColor)
        #expect(spoken != upcoming)
    }

    @Test("A delayed fitting pass cannot replace measured prose with its old estimate")
    func staleFittingPreservesMeasuredParagraphAndFollowingText() throws {
        let (vc, coordinator) = makeRestoredReader(db: try .inMemory(), index: 3, width: 393)
        let cv = vc.collectionView
        let layout = coordinator.layout
        let blocks = coordinator.snapshot.blocks
        let item = try #require(layout.index(forItemID: blocks[30].locatorID))
        let path = IndexPath(item: item, section: 0)
        let estimate = try #require(layout.layoutAttributesForItem(at: path))
        cv.setContentOffset(CGPoint(x: 0, y: estimate.frame.minY - cv.adjustedContentInset.top - 48), animated: false)
        cv.layoutIfNeeded()
        let cell = try #require(cv.cellForItem(at: path) as? ReaderParagraphCollectionCell)
        let translation = try #require(cell.secondaryTextViewForTesting)
        let textHeight = translation.frame.maxY
        try #require(abs(estimate.size.height - textHeight) > 1, "The paragraph needs a real height correction")
        let fitted = cell.preferredLayoutAttributesFitting(estimate)
        if layout.shouldInvalidateLayout(forPreferredLayoutAttributes: fitted, withOriginalAttributes: estimate) {
            _ = layout.invalidationContext(forPreferredLayoutAttributes: fitted, withOriginalAttributes: estimate)
        }
        let paragraph = try #require(layout.frame(forItemID: blocks[30].locatorID))
        let following = try #require(layout.frame(forItemID: blocks[31].locatorID))
        #expect(abs(paragraph.height - textHeight) < 1, "The cell must contain the final line without extra blank space")
        #expect(following.minY >= paragraph.minY + textHeight)
    }

    @Test("Elastic pulls keep the reading viewport stable and open the next article only on armed release")
    func elasticEdgesPreserveReadingPositionAndNextArticleGesture() throws {
        for (width, count) in [(393, 40), (834, 1)] {
            var seed = ReaderContinuityAcceptanceSeed.makeSeedItem()
            seed.blocks = Array(seed.blocks.prefix(count))
            var opened = 0
            let (vc, coordinator) = makeRestoredReader(
                db: try .inMemory(), index: count - 1, width: CGFloat(width), seed: seed,
                onOpenNextArticle: { opened += 1 }
            )
            let cv = vc.collectionView
            let metrics = coordinator.scrollMetrics
            let pill = coordinator.bottomPillState
            func drag(to y: CGFloat) {
                cv.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                cv.layoutIfNeeded()
                coordinator.scrollViewDidScroll(cv)
            }

            for atEnd in [false, true] {
                coordinator.scrollViewWillBeginDragging(cv)
                let top = -cv.adjustedContentInset.top
                let end = max(top, cv.contentSize.height + cv.adjustedContentInset.bottom - cv.bounds.height)
                let limit = atEnd ? end : top
                drag(to: limit)
                let readingFrames = metrics.blockFrames
                try #require(!readingFrames.isEmpty)
                let anchor = metrics.firstVisibleLocatorID
                let progress = metrics.pendingProgressBlock?.locatorID
                for distance in [32, 84, 144, 60, 0] {
                    let offset = limit + CGFloat(atEnd ? distance : -distance)
                    drag(to: offset)
                    #expect(abs(cv.contentOffset.y - offset) < 0.5, "UIKit must remain free to bounce")
                    #expect(metrics.blockFrames.keys == readingFrames.keys)
                    for (id, frame) in readingFrames {
                        let current = try #require(metrics.blockFrames[id])
                        #expect(abs(current.minY - frame.minY) < 0.5)
                        #expect(abs(current.maxY - frame.maxY) < 0.5)
                    }
                    #expect(metrics.firstVisibleLocatorID == anchor)
                    #expect(metrics.pendingProgressBlock?.locatorID == progress)
                    #expect(pill.isArmedForNextArticle == (atEnd && distance >= 84))
                }
                coordinator.scrollViewDidEndDragging(cv, willDecelerate: false)
                #expect(opened == 0)
            }

            coordinator.scrollViewWillBeginDragging(cv)
            drag(to: cv.contentOffset.y + 100)
            coordinator.scrollViewDidEndDragging(cv, willDecelerate: true)
            coordinator.scrollViewDidEndDecelerating(cv)
            #expect(opened == 1)
            #expect(!pill.isArmedForNextArticle)
        }
    }

    @Test("ReaderArticleCollectionCoordinator restores mid-article on Frame 0 and compensates above-viewport height shifts at 0.0pt visual delta")
    func coordinatorFrameZeroRestoreAndAboveViewportZeroShift() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-cv-engine-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let db = try ReaderPodDatabase.atPath(tempURL.path)
        let (vc, coordinator) = makeRestoredReader(db: db, index: 20, width: 393)
        let layout = coordinator.layout
        let targetLocator = coordinator.snapshot.blocks[20].locatorID

        // Frame-0 restore must position blk_cont_20 at the visible viewport center directly.
        let targetFrameBefore = try #require(layout.frame(forItemID: targetLocator))
        let offsetBefore = vc.collectionView.contentOffset.y
        let visibleCenterY = vc.collectionView.adjustedContentInset.top
            + (vc.collectionView.bounds.height - vc.collectionView.adjustedContentInset.top - vc.collectionView.adjustedContentInset.bottom) * 0.5
        #expect(abs((targetFrameBefore.midY - offsetBefore) - visibleCenterY) < 1.0)
        #expect(offsetBefore > 1000, "Restored offset must sit deep mid-article, not at y=0")

        // Simulate an item strictly above the viewport (index 3) growing by +125pt -> atomic compensation!
        let screenYBefore = targetFrameBefore.minY - vc.collectionView.contentOffset.y
        let oldHeight3 = try #require(layout.height(at: 3))
        let appliedDelta = layout.applyMeasuredHeight(oldHeight3 + 125, forItemAt: 3, in: vc.collectionView)
        vc.collectionView.layoutIfNeeded()
        let targetFrameAfter = try #require(layout.frame(forItemID: targetLocator))
        let screenYAfter = targetFrameAfter.minY - vc.collectionView.contentOffset.y

        #expect(abs(appliedDelta - 125) < 0.5)
        #expect(abs(screenYAfter - screenYBefore) < 0.5, "Above-viewport height growth must keep visible paragraph locked at 0.0pt visual shift")
    }

    @Test("Above-screen changes preserve visible text and progress follows each settled swipe")
    func restoredParagraphAndSettledProgressFollowRealCollectionCells() throws {
        for (initial, width) in [(8, 320), (20, 393), (26, 834)] {
            var flushed: [String?] = []
            let (vc, coordinator) = makeRestoredReader(
                db: try .inMemory(), index: initial, width: CGFloat(width), onFlush: { flushed.append($0) }
            )
            let cv = vc.collectionView
            let layout = coordinator.layout
            let blocks = coordinator.snapshot.blocks
            let path = try #require(layout.index(forItemID: blocks[initial].locatorID))
            var firstLocator: [UITextView: String] = [:]
            var reusedTextView = false
            func visibleParagraph(_ index: Int) throws -> ReaderParagraphCollectionCell {
                let item = try #require(layout.index(forItemID: blocks[index].locatorID))
                let indexPath = IndexPath(item: item, section: 0)
                try #require(cv.indexPathsForVisibleItems.contains(indexPath))
                let cell = try #require(cv.cellForItem(at: indexPath) as? ReaderParagraphCollectionCell)
                let original = cell.primaryTextViewForTesting
                #expect(original.text == blocks[index].plainText)
                if let previous = firstLocator[original] {
                    if previous != blocks[index].locatorID { reusedTextView = true }
                } else {
                    firstLocator[original] = blocks[index].locatorID
                }
                let translation = try #require(cell.secondaryTextViewForTesting)
                #expect(!translation.isHidden)
                #expect(translation.text.hasPrefix(String(format: "[Z%02d]", index)))
                return cell
            }

            let restored = try visibleParagraph(initial)
            let originalTop = restored.convert(restored.bounds, to: vc.view).minY
            for (relativeIndex, delta) in [(-5, 125), (5, 82), (-5, -71), (-5, -54)] {
                let item = path + relativeIndex
                let oldHeight = try #require(layout.height(at: item))
                layout.applyMeasuredHeight(oldHeight + CGFloat(delta), forItemAt: item, in: cv)
                cv.layoutIfNeeded()
                let visible = try visibleParagraph(initial)
                #expect(abs(visible.convert(visible.bounds, to: vc.view).minY - originalTop) < 0.5)
            }

            let center = (cv.bounds.height + cv.adjustedContentInset.top - cv.adjustedContentInset.bottom) / 2
            for decelerates in [true, false] {
                coordinator.scrollViewWillBeginDragging(cv)
                for step in 1...8 {
                    let index = initial + (decelerates ? step : 8 - step)
                    let frame = try #require(layout.frame(forItemID: blocks[index].locatorID))
                    cv.setContentOffset(CGPoint(x: 0, y: frame.midY - center), animated: false)
                    cv.layoutIfNeeded()
                    coordinator.scrollViewDidScroll(cv)
                    _ = try visibleParagraph(index)
                    #expect(flushed.isEmpty)
                }
                coordinator.scrollViewDidEndDragging(cv, willDecelerate: decelerates)
                if decelerates {
                    #expect(flushed.isEmpty)
                    coordinator.scrollViewDidEndDecelerating(cv)
                }
                let destination = blocks[initial + (decelerates ? 8 : 0)].locatorID
                #expect(flushed == [destination])
                flushed.removeAll()
            }
            #expect(reusedTextView, "Scrolling past multiple screens must reuse text views for different paragraphs")
        }
    }

    @Test("Late saved position cannot override a user-settled live viewport")
    func lateSavedRestoreCannotReplaceLiveViewport() throws {
        var flushed: [String?] = []
        let (vc, coordinator) = makeRestoredReader(
            db: try .inMemory(), index: 2, width: 393, onFlush: { flushed.append($0) }
        )
        let cv = vc.collectionView
        let layout = coordinator.layout
        let blocks = coordinator.snapshot.blocks
        let live = blocks[26].locatorID
        let stale = blocks[2].locatorID
        let estimatedFrame = try #require(layout.frame(forItemID: live))

        // A far-away frame initially uses a typography estimate. At AX3, merely
        // setting that offset can reveal P25 when TextKit measures P26. Exercise
        // the real UICollectionView prefetch path in its six-prose-item batches
        // to establish the same measured prefix a reader has after scrolling.
        let prefixPaths = try blocks.prefix(33).map { block in
            IndexPath(item: try #require(layout.index(forItemID: block.locatorID)), section: 0)
        }
        for start in stride(from: 0, to: prefixPaths.count, by: 6) {
            coordinator.collectionView(
                cv, prefetchItemsAt: Array(prefixPaths[start..<min(start + 6, prefixPaths.count)])
            )
            cv.layoutIfNeeded()
        }

        let center = (cv.bounds.height + cv.adjustedContentInset.top - cv.adjustedContentInset.bottom) / 2
        let frame = try #require(layout.frame(forItemID: live))
        coordinator.scrollViewWillBeginDragging(cv)
        cv.setContentOffset(CGPoint(x: 0, y: frame.midY - center), animated: false)
        cv.layoutIfNeeded()
        coordinator.scrollViewDidScroll(cv)
        coordinator.scrollViewDidEndDragging(cv, willDecelerate: false)
        let visibleIndex = try #require(layout.index(forItemID: live))
        let livePath = IndexPath(item: visibleIndex, section: 0)
        let settledFrame = try #require(layout.frame(forItemID: live))
        let metrics = coordinator.scrollMetrics
        print(
            "[ReaderLateRestore] estimated=\(estimatedFrame) prefetched=\(frame) settled=\(settledFrame) "
            + "offset=\(cv.contentOffset) inset=\(cv.adjustedContentInset) "
            + "visible=\(cv.indexPathsForVisibleItems.map(\.item).sorted()) "
            + "centered=\(metrics.centeredLocatorID ?? "none") pending=\(metrics.pendingProgressBlock?.locatorID ?? "none")"
        )
        try #require(cv.indexPathsForVisibleItems.contains(livePath))
        let liveCell = try #require(cv.cellForItem(at: livePath) as? ReaderParagraphCollectionCell)
        try #require(liveCell.primaryTextViewForTesting.text == blocks[26].plainText)
        try #require(metrics.centeredLocatorID == live)
        try #require(metrics.pendingProgressBlock?.locatorID == live)
        try #require(flushed == [live])
        let priorOffset = cv.contentOffset.y

        // Delayed save/reconciliation provides the initial persisted locator after the
        // reader has already moved. This is the production imperative restoration entry.
        #expect(!coordinator.restoreSavedLocator(stale))
        cv.layoutIfNeeded()

        #expect(abs(cv.contentOffset.y - priorOffset) < 0.5)
        #expect(cv.indexPathsForVisibleItems.contains(livePath))
        #expect(metrics.centeredLocatorID == live)
        #expect(metrics.pendingProgressBlock?.locatorID == live)
        #expect(flushed == [live])
    }

    @Test("ReaderArticleCollectionLayout breaks oscillating preferredLayoutAttributes bursts and returns isolated attribute copies")
    func testLayoutSelfSizingCircuitBreakerAndAttributeCopies() throws {
        let layout = ReaderArticleCollectionLayout()
        let items = [
            ReaderCollectionLayoutItem(id: "__reader_header"),
            ReaderCollectionLayoutItem(id: "blk_0")
        ]
        layout.configure(
            items: items,
            heights: [180, 120],
            horizontalPadding: 20,
            stackBaseSpacing: 12,
            viewportWidth: 393
        )

        let path = IndexPath(item: 0, section: 0)
        let copyA = try #require(layout.layoutAttributesForItem(at: path))
        copyA.size = CGSize(width: 999, height: 999)
        let copyB = try #require(layout.layoutAttributesForItem(at: path))
        #expect(copyB.size.height == 180, "Mutating returned layout attributes must not corrupt cached layout attributes")

        // Simulate an oscillating hosted cell flipping 180 <-> 184 repeatedly within one layout burst.
        var accepted = 0
        for step in 0..<10 {
            let nextHeight: CGFloat = (step % 2 == 0) ? 184 : 180
            let original = try #require(layout.layoutAttributesForItem(at: path))
            let preferred = (original.copy() as? UICollectionViewLayoutAttributes) ?? original
            preferred.size = CGSize(width: original.size.width, height: nextHeight)
            if layout.shouldInvalidateLayout(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original) {
                accepted += 1
                _ = layout.invalidationContext(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original)
            }
        }
        #expect(accepted == 4, "Oscillating self-sizing bursts must be bounded at 4 invalidations to make recursive _updateVisibleCellsNow crashes impossible")
    }

    @Test("CachedRemoteImagePolicy resolves memory-cached frames synchronously, preserves loaded images across redundant updates, and isolates failures per URL")
    func cachedRemoteImagePolicyPreventsScrollFlashAndStaleFailures() throws {
        let urlA = try #require(URL(string: "https://pbs.twimg.com/media/flash-test-a.jpg"))
        let urlB = try #require(URL(string: "https://pbs.twimg.com/media/flash-test-b.jpg"))
        let referer1 = try #require(URL(string: "https://x.com/"))
        let referer2 = try #require(URL(string: "https://x.com/i/article/123"))

        let imageA = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 60)).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        }
        let imageB = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 60)).image { ctx in
            UIColor.magenta.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        }

        // 1. Fresh appearance with memory-cache hit resolves synchronously on Frame 0.
        let memHit = CachedRemoteImagePolicy.resolveFrameImage(
            url: urlB,
            retryID: 0,
            maxPixelSize: RemoteImageCache.defaultMaxPixelSize,
            loadedImage: nil,
            loadedURL: nil,
            memoryLookup: { url, _ in url == urlB ? imageB : nil }
        )
        #expect(memHit.image === imageB)
        #expect(memHit.isSynchronousMemoryHit)

        // 2. Recycled view still holding urlA's state immediately resolves urlB from memory cache without nil flash.
        let recycledHit = CachedRemoteImagePolicy.resolveFrameImage(
            url: urlB,
            retryID: 0,
            maxPixelSize: RemoteImageCache.defaultMaxPixelSize,
            loadedImage: imageA,
            loadedURL: urlA,
            memoryLookup: { url, _ in url == urlB ? imageB : nil }
        )
        #expect(recycledHit.image === imageB)
        #expect(recycledHit.isSynchronousMemoryHit)

        // 3. Redundant update (e.g. referer change or scroll re-appear) preserves loaded image instead of resetting to nil.
        let keySameURLNewReferer = CachedRemoteImagePolicy.LoadKey(
            url: urlA,
            refererURL: referer2,
            retryID: 0,
            maxPixelSize: RemoteImageCache.defaultMaxPixelSize
        )
        #expect(CachedRemoteImagePolicy.shouldPreserveLoadedImage(
            for: keySameURLNewReferer,
            loadedURL: urlA,
            hasLoadedImage: true
        ))
        // Explicit manual retry (retryID > 0) must bypass preservation and reload.
        let keyManualRetry = CachedRemoteImagePolicy.LoadKey(
            url: urlA,
            refererURL: referer1,
            retryID: 1,
            maxPixelSize: RemoteImageCache.defaultMaxPixelSize
        )
        #expect(!CachedRemoteImagePolicy.shouldPreserveLoadedImage(
            for: keyManualRetry,
            loadedURL: urlA,
            hasLoadedImage: true
        ))

        // 4. Failure on urlA must never flash failure UI when recycled to urlB.
        let failedKeyA = CachedRemoteImagePolicy.LoadKey(
            url: urlA,
            refererURL: referer1,
            retryID: 0,
            maxPixelSize: RemoteImageCache.defaultMaxPixelSize
        )
        let activeKeyB = CachedRemoteImagePolicy.LoadKey(
            url: urlB,
            refererURL: referer1,
            retryID: 0,
            maxPixelSize: RemoteImageCache.defaultMaxPixelSize
        )
        #expect(CachedRemoteImagePolicy.isFailureVisible(failedKey: failedKeyA, currentKey: failedKeyA))
        #expect(!CachedRemoteImagePolicy.isFailureVisible(failedKey: failedKeyA, currentKey: activeKeyB))

        // 5. Frame-0 render of NaturalFitRemoteImage paints seeded memory-cached pixels immediately (zero white/placeholder flash).
        let seededURL = try #require(URL(string: "https://pbs.twimg.com/media/frame0-seed-\(UUID().uuidString).png"))
        RemoteImageCache.shared.seedMemoryCache(imageB, for: seededURL)
        let host = UIHostingController(
            rootView: NaturalFitRemoteImage(
                url: seededURL,
                cornerRadius: 10,
                maxHeight: 240,
                surfaceColor: ReaderTheme.light.secondarySurfaceColor(for: .light)
            )
        )
        host.safeAreaRegions = []
        host.view.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        host.view.backgroundColor = .white
        host.view.layoutIfNeeded()
        let rows = try paintedPixelsPerRow(
            in: host.view,
            region: CGRect(x: 0, y: 120, width: 320, height: 1)
        ) { $0 > 200 && $1 < 50 && $2 > 200 }
        let magentaCount = try #require(rows.first)
        #expect(magentaCount >= 300, "Memory-cached NaturalFitRemoteImage must paint image pixels across full width on Frame 0 without placeholder/white flash")
    }

    @Test("InlineVideoPlaybackHandoffState keeps poster visible until AVPlayerLayer.isReadyForDisplay and resets cleanly across recycled URLs")
    func inlineVideoHandoffStatePreventsWhiteFlash() async throws {
        let videoA = try #require(URL(string: "https://video.twimg.com/amplify_video/111/vid/avc1/720x1280/a.mp4"))
        let videoB = try #require(URL(string: "https://video.twimg.com/amplify_video/222/vid/avc1/720x1280/b.mp4"))

        var state = InlineVideoPlaybackHandoffState(activeVideoURL: videoA)
        #expect(!state.showsVideoLayer)
        #expect(state.keepsPosterVisible)

        // Attaching AVQueuePlayer before AVPlayerLayer decodes frame 0 MUST keep poster solidly visible.
        state.isVisible = true
        state.markPlayerAttached(for: videoA)
        #expect(state.hasPlayer)
        #expect(!state.showsVideoLayer, "Video layer must stay hidden until isReadyForDisplay == true")
        #expect(state.keepsPosterVisible)

        // Stale readiness notification for a different URL must be ignored.
        state.updateLayerReadyForDisplay(true, for: videoB)
        #expect(!state.showsVideoLayer)

        // Matching readiness reveals the video layer smoothly over the poster.
        state.updateLayerReadyForDisplay(true, for: videoA)
        #expect(state.showsVideoLayer)
        #expect(!state.keepsPosterVisible)

        // Fullscreen presentation suppresses inline autoplay without tearing down state.
        state.isShowingFullScreen = true
        #expect(!state.shouldAutoPlay)
        state.isShowingFullScreen = false
        #expect(state.shouldAutoPlay)

        // Recycling the cell to videoB resets player & readiness immediately so videoB's poster is shown (never videoA's stale frame).
        let neededTeardown = state.prepareForVideoURL(videoB)
        #expect(neededTeardown)
        #expect(state.activeVideoURL == videoB)
        #expect(!state.hasPlayer)
        #expect(!state.showsVideoLayer)
        #expect(state.keepsPosterVisible)

        // Redundant prepareForVideoURL for the same active URL is a no-op.
        let redundantTeardown = state.prepareForVideoURL(videoB)
        #expect(!redundantTeardown)

        // Sanitized poster URL helper accepts HTTP(S) and rejects plain text captions.
        #expect(InlineVideoPlaybackHandoffState.sanitizedPosterURL(from: "https://pbs.twimg.com/thumb.jpg")?.absoluteString == "https://pbs.twimg.com/thumb.jpg")
        #expect(InlineVideoPlaybackHandoffState.sanitizedPosterURL(from: "Video") == nil)
        #expect(InlineVideoPlaybackHandoffState.sanitizedPosterURL(from: "  ") == nil)

        // PlayerLayerContainerView must never use a white backing surface and must defer readiness callbacks out of attach().
        let container = PlayerLayerContainerView(frame: CGRect(x: 0, y: 0, width: 320, height: 220))
        #expect(container.backgroundColor == .clear)
        #expect(!container.isOpaque)
        #expect(container.playerLayer.backgroundColor == UIColor.clear.cgColor)

        var readinessEvents: [Bool] = []
        container.onReadyForDisplayChanged = { readinessEvents.append($0) }
        container.attach(player: AVQueuePlayer(), videoGravity: .resizeAspectFill)
        #expect(readinessEvents.isEmpty, "attach(player:) must defer readiness callbacks out of makeUIView/updateUIView")
        _ = await waitUntil { !readinessEvents.isEmpty }
        #expect(readinessEvents == [false], "Deferred initial readiness report must fire asynchronously on MainActor")

        let countBeforeNilAttach = readinessEvents.count
        container.attach(player: nil, videoGravity: .resizeAspectFill)
        #expect(readinessEvents.count == countBeforeNilAttach, "attach(player: nil) must also defer callbacks out of updateUIView")
        _ = await waitUntil { readinessEvents.count > countBeforeNilAttach }
        #expect(readinessEvents.count == countBeforeNilAttach + 1)
        #expect(readinessEvents.last == false)

        container.detach()
        #expect(container.playerLayer.player == nil)
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        condition: @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    @Test("ImagePrefetchCoordinator token guard prevents a slow-cancelling task from evicting a re-scheduled replacement")
    func imagePrefetchCoordinatorTokenGuardPreventsStaleCompletionEviction() async throws {
        let urlA = try #require(URL(string: "https://pbs.twimg.com/media/prefetch-race-\(UUID().uuidString).jpg"))
        let reqA = RemoteImagePrefetchRequest(url: urlA)
        let keyA = "\(urlA.absoluteString)@\(reqA.maxPixelSize)"

        actor RaceProbe {
            var startCount = 0
            var firstFinished = false
            var secondCancelled = false
            var firstReleaseRequested = false
            var firstReleaseContinuation: CheckedContinuation<Void, Never>?

            func nextAttempt() -> Int {
                startCount += 1
                return startCount
            }

            func waitUntilFirstCanFinish() async {
                if firstReleaseRequested { return }
                await withCheckedContinuation { continuation in
                    if firstReleaseRequested {
                        continuation.resume()
                    } else {
                        firstReleaseContinuation = continuation
                    }
                }
            }

            func releaseFirstToFinish() {
                firstReleaseRequested = true
                firstReleaseContinuation?.resume()
                firstReleaseContinuation = nil
            }

            func markFirstFinished() { firstFinished = true }
            func markSecondCancelled() { secondCancelled = true }
            func snapshot() -> (starts: Int, firstFinished: Bool, secondCancelled: Bool) {
                (startCount, firstFinished, secondCancelled)
            }
        }
        let probe = RaceProbe()
        let coordinator = ImagePrefetchCoordinator { _ in
            let attempt = await probe.nextAttempt()
            if attempt == 1 {
                // Wait for cancellation, then hold until replacement token 2 is deterministically installed.
                try? await Task.sleep(for: .seconds(30))
                await probe.waitUntilFirstCanFinish()
                await probe.markFirstFinished()
            } else {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    await probe.markSecondCancelled()
                }
            }
        }
        defer {
            coordinator.reset()
            Task { await probe.releaseFirstToFinish() }
        }

        // 1. Start attempt #1 and wait deterministically for it to enter the executor.
        coordinator.schedule(requests: [reqA], maxConcurrent: 2)
        _ = await waitUntil { await probe.snapshot().starts == 1 }
        #expect(coordinator.inFlightKeysForTesting.contains(keyA))

        // 2. Cancel attempt #1, immediately re-schedule urlA as attempt #2, then allow #1 to finish unwinding.
        coordinator.schedule(requests: [], maxConcurrent: 2)
        coordinator.schedule(requests: [reqA], maxConcurrent: 2)
        _ = await waitUntil { await probe.snapshot().starts == 2 }
        await probe.releaseFirstToFinish()

        // 3. Wait deterministically for attempt #1's unwind + MainActor completion hop to execute.
        _ = await waitUntil {
            await probe.snapshot().firstFinished && coordinator.completedTaskCountForTesting >= 1
        }
        let midState = await probe.snapshot()
        #expect(midState.firstFinished, "Cancelled attempt #1 should have finished unwinding")
        #expect(midState.starts == 2, "Replacement attempt #2 should have started once")
        #expect(coordinator.inFlightKeysForTesting.contains(keyA), "Cancelled attempt #1 must not evict replacement attempt #2")

        // 4. Re-scheduling urlA while attempt #2 is still tracked must NOT spawn attempt #3.
        coordinator.schedule(requests: [reqA], maxConcurrent: 2)
        await Task(priority: .utility) { await Task.yield() }.value
        for _ in 0..<5 { await Task.yield() }
        let afterReschedule = await probe.snapshot()
        #expect(afterReschedule.starts == 2, "Tracking attempt #2 must prevent duplicate concurrent executions")

        // 5. Reset must cancel replacement attempt #2 cleanly.
        coordinator.reset()
        _ = await waitUntil { await probe.snapshot().secondCancelled }
        let finalState = await probe.snapshot()
        #expect(finalState.secondCancelled, "reset() must cancel replacement attempt #2")
        #expect(coordinator.inFlightKeysForTesting.isEmpty)
    }

    @Test("ImagePrefetchCoordinator keeps overlapping in-flight prefetches alive across scroll ticks and covers quoted tweet media")
    func imagePrefetchCoordinatorPreservesOverlappingRequestsAndQuotedTweetMedia() async throws {
        let urlA = try #require(URL(string: "https://pbs.twimg.com/media/prefetch-a-\(UUID().uuidString).jpg"))
        let urlB = try #require(URL(string: "https://pbs.twimg.com/media/prefetch-b-\(UUID().uuidString).jpg"))
        let urlC = try #require(URL(string: "https://pbs.twimg.com/media/prefetch-c-\(UUID().uuidString).jpg"))
        let urlD = try #require(URL(string: "https://pbs.twimg.com/media/prefetch-d-\(UUID().uuidString).jpg"))

        actor EventLog {
            var started: [URL] = []
            var cancelled: [URL] = []
            func recordStart(_ url: URL) { started.append(url) }
            func recordCancel(_ url: URL) { cancelled.append(url) }
            func snapshot() -> (started: [URL], cancelled: [URL]) { (started, cancelled) }
        }
        let log = EventLog()
        let coordinator = ImagePrefetchCoordinator { request in
            await log.recordStart(request.url)
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await log.recordCancel(request.url)
            }
        }
        defer { coordinator.reset() }

        let reqA = RemoteImagePrefetchRequest(url: urlA)
        let reqB = RemoteImagePrefetchRequest(url: urlB)
        let reqC = RemoteImagePrefetchRequest(url: urlC)
        let reqD = RemoteImagePrefetchRequest(url: urlD)

        // Initial lookahead window: [A, B, C]
        coordinator.schedule(requests: [reqA, reqB, reqC], maxConcurrent: 3)
        _ = await waitUntil {
            let started = await log.snapshot().started
            return started.contains(urlA) && started.contains(urlB) && started.contains(urlC)
        }

        // Scroll advances by 1 item -> window slides to [B, C, D].
        // A must cancel, B & C must NOT be cancelled or restarted, D must start.
        coordinator.schedule(requests: [reqB, reqC, reqD], maxConcurrent: 3)
        _ = await waitUntil {
            let events = await log.snapshot()
            return events.cancelled.contains(urlA)
                && events.started.contains(urlD)
                && coordinator.completedTaskCountForTesting >= 1
        }
        await Task(priority: .utility) { await Task.yield() }.value

        let events = await log.snapshot()
        #expect(events.cancelled.contains(urlA), "Out-of-window prefetch A must be cancelled")
        #expect(!events.cancelled.contains(urlB), "Overlapping prefetch B must stay alive across scroll ticks")
        #expect(!events.cancelled.contains(urlC), "Overlapping prefetch C must stay alive across scroll ticks")
        #expect(events.started.filter { $0 == urlB }.count == 1, "Overlapping prefetch B must not restart")
        #expect(events.started.filter { $0 == urlC }.count == 1, "Overlapping prefetch C must not restart")
        #expect(events.started.contains(urlD), "Newly visible lookahead prefetch D must start")

        // Verify quoted-tweet media (cover, image, video poster, avatar) are included in articleImageEntries.
        let quoted = EmbeddedQuotedTweet(
            tweetID: "2",
            authorName: "Quoted Author",
            screenName: "quoted",
            avatarURL: "https://pbs.twimg.com/profile_images/quoted-avatar.jpg",
            text: "Quoted post",
            imageURLs: ["https://pbs.twimg.com/media/quoted-photo.jpg"],
            videoURL: "https://video.twimg.com/quoted.mp4",
            videoPosterURL: "https://pbs.twimg.com/amplify_video_thumb/quoted-poster.jpg",
            tweetURL: "https://x.com/quoted/status/2",
            articleCoverURL: "https://pbs.twimg.com/media/quoted-cover.jpg"
        )
        let tweet = EmbeddedTweetPayload(
            tweetID: "1",
            authorName: "Main Author",
            screenName: "main",
            avatarURL: "https://pbs.twimg.com/profile_images/main-avatar.jpg",
            text: "Main post",
            imageURLs: ["https://pbs.twimg.com/media/main-photo.jpg"],
            videoURL: nil,
            videoPosterURL: nil,
            tweetURL: "https://x.com/main/status/1",
            quotedTweet: quoted
        )
        let encoded = try String(decoding: JSONEncoder().encode(tweet), as: UTF8.self)
        let tweetBlock = ContentBlock(
            locatorID: "blk_tweet_1",
            position: 0,
            blockType: "tweet",
            plainText: tweet.text,
            mediaRef: encoded
        )
        let entries = ImagePrefetchPlanner.articleImageEntries(
            blocks: [tweetBlock],
            canonicalURL: "https://x.com/main/status/1"
        )
        let entryURLs = Set(entries.map { $0.request.url.absoluteString })
        #expect(entryURLs.contains("https://pbs.twimg.com/media/main-photo.jpg"))
        #expect(entryURLs.contains("https://pbs.twimg.com/media/quoted-photo.jpg"))
        #expect(entryURLs.contains("https://pbs.twimg.com/amplify_video_thumb/quoted-poster.jpg"))
        #expect(entryURLs.contains("https://pbs.twimg.com/media/quoted-cover.jpg"))
        #expect(entryURLs.contains("https://pbs.twimg.com/profile_images/quoted-avatar.jpg"))
    }

    @Test("Header translation status toggles never force-reconfigure visible inline image or video cells")
    func headerTranslationToggleSkipsVisibleMediaCellReconfiguration() throws {
        var seed = ReaderContinuityAcceptanceSeed.makeSeedItem()
        let imageBlock = ContentBlock(
            locatorID: "blk_media_img",
            position: 0,
            blockType: "image",
            plainText: "",
            mediaRef: "https://pbs.twimg.com/media/stable-inline.jpg"
        )
        let videoBlock = ContentBlock(
            locatorID: "blk_media_vid",
            position: 1,
            blockType: "video",
            plainText: "https://pbs.twimg.com/amplify_video_thumb/stable-poster.jpg",
            mediaRef: "https://video.twimg.com/amplify_video/1/stable.mp4"
        )
        seed.blocks = [imageBlock, videoBlock] + Array(seed.blocks.prefix(6))

        let (vc, coordinator) = makeRestoredReader(
            db: try .inMemory(),
            index: 0,
            width: 393,
            seed: seed,
            languageMode: .original
        )
        let cv = vc.collectionView
        cv.setContentOffset(CGPoint(x: 0, y: -cv.adjustedContentInset.top), animated: false)
        cv.layoutIfNeeded()

        let imgIndex = try #require(coordinator.layout.index(forItemID: imageBlock.locatorID))
        let vidIndex = try #require(coordinator.layout.index(forItemID: videoBlock.locatorID))
        let imgCell = try #require(cv.cellForItem(at: IndexPath(item: imgIndex, section: 0)) as? ReaderHostedSwiftUICell)
        let vidCell = try #require(cv.cellForItem(at: IndexPath(item: vidIndex, section: 0)) as? ReaderHostedSwiftUICell)

        let imgContentViewBefore = ObjectIdentifier(imgCell.contentView.subviews.first ?? imgCell.contentView)
        let vidContentViewBefore = ObjectIdentifier(vidCell.contentView.subviews.first ?? vidCell.contentView)
        let imgSigBefore = imgCell.lastConfigSignature
        let vidSigBefore = vidCell.lastConfigSignature

        // Flip isActivelyTranslating false -> true (which previously triggered forceHostedRefresh: true on ALL cells).
        let snap = coordinator.snapshot
        let translatingSnapshot = ReaderArticleCollectionSnapshot(
            item: snap.item,
            store: snap.store,
            blocks: snap.blocks,
            previewTextBlocks: snap.previewTextBlocks,
            languageMode: snap.languageMode,
            targetLanguage: snap.targetLanguage,
            detectedArticleLanguage: snap.detectedArticleLanguage,
            articleContentVersion: snap.articleContentVersion,
            locatorAliases: snap.locatorAliases,
            annotationsByLocator: snap.annotationsByLocator,
            annotationsRevision: snap.annotationsRevision + 1,
            appearance: snap.appearance,
            appearanceLayoutKey: snap.appearanceLayoutKey,
            systemColorScheme: snap.systemColorScheme,
            effectiveThemeColorScheme: snap.effectiveThemeColorScheme,
            mastheadDomain: snap.mastheadDomain,
            mastheadTitle: snap.mastheadTitle,
            showBrandMasthead: snap.showBrandMasthead,
            isAwaitingExtraction: snap.isAwaitingExtraction,
            isPaywallHandoff: snap.isPaywallHandoff,
            isSummaryExpanded: snap.isSummaryExpanded,
            heroVideo: snap.heroVideo,
            heroBannerURL: snap.heroBannerURL,
            articleRefererURL: snap.articleRefererURL,
            heroLoadFailed: snap.heroLoadFailed,
            showsTranslationBanner: snap.showsTranslationBanner,
            showsAccessBanner: snap.showsAccessBanner,
            isActivelyTranslating: true,
            isAudioActiveOnThisArticle: snap.isAudioActiveOnThisArticle,
            isPlayingAudio: snap.isPlayingAudio,
            resolvedAudioLocator: snap.resolvedAudioLocator,
            audioTickState: snap.audioTickState,
            followsAudioPlayback: snap.followsAudioPlayback,
            findController: snap.findController,
            findHighlightSignature: snap.findHighlightSignature,
            citationFlashLocatorID: snap.citationFlashLocatorID,
            isDeviceOffline: snap.isDeviceOffline,
            safeAreaInsets: snap.safeAreaInsets,
            hideTopScrollEdge: snap.hideTopScrollEdge,
            isReaderForegroundVisible: snap.isReaderForegroundVisible,
            mediaZoomNamespace: snap.mediaZoomNamespace,
            resolvedAuthorProfile: snap.resolvedAuthorProfile,
            resolvedAuthorID: snap.resolvedAuthorID,
            resolvedAuthorAvatarURL: snap.resolvedAuthorAvatarURL,
            authorAvatarRefreshToken: snap.authorAvatarRefreshToken,
            formattedPublishDate: snap.formattedPublishDate,
            initialRestoreLocatorID: snap.initialRestoreLocatorID,
            stackBaseSpacing: snap.stackBaseSpacing,
            blockSpacingByID: snap.blockSpacingByID
        )
        coordinator.applySnapshot(translatingSnapshot, callbacks: coordinator.callbacks)

        #expect(imgCell.lastConfigSignature == imgSigBefore, "Inline image signature must stay unchanged when header translation state or unrelated annotations change")
        #expect(vidCell.lastConfigSignature == vidSigBefore, "Inline video signature must stay unchanged when header translation state or unrelated annotations change")
        #expect(ObjectIdentifier(imgCell.contentView.subviews.first ?? imgCell.contentView) == imgContentViewBefore)
        #expect(ObjectIdentifier(vidCell.contentView.subviews.first ?? vidCell.contentView) == vidContentViewBefore)

        // Annotated image blocks MUST update signature when annotationsRevision bumps (e.g. color/style/note edits).
        let imgAnnotation = ReaderAnnotation(
            itemID: snap.item.id,
            articleID: snap.item.id,
            articleTitle: snap.item.title,
            sourceDomain: "x.com",
            locatorID: imageBlock.locatorID,
            quotedText: "Inline caption"
        )
        let annotatedSnapshot = ReaderArticleCollectionSnapshot(
            item: snap.item,
            store: snap.store,
            blocks: snap.blocks,
            previewTextBlocks: snap.previewTextBlocks,
            languageMode: snap.languageMode,
            targetLanguage: snap.targetLanguage,
            detectedArticleLanguage: snap.detectedArticleLanguage,
            articleContentVersion: snap.articleContentVersion,
            locatorAliases: snap.locatorAliases,
            annotationsByLocator: [imageBlock.locatorID: [imgAnnotation]],
            annotationsRevision: snap.annotationsRevision + 2,
            appearance: snap.appearance,
            appearanceLayoutKey: snap.appearanceLayoutKey,
            systemColorScheme: snap.systemColorScheme,
            effectiveThemeColorScheme: snap.effectiveThemeColorScheme,
            mastheadDomain: snap.mastheadDomain,
            mastheadTitle: snap.mastheadTitle,
            showBrandMasthead: snap.showBrandMasthead,
            isAwaitingExtraction: snap.isAwaitingExtraction,
            isPaywallHandoff: snap.isPaywallHandoff,
            isSummaryExpanded: snap.isSummaryExpanded,
            heroVideo: snap.heroVideo,
            heroBannerURL: snap.heroBannerURL,
            articleRefererURL: snap.articleRefererURL,
            heroLoadFailed: snap.heroLoadFailed,
            showsTranslationBanner: snap.showsTranslationBanner,
            showsAccessBanner: snap.showsAccessBanner,
            isActivelyTranslating: true,
            isAudioActiveOnThisArticle: snap.isAudioActiveOnThisArticle,
            isPlayingAudio: snap.isPlayingAudio,
            resolvedAudioLocator: snap.resolvedAudioLocator,
            audioTickState: snap.audioTickState,
            followsAudioPlayback: snap.followsAudioPlayback,
            findController: snap.findController,
            findHighlightSignature: snap.findHighlightSignature,
            citationFlashLocatorID: snap.citationFlashLocatorID,
            isDeviceOffline: snap.isDeviceOffline,
            safeAreaInsets: snap.safeAreaInsets,
            hideTopScrollEdge: snap.hideTopScrollEdge,
            isReaderForegroundVisible: snap.isReaderForegroundVisible,
            mediaZoomNamespace: snap.mediaZoomNamespace,
            resolvedAuthorProfile: AuthorEntityProfile(
                authorID: "author-1",
                domain: "x.com",
                displayName: "Author",
                isPersonalSite: false,
                avatarURL: "https://pbs.twimg.com/profile_images/a.jpg"
            ),
            resolvedAuthorID: "author-1",
            resolvedAuthorAvatarURL: URL(string: "https://pbs.twimg.com/profile_images/a.jpg"),
            authorAvatarRefreshToken: snap.authorAvatarRefreshToken,
            formattedPublishDate: snap.formattedPublishDate,
            initialRestoreLocatorID: snap.initialRestoreLocatorID,
            stackBaseSpacing: snap.stackBaseSpacing,
            blockSpacingByID: snap.blockSpacingByID
        )
        coordinator.applySnapshot(annotatedSnapshot, callbacks: coordinator.callbacks)
        let imgSigAnnotatedRev1 = imgCell.lastConfigSignature
        #expect(imgSigAnnotatedRev1 != imgSigBefore, "Adding an annotation on the image block must update its signature")

        let headerIndex = try #require(coordinator.layout.index(forItemID: "__reader_header"))
        let headerCell = try #require(cv.cellForItem(at: IndexPath(item: headerIndex, section: 0)) as? ReaderHostedSwiftUICell)
        let headerSigBeforeProfileUpdate = headerCell.lastConfigSignature

        // Mutating the existing annotation (same count == 1, higher annotationsRevision) AND updating author profile fields
        // (isPersonalSite / resolvedAuthorID / resolvedAuthorAvatarURL) must update both signatures.
        let editedSnapshot = ReaderArticleCollectionSnapshot(
            item: snap.item,
            store: snap.store,
            blocks: snap.blocks,
            previewTextBlocks: snap.previewTextBlocks,
            languageMode: snap.languageMode,
            targetLanguage: snap.targetLanguage,
            detectedArticleLanguage: snap.detectedArticleLanguage,
            articleContentVersion: snap.articleContentVersion,
            locatorAliases: snap.locatorAliases,
            annotationsByLocator: [imageBlock.locatorID: [imgAnnotation]],
            annotationsRevision: snap.annotationsRevision + 3,
            appearance: snap.appearance,
            appearanceLayoutKey: snap.appearanceLayoutKey,
            systemColorScheme: snap.systemColorScheme,
            effectiveThemeColorScheme: snap.effectiveThemeColorScheme,
            mastheadDomain: snap.mastheadDomain,
            mastheadTitle: snap.mastheadTitle,
            showBrandMasthead: snap.showBrandMasthead,
            isAwaitingExtraction: snap.isAwaitingExtraction,
            isPaywallHandoff: snap.isPaywallHandoff,
            isSummaryExpanded: snap.isSummaryExpanded,
            heroVideo: snap.heroVideo,
            heroBannerURL: snap.heroBannerURL,
            articleRefererURL: snap.articleRefererURL,
            heroLoadFailed: snap.heroLoadFailed,
            showsTranslationBanner: snap.showsTranslationBanner,
            showsAccessBanner: snap.showsAccessBanner,
            isActivelyTranslating: true,
            isAudioActiveOnThisArticle: snap.isAudioActiveOnThisArticle,
            isPlayingAudio: snap.isPlayingAudio,
            resolvedAudioLocator: snap.resolvedAudioLocator,
            audioTickState: snap.audioTickState,
            followsAudioPlayback: snap.followsAudioPlayback,
            findController: snap.findController,
            findHighlightSignature: snap.findHighlightSignature,
            citationFlashLocatorID: snap.citationFlashLocatorID,
            isDeviceOffline: snap.isDeviceOffline,
            safeAreaInsets: snap.safeAreaInsets,
            hideTopScrollEdge: snap.hideTopScrollEdge,
            isReaderForegroundVisible: snap.isReaderForegroundVisible,
            mediaZoomNamespace: snap.mediaZoomNamespace,
            resolvedAuthorProfile: AuthorEntityProfile(
                authorID: "author-2",
                domain: "x.com",
                displayName: "Author",
                isPersonalSite: true,
                avatarURL: "https://pbs.twimg.com/profile_images/a.jpg"
            ),
            resolvedAuthorID: "author-2",
            resolvedAuthorAvatarURL: URL(string: "https://pbs.twimg.com/profile_images/b.jpg"),
            authorAvatarRefreshToken: snap.authorAvatarRefreshToken,
            formattedPublishDate: snap.formattedPublishDate,
            initialRestoreLocatorID: snap.initialRestoreLocatorID,
            stackBaseSpacing: snap.stackBaseSpacing,
            blockSpacingByID: snap.blockSpacingByID
        )
        coordinator.applySnapshot(editedSnapshot, callbacks: coordinator.callbacks)
        #expect(imgCell.lastConfigSignature != imgSigAnnotatedRev1, "Editing an annotated image's annotation (same count, new revision) must refresh the image cell")
        #expect(headerCell.lastConfigSignature != headerSigBeforeProfileUpdate, "Updating header author profile isPersonalSite/authorID/avatarURL must refresh the header cell")
        #expect(vidCell.lastConfigSignature == vidSigBefore, "Unrelated inline video cell must still stay untouched")
    }
}
#endif
