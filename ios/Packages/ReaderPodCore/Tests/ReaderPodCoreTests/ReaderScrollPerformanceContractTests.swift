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
    private static let contentBlockPath = "Apps/ReaderPodApp/Features/Reader/ReaderContentBlockView.swift"
    private static let textKit2Path = "Apps/ReaderPodApp/Features/Reader/TextKit2ParagraphView.swift"
    private static let findBarPath = "Apps/ReaderPodApp/Features/Reader/ReaderFindBarView.swift"
    private static let appStorePath = "Apps/ReaderPodApp/Features/Library/ReaderPodAppStore.swift"

    @Test func articleReaderViewEliminatesPerFrameScrollStateInvalidations() throws {
        let source = try loadAppSource(relativePath: Self.articleReaderPath)

        #expect(!source.contains("@State private var isDraggingScroll"), "isDraggingScroll must live on non-observable ReaderScrollMetrics, never @State")
        #expect(!source.contains("@State private var bottomOverscroll"), "bottomOverscroll must live in isolated ReaderBottomPillState, never @State on ArticleReaderView")
        #expect(!source.contains("@State private var isNearArticleEnd"), "isNearArticleEnd must live in isolated ReaderBottomPillState, never @State on ArticleReaderView")
        #expect(!source.contains("@State private var isArmedForNextArticle"), "isArmedForNextArticle must live in isolated ReaderBottomPillState, never @State on ArticleReaderView")
        #expect(!source.contains("@State private var activeLocatorID"), "activeLocatorID must live on non-observable ReaderScrollMetrics, never @State")
        #expect(!source.contains("@State private var lastPersistedProgressRatio"), "lastPersistedProgressRatio must live on non-observable ReaderScrollMetrics, never @State")
        #expect(source.contains("@State private var bottomPillState = ReaderBottomPillState()"))
        #expect(!source.contains("withAnimation(.easeInOut(duration: 0.2)) { isScrolledPastMasthead"), "Masthead threshold flip must not wrap ArticleReaderView in an implicit animation")
        #expect(!source.contains(".sensoryFeedback(.impact(weight: .medium), trigger: isArmedForNextArticle)"), "Sensory feedback must observe bottomPillState inside leaf ReaderBottomFloatingPills")
        #expect(source.components(separatedBy: .newlines).count <= 1200, "ArticleReaderView.swift must remain <= 1200 lines")
    }

    @Test func articleReaderViewDefersProgressPersistenceUntilScrollIdleOrDisappear() throws {
        let source = try loadAppSource(relativePath: Self.articleReaderPath)
        let updateVisibleBody = try extractBlock(containing: "private func updateVisibleBlocks(", in: source)
        let recomputeBody = try extractBlock(containing: "private func recomputeViewportAnchors(", in: source)
        let phaseChangeBody = try extractBlock(containing: ".onScrollPhaseChange {", in: source)
        let disappearBody = try extractBlock(containing: ".onDisappear {", in: source)
        let flushBody = try extractBlock(containing: "private func flushPendingReadingProgress(", in: source)

        #expect(!source.contains(".onChange(of: centeredBlockLocatorID)"), "Ordinary scroll progress must not fire through @State centeredBlockLocatorID.onChange")
        #expect(!updateVisibleBody.contains("store.updateReadingProgress"), "updateVisibleBlocks must never write progress mid-scroll")
        #expect(!recomputeBody.contains("store.updateReadingProgress"), "recomputeViewportAnchors must never write progress mid-scroll")
        #expect(recomputeBody.contains("scrollMetrics.pendingProgressBlock = block"))
        #expect(recomputeBody.contains("if isAudioActiveOnThisArticle"))
        #expect(phaseChangeBody.contains("scrollMetrics.isDraggingScroll = (newPhase == .interacting)"))
        #expect(phaseChangeBody.contains("scrollMetrics.isScrolling = (newPhase != .idle)"))
        #expect(phaseChangeBody.contains("if newPhase == .idle { flushPendingReadingProgress() }"))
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
        let readerSource = try loadAppSource(relativePath: Self.articleReaderPath)
        let blockSource = try loadAppSource(relativePath: Self.contentBlockPath)
        let metricsBody = try extractBlock(containing: "final class ReaderScrollMetrics", in: blockSource)

        #expect(blockSource.contains("struct ReaderParagraphStyleContext"))
        #expect(readerSource.contains("let paragraphStyleContext = ReaderParagraphStyleContext("))
        #expect(readerSource.contains("paragraphStyleContext: paragraphStyleContext"))
        #expect(metricsBody.contains("var isDraggingScroll: Bool"))
        #expect(metricsBody.contains("var isScrolling: Bool"))
        #expect(metricsBody.contains("var centeredLocatorID: String?"))
        #expect(metricsBody.contains("var activeLocatorID: String?"))
        #expect(metricsBody.contains("var pendingProgressBlock: ContentBlock?"))
        #expect(metricsBody.contains("var anchorCoordinator = ReaderScrollAnchorCoordinator()"))
    }

    @Test func articleReaderPersistsPerArticleTranslationAndPinsAnchorAcrossReflows() throws {
        let readerSource = try loadAppSource(relativePath: Self.articleReaderPath)
        let continuitySource = try loadAppSource(relativePath: "Apps/ReaderPodApp/Features/Reader/ArticleReaderView+ReadingContinuity.swift")
        let updateVisibleBody = try extractBlock(containing: "private func updateVisibleBlocks(", in: readerSource)
        let recomputeBody = try extractBlock(containing: "private func recomputeViewportAnchors(", in: readerSource)

        // Frame-0 per-article hydration + GRDB persistence on language mode changes & exit
        #expect(readerSource.contains("resolveFrameZeroLanguageState("))
        #expect(continuitySource.contains("store.saveArticleLanguageMode("))
        #expect(readerSource.contains("store.saveArticleReadingProgress("))

        // Top-visible locator tracking must NEVER be skipped in Original mode
        let guardOriginalRange = recomputeBody.range(of: "guard languageMode != .original else { return }")
        let firstVisibleRange = recomputeBody.range(of: "scrollMetrics.firstVisibleLocatorID = nextFirstVisible")
        #expect(firstVisibleRange != nil)
        if let guardOriginalRange, let firstVisibleRange {
            #expect(firstVisibleRange.lowerBound < guardOriginalRange.lowerBound, "firstVisibleLocatorID must update in Original mode before translation-only guard")
        }

        // Reflow drift suppression, touch cancellation, non-animated mode flip, and anti-feedback-loop invariants
        #expect(updateVisibleBody.contains("scrollMetrics.anchorCoordinator.shouldIgnoreVisibilityDrift("))
        #expect(readerSource.contains("scrollMetrics.anchorCoordinator.handleUserInteractionStarted()"))
        #expect(!readerSource.contains("handleContentHeightChangeForAnchor"), "Must never re-trigger proxy.scrollTo from LazyVStack contentHeight changes (feedback loop)")
        #expect(!readerSource.contains("handleTranslationBlocksUpdated"), "Must never re-trigger proxy.scrollTo from streaming translation chunks (fights scrolling)")
        #expect(!continuitySource.contains("anchor: .top"), "Reading continuity settle must use fixed-point anchor: .center to avoid top-bar overlap upward crawl")
        #expect(continuitySource.contains("anchor: .center"))
        #expect(continuitySource.contains("tx.disablesAnimations = true"))
        #expect(!continuitySource.contains("withAnimation(.snappy(duration: 0.2)) { languageMode"), "Mode toggle must not run a competing height animation against scroll anchoring")
    }

    @Test func articleReaderEnforcesZeroJumpReopenAndChromeIsolationContracts() throws {
        let readerSource = try loadAppSource(relativePath: Self.articleReaderPath)
        let continuitySource = try loadAppSource(relativePath: "Apps/ReaderPodApp/Features/Reader/ArticleReaderView+ReadingContinuity.swift")
        let settleBody = try extractBlock(containing: "func scheduleAnchorSettle(", in: continuitySource)
        let flushBody = try extractBlock(containing: "private func flushPendingReadingProgress(", in: readerSource)

        // Zero-jump Frame-0 restoration & exact-height virtualized VStack (prevents LazyVStack 260pt first-swipe lurch)
        #expect(readerSource.contains("ReaderBlockHeightEngine.shared.reservedHeights("))
        #expect(readerSource.contains(".scrollPosition(scrollPositionBinding, anchor: .center)"))
        #expect(readerSource.contains(".frame(minHeight: reservedMinHeight > 0 ? reservedMinHeight : nil, alignment: .top)"))
        #expect(readerSource.contains("materializedWindowCenter"))
        #expect(!readerSource.contains("LazyVStack(alignment: .leading, spacing: stackBaseSpacing)"), "ArticleReaderView body must use exact-height virtualized VStack so above-viewport blocks never lurch on first swipe")
        #expect(!settleBody.contains("Task.sleep"), "scheduleAnchorSettle must not run a delayed Task.sleep second hop that races user swipes")

        // Protect scrollOffsetY during anchor lock & top-of-article exit guard
        #expect(readerSource.contains("isAnchorLocked && !snapshot.isScrolledPastTop && scrollMetrics.scrollOffsetY >= 48"))
        #expect(flushBody.contains("scrollMetrics.scrollOffsetY < 48 && !scrollMetrics.isNearArticleEnd"))
        #expect(readerSource.contains("@Environment(\\.scenePhase)"))

        // No async +48pt safeAreaInset HN pushdown; keep ScrollView mounted across HN toggle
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
}
