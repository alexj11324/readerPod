import Foundation
import Testing

// MARK: - Helpers

private func iosDirectoryURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // ReaderPodCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // ReaderPodCore
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent() // ios
}

private func loadAppSource(relativePath: String) throws -> String {
    let url = iosDirectoryURL().appendingPathComponent(relativePath)
    return try String(contentsOf: url, encoding: .utf8)
}

/// Extracts the balanced `{ ... }` block for the declaration matching `anchor` in Swift source,
/// ignoring braces inside line comments and double-quoted string literals.
private func extractBlock(containing anchor: String, in source: String) throws -> String {
    let anchorRange = try #require(source.range(of: anchor), "Expected declaration matching '\(anchor)'")
    var index = anchorRange.upperBound
    while index < source.endIndex, source[index] != "{" {
        index = source.index(after: index)
    }
    try #require(index < source.endIndex && source[index] == "{", "Missing opening brace for '\(anchor)'")

    let blockStart = anchorRange.lowerBound
    var depth = 0
    var inLineComment = false
    var inString = false
    var escaped = false

    while index < source.endIndex {
        let ch = source[index]
        let next = source.index(after: index)

        if inLineComment {
            if ch == "\n" { inLineComment = false }
            index = next
            continue
        }

        if inString {
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                inString = false
            }
            index = next
            continue
        }

        if ch == "/", next < source.endIndex, source[next] == "/" {
            inLineComment = true
            index = source.index(after: next)
            continue
        }

        if ch == "\"" {
            inString = true
            index = next
            continue
        }

        if ch == "{" {
            depth += 1
        } else if ch == "}" {
            depth -= 1
            if depth == 0 {
                return String(source[blockStart...index])
            }
        }
        index = next
    }

    Issue.record("Unbalanced braces while parsing '\(anchor)'")
    return ""
}

// MARK: - Permanent Article Reader Scroll Performance Contract Tests

struct ReaderScrollPerformanceContractTests {
    private static let articleReaderPath = "Apps/ReaderPodApp/Features/Reader/ArticleReaderView.swift"
    private static let continuityPath = "Apps/ReaderPodApp/Features/Reader/ArticleReaderView+ReadingContinuity.swift"
    private static let collectionHostPath = "Apps/ReaderPodApp/Features/Reader/ReaderArticleCollectionHostView.swift"
    private static let collectionCoordinatorPath = "Apps/ReaderPodApp/Features/Reader/ReaderArticleCollectionCoordinator.swift"
    private static let collectionLayoutPath = "Apps/ReaderPodApp/Features/Reader/ReaderArticleCollectionLayout.swift"
    private static let paragraphCellPath = "Apps/ReaderPodApp/Features/Reader/ReaderParagraphCollectionCell.swift"
    private static let contentBlockPath = "Apps/ReaderPodApp/Features/Reader/ReaderContentBlockView.swift"
    private static let textKit2Path = "Apps/ReaderPodApp/Features/Reader/TextKit2ParagraphView.swift"
    private static let findBarPath = "Apps/ReaderPodApp/Features/Reader/ReaderFindBarView.swift"
    private static let appStorePath = "Apps/ReaderPodApp/Features/Library/ReaderPodAppStore.swift"

