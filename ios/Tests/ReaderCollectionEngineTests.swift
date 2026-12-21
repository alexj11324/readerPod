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
        db: ReaderPodDatabase, index: Int, width: CGFloat, onFlush: @escaping (String?) -> Void = { _ in }
    ) -> (ReaderArticleCollectionViewController, ReaderArticleCollectionCoordinator) {
        let seed = ReaderContinuityAcceptanceSeed.makeSeedItem()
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
            isCJKDominant: true,
            isBilingual: true,
            stackBaseSpacing: Double(stackBase)
        )

        let snapshot = ReaderArticleCollectionSnapshot(
            item: seed,
            store: store,
            blocks: seed.blocks,
            previewTextBlocks: seed.blocks,
            languageMode: .bilingual,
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
            showBrandMasthead: false,
            isAwaitingExtraction: false,
            isPaywallHandoff: false,
            isSummaryExpanded: false,
            heroVideo: nil,
            heroBannerURL: nil,
            articleRefererURL: nil,
            heroLoadFailed: false,
            showsTranslationBanner: false,
            showsAccessBanner: false,
            isActivelyTranslating: false,
            isAudioActiveOnThisArticle: false,
            isPlayingAudio: false,
            resolvedAudioLocator: nil,
            audioTickState: nil,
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
            onOpenNextArticle: {}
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
            let (vc, coordinator) = makeRestoredReader(db: try .inMemory(), index: initial, width: CGFloat(width)) {
                flushed.append($0)
            }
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
            let nextHeight: CGFloat = step.isMultiple(of: 2) ? 184 : 180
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

    @Test("Retry updating AccessStateBannerView reason/importStatus reconfigures visible cell, invalidates chrome height cache, and resizes layout")
    func testRetryUpdatesVisibleAccessBannerAndHeaderSignaturesWithoutStaleState() throws {
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(),
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        var item = try #require(ReaderPodAppStore.sampleItems.first)
        item.accessState = .fetchFailed
        item.importStatus = "failed"
        item.bodyCompleteness = .empty
        item.fallbackReason = nil
        item.blocks = []

        func makeSnapshot(for currentItem: LibraryItemViewModel) -> ReaderArticleCollectionSnapshot {
            let stackBase = CGFloat(ReaderTypographyMetrics.listItemSpacing(fontSize: store.appearance.fontSize))
            return ReaderArticleCollectionSnapshot(
                item: currentItem,
                store: store,
                blocks: currentItem.blocks,
                previewTextBlocks: currentItem.blocks,
                languageMode: .original,
                targetLanguage: .zhHans,
                detectedArticleLanguage: "en",
                articleContentVersion: currentItem.contentVersion,
                locatorAliases: nil,
                annotationsByLocator: [:],
                annotationsRevision: 0,
                appearance: store.appearance,
                appearanceLayoutKey: "default",
                systemColorScheme: .light,
                effectiveThemeColorScheme: .light,
                mastheadDomain: currentItem.sourceDomain,
                mastheadTitle: currentItem.sourceDomain,
                showBrandMasthead: true,
                isAwaitingExtraction: false,
                isPaywallHandoff: false,
                isSummaryExpanded: false,
                heroVideo: nil,
                heroBannerURL: nil,
                articleRefererURL: nil,
                heroLoadFailed: false,
                showsTranslationBanner: false,
                showsAccessBanner: true,
                isActivelyTranslating: false,
                isAudioActiveOnThisArticle: false,
                isPlayingAudio: false,
                resolvedAudioLocator: nil,
                audioTickState: nil,
                followsAudioPlayback: false,
                findController: ReaderDocumentFindController(),
                findHighlightSignature: "hidden",
                citationFlashLocatorID: nil,
                isDeviceOffline: false,
                safeAreaInsets: EdgeInsets(top: 98, leading: 0, bottom: 34, trailing: 0),
                hideTopScrollEdge: true,
                isReaderForegroundVisible: true,
                mediaZoomNamespace: nil,
                resolvedAuthorProfile: nil,
                resolvedAuthorID: nil,
                resolvedAuthorAvatarURL: nil,
                authorAvatarRefreshToken: 0,
                formattedPublishDate: "Dec 21",
                initialRestoreLocatorID: nil,
                stackBaseSpacing: stackBase,
                blockSpacingByID: [:]
            )
        }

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
            onFlushReadingProgress: { _ in },
            onOpenNextArticle: {}
        )

        let layout = ReaderArticleCollectionLayout()
        let initialSnapshot = makeSnapshot(for: item)
        let coordinator = ReaderArticleCollectionCoordinator(
            layout: layout,
            snapshot: initialSnapshot,
            callbacks: callbacks,
            scrollMetrics: ReaderScrollMetrics(),
            bottomPillState: ReaderBottomPillState(),
            audioFollowOverlayState: ReaderAudioFollowOverlayState()
        )
        let vc = ReaderArticleCollectionViewController(layout: layout)
        vc.coordinator = coordinator
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.frame = window.bounds
        vc.loadViewIfNeeded()
        vc.view.layoutIfNeeded()
        coordinator.attach(to: vc.collectionView)
        vc.viewDidLayoutSubviews()
        vc.updateSafeAreaInsets(EdgeInsets(top: 98, leading: 0, bottom: 34, trailing: 0))
        vc.collectionView.layoutIfNeeded()

        let bannerPath = try #require(
            layout.items.firstIndex(where: { $0.id == ReaderCollectionItem.accessBanner.id })
                .map { IndexPath(item: $0, section: 0) }
        )
        let headerPath = try #require(
            layout.items.firstIndex(where: { $0.id == ReaderCollectionItem.header.id })
                .map { IndexPath(item: $0, section: 0) }
        )
        let initialBannerCell = try #require(vc.collectionView.cellForItem(at: bannerPath) as? ReaderHostedSwiftUICell)
        let initialHeaderCell = try #require(vc.collectionView.cellForItem(at: headerPath) as? ReaderHostedSwiftUICell)
        let initialBannerSig = try #require(initialBannerCell.lastConfigSignature)
        let initialHeaderSig = try #require(initialHeaderCell.lastConfigSignature)
        #expect(initialBannerSig.contains("|failed|"))
        #expect(initialHeaderSig.contains("|ha:false|"))

        // Prime ReaderChromeHeightCache for the access banner to verify transition invalidates cached height.
        let cachedBannerKey = ReaderChromeHeightCache.Key(
            articleID: initialSnapshot.articleKey,
            itemID: ReaderCollectionItem.accessBanner.id,
            widthTenths: Int((layout.columnWidth(for: 393) * 10).rounded()),
            appearanceLayoutKey: initialSnapshot.appearanceLayoutKey,
            languageModeRaw: initialSnapshot.languageMode.rawValue,
            targetLanguageRaw: initialSnapshot.targetLanguage.rawValue,
            contentSizeCategory: ReaderBlockHeightEngine.activeContentSizeCategory()
        )
        ReaderChromeHeightCache.shared.store(140, for: cachedBannerKey)
        #expect(ReaderChromeHeightCache.shared.height(for: cachedBannerKey) == 140)

        // Simulate Retry failing with a long localized reason while structureSignature & blocks remain identical (`[]`).
        var retriedItem = item
        let retryReason = "Sign in to ReaderPod to load this article. Additional retry context spanning multiple lines to confirm banner cell height expands cleanly."
        retriedItem.accessState = .partialExtraction
        retriedItem.importStatus = "fallback"
        retriedItem.fallbackReason = retryReason
        let retriedSnapshot = makeSnapshot(for: retriedItem)
        let initialBannerHeight = try #require(layout.height(at: bannerPath.item))

        coordinator.applySnapshot(retriedSnapshot, callbacks: callbacks)
        vc.collectionView.layoutIfNeeded()

        #expect(
            ReaderChromeHeightCache.shared.height(for: cachedBannerKey) == nil,
            "AccessStateBanner transition must invalidate stale ReaderChromeHeightCache entry"
        )
        let updatedBannerCell = try #require(vc.collectionView.cellForItem(at: bannerPath) as? ReaderHostedSwiftUICell)
        let updatedBannerSig = try #require(updatedBannerCell.lastConfigSignature)
        #expect(updatedBannerSig != initialBannerSig)
        #expect(updatedBannerSig.contains("partial_extraction|fallback|\(retryReason)"))
        let updatedBannerHeight = try #require(layout.height(at: bannerPath.item))
        #expect(updatedBannerHeight > initialBannerHeight, "Expanded localized retry reason must resize banner layout height")

        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif
