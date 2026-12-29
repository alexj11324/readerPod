import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit

/// `UICollectionViewDataSource`, `UICollectionViewDelegate`, and `UICollectionViewDataSourcePrefetching`
/// coordinator powering `ArticleReaderView`'s 120Hz UIKit reader engine.
@MainActor
final class ReaderArticleCollectionCoordinator: NSObject,
    UICollectionViewDataSource,
    UICollectionViewDelegate,
    UICollectionViewDataSourcePrefetching
{
    let layout: ReaderArticleCollectionLayout
    weak var collectionView: UICollectionView?
    let scrollMetrics: ReaderScrollMetrics
    let bottomPillState: ReaderBottomPillState
    let audioFollowOverlayState: ReaderAudioFollowOverlayState

    private(set) var snapshot: ReaderArticleCollectionSnapshot
    var callbacks: ReaderArticleCollectionCallbacks
    private(set) var items: [ReaderCollectionItem] = []
    private(set) var lastContainerWidth: CGFloat = 0

    var styleContext: ReaderParagraphStyleContext
    private var lastItemStructureSignature: String = ""
    private var lastLayoutMetricsSignature: String = ""
    private var lastVisualStyleSignature: String = ""
    private var lastAnnotationsRevision: Int = -1
    private var lastFindHighlightSignature: String = ""
    private var lastActiveAudioLocator: String?
    private var lastIsPlayingAudio: Bool = false
    private var lastFollowsAudioPlayback: Bool = true
    private var lastCitationFlashLocator: String?
    private var currentCenteredAudioPreviewLocatorID: String?

    private var pendingInitialRestoreLocatorID: String?
    private var hasAppliedInitialRestore: Bool = false
    private var hasUserInteractedWithScroll: Bool = false
    private var pendingReflowAnchor: ReaderPixelAnchor?
    private var isApplyingProgrammaticOffset: Bool = false
    private var representableUpdateDepth: Int = 0
    private var exactMeasuredItemIDs: Set<String> = []
    private var lastReportedScrolledPastMasthead: Bool?
    private var openingTranslationLocatorID: String?

    func performRepresentableUpdate(_ body: () -> Void) {
        representableUpdateDepth += 1
        defer { representableUpdateDepth -= 1 }
        body()
    }

    private func emitSwiftUIStateUpdate(_ work: @escaping @MainActor () -> Void) {
        if representableUpdateDepth > 0 {
            Task { @MainActor in
                work()
            }
        } else {
            work()
        }
    }

    init(
        layout: ReaderArticleCollectionLayout,
        snapshot: ReaderArticleCollectionSnapshot,
        callbacks: ReaderArticleCollectionCallbacks,
        scrollMetrics: ReaderScrollMetrics,
        bottomPillState: ReaderBottomPillState,
        audioFollowOverlayState: ReaderAudioFollowOverlayState
    ) {
        self.layout = layout
        self.snapshot = snapshot
        self.callbacks = callbacks
        self.scrollMetrics = scrollMetrics
        self.bottomPillState = bottomPillState
        self.audioFollowOverlayState = audioFollowOverlayState
        self.styleContext = ReaderParagraphStyleContext(
            appearance: snapshot.appearance,
            systemColorScheme: snapshot.systemColorScheme
        )
        self.pendingInitialRestoreLocatorID = snapshot.initialRestoreLocatorID
        super.init()

        layout.onHostedCellHeightUpdated = { [weak self] itemID, height in
            self?.cacheHostedHeight(height, forItemID: itemID)
        }
    }

    func attach(to collectionView: UICollectionView) {
        self.collectionView = collectionView
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        applySnapshot(snapshot, callbacks: callbacks, forceRebuild: true)
    }

    // MARK: - Snapshot Diffing & Incremental Updates

    func applySnapshot(
        _ nextSnapshot: ReaderArticleCollectionSnapshot,
        callbacks nextCallbacks: ReaderArticleCollectionCallbacks,
        forceRebuild: Bool = false
    ) {
        self.callbacks = nextCallbacks
        let previousSnapshot = self.snapshot
        self.snapshot = nextSnapshot

        let articleChanged = !nextSnapshot.store.isSameReconciledArticle(
            previousSnapshot.item,
            nextSnapshot.item
        )
        let visualStyleChanged = forceRebuild || lastVisualStyleSignature != nextSnapshot.visualStyleSignature
        let layoutMetricsChanged = forceRebuild || lastLayoutMetricsSignature != nextSnapshot.layoutMetricsSignature
        if visualStyleChanged {
            styleContext = ReaderParagraphStyleContext(
                appearance: nextSnapshot.appearance,
                systemColorScheme: nextSnapshot.systemColorScheme
            )
        }

        let nextItems = Self.buildItems(from: nextSnapshot)
        let nextStructureSignature = Self.structureSignature(for: nextSnapshot, items: nextItems)
        let structureChanged = forceRebuild || articleChanged || nextStructureSignature != lastItemStructureSignature

        if articleChanged {
            hasAppliedInitialRestore = false
            hasUserInteractedWithScroll = false
            pendingInitialRestoreLocatorID = nextSnapshot.initialRestoreLocatorID
            pendingReflowAnchor = nil
            exactMeasuredItemIDs.removeAll()
            currentCenteredAudioPreviewLocatorID = nil
            lastReportedScrolledPastMasthead = nil
        }

        if structureChanged || layoutMetricsChanged {
            rebuildItemsAndLayout(
                nextItems: nextItems,
                nextStructureSignature: nextStructureSignature,
                structureChanged: structureChanged,
                articleChanged: articleChanged
            )
        } else {
            let annotationsChanged = lastAnnotationsRevision != nextSnapshot.annotationsRevision
            let findChanged = lastFindHighlightSignature != nextSnapshot.findHighlightSignature
            let audioChanged = lastActiveAudioLocator != nextSnapshot.resolvedAudioLocator
                || lastIsPlayingAudio != nextSnapshot.isPlayingAudio
                || lastFollowsAudioPlayback != nextSnapshot.followsAudioPlayback
            let flashChanged = lastCitationFlashLocator != nextSnapshot.citationFlashLocatorID
            let headerMetadataChanged = previousSnapshot.isActivelyTranslating != nextSnapshot.isActivelyTranslating
                || previousSnapshot.authorAvatarRefreshToken != nextSnapshot.authorAvatarRefreshToken
                || previousSnapshot.resolvedAuthorProfile != nextSnapshot.resolvedAuthorProfile
                || previousSnapshot.mastheadTitle != nextSnapshot.mastheadTitle
                || previousSnapshot.isSummaryExpanded != nextSnapshot.isSummaryExpanded

            if visualStyleChanged || annotationsChanged || findChanged || audioChanged || flashChanged || headerMetadataChanged {
                reconfigureVisibleCells(forceHostedRefresh: visualStyleChanged)
            }
            // A retained banner captures these values by copy. Refresh just its hosted cell,
            // including a prepared cell that UIKit may redisplay without a fresh dequeue.
            if nextSnapshot.showsTranslationBanner,
               previousSnapshot.isDeviceOffline != nextSnapshot.isDeviceOffline
                || previousSnapshot.hasPartialTranslation != nextSnapshot.hasPartialTranslation,
               let index = layout.index(forItemID: ReaderCollectionItem.translationBanner.id),
               let cell = collectionView?.cellForItem(at: IndexPath(item: index, section: 0)) as? ReaderHostedSwiftUICell {
                configureHostedCell(cell, for: .translationBanner)
                cell.invalidateIntrinsicContentSize()
            }
        }

        lastAnnotationsRevision = nextSnapshot.annotationsRevision
        lastFindHighlightSignature = nextSnapshot.findHighlightSignature
        lastActiveAudioLocator = nextSnapshot.resolvedAudioLocator
        lastIsPlayingAudio = nextSnapshot.isPlayingAudio
        lastFollowsAudioPlayback = nextSnapshot.followsAudioPlayback
        lastCitationFlashLocator = nextSnapshot.citationFlashLocatorID
        lastLayoutMetricsSignature = nextSnapshot.layoutMetricsSignature
        lastVisualStyleSignature = nextSnapshot.visualStyleSignature
    }

    private func rebuildItemsAndLayout(
        nextItems: [ReaderCollectionItem],
        nextStructureSignature: String,
        structureChanged: Bool,
        articleChanged: Bool
    ) {
        let cv = collectionView
        let viewportWidth = resolvedViewportWidth(in: cv)

        var anchorToRestore: ReaderPixelAnchor?
        if !articleChanged, let cv, pendingInitialRestoreLocatorID == nil || hasUserInteractedWithScroll {
            if let explicit = pendingReflowAnchor {
                anchorToRestore = explicit
                pendingReflowAnchor = nil
            } else {
                let minOffsetY = -cv.adjustedContentInset.top
                if (cv.contentOffset.y - minOffsetY) >= 48 {
                    let blockIDs = Set(snapshot.blocks.map(\.locatorID))
                    anchorToRestore = layout.capturePixelAnchor(
                        contentOffsetY: cv.contentOffset.y,
                        viewportHeight: cv.bounds.height,
                        topInset: cv.adjustedContentInset.top,
                        bottomInset: cv.adjustedContentInset.bottom,
                        preferredItemID: scrollMetrics.currentReadingAnchorLocatorID(
                            now: ProcessInfo.processInfo.systemUptime
                        ),
                        eligibleIDs: blockIDs
                    )
                }
            }
        } else if articleChanged {
            pendingReflowAnchor = nil
        }

        items = nextItems
        openingTranslationLocatorID = snapshot.blocks.first(where: { LiveTranslationCache.isTranslatableBlock($0) })?.locatorID
            ?? snapshot.blocks.first?.locatorID
        lastItemStructureSignature = nextStructureSignature
        exactMeasuredItemIDs.removeAll()

        let columnWidth = layout.columnWidth(for: viewportWidth)
        let premeasureLimit = computeExactPremeasureLimit(
            items: nextItems,
            anchorID: pendingInitialRestoreLocatorID ?? anchorToRestore?.itemID
        )
        let (layoutItems, heights) = buildLayoutSpecsAndHeights(
            items: nextItems,
            columnWidth: columnWidth,
            premeasureThroughItemIndex: premeasureLimit
        )

        layout.configure(
            items: layoutItems,
            heights: heights,
            horizontalPadding: snapshot.appearance.marginWidth.horizontalPadding,
            stackBaseSpacing: snapshot.stackBaseSpacing,
            viewportWidth: viewportWidth
        )

        guard let cv else { return }

        let targetOffsetAfterRebuild: CGFloat?
        if let restoreID = pendingInitialRestoreLocatorID,
           !hasUserInteractedWithScroll,
           cv.bounds.width > 0,
           cv.bounds.height > 0 {
            targetOffsetAfterRebuild = layout.targetContentOffsetY(
                forCenteringItemID: restoreID,
                viewportHeight: cv.bounds.height,
                contentInset: cv.adjustedContentInset,
                alignment: .center
            )
            if targetOffsetAfterRebuild != nil {
                hasAppliedInitialRestore = true
            }
        } else if let anchor = anchorToRestore {
            targetOffsetAfterRebuild = layout.targetContentOffsetY(
                forPreservingAnchor: anchor,
                viewportHeight: cv.bounds.height,
                contentInset: cv.adjustedContentInset
            )
        } else if articleChanged {
            targetOffsetAfterRebuild = -cv.adjustedContentInset.top
        } else {
            targetOffsetAfterRebuild = nil
        }

        if structureChanged {
            UIView.performWithoutAnimation {
                isApplyingProgrammaticOffset = true
                cv.reloadData()
                if let targetY = targetOffsetAfterRebuild, targetY.isFinite {
                    cv.contentOffset = CGPoint(x: 0, y: targetY)
                }
                cv.layoutIfNeeded()
                if let targetY = targetOffsetAfterRebuild, targetY.isFinite {
                    cv.contentOffset = CGPoint(x: 0, y: targetY)
                }
                isApplyingProgrammaticOffset = false
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            isApplyingProgrammaticOffset = true
            layout.invalidateLayout()
            if let targetY = targetOffsetAfterRebuild, targetY.isFinite {
                cv.contentOffset = CGPoint(x: 0, y: targetY)
            }
            cv.layoutIfNeeded()
            reconfigureVisibleCells(forceHostedRefresh: true)
            if let targetY = targetOffsetAfterRebuild, targetY.isFinite {
                cv.contentOffset = CGPoint(x: 0, y: targetY)
            }
            isApplyingProgrammaticOffset = false
            CATransaction.commit()
        }
        syncVisibleGeometry(in: cv)
    }

    // MARK: - Imperative Scroll & Anchor Operations

    func capturePixelAnchorForUpcomingReflow(reason: ReaderAnchorLockReason) {
        guard let cv = collectionView else { return }
        pendingInitialRestoreLocatorID = nil
        let minOffsetY = -cv.adjustedContentInset.top
        guard (cv.contentOffset.y - minOffsetY) >= 48 else {
            pendingReflowAnchor = nil
            return
        }
        let blockIDs = Set(snapshot.blocks.map(\.locatorID))
        let anchor = layout.capturePixelAnchor(
            contentOffsetY: cv.contentOffset.y,
            viewportHeight: cv.bounds.height,
            topInset: cv.adjustedContentInset.top,
            bottomInset: cv.adjustedContentInset.bottom,
            preferredItemID: scrollMetrics.currentReadingAnchorLocatorID(
                now: ProcessInfo.processInfo.systemUptime
            ),
            eligibleIDs: blockIDs
        )
        pendingReflowAnchor = anchor
        if let anchor {
            scrollMetrics.anchorCoordinator.beginLock(
                anchorLocatorID: anchor.itemID,
                reason: reason,
                now: ProcessInfo.processInfo.systemUptime
            )
        }
    }

    func restoreSavedLocator(_ locatorID: String) {
        pendingInitialRestoreLocatorID = locatorID
        hasAppliedInitialRestore = false
        guard let cv = collectionView, cv.bounds.width > 0, cv.bounds.height > 0 else { return }
        ensurePrefixMeasured(throughItemID: locatorID, in: cv)
        applyInitialRestoreOffset(locatorID: locatorID, in: cv)
    }

    func resetForNewArticle(initialRestoreLocatorID: String? = nil) {
        hasAppliedInitialRestore = false
        hasUserInteractedWithScroll = false
        pendingInitialRestoreLocatorID = initialRestoreLocatorID
        pendingReflowAnchor = nil
        exactMeasuredItemIDs.removeAll()
        currentCenteredAudioPreviewLocatorID = nil
        lastReportedScrolledPastMasthead = nil
        if let cv = collectionView, initialRestoreLocatorID == nil {
            setContentOffsetAtomically(-cv.adjustedContentInset.top, in: cv)
        }
    }

    func scrollTo(
        itemID: String,
        alignment: ReaderScrollAlignment,
        animated: Bool
    ) {
        pendingInitialRestoreLocatorID = nil
        guard let cv = collectionView, cv.bounds.width > 0, cv.bounds.height > 0 else { return }
        ensurePrefixMeasured(throughItemID: itemID, in: cv)
        guard let targetY = layout.targetContentOffsetY(
            forCenteringItemID: itemID,
            viewportHeight: cv.bounds.height,
            contentInset: cv.adjustedContentInset,
            alignment: alignment
        ) else {
            return
        }
        if animated {
            cv.setContentOffset(CGPoint(x: 0, y: targetY), animated: true)
        } else {
            setContentOffsetAtomically(targetY, in: cv)
            syncVisibleGeometry(in: cv)
        }
    }

    // MARK: - Bounds & Safe Area Lifecycle (Frame-0 Restore & Width Change)

    func handleSafeAreaInsetsChanged(
        from oldInsets: UIEdgeInsets,
        to newInsets: UIEdgeInsets,
        in collectionView: UICollectionView
    ) {
        let wasAtTop = abs(collectionView.contentOffset.y - (-oldInsets.top)) <= 2.0
        isApplyingProgrammaticOffset = true
        collectionView.contentInset = newInsets
        collectionView.verticalScrollIndicatorInsets = UIEdgeInsets(
            top: newInsets.top,
            left: 0,
            bottom: newInsets.bottom,
            right: 0
        )
        isApplyingProgrammaticOffset = false

        if let restoreID = pendingInitialRestoreLocatorID,
           !hasUserInteractedWithScroll,
           collectionView.bounds.width > 0,
           collectionView.bounds.height > 0 {
            applyInitialRestoreOffset(locatorID: restoreID, in: collectionView)
        } else if wasAtTop {
            setContentOffsetAtomically(-newInsets.top, in: collectionView)
            syncVisibleGeometry(in: collectionView)
        } else {
            let deltaTop = newInsets.top - oldInsets.top
            if abs(deltaTop) >= 0.5 {
                let minOffsetY = -newInsets.top
                let nextY = max(minOffsetY, collectionView.contentOffset.y - deltaTop)
                setContentOffsetAtomically(nextY, in: collectionView)
                syncVisibleGeometry(in: collectionView)
            }
        }
    }

    func handleBoundsChanged(
        previousWidth: CGFloat,
        newSize: CGSize,
        in collectionView: UICollectionView
    ) {
        lastContainerWidth = newSize.width
        scrollMetrics.viewportHeight = max(
            1,
            newSize.height - collectionView.adjustedContentInset.top - collectionView.adjustedContentInset.bottom
        )

        let widthChanged = abs(previousWidth - newSize.width) >= 0.5
        if widthChanged && !items.isEmpty {
            let minOffsetY = -collectionView.adjustedContentInset.top
            var anchor: ReaderPixelAnchor?
            if previousWidth > 0, pendingInitialRestoreLocatorID == nil,
               (collectionView.contentOffset.y - minOffsetY) >= 48 {
                anchor = layout.capturePixelAnchor(
                    contentOffsetY: collectionView.contentOffset.y,
                    viewportHeight: newSize.height,
                    topInset: collectionView.adjustedContentInset.top,
                    bottomInset: collectionView.adjustedContentInset.bottom,
                    eligibleIDs: Set(snapshot.blocks.map(\.locatorID))
                )
            }

            exactMeasuredItemIDs.removeAll()
            let columnWidth = layout.columnWidth(for: newSize.width)
            let premeasureLimit = computeExactPremeasureLimit(
                items: items,
                anchorID: pendingInitialRestoreLocatorID ?? anchor?.itemID
            )
            let (layoutItems, heights) = buildLayoutSpecsAndHeights(
                items: items,
                columnWidth: columnWidth,
                premeasureThroughItemIndex: premeasureLimit
            )
            layout.configure(
                items: layoutItems,
                heights: heights,
                horizontalPadding: snapshot.appearance.marginWidth.horizontalPadding,
                stackBaseSpacing: snapshot.stackBaseSpacing,
                viewportWidth: newSize.width
            )

            var targetOffsetY: CGFloat?
            if let restoreID = pendingInitialRestoreLocatorID, !hasUserInteractedWithScroll {
                targetOffsetY = layout.targetContentOffsetY(
                    forCenteringItemID: restoreID,
                    viewportHeight: newSize.height,
                    contentInset: collectionView.adjustedContentInset,
                    alignment: .center
                )
                if targetOffsetY != nil {
                    hasAppliedInitialRestore = true
                }
            } else if let anchor {
                targetOffsetY = layout.targetContentOffsetY(
                    forPreservingAnchor: anchor,
                    viewportHeight: newSize.height,
                    contentInset: collectionView.adjustedContentInset
                )
            } else if previousWidth == 0 {
                targetOffsetY = -collectionView.adjustedContentInset.top
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            isApplyingProgrammaticOffset = true
            layout.invalidateLayout()
            if let targetY = targetOffsetY, targetY.isFinite {
                collectionView.contentOffset = CGPoint(x: 0, y: targetY)
            }
            collectionView.layoutIfNeeded()
            reconfigureVisibleCells(forceHostedRefresh: true)
            if let targetY = targetOffsetY, targetY.isFinite {
                collectionView.contentOffset = CGPoint(x: 0, y: targetY)
            }
            isApplyingProgrammaticOffset = false
            CATransaction.commit()
            syncVisibleGeometry(in: collectionView)
            return
        }

        applyPendingInitialRestoreIfReady(in: collectionView)
    }

    func applyPendingInitialRestoreIfReady(in collectionView: UICollectionView) {
        guard let restoreID = pendingInitialRestoreLocatorID,
              !hasAppliedInitialRestore,
              collectionView.bounds.width > 0,
              collectionView.bounds.height > 0 else {
            return
        }
        applyInitialRestoreOffset(locatorID: restoreID, in: collectionView)
    }

    private func applyInitialRestoreOffset(locatorID: String, in collectionView: UICollectionView) {
        ensurePrefixMeasured(throughItemID: locatorID, in: collectionView)
        guard let targetY = layout.targetContentOffsetY(
            forCenteringItemID: locatorID,
            viewportHeight: collectionView.bounds.height,
            contentInset: collectionView.adjustedContentInset,
            alignment: .center
        ) else {
            return
        }
        hasAppliedInitialRestore = true
        setContentOffsetAtomically(targetY, in: collectionView)
        collectionView.layoutIfNeeded()
        syncVisibleGeometry(in: collectionView)
    }

    private func setContentOffsetAtomically(_ y: CGFloat, in collectionView: UICollectionView) {
        guard y.isFinite else { return }
        isApplyingProgrammaticOffset = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        collectionView.contentOffset = CGPoint(x: 0, y: y)
        CATransaction.commit()
        isApplyingProgrammaticOffset = false
    }

    // MARK: - UICollectionViewDataSource

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        1
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        guard items.indices.contains(indexPath.item) else {
            return collectionView.dequeueReusableCell(
                withReuseIdentifier: ReaderHostedSwiftUICell.reuseIdentifier,
                for: indexPath
            )
        }
        let item = items[indexPath.item]
        if case .block(let block) = item, ReaderParagraphCollectionCell.isProseBlock(block.blockType) {
            guard let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: ReaderParagraphCollectionCell.reuseIdentifier,
                for: indexPath
            ) as? ReaderParagraphCollectionCell else {
                return UICollectionViewCell()
            }
            let columnWidth = layout.columnWidth(for: resolvedViewportWidth(in: collectionView))
            ensureSingleProseHeightUpToDate(at: indexPath.item, block: block, columnWidth: columnWidth, in: collectionView)
            cell.configure(with: makeParagraphConfiguration(for: block, columnWidth: columnWidth))
            return cell
        }

        guard let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: ReaderHostedSwiftUICell.reuseIdentifier,
            for: indexPath
        ) as? ReaderHostedSwiftUICell else {
            return UICollectionViewCell()
        }
        configureHostedCell(cell, for: item)
        return cell
    }

    func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        // A quick reversal can redisplay a prepared cell without a new dequeue.
        guard let paragraph = cell as? ReaderParagraphCollectionCell,
              paragraph.needsDisplayConfiguration,
              items.indices.contains(indexPath.item),
              case .block(let block) = items[indexPath.item] else { return }
        let width = layout.columnWidth(for: resolvedViewportWidth(in: collectionView))
        paragraph.configure(
            with: makeParagraphConfiguration(for: block, columnWidth: width),
            notifyHeightChangeIfNeeded: true
        )
    }

    func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        if let paragraphCell = cell as? ReaderParagraphCollectionCell {
            paragraphCell.stopObservations()
        }
    }

    // MARK: - UICollectionViewDataSourcePrefetching (Budgeted Zero-Hitch Pre-Warm)

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !indexPaths.isEmpty else { return }
        let columnWidth = layout.columnWidth(for: resolvedViewportWidth(in: collectionView))
        var measuredCount = 0
        let maxPerBatch = 6
        var sawMediaItem = false

        for indexPath in indexPaths {
            guard items.indices.contains(indexPath.item) else { continue }
            guard case .block(let block) = items[indexPath.item] else { continue }
            if block.blockType == "image" || block.blockType == "video" {
                sawMediaItem = true
                continue
            }
            guard ReaderParagraphCollectionCell.isProseBlock(block.blockType) else { continue }
            guard !exactMeasuredItemIDs.contains(block.locatorID) else { continue }
            ensureSingleProseHeightUpToDate(
                at: indexPath.item,
                block: block,
                columnWidth: columnWidth,
                in: collectionView
            )
            measuredCount += 1
            if measuredCount >= maxPerBatch {
                break
            }
        }
        if sawMediaItem {
            callbacks.onPrefetchImages()
        }
    }

    // MARK: - UIScrollViewDelegate (Zero SwiftUI State Thrashing at 120Hz)

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        hasUserInteractedWithScroll = true
        pendingInitialRestoreLocatorID = nil
        scrollMetrics.isDraggingScroll = true
        scrollMetrics.isScrolling = true
        scrollMetrics.anchorSettleTask?.cancel()
        scrollMetrics.anchorSettleTask = nil
        scrollMetrics.anchorCoordinator.handleUserInteractionStarted()
        if snapshot.isAudioActiveOnThisArticle {
            callbacks.onUserStartedScrollingDuringAudio()
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isApplyingProgrammaticOffset, let cv = collectionView else { return }
        syncVisibleGeometry(in: cv)
        updateScrollChromeAndOverscroll(in: scrollView)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        scrollMetrics.isDraggingScroll = false
        if bottomPillState.isArmedForNextArticle && !snapshot.store.audioPlayer.hasActiveSession {
            bottomPillState.isArmedForNextArticle = false
            bottomPillState.bottomOverscroll = 0
            callbacks.onFlushReadingProgress(true)
            callbacks.onOpenNextArticle()
        } else if bottomPillState.bottomOverscroll > 0 {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                bottomPillState.bottomOverscroll = 0
            }
        }
        if !decelerate {
            scrollMetrics.isScrolling = false
            callbacks.onFlushReadingProgress(false)
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scrollMetrics.isDraggingScroll = false
        scrollMetrics.isScrolling = false
        callbacks.onFlushReadingProgress(false)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        scrollMetrics.isScrolling = false
        if let cv = collectionView {
            syncVisibleGeometry(in: cv)
        }
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        scrollMetrics.isScrolling = false
        if let cv = collectionView {
            syncVisibleGeometry(in: cv)
            updateScrollChromeAndOverscroll(in: scrollView)
        }
        callbacks.onFlushReadingProgress(false)
    }

    // MARK: - Real Pixel-Accurate Visible Geometry Tracking

    private func syncVisibleGeometry(in collectionView: UICollectionView) {
        guard snapshot.isReaderForegroundVisible else { return }
        let topInset = collectionView.adjustedContentInset.top
        let bottomInset = collectionView.adjustedContentInset.bottom
        let viewportH = max(1, collectionView.bounds.height - topInset - bottomInset)
        // Keep reading anchors inside the article throughout UIKit's elastic bounce.
        let visibleTopY = max(0, min(collectionView.contentOffset.y + topInset, layout.collectionViewContentSize.height - viewportH))
        let viewport = CGRect(x: 0, y: visibleTopY, width: collectionView.bounds.width, height: viewportH)
        scrollMetrics.viewportHeight = viewportH
        let visible = layout.visibleBlocks(in: viewport, content: items)
        let visibilityChanged = visible.ids != scrollMetrics.visibleLocatorIDs
        scrollMetrics.hasReportedVisibility = true
        scrollMetrics.visibleLocatorIDs = visible.ids
        scrollMetrics.blockFrames = visible.frames

        let now = ProcessInfo.processInfo.systemUptime
        let isLocked = scrollMetrics.anchorCoordinator.shouldIgnoreVisibilityDrift(now: now)
        if !isLocked, !visible.ids.isEmpty, let openingTranslationLocatorID {
            let fallback = (scrollMetrics.centeredLocatorID ?? scrollMetrics.activeLocatorID).flatMap {
                layout.index(forItemID: $0) == nil ? nil : $0
            }
            let nextFirstVisible = visibleTopY < 48
                ? openingTranslationLocatorID
                : visible.firstTranslatableID ?? fallback ?? openingTranslationLocatorID
            let topChanged = nextFirstVisible != scrollMetrics.firstVisibleLocatorID
            if topChanged {
                scrollMetrics.firstVisibleLocatorID = nextFirstVisible
                let handler = callbacks.onVisibleTopBlockChangedForTranslation
                emitSwiftUIStateUpdate { handler(nextFirstVisible) }
            }

            if let bestID = scrollMetrics.computeCenteredLocatorID(), bestID != scrollMetrics.centeredLocatorID {
                scrollMetrics.centeredLocatorID = bestID
                scrollMetrics.activeLocatorID = bestID
                if let index = layout.index(forItemID: bestID), case .block(let block) = items[index] {
                    scrollMetrics.pendingProgressBlock = block
                }
            }
        }

        if visibilityChanged || snapshot.isAudioActiveOnThisArticle {
            if snapshot.isAudioActiveOnThisArticle {
                let syncOverlay = callbacks.onSyncAudioFollowOverlay
                emitSwiftUIStateUpdate { syncOverlay() }
                updateCenteredAudioPreviewCellIfNeeded(in: collectionView)
            }
            if visibilityChanged {
                callbacks.onPrefetchImages()
            }
        }
    }

    private func updateScrollChromeAndOverscroll(in scrollView: UIScrollView) {
        guard snapshot.isReaderForegroundVisible else { return }
        let minOffsetY = -scrollView.adjustedContentInset.top
        let maxOffsetY = max(
            minOffsetY,
            scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height
        )
        let scrollRange = max(0, maxOffsetY - minOffsetY)
        let scrollProgress = scrollRange > 80
            ? (scrollView.contentOffset.y - minOffsetY) / scrollRange
            : 1.0
        let isNearEnd = scrollView.contentSize.height > 0 && scrollProgress >= 0.90
        let rawOverscroll = max(0, scrollView.contentOffset.y - maxOffsetY)
        let roundedOverscroll = (rawOverscroll * 2).rounded() / 2
        let isScrolledPastTop = (scrollView.contentOffset.y - minOffsetY) >= 48

        let now = ProcessInfo.processInfo.systemUptime
        let isAnchorLocked = scrollMetrics.anchorCoordinator.isLocked(now: now)
        let newScrollOffsetY: CGFloat = isScrolledPastTop ? 64 : 0
        if !(isAnchorLocked && !isScrolledPastTop && scrollMetrics.scrollOffsetY >= 48) {
            scrollMetrics.scrollOffsetY = newScrollOffsetY
            if lastReportedScrolledPastMasthead != isScrolledPastTop {
                lastReportedScrolledPastMasthead = isScrolledPastTop
                let handler = callbacks.onScrolledPastMastheadChanged
                emitSwiftUIStateUpdate { handler(isScrolledPastTop) }
            }
        }

        if isNearEnd != bottomPillState.isNearArticleEnd {
            scrollMetrics.isNearArticleEnd = isNearEnd
            let pillState = bottomPillState
            let shouldFlushShort = isNearEnd && snapshot.blocks.count <= 4 && !scrollMetrics.isScrolling
            if isNearEnd, snapshot.blocks.count <= 4, let lastBlock = snapshot.blocks.last {
                scrollMetrics.activeLocatorID = lastBlock.locatorID
                scrollMetrics.pendingProgressBlock = lastBlock
            }
            let flushHandler = callbacks.onFlushReadingProgress
            emitSwiftUIStateUpdate {
                pillState.isNearArticleEnd = isNearEnd
                if shouldFlushShort {
                    flushHandler(false)
                }
            }
        }

        let threshold = ReaderBottomPillState.nextArticleThreshold
        let nextOverscroll = scrollMetrics.isDraggingScroll ? min(roundedOverscroll, threshold) : 0
        let shouldArm = nextOverscroll >= threshold && !snapshot.store.audioPlayer.hasActiveSession
        if bottomPillState.bottomOverscroll != nextOverscroll || bottomPillState.isArmedForNextArticle != shouldArm {
            let pillState = bottomPillState
            emitSwiftUIStateUpdate {
                pillState.bottomOverscroll = nextOverscroll
                pillState.isArmedForNextArticle = shouldArm
            }
        }
    }

    private func updateCenteredAudioPreviewCellIfNeeded(in collectionView: UICollectionView) {
        let nextPreviewID: String?
        if snapshot.isAudioActiveOnThisArticle,
           snapshot.isPlayingAudio,
           audioFollowOverlayState.isScrolledAway,
           let centered = scrollMetrics.centeredLocatorID,
           centered != snapshot.resolvedAudioLocator {
            nextPreviewID = centered
        } else {
            nextPreviewID = nil
        }

        guard nextPreviewID != currentCenteredAudioPreviewLocatorID else { return }
        let oldID = currentCenteredAudioPreviewLocatorID
        currentCenteredAudioPreviewLocatorID = nextPreviewID

        let columnWidth = layout.columnWidth(for: resolvedViewportWidth(in: collectionView))
        for targetID in [oldID, nextPreviewID].compactMap({ $0 }) {
            let z = (targetID == nextPreviewID) ? 5 : 0
            layout.updateZIndex(z, forItemID: targetID)
            if let idx = layout.index(forItemID: targetID),
               let cell = collectionView.cellForItem(at: IndexPath(item: idx, section: 0)) as? ReaderParagraphCollectionCell,
               case .block(let block) = items[idx] {
                cell.configure(with: makeParagraphConfiguration(for: block, columnWidth: columnWidth))
            }
        }
    }

    // MARK: - Cell Reconfiguration & Height Measurement Helpers

    private func reconfigureVisibleCells(forceHostedRefresh: Bool) {
        guard let cv = collectionView else { return }
        let columnWidth = layout.columnWidth(for: resolvedViewportWidth(in: cv))
        for indexPath in cv.indexPathsForVisibleItems {
            guard items.indices.contains(indexPath.item) else { continue }
            let item = items[indexPath.item]
            if let paragraphCell = cv.cellForItem(at: indexPath) as? ReaderParagraphCollectionCell,
               case .block(let block) = item {
                paragraphCell.configure(with: makeParagraphConfiguration(for: block, columnWidth: columnWidth))
            } else if let hostedCell = cv.cellForItem(at: indexPath) as? ReaderHostedSwiftUICell {
                configureHostedCell(hostedCell, for: item, force: forceHostedRefresh)
            }
        }
    }

    private func makeParagraphConfiguration(
        for block: ContentBlock,
        columnWidth: CGFloat
    ) -> ReaderParagraphCollectionCell.Configuration {
        let blockAnnotations = snapshot.annotationsByLocator[block.locatorID] ?? []
        let isAudioActive = snapshot.resolvedAudioLocator == block.locatorID
        let isCenteredPreview = snapshot.isAudioActiveOnThisArticle
            && snapshot.isPlayingAudio
            && audioFollowOverlayState.isScrolledAway
            && currentCenteredAudioPreviewLocatorID == block.locatorID
            && !isAudioActive
        let actions = ReaderParagraphCollectionCell.Actions(
            onQuickHighlight: { [weak self] anchor, color, style in
                self?.callbacks.onQuickHighlight(block, anchor, color, style)
            },
            onEditNote: { [weak self] anchor, quote in
                self?.callbacks.onEditNote(block, anchor, quote)
            },
            onCopyText: { [weak self] in
                self?.callbacks.onCopyText(block)
            },
            onAskFolio: { [weak self] quote in
                self?.callbacks.onAskFolio(block, quote)
            },
            onRemoveHighlight: { [weak self] in
                self?.callbacks.onRemoveHighlight(block)
            },
            onChangeHighlightColor: { [weak self] ann, color in
                self?.callbacks.onChangeHighlightColor(ann, color)
            },
            onChangeHighlightStyle: { [weak self] ann, style in
                self?.callbacks.onChangeHighlightStyle(ann, style)
            },
            onRemoveSpecificHighlight: { [weak self] ann in
                self?.callbacks.onRemoveSpecificHighlight(ann)
            },
            onListenFromHere: { [weak self] in
                self?.callbacks.onListenFromHere(block)
            },
            onOpenLink: { [weak self] url in
                self?.callbacks.onOpenLink(url)
            },
            onMeasuredHeightChanged: { [weak self] locatorID, newHeight in
                self?.handleCellMeasuredHeightChanged(locatorID: locatorID, newHeight: newHeight)
            }
        )
        return ReaderParagraphCollectionCell.Configuration(
            block: block,
            languageMode: snapshot.languageMode,
            targetLanguage: snapshot.targetLanguage,
            articleDetectedLanguage: snapshot.detectedArticleLanguage,
            contentVersion: snapshot.articleContentVersion,
            locatorAliases: snapshot.locatorAliases,
            appearance: snapshot.appearance,
            styleContext: styleContext,
            isDarkSurface: snapshot.isDarkSurface,
            isDarkSystemColorScheme: snapshot.isDarkSystemColorScheme,
            paragraphAnnotations: blockAnnotations,
            isAudioPlayingBlock: isAudioActive,
            isPlayingAudio: snapshot.isAudioActiveOnThisArticle && snapshot.isPlayingAudio,
            audioTickState: isAudioActive ? snapshot.audioTickState : nil,
            isCenteredAudioPreview: isCenteredPreview,
            followsSpokenLine: snapshot.followsAudioPlayback && !snapshot.findController.isNavigatorVisible,
            originalSearchMatchRanges: snapshot.findController.matchRanges(for: block.locatorID, track: .original),
            activeOriginalSearchMatchRange: snapshot.findController.activeMatchRange(for: block.locatorID, track: .original),
            translationSearchMatchRanges: snapshot.findController.matchRanges(for: block.locatorID, track: .translation),
            activeTranslationSearchMatchRange: snapshot.findController.activeMatchRange(for: block.locatorID, track: .translation),
            isCitationFlash: snapshot.citationFlashLocatorID == block.locatorID,
            columnWidth: columnWidth,
            actions: actions
        )
    }

    private func handleCellMeasuredHeightChanged(locatorID: String, newHeight: CGFloat) {
        guard let idx = layout.index(forItemID: locatorID), let cv = collectionView else { return }
        exactMeasuredItemIDs.insert(locatorID)
        _ = layout.applyMeasuredHeight(newHeight, forItemAt: idx, in: cv)
    }

    private func ensureSingleProseHeightUpToDate(
        at itemIndex: Int,
        block: ContentBlock,
        columnWidth: CGFloat,
        in collectionView: UICollectionView
    ) {
        let translated = snapshot.languageMode == .original
            ? block.plainText
            : resolvedTranslatedText(for: block)
        let exact = ReaderParagraphCollectionCell.measureExactProseHeight(
            block: block,
            translatedText: translated,
            contentWidth: columnWidth,
            appearance: snapshot.appearance,
            languageMode: snapshot.languageMode,
            styleContext: styleContext
        )
        exactMeasuredItemIDs.insert(block.locatorID)
        if let current = layout.height(at: itemIndex), abs(exact - current) >= 0.5 {
            _ = layout.applyMeasuredHeight(exact, forItemAt: itemIndex, in: collectionView)
        }
    }

    private func ensurePrefixMeasured(throughItemID itemID: String, in collectionView: UICollectionView) {
        guard let targetIdx = layout.index(forItemID: itemID) else { return }
        let columnWidth = layout.columnWidth(for: resolvedViewportWidth(in: collectionView))
        let upperBound = min(items.count - 1, targetIdx + 8)
        guard upperBound >= 0 else { return }

        var anyChanged = false
        var updatedHeights = layout.itemHeights
        for idx in 0...upperBound {
            guard case .block(let block) = items[idx],
                  ReaderParagraphCollectionCell.isProseBlock(block.blockType),
                  !exactMeasuredItemIDs.contains(block.locatorID) else {
                continue
            }
            let translated = snapshot.languageMode == .original
                ? block.plainText
                : resolvedTranslatedText(for: block)
            let exact = ReaderParagraphCollectionCell.measureExactProseHeight(
                block: block,
                translatedText: translated,
                contentWidth: columnWidth,
                appearance: snapshot.appearance,
                languageMode: snapshot.languageMode,
                styleContext: styleContext
            )
            exactMeasuredItemIDs.insert(block.locatorID)
            if abs(exact - updatedHeights[idx]) >= 0.5 {
                updatedHeights[idx] = exact
                anyChanged = true
            }
        }
        if anyChanged {
            layout.configure(
                items: layout.items,
                heights: updatedHeights,
                horizontalPadding: snapshot.appearance.marginWidth.horizontalPadding,
                stackBaseSpacing: snapshot.stackBaseSpacing,
                viewportWidth: resolvedViewportWidth(in: collectionView)
            )
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layout.invalidateLayout()
            CATransaction.commit()
        }
    }

    private func resolvedViewportWidth(in collectionView: UICollectionView?) -> CGFloat {
        if let width = collectionView?.bounds.width, width.isFinite, width > 0 {
            return width
        }
        if lastContainerWidth.isFinite, lastContainerWidth > 0 {
            return lastContainerWidth
        }
        let margin = snapshot.appearance.marginWidth
        let colW = ReaderBlockHeightEngine.defaultColumnWidth(marginWidth: margin)
        return colW + (margin.horizontalPadding * 2)
    }

    private func resolvedTranslatedText(for block: ContentBlock) -> String {
        if let live = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: snapshot.targetLanguage) {
            return live
        }
        return ArticleTranslationHelper.translatedText(for: block, targetLanguage: snapshot.targetLanguage)
    }

    private func computeExactPremeasureLimit(
        items: [ReaderCollectionItem],
        anchorID: String?
    ) -> Int {
        if let anchorID, let anchorIdx = items.firstIndex(where: { $0.id == anchorID }) {
            return min(items.count, anchorIdx + 10)
        }
        return min(items.count, 18)
    }

    private func buildLayoutSpecsAndHeights(
        items: [ReaderCollectionItem],
        columnWidth: CGFloat,
        premeasureThroughItemIndex: Int
    ) -> ([ReaderCollectionLayoutItem], [CGFloat]) {
        var layoutItems: [ReaderCollectionLayoutItem] = []
        var heights: [CGFloat] = []
        layoutItems.reserveCapacity(items.count)
        heights.reserveCapacity(items.count)

        let widthTenths = Int((max(1, columnWidth) * 10).rounded())
        let sizeCategory = ReaderBlockHeightEngine.activeContentSizeCategory()

        for (idx, item) in items.enumerated() {
            switch item {
            case .block(let block):
                let spacing = snapshot.blockSpacingByID[block.locatorID] ?? .zero
                let zIndex = (currentCenteredAudioPreviewLocatorID == block.locatorID) ? 5 : 0
                layoutItems.append(
                    ReaderCollectionLayoutItem(
                        id: block.locatorID,
                        isFullBleed: false,
                        usesHostedSizing: !item.isProseTextKitCell,
                        extraTopSpacing: CGFloat(spacing.top),
                        extraBottomSpacing: CGFloat(spacing.bottom),
                        zIndex: zIndex
                    )
                )
                heights.append(
                    initialHeight(
                        for: block,
                        itemIndex: idx,
                        premeasureLimit: premeasureThroughItemIndex,
                        columnWidth: columnWidth,
                        widthTenths: widthTenths,
                        sizeCategory: sizeCategory
                    )
                )

            default:
                layoutItems.append(
                    ReaderCollectionLayoutItem(
                        id: item.id,
                        isFullBleed: item.isFullBleed
                    )
                )
                let cacheKey = ReaderChromeHeightCache.Key(
                    articleID: snapshot.articleKey,
                    itemID: snapshot.chromeHeightCacheID(for: item.id),
                    widthTenths: widthTenths,
                    appearanceLayoutKey: snapshot.appearanceLayoutKey,
                    languageModeRaw: snapshot.languageMode.rawValue,
                    targetLanguageRaw: snapshot.targetLanguage.rawValue,
                    contentSizeCategory: sizeCategory
                )
                if let cached = ReaderChromeHeightCache.shared.height(for: cacheKey) {
                    heights.append(cached)
                } else {
                    heights.append(defaultEstimatedChromeHeight(for: item, columnWidth: columnWidth))
                }
            }
        }
        return (layoutItems, heights)
    }

    private func initialHeight(
        for block: ContentBlock,
        itemIndex: Int,
        premeasureLimit: Int,
        columnWidth: CGFloat,
        widthTenths: Int,
        sizeCategory: String
    ) -> CGFloat {
        switch block.blockType {
        case "cover":
            return 0
        case "divider":
            return 13
        case "video":
            return 220
        case "image":
            let displayText = snapshot.languageMode == .fullTranslation
                ? resolvedTranslatedText(for: block)
                : block.plainText
            let captionExtra: CGFloat = displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 22
            if let mediaRef = block.mediaRef,
               let url = URL(string: mediaRef),
               let fitted = ImageAspectRatioCache.shared.fittedHeight(
                   for: url,
                   contentWidth: columnWidth,
                   maxHeight: 460
               ),
               fitted > 0 {
                return ceil(fitted) + captionExtra
            }
            return 200 + captionExtra

        case "heading", "code", "table", "formula", "tweet":
            let cacheKey = ReaderChromeHeightCache.Key(
                articleID: snapshot.articleKey,
                itemID: block.locatorID,
                widthTenths: widthTenths,
                appearanceLayoutKey: snapshot.appearanceLayoutKey,
                languageModeRaw: snapshot.languageMode.rawValue,
                targetLanguageRaw: snapshot.targetLanguage.rawValue,
                contentSizeCategory: sizeCategory
            )
            if let cached = ReaderChromeHeightCache.shared.height(for: cacheKey) {
                return cached
            }
            switch block.blockType {
            case "heading": return 44
            case "code": return 140
            case "table": return 180
            case "formula": return 68
            case "tweet": return 240
            default: return 64
            }

        default:
            let translated = snapshot.languageMode == .original
                ? block.plainText
                : resolvedTranslatedText(for: block)
            if itemIndex < premeasureLimit {
                exactMeasuredItemIDs.insert(block.locatorID)
                return ReaderParagraphCollectionCell.measureExactProseHeight(
                    block: block,
                    translatedText: translated,
                    contentWidth: columnWidth,
                    appearance: snapshot.appearance,
                    languageMode: snapshot.languageMode,
                    styleContext: styleContext
                )
            }
            return ReaderParagraphCollectionCell.fastEstimatedProseHeight(
                block: block,
                translatedText: snapshot.languageMode == .original ? nil : translated,
                contentWidth: columnWidth,
                appearance: snapshot.appearance,
                languageMode: snapshot.languageMode
            )
        }
    }

    private func cacheHostedHeight(_ height: CGFloat, forItemID itemID: String) {
        let columnWidth = layout.columnWidth(for: resolvedViewportWidth(in: collectionView))
        let key = ReaderChromeHeightCache.Key(
            articleID: snapshot.articleKey,
            itemID: snapshot.chromeHeightCacheID(for: itemID),
            widthTenths: Int((max(1, columnWidth) * 10).rounded()),
            appearanceLayoutKey: snapshot.appearanceLayoutKey,
            languageModeRaw: snapshot.languageMode.rawValue,
            targetLanguageRaw: snapshot.targetLanguage.rawValue,
            contentSizeCategory: ReaderBlockHeightEngine.activeContentSizeCategory()
        )
        ReaderChromeHeightCache.shared.store(height, for: key)
    }
}
#endif