    @Test func articleReaderViewEliminatesPerFrameScrollStateInvalidations() throws {
        let source = try loadAppSource(relativePath: Self.articleReaderPath)
        let hostSource = try loadAppSource(relativePath: Self.collectionHostPath)
        let coordinatorSource = try loadAppSource(relativePath: Self.collectionCoordinatorPath)
        let layoutSource = try loadAppSource(relativePath: Self.collectionLayoutPath)
        let cellSource = try loadAppSource(relativePath: Self.paragraphCellPath)

        #expect(!source.contains("@State private var isDraggingScroll"), "isDraggingScroll must live on non-observable ReaderScrollMetrics, never @State")
        #expect(!source.contains("@State private var bottomOverscroll"), "bottomOverscroll must live in isolated ReaderBottomPillState, never @State on ArticleReaderView")
        #expect(!source.contains("@State private var isNearArticleEnd"), "isNearArticleEnd must live in isolated ReaderBottomPillState, never @State on ArticleReaderView")
        #expect(!source.contains("@State private var isArmedForNextArticle"), "isArmedForNextArticle must live in isolated ReaderBottomPillState, never @State on ArticleReaderView")
        #expect(!source.contains("@State private var activeLocatorID"), "activeLocatorID must live on non-observable ReaderScrollMetrics, never @State")
        #expect(!source.contains("@State private var lastPersistedProgressRatio"), "lastPersistedProgressRatio must live on non-observable ReaderScrollMetrics, never @State")
        #expect(!source.contains("@State var materializedWindowCenter"), "ArticleReaderView must never use hand-rolled SwiftUI VStack sliding windows (causes periodic scroll stutter)")
        #expect(source.contains("@State private var bottomPillState = ReaderBottomPillState()"))
        #expect(!source.contains("withAnimation(.easeInOut(duration: 0.2)) { isScrolledPastMasthead"), "Masthead threshold flip must not wrap ArticleReaderView in an implicit animation")
        #expect(!source.contains(".sensoryFeedback(.impact(weight: .medium), trigger: isArmedForNextArticle)"), "Sensory feedback must observe bottomPillState inside leaf ReaderBottomFloatingPills")

        // All reader engine source files must stay clean and <= 1200 lines.
        #expect(source.components(separatedBy: .newlines).count <= 1200, "ArticleReaderView.swift must remain <= 1200 lines")
        #expect(hostSource.components(separatedBy: .newlines).count <= 1200, "ReaderArticleCollectionHostView.swift must remain <= 1200 lines")
        #expect(coordinatorSource.components(separatedBy: .newlines).count <= 1200, "ReaderArticleCollectionCoordinator.swift must remain <= 1200 lines")
        #expect(layoutSource.components(separatedBy: .newlines).count <= 1200, "ReaderArticleCollectionLayout.swift must remain <= 1200 lines")
        #expect(cellSource.components(separatedBy: .newlines).count <= 1200, "ReaderParagraphCollectionCell.swift must remain <= 1200 lines")
    }

    @Test func articleReaderViewDefersProgressPersistenceUntilScrollIdleOrDisappear() throws {
        let readerSource = try loadAppSource(relativePath: Self.articleReaderPath)
        let coordinatorSource = try loadAppSource(relativePath: Self.collectionCoordinatorPath)
        let didScrollBody = try extractBlock(containing: "func scrollViewDidScroll(", in: coordinatorSource)
        let syncVisibleBody = try extractBlock(containing: "private func syncVisibleGeometry(", in: coordinatorSource)
        let beginDragBody = try extractBlock(containing: "func scrollViewWillBeginDragging(", in: coordinatorSource)
        let endDragBody = try extractBlock(containing: "func scrollViewDidEndDragging(", in: coordinatorSource)
        let endDecelBody = try extractBlock(containing: "func scrollViewDidEndDecelerating(", in: coordinatorSource)
        let disappearBody = try extractBlock(containing: ".onDisappear {", in: readerSource)
        let flushBody = try extractBlock(containing: "private func flushPendingReadingProgress(", in: readerSource)

        #expect(!readerSource.contains(".onChange(of: centeredBlockLocatorID)"), "Ordinary scroll progress must not fire through @State centeredBlockLocatorID.onChange")
        #expect(!didScrollBody.contains("store.updateReadingProgress"), "scrollViewDidScroll must never write progress mid-scroll")
        #expect(!syncVisibleBody.contains("store.updateReadingProgress"), "syncVisibleGeometry must never write progress mid-scroll")
        #expect(syncVisibleBody.contains("scrollMetrics.pendingProgressBlock = block"))
        #expect(beginDragBody.contains("scrollMetrics.isDraggingScroll = true"))
        #expect(beginDragBody.contains("scrollMetrics.isScrolling = true"))
        #expect(beginDragBody.contains("scrollMetrics.anchorCoordinator.handleUserInteractionStarted()"))
        #expect(endDragBody.contains("callbacks.onFlushReadingProgress(false)"))
        #expect(endDecelBody.contains("callbacks.onFlushReadingProgress(false)"))
        #expect(disappearBody.contains("flushPendingReadingProgress(force: true)"))
        #expect(disappearBody.contains("if !isShowingAuthorDetail && pushedReaderArticle == nil"))
        #expect(flushBody.contains("store.updateReadingProgress("))
    }

    @Test func readerPodAppStoreUpdateReadingProgressSkipsNoOpMutations() throws {
        let source = try loadAppSource(relativePath: Self.appStorePath)
        let body = try extractBlock(containing: "public func updateReadingProgress(", in: source)

        let guardIndex = try #require(
            body.range(of: "current.progressLocatorID == locatorID && abs(previousRatio - clamped) < 0.001"),
            "updateReadingProgress must early-return when locatorID and clamped ratio are unchanged"
        )
        let mutationIndex = try #require(
            body.range(of: "items[index].progressLocatorID = locatorID"),
            "Expected items[index].progressLocatorID mutation"
        )
        #expect(guardIndex.lowerBound < mutationIndex.lowerBound, "No-op early return must precede items mutation and GRDB write")
    }

    @Test func readerBottomFloatingPillsObservesIsolatedBottomPillState() throws {
        let findBarSource = try loadAppSource(relativePath: Self.findBarPath)
        let readerSource = try loadAppSource(relativePath: Self.articleReaderPath)
        let bottomPillsBody = try extractBlock(containing: "private var bottomFloatingPills: some View", in: readerSource)

        #expect(findBarSource.contains("@Observable"))
        #expect(findBarSource.contains("final class ReaderBottomPillState"))
        #expect(findBarSource.contains("let state: ReaderBottomPillState"))
        #expect(findBarSource.contains(".sensoryFeedback(.impact(weight: .medium), trigger: state.isArmedForNextArticle)"))
        #expect(bottomPillsBody.contains("state: bottomPillState"))
        #expect(!bottomPillsBody.contains("bottomPillState.bottomOverscroll"))
        #expect(!bottomPillsBody.contains("bottomPillState.isNearArticleEnd"))
        #expect(!bottomPillsBody.contains("bottomPillState.isArmedForNextArticle"))
    }

    @Test func textKit2ParagraphViewCachesFontsAttributedStringsAndMeasuredSizes() throws {
        let source = try loadAppSource(relativePath: Self.textKit2Path)
        let bodyUIFontBody = try extractBlock(containing: "public func bodyUIFont(", in: source)
        let titleUIFontBody = try extractBlock(containing: "public func titleUIFont(", in: source)
        let chineseBodyUIFontBody = try extractBlock(containing: "public func chineseBodyUIFont(", in: source)
        let updateUIViewBody = try extractBlock(containing: "func updateUIView(", in: source)
        let measurement = try extractBlock(containing: "func measuredSize(", in: source)

        // Font cache keyed by Dynamic Type category
        #expect(source.contains("final class ReaderFontCache"))
        #expect(source.contains("preferredContentSizeCategory"))
        #expect(bodyUIFontBody.contains("ReaderFontCache.shared.pairedFont("))
        #expect(titleUIFontBody.contains("ReaderFontCache.shared.pairedFont("))
        #expect(chineseBodyUIFontBody.contains("ReaderFontCache.shared.chineseBodyFont("))

        // Collision-free NSCache for heights & clean attributed strings (zero Hasher cache key collisions)
        #expect(source.contains("final class TextKit2LayoutCache"))
        #expect(source.contains("NSCache<"))
        #expect(!updateUIViewBody.contains("var hasher = Hasher()"), "Must use exact Hashable/Equatable key struct instead of Hasher() for cache keys")
        #expect(updateUIViewBody.contains("TextKit2LayoutCache.shared.cachedAttributedString("))
        #expect(updateUIViewBody.contains("TextKit2LayoutCache.shared.storeAttributedString("))

        // Coordinator fast cache + NSCache height lookup + guarded textContainer.size reassignment
        #expect(source.contains("var lastMeasuredBaseKey: TextKit2BaseKey?"))
        #expect(source.contains("var lastMeasuredWidth: CGFloat?"))
        #expect(source.contains("var lastMeasuredSize: CGSize?"))
        #expect(measurement.contains("currentKey == coordinator.lastMeasuredBaseKey"))
        #expect(measurement.contains("TextKit2LayoutCache.shared.cachedHeight("))
        #expect(measurement.contains("TextKit2LayoutCache.shared.storeHeight("))
        #expect(measurement.contains("!coordinator.lastResolvedHighlights.isEmpty || coordinator.yellowBackdropLayer != nil"))
        #expect(updateUIViewBody.contains("!resolvedHighlights.isEmpty || context.coordinator.yellowBackdropLayer != nil"))

        // ReaderParagraphSizingTests exercises actual width changes, invalid
        // proposals and height reuse on the device. Keep the API boundaries here.
        #expect(source.contains("UITextView(usingTextLayoutManager: true)"))
        #expect(!source.contains("textView.layoutManager"), "Must never fall back to TextKit 1 layoutManager")
        #expect(source.components(separatedBy: .newlines).count <= 1200, "TextKit2ParagraphView.swift must remain <= 1200 lines")
    }

    @Test func readerPrecomputesParagraphStyleContextAndNonObservableScrollMetrics() throws {
        let coordinatorSource = try loadAppSource(relativePath: Self.collectionCoordinatorPath)
        let blockSource = try loadAppSource(relativePath: Self.contentBlockPath)
        let metricsBody = try extractBlock(containing: "final class ReaderScrollMetrics", in: blockSource)

        #expect(blockSource.contains("struct ReaderParagraphStyleContext"))
        #expect(coordinatorSource.contains("ReaderParagraphStyleContext("))
        #expect(metricsBody.contains("var isDraggingScroll: Bool"))
        #expect(metricsBody.contains("var isScrolling: Bool"))
        #expect(metricsBody.contains("var centeredLocatorID: String?"))
        #expect(metricsBody.contains("var activeLocatorID: String?"))
        #expect(metricsBody.contains("var pendingProgressBlock: ContentBlock?"))
        #expect(metricsBody.contains("var anchorCoordinator = ReaderScrollAnchorCoordinator()"))
    }

    @Test func articleReaderPersistsPerArticleTranslationAndPinsAnchorAcrossReflows() throws {
        let readerSource = try loadAppSource(relativePath: Self.articleReaderPath)
        let continuitySource = try loadAppSource(relativePath: Self.continuityPath)
        let coordinatorSource = try loadAppSource(relativePath: Self.collectionCoordinatorPath)
        let syncVisibleBody = try extractBlock(containing: "private func syncVisibleGeometry(", in: coordinatorSource)

        // Frame-0 per-article hydration + GRDB persistence on language mode changes & exit
        #expect(readerSource.contains("resolveFrameZeroLanguageState("))
        #expect(continuitySource.contains("store.saveArticleLanguageMode("))
        #expect(readerSource.contains("store.saveArticleReadingProgress("))

        // Top-visible locator tracking must NEVER be skipped in Original mode
        #expect(syncVisibleBody.contains("scrollMetrics.firstVisibleLocatorID = nextFirstVisible"))
        #expect(syncVisibleBody.contains("scrollMetrics.anchorCoordinator.shouldIgnoreVisibilityDrift("))

        // Non-animated mode flip, pixel anchor capture, and anti-feedback-loop invariants
        #expect(readerSource.contains("scrollController.capturePixelAnchorForUpcomingReflow("))
        #expect(!readerSource.contains("handleContentHeightChangeForAnchor"), "Must never re-trigger proxy.scrollTo from contentHeight changes (feedback loop)")
        #expect(!readerSource.contains("handleTranslationBlocksUpdated"), "Must never re-trigger proxy.scrollTo from streaming translation chunks (fights scrolling)")
        #expect(continuitySource.contains("tx.disablesAnimations = true"))
        #expect(!continuitySource.contains("withAnimation(.snappy(duration: 0.2)) { languageMode"), "Mode toggle must not run a competing height animation against scroll anchoring")
    }

    @Test func articleReaderEnforcesZeroJumpReopenAndChromeIsolationContracts() throws {
        let readerSource = try loadAppSource(relativePath: Self.articleReaderPath)
        let continuitySource = try loadAppSource(relativePath: Self.continuityPath)
        let hostSource = try loadAppSource(relativePath: Self.collectionHostPath)
        let coordinatorSource = try loadAppSource(relativePath: Self.collectionCoordinatorPath)
        let layoutSource = try loadAppSource(relativePath: Self.collectionLayoutPath)
        let cellSource = try loadAppSource(relativePath: Self.paragraphCellPath)
        let flushBody = try extractBlock(containing: "private func flushPendingReadingProgress(", in: readerSource)

        // Permanent UIKit UICollectionView + dequeueReusableCell + UIHostingConfiguration architecture:
        // NEVER regress back to SwiftUI LazyVStack or hand-rolled VStack sliding windows!
        #expect(readerSource.contains("ReaderArticleCollectionHostView("), "ArticleReaderView must render through UIKit ReaderArticleCollectionHostView")
        #expect(!readerSource.contains("LazyVStack("), "ArticleReaderView must never regress to SwiftUI LazyVStack")
        #expect(!readerSource.contains("materializedWindowCenter"), "ArticleReaderView must never regress to hand-rolled VStack sliding windows")
        #expect(!readerSource.contains("updateMaterializedWindowIfNeeded"), "ArticleReaderView must never regress to hand-rolled VStack sliding windows")
        #expect(!readerSource.contains("ScrollViewReader"), "ArticleReaderView must use imperative ReaderCollectionScrollController instead of SwiftUI ScrollViewReader")
        #expect(!continuitySource.contains("scheduleAnchorSettle"), "Must never reintroduce Task.yield/Task.sleep SwiftUI scroll settle hacks")

        // True UIKit cell reuse & zero TextKit 1 fallback
        #expect(hostSource.contains("UICollectionView("))
        #expect(coordinatorSource.contains("dequeueReusableCell("))
        #expect(hostSource.contains("UIHostingConfiguration"))
        #expect(coordinatorSource.contains("UICollectionViewDataSourcePrefetching"))
        #expect(cellSource.contains("final class ReaderParagraphCollectionCell: UICollectionViewCell"))
        #expect(cellSource.contains("UITextView(usingTextLayoutManager: true)"))
        #expect(cellSource.contains("withObservationTracking"))
        #expect(cellSource.contains("LiveTranslationCache.shared.slot("))
        #expect(!cellSource.contains("textView.layoutManager"), "ReaderParagraphCollectionCell must never fall back to TextKit 1 layoutManager")

        // Deterministic exact-height layout with atomic above-viewport contentOffsetAdjustment
        #expect(layoutSource.contains("final class ReaderArticleCollectionLayout: UICollectionViewLayout"))
        #expect(layoutSource.contains("contentOffsetAdjustment"))
        #expect(layoutSource.contains("aboveViewportContentOffsetDelta("))
        #expect(layoutSource.contains("targetContentOffsetY("))

        // Protect scrollOffsetY during anchor lock & top-of-article exit guard
        #expect(coordinatorSource.contains("isAnchorLocked && !isScrolledPastTop && scrollMetrics.scrollOffsetY >= 48"))
        #expect(flushBody.contains("scrollMetrics.scrollOffsetY < 48 && !scrollMetrics.isNearArticleEnd"))
        #expect(readerSource.contains("@Environment(\\.scenePhase)"))

        // No async +48pt safeAreaInset HN pushdown; keep CollectionView mounted across HN toggle
        #expect(!readerSource.contains(".safeAreaInset(edge: .top, spacing: 0) { hnDualCoreHeaderSwitcher }"))
        #expect(readerSource.contains(".opacity(isArticleMode ? 1 : 0)"))

        // No LiveTranslationCache.translations.count blast radius in ArticleReaderView find snapshot key
        #expect(!readerSource.contains("LiveTranslationCache.shared.translations.count"))
        #expect(readerSource.contains("guard findController.isNavigatorVisible else { return }"))
    }

    @Test func authorDetailViewEnforcesQuietZeroLayoutShiftBackgroundRefresh() throws {
        let source = try loadAppSource(relativePath: "Apps/ReaderPodApp/Features/Reader/AuthorDetailView.swift")

        // Silent background refresh when articles are visible must stay 100% quiet (zero inline row or layout jump)
        #expect(!source.contains("Updating articles…"), "AuthorDetailView must not insert an inline 'Updating articles…' row between Articles and the first article")
        #expect(!source.contains("Checking for latest articles…"), "AuthorDetailView must not insert an inline 'Checking for latest articles…' row between Articles and the first article")
        #expect(!source.contains("isRefreshingInBackground"), "Silent background refreshes must remain 100% quiet without inline spinner state")

        // Native pull-to-refresh, structural Divider, and canonical accessibility identifiers remain intact
        #expect(source.contains(".refreshable { await loadAuthorProfileAndFeed(forceRefresh: true) }"))
        #expect(source.contains("Divider()"))
        for identifier in ["author.header.name", "author.header.subtitle", "author.header.bio", "author.detail.followButton"] {
            #expect(source.contains("\"\(identifier)\""), "Missing required accessibilityIdentifier: \(identifier)")
        }
        #expect(source.components(separatedBy: .newlines).count <= 1200, "AuthorDetailView.swift must remain <= 1200 lines")
    }

    @Test func readerRelatedNotesNeverMountsTopOverlayAndAccessBannerNeverShowsGreenShield() throws {
        let readerSource = try loadAppSource(relativePath: Self.articleReaderPath)
        let relatedSource = try loadAppSource(relativePath: "Apps/ReaderPodApp/Features/Reader/ArticleReaderView+RelatedNotes.swift")
        let supportSource = try loadAppSource(relativePath: "Apps/ReaderPodApp/Features/Reader/ReaderSupportViews.swift")
        let appStoreSource = try loadAppSource(relativePath: Self.appStorePath)

        // 1. Related Notes pill MUST live in the bottom overlay stack, NEVER colliding with top Masthead/Author/Title.
        let topOverlayBlock = try extractBlock(containing: ".overlay(alignment: .top)", in: readerSource)
        #expect(!topOverlayBlock.contains("relatedNotes"), "Top overlay must host only HN switcher — never Related Notes pill")
        #expect(readerSource.contains("relatedNotesBottomOverlay("))
        #expect(relatedSource.contains("enum RelatedNotesOverlayPolicy"))
        #expect(relatedSource.contains("struct ReaderRelatedNotesBottomOverlay"))
        #expect(!relatedSource.contains("showBrandMasthead ? 74"), "Hardcoded topPadding 74pt collided with Author row and must stay removed")

        // 2. AccessStateBannerView MUST NEVER render a green checkmark.shield / Full Text Available state.
        let accessBannerBlock = try extractBlock(containing: "public struct AccessStateBannerView: View", in: supportSource)
        #expect(!accessBannerBlock.contains("checkmark.shield"), "AccessStateBannerView must never render green checkmark.shield")
        #expect(!accessBannerBlock.contains("Full Text Available"), "AccessStateBannerView must never claim Full Text Available on error/incomplete banners")
        #expect(accessBannerBlock.contains("resolvedBannerKind("))

        // 3. markExtractionFailed MUST set accessState = .fetchFailed and NEVER inject mixed-language English error prose.
        let markFailedBlock = try extractBlock(containing: "func markExtractionFailed(", in: appStoreSource)
        #expect(markFailedBlock.contains("updated.accessState = .fetchFailed"))
        #expect(markFailedBlock.contains("Self.hasReadableArticleBody(updated)"))
        #expect(!markFailedBlock.contains("Open the original link in Safari or retry later."), "Never dump unlocalized mixed-language error prose into article blocks")

        // 4. Production fetchAndExtractResult MUST delegate directly to runAdmittedExtractionPipeline (zero shadow test copy).
        let extractorSource = try loadAppSource(relativePath: "Apps/ReaderPodApp/Services/LiveWebArticleExtractor.swift")
        let fetchEntrypointBlock = try extractBlock(containing: "public static func fetchAndExtractResult(", in: extractorSource)
        #expect(fetchEntrypointBlock.contains("runAdmittedExtractionPipeline("))
    }
}
