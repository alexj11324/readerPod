import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit

/// Reusable `UIHostingConfiguration` cell for non-prose rich blocks & reader chrome
/// (Masthead, Header, Summary Card, Hero Media, Banners, Headings, Code, Tables, Formulas,
/// Images, Videos, Tweets, Dividers, Paywall Handoff, Loading Skeleton).
@MainActor
final class ReaderHostedSwiftUICell: UICollectionViewCell {
    static let reuseIdentifier = "ReaderHostedSwiftUICell"

    var lastConfigSignature: String?

    // The collection owns vertical safe-area padding, even while a row crosses the viewport edge.
    override var safeAreaInsets: UIEdgeInsets {
        var insets = super.safeAreaInsets
        insets.top = 0
        insets.bottom = 0
        return insets
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        clipsToBounds = false
        contentView.clipsToBounds = false
        isAccessibilityElement = false
        contentView.isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        lastConfigSignature = nil
    }

    /// Locks width strictly to `layoutAttributes.size.width` so SwiftUI content wraps at the exact
    /// column width and reports its deterministic compressed height back to `ReaderArticleCollectionLayout`.
    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let fitted = (layoutAttributes.copy() as? UICollectionViewLayoutAttributes) ?? layoutAttributes
        let targetWidth = layoutAttributes.size.width
        guard targetWidth.isFinite, targetWidth > 0 else { return fitted }
        let measured = contentView.systemLayoutSizeFitting(
            CGSize(width: targetWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        let nextHeight = measured.height.isFinite ? max(0, ceil(measured.height)) : layoutAttributes.size.height
        let resolvedHeight = abs(nextHeight - layoutAttributes.size.height) < 1.0
            ? layoutAttributes.size.height
            : nextHeight
        fitted.size = CGSize(width: targetWidth, height: resolvedHeight)
        return fitted
    }
}

/// Logical item inside section 0 of the Reader `UICollectionView`.
enum ReaderCollectionItem {
    case masthead
    case loadingSkeleton
    case header
    case summary
    case hero
    case translationBanner
    case accessBanner
    case unavailableFallback
    case paywallHandoff
    case block(ContentBlock)

    var id: String {
        switch self {
        case .masthead: return "__reader_masthead"
        case .loadingSkeleton: return "__reader_loading_skeleton"
        case .header: return "__reader_header"
        case .summary: return "__reader_summary"
        case .hero: return "__reader_hero"
        case .translationBanner: return "__reader_translation_banner"
        case .accessBanner: return "__reader_access_banner"
        case .unavailableFallback: return "__reader_unavailable_fallback"
        case .paywallHandoff: return "paywall_handoff_cta"
        case .block(let block): return block.locatorID
        }
    }

    var isFullBleed: Bool {
        if case .masthead = self { return true }
        return false
    }

    var isProseTextKitCell: Bool {
        if case .block(let block) = self {
            return ReaderParagraphCollectionCell.isProseBlock(block.blockType)
        }
        return false
    }
}

/// Non-observable imperative bridge owned by `ArticleReaderView` to drive deterministic
/// `UICollectionView` jumps, pixel-anchor capture before reflows, and Frame-0 restores
/// without SwiftUI `ScrollViewProxy` or `ScrollPosition` hacks.
@MainActor
final class ReaderCollectionScrollController {
    weak var coordinator: ReaderArticleCollectionCoordinator?

    var containerWidth: CGFloat {
        coordinator?.lastContainerWidth ?? 0
    }

    func scrollTo(
        itemID: String,
        alignment: ReaderScrollAlignment = .center,
        animated: Bool = true
    ) {
        coordinator?.scrollTo(itemID: itemID, alignment: alignment, animated: animated)
    }

    func capturePixelAnchorForUpcomingReflow(reason: ReaderAnchorLockReason) {
        coordinator?.capturePixelAnchorForUpcomingReflow(reason: reason)
    }

    func restoreSavedLocator(_ locatorID: String) {
        coordinator?.restoreSavedLocator(locatorID)
    }

    func resetForNewArticle(initialRestoreLocatorID: String? = nil) {
        coordinator?.resetForNewArticle(initialRestoreLocatorID: initialRestoreLocatorID)
    }
}

@MainActor
struct ReaderArticleCollectionSnapshot {
    let item: LibraryItemViewModel
    let store: ReaderPodAppStore
    let blocks: [ContentBlock]
    let previewTextBlocks: [ContentBlock]
    let languageMode: ReaderLanguageMode
    let targetLanguage: SupportedLanguage
    let detectedArticleLanguage: ArticleLanguageCode
    let articleContentVersion: Int
    let locatorAliases: [String: String]?
    let annotationsByLocator: [String: [ReaderAnnotation]]
    let annotationsRevision: Int
    let appearance: ReaderAppearanceSettings
    let appearanceLayoutKey: String
    let systemColorScheme: ColorScheme
    let effectiveThemeColorScheme: ColorScheme
    let mastheadDomain: String
    let mastheadTitle: String
    let showBrandMasthead: Bool
    let isAwaitingExtraction: Bool
    let isPaywallHandoff: Bool
    let isSummaryExpanded: Bool
    let heroVideo: ArticleHeroVideoDescriptor?
    let heroBannerURL: URL?
    let articleRefererURL: URL?
    let heroLoadFailed: Bool
    let showsTranslationBanner: Bool
    let showsAccessBanner: Bool
    let isActivelyTranslating: Bool
    let isAudioActiveOnThisArticle: Bool
    let isPlayingAudio: Bool
    let resolvedAudioLocator: String?
    let audioTickState: AudioPlaybackTickState?
    let followsAudioPlayback: Bool
    let findController: ReaderDocumentFindController
    let findHighlightSignature: String
    let citationFlashLocatorID: String?
    let isDeviceOffline: Bool
    let safeAreaInsets: EdgeInsets
    let hideTopScrollEdge: Bool
    let isReaderForegroundVisible: Bool
    let mediaZoomNamespace: Namespace.ID?
    let resolvedAuthorProfile: AuthorEntityProfile?
    let resolvedAuthorID: String?
    let resolvedAuthorAvatarURL: URL?
    let authorAvatarRefreshToken: Int
    let formattedPublishDate: String
    let initialRestoreLocatorID: String?
    let stackBaseSpacing: CGFloat
    let blockSpacingByID: [String: ReaderBlockSpacing]

    var articleKey: String {
        item.articleID.isEmpty ? item.id : item.articleID
    }

    var isDarkSurface: Bool {
        switch appearance.theme {
        case .dark, .carbon, .pureBlack: return true
        case .matchSystem: return systemColorScheme == .dark
        default: return false
        }
    }

    var isDarkSystemColorScheme: Bool {
        systemColorScheme == .dark
    }

    var layoutMetricsSignature: String {
        "\(appearanceLayoutKey)|\(languageMode.rawValue)|\(targetLanguage.rawValue)|\(ReaderBlockHeightEngine.activeContentSizeCategory())"
    }

    var canRunHeaderActions: Bool {
        !isPaywallHandoff && ArticleReaderView.canRunFullArticleFeatures(for: item, blocks: blocks)
    }

    var accessBannerStateSignature: String {
        "\(item.accessState.rawValue)|\(item.importStatus)|\(item.fallbackReason ?? "")"
    }

    var visualStyleSignature: String {
        "\(layoutMetricsSignature)|\(appearance.theme.rawValue)|\(systemColorScheme == .dark ? "d" : "l")"
    }
}

struct ReaderArticleCollectionCallbacks {
    let onSurfacePolarityChanged: (Bool) -> Void
    let onSiteNameResolved: (String) -> Void
    let onTapAuthor: () -> Void
    let onToggleSummary: () -> Void
    let onCollapseSummary: () -> Void
    let onToggleTranslate: () -> Void
    let onPlayVideo: (ArticleHeroVideoDescriptor) -> Void
    let onHeroImageLoadFailed: () -> Void
    let onOpenFullScreenImage: (URL) -> Void
    let onRetryTranslation: () -> Void
    let onOpenOriginal: () -> Void
    let onRetryExtraction: () -> Void
    let onArchive: () -> Void
    let onDelete: () -> Void
    let onOpenLink: (URL) -> Void
    let onQuickHighlight: (ContentBlock, HighlightAnchor, HighlightColor, HighlightPresentationStyle) -> Void
    let onEditNote: (ContentBlock, HighlightAnchor?, String?) -> Void
    let onCopyText: (ContentBlock) -> Void
    let onAskFolio: (ContentBlock, String?) -> Void
    let onRemoveHighlight: (ContentBlock) -> Void
    let onChangeHighlightColor: (ReaderAnnotation, HighlightColor) -> Void
    let onChangeHighlightStyle: (ReaderAnnotation, HighlightPresentationStyle) -> Void
    let onRemoveSpecificHighlight: (ReaderAnnotation) -> Void
    let onListenFromHere: (ContentBlock) -> Void
    let onActiveDisplayText: (ContentBlock) -> String
    let onScrolledPastMastheadChanged: (Bool) -> Void
    let onVisibleTopBlockChangedForTranslation: (String) -> Void
    let onSyncAudioFollowOverlay: () -> Void
    let onUserStartedScrollingDuringAudio: () -> Void
    let onPrefetchImages: () -> Void
    let onFlushReadingProgress: (Bool) -> Void
    let onOpenNextArticle: () -> Void
}

// MARK: - UIKit ViewController Hosting the Reader UICollectionView

@MainActor
final class ReaderArticleCollectionViewController: UIViewController {
    let layout: ReaderArticleCollectionLayout
    let collectionView: UICollectionView
    weak var coordinator: ReaderArticleCollectionCoordinator?

    private var appliedSafeAreaInsets: UIEdgeInsets = .zero
    private var lastAppliedBoundsSize: CGSize = .zero
    private var hideTopScrollEdge: Bool = false

    init(layout: ReaderArticleCollectionLayout) {
        self.layout = layout
        self.collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.allowsSelection = false
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.isPrefetchingEnabled = true
        collectionView.selfSizingInvalidation = .enabled
        collectionView.clipsToBounds = true
        collectionView.accessibilityIdentifier = "reader.articleCollectionView"
        collectionView.translatesAutoresizingMaskIntoConstraints = false

        collectionView.register(
            ReaderParagraphCollectionCell.self,
            forCellWithReuseIdentifier: ReaderParagraphCollectionCell.reuseIdentifier
        )
        collectionView.register(
            ReaderHostedSwiftUICell.self,
            forCellWithReuseIdentifier: ReaderHostedSwiftUICell.reuseIdentifier
        )

        if #available(iOS 26.0, *) {
            collectionView.topEdgeEffect.style = .soft
            collectionView.topEdgeEffect.isHidden = hideTopScrollEdge
            collectionView.bottomEdgeEffect.style = .soft
        }

        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        setContentScrollView(collectionView, for: .all)
    }

    func updateTopScrollEdgeHidden(_ hidden: Bool) {
        guard hideTopScrollEdge != hidden else { return }
        hideTopScrollEdge = hidden
        if #available(iOS 26.0, *) {
            collectionView.topEdgeEffect.isHidden = hidden
        }
    }

    func updateSafeAreaInsets(_ swiftUIInsets: EdgeInsets) {
        let next = UIEdgeInsets(
            top: max(0, swiftUIInsets.top),
            left: max(0, swiftUIInsets.leading),
            bottom: max(0, swiftUIInsets.bottom),
            right: max(0, swiftUIInsets.trailing)
        )
        guard abs(next.top - appliedSafeAreaInsets.top) >= 0.5
            || abs(next.bottom - appliedSafeAreaInsets.bottom) >= 0.5
            || abs(next.left - appliedSafeAreaInsets.left) >= 0.5
            || abs(next.right - appliedSafeAreaInsets.right) >= 0.5 else {
            return
        }
        let previous = appliedSafeAreaInsets
        appliedSafeAreaInsets = next
        coordinator?.handleSafeAreaInsetsChanged(from: previous, to: next, in: collectionView)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = collectionView.bounds.size
        guard size.width.isFinite, size.width > 0, size.height.isFinite, size.height > 0 else {
            return
        }
        coordinator?.performRepresentableUpdate {
            if abs(size.width - lastAppliedBoundsSize.width) >= 0.5
                || abs(size.height - lastAppliedBoundsSize.height) >= 0.5 {
                let previousWidth = lastAppliedBoundsSize.width
                lastAppliedBoundsSize = size
                coordinator?.handleBoundsChanged(
                    previousWidth: previousWidth,
                    newSize: size,
                    in: collectionView
                )
            } else {
                coordinator?.applyPendingInitialRestoreIfReady(in: collectionView)
            }
        }
    }
}

// MARK: - Hosted SwiftUI Cell Content Builder (`UIHostingConfiguration`)

extension ReaderArticleCollectionCoordinator {
    func configureHostedCell(
        _ cell: ReaderHostedSwiftUICell,
        for item: ReaderCollectionItem,
        force: Bool = false
    ) {
        let signature = hostedSignature(for: item)
        guard force || cell.lastConfigSignature != signature else { return }
        cell.lastConfigSignature = signature
        let snap = snapshot
        let cbs = callbacks
        let openURLAction = OpenURLAction { url in
            let isCanonicalSelf = url.absoluteString == snap.item.canonicalURL
                || (!snap.item.canonicalURL.isEmpty
                    && ReaderPodAppStore.normalizedCanonicalURLKey(url.absoluteString)
                        == ReaderPodAppStore.normalizedCanonicalURLKey(snap.item.canonicalURL))
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  !isCanonicalSelf else {
                return .systemAction
            }
            cbs.onOpenLink(url)
            return .handled
        }

        cell.contentConfiguration = UIHostingConfiguration {
            makeHostedSwiftUIView(for: item, snap: snap, cbs: cbs)
                .environment(\.colorScheme, snap.effectiveThemeColorScheme)
                .environment(\.readerMediaZoomNamespace, snap.mediaZoomNamespace)
                .environment(\.openURL, openURLAction)
        }
        .margins(.all, 0)
        .background(.clear)
    }

    private func hostedSignature(for item: ReaderCollectionItem) -> String {
        switch item {
        case .masthead:
            return "masthead|\(snapshot.mastheadDomain)|\(snapshot.item.sourceType.rawValue)|\(snapshot.mastheadTitle)|\(snapshot.visualStyleSignature)"
        case .loadingSkeleton:
            return "loading|\(snapshot.articleKey)|\(snapshot.visualStyleSignature)|\(snapshot.showBrandMasthead)"
        case .header:
            return "header|\(snapshot.articleKey)|\(snapshot.visualStyleSignature)|sum:\(snapshot.isSummaryExpanded)|tr:\(snapshot.isActivelyTranslating)|av:\(snapshot.authorAvatarRefreshToken)|pw:\(snapshot.isPaywallHandoff)|ha:\(snapshot.canRunHeaderActions)|mh:\(snapshot.showBrandMasthead)|\(snapshot.mastheadTitle)"
        case .summary:
            return "summary|\(snapshot.articleKey)|\(snapshot.visualStyleSignature)"
        case .hero:
            return "hero|\(snapshot.heroVideo?.locatorID ?? "none")|\(snapshot.heroBannerURL?.absoluteString ?? "none")|\(snapshot.heroLoadFailed)|\(snapshot.visualStyleSignature)"
        case .translationBanner:
            return "trbanner|\(snapshot.articleKey)|\(snapshot.targetLanguage.rawValue)|\(snapshot.isDeviceOffline)|\(snapshot.visualStyleSignature)"
        case .accessBanner:
            return "access|\(snapshot.item.accessState.rawValue)|\(snapshot.item.importStatus)|\(snapshot.item.fallbackReason ?? "")|\(snapshot.visualStyleSignature)"
        case .unavailableFallback:
            return "unavail|\(snapshot.visualStyleSignature)"
        case .paywallHandoff:
            return "paywall|\(snapshot.articleKey)|\(snapshot.previewTextBlocks.count)|\(snapshot.visualStyleSignature)"
        case .block(let block):
            let isAudio = snapshot.resolvedAudioLocator == block.locatorID
            let isFlash = snapshot.citationFlashLocatorID == block.locatorID
            return "blk|\(block.locatorID)|\(snapshot.visualStyleSignature)|a:\(snapshot.annotationsRevision)|f:\(snapshot.findHighlightSignature)|au:\(isAudio)|fl:\(isFlash)|off:\(snapshot.isDeviceOffline)"
        }
    }

    @ViewBuilder
    private func makeHostedSwiftUIView(
        for item: ReaderCollectionItem,
        snap: ReaderArticleCollectionSnapshot,
        cbs: ReaderArticleCollectionCallbacks
    ) -> some View {
        switch item {
        case .masthead:
            ArticlePublicationMastheadView(
                domain: snap.mastheadDomain,
                sourceType: snap.item.sourceType,
                publicationTitle: snap.mastheadTitle,
                theme: snap.appearance.theme,
                onSurfacePolarityChanged: cbs.onSurfacePolarityChanged,
                onSiteNameResolved: cbs.onSiteNameResolved
            )

        case .loadingSkeleton:
            VStack(alignment: .leading, spacing: snap.appearance.paragraphSpacing(isCJKDominant: false)) {
                ArticleReaderHeaderView(
                    item: snap.item,
                    languageMode: snap.languageMode,
                    targetLanguage: snap.targetLanguage,
                    detectedArticleLanguage: snap.detectedArticleLanguage,
                    appearance: snap.appearance,
                    authorProfile: snap.resolvedAuthorProfile,
                    authorID: snap.resolvedAuthorID,
                    preResolvedAvatarURL: snap.resolvedAuthorAvatarURL,
                    formattedPublishDate: snap.formattedPublishDate,
                    showReadingTime: snap.item.shouldDisplayReadingTime,
                    showsPublicationMasthead: snap.showBrandMasthead,
                    mastheadPublicationTitle: snap.mastheadTitle,
                    isSummaryExpanded: false,
                    isTranslating: false,
                    isLoading: true,
                    onTapAuthor: {}
                )
                ArticleLoadingSkeletonView(appearance: snap.appearance)
            }
            .redacted(reason: .placeholder)
            .allowsHitTesting(false)
            .accessibilityRepresentation {
                Text("Loading article").accessibilityIdentifier("reader.loading")
            }

        case .header:
            let canRunHeaderActions = snap.canRunHeaderActions
            ArticleReaderHeaderView(
                item: snap.item,
                languageMode: snap.languageMode,
                targetLanguage: snap.targetLanguage,
                detectedArticleLanguage: snap.detectedArticleLanguage,
                appearance: snap.appearance,
                authorProfile: snap.resolvedAuthorProfile,
                authorID: snap.resolvedAuthorID,
                preResolvedAvatarURL: snap.resolvedAuthorAvatarURL,
                formattedPublishDate: snap.formattedPublishDate,
                showReadingTime: canRunHeaderActions && snap.item.shouldDisplayReadingTime,
                showsPublicationMasthead: snap.showBrandMasthead,
                mastheadPublicationTitle: snap.mastheadTitle,
                isSummaryExpanded: snap.isSummaryExpanded,
                isTranslating: snap.isActivelyTranslating,
                isLoading: false,
                onTapAuthor: cbs.onTapAuthor,
                onTapSummary: canRunHeaderActions ? cbs.onToggleSummary : nil,
                onToggleTranslate: canRunHeaderActions ? cbs.onToggleTranslate : nil
            )

        case .summary:
            InlineArticleSummaryCard(
                item: snap.item,
                store: snap.store,
                onCollapse: cbs.onCollapseSummary
            )

        case .hero:
            ArticleReaderHeroMediaSection(
                heroVideo: snap.isPaywallHandoff ? nil : snap.heroVideo,
                heroBannerURL: snap.heroBannerURL,
                articleRefererURL: snap.articleRefererURL,
                heroLoadFailed: snap.heroLoadFailed,
                caption: ArticleEditorialMetadata.heroCaption(for: snap.item),
                theme: snap.appearance.theme,
                onPlayVideo: cbs.onPlayVideo,
                onImageLoadFailed: cbs.onHeroImageLoadFailed,
                onOpenFullScreenImage: cbs.onOpenFullScreenImage
            )

        case .translationBanner:
            ReaderTranslationUnavailableBanner(
                articleID: snap.item.articleID,
                displayBlocks: snap.blocks,
                targetLanguage: snap.targetLanguage,
                isOfflineMode: snap.isDeviceOffline,
                theme: snap.appearance.theme,
                onRetry: cbs.onRetryTranslation
            )

        case .accessBanner:
            AccessStateBannerView(
                accessState: snap.item.accessState,
                importStatus: snap.item.importStatus,
                fallbackReason: snap.item.fallbackReason,
                surfaceColor: snap.appearance.theme.secondarySurfaceColor(for: snap.systemColorScheme),
                onOpenOriginal: cbs.onOpenOriginal,
                onRetry: cbs.onRetryExtraction
            )

        case .unavailableFallback:
            ReaderUnavailableFallbackView(
                theme: snap.appearance.theme,
                onOpenInSafari: cbs.onOpenOriginal,
                onRetry: cbs.onRetryExtraction
            )

        case .paywallHandoff:
            PaywallPreviewHandoffSection(
                item: snap.item,
                previewBlocks: snap.previewTextBlocks,
                appearance: snap.appearance,
                theme: snap.appearance.theme,
                displayText: cbs.onActiveDisplayText,
                onOpenOriginal: cbs.onOpenOriginal,
                onArchive: cbs.onArchive,
                onRemoveFromQueue: cbs.onDelete
            )

        case .block(let block):
            let blockAnnotations = snap.annotationsByLocator[block.locatorID] ?? []
            let annotation = blockAnnotations.first
            let isAudioActive = snap.resolvedAudioLocator == block.locatorID
            ReaderContentBlockView(
                block: block,
                languageMode: snap.languageMode,
                targetLanguage: snap.targetLanguage,
                articleDetectedLanguage: snap.detectedArticleLanguage,
                contentVersion: snap.articleContentVersion,
                locatorAliases: snap.locatorAliases,
                appearance: snap.appearance,
                annotation: annotation,
                paragraphAnnotations: blockAnnotations,
                isAudioPlayingBlock: isAudioActive,
                isPlayingAudio: snap.isAudioActiveOnThisArticle && snap.isPlayingAudio,
                audioTickState: isAudioActive ? snap.audioTickState : nil,
                isCenteredAudioPreview: false,
                followsSpokenLine: snap.followsAudioPlayback && !snap.findController.isNavigatorVisible,
                originalSearchMatchRanges: snap.findController.matchRanges(for: block.locatorID, track: .original),
                activeOriginalSearchMatchRange: snap.findController.activeMatchRange(for: block.locatorID, track: .original),
                translationSearchMatchRanges: snap.findController.matchRanges(for: block.locatorID, track: .translation),
                activeTranslationSearchMatchRange: snap.findController.activeMatchRange(for: block.locatorID, track: .translation),
                isCitationFlash: snap.citationFlashLocatorID == block.locatorID,
                onQuickHighlight: { cbs.onQuickHighlight(block, $0, $1, $2) },
                onEditNote: { cbs.onEditNote(block, $0, $1) },
                onCopyText: { cbs.onCopyText(block) },
                onAskFolio: { cbs.onAskFolio(block, $0) },
                onRemoveHighlight: { cbs.onRemoveHighlight(block) },
                onChangeHighlightColor: cbs.onChangeHighlightColor,
                onChangeHighlightStyle: cbs.onChangeHighlightStyle,
                onRemoveSpecificHighlight: cbs.onRemoveSpecificHighlight,
                onListenFromHere: { cbs.onListenFromHere(block) },
                onOpenFullScreen: cbs.onOpenFullScreenImage,
                tableData: ArticleDocumentProjectionCache.shared.tableData(
                    for: snap.item.articleID,
                    locatorID: block.locatorID
                ),
                codeLanguage: ArticleDocumentProjectionCache.shared.codeLanguage(
                    for: snap.item.articleID,
                    locatorID: block.locatorID
                ),
                articleRefererURL: snap.articleRefererURL,
                isDeviceOffline: snap.isDeviceOffline,
                paragraphStyleContext: styleContext,
                extraTopSpacing: 0,
                extraBottomSpacing: 0
            )
        }
    }
    func handleAccessOrHeaderMetadataTransition(
        previous: ReaderArticleCollectionSnapshot,
        next: ReaderArticleCollectionSnapshot,
        in collectionView: UICollectionView?
    ) -> Bool {
        let accessChanged = previous.accessBannerStateSignature != next.accessBannerStateSignature
        let headerActionsChanged = previous.canRunHeaderActions != next.canRunHeaderActions
        guard accessChanged || headerActionsChanged else { return false }
        var invalidated: Set<String> = []
        if accessChanged { invalidated.insert(ReaderCollectionItem.accessBanner.id) }
        if headerActionsChanged { invalidated.insert(ReaderCollectionItem.header.id) }
        ReaderChromeHeightCache.shared.invalidate(articleID: next.articleKey, itemIDs: invalidated)
        if let cv = collectionView {
            for itemID in invalidated {
                guard let idx = items.firstIndex(where: { $0.id == itemID }),
                      let cell = cv.cellForItem(at: IndexPath(item: idx, section: 0)) as? ReaderHostedSwiftUICell else {
                    continue
                }
                configureHostedCell(cell, for: items[idx], force: true)
                cell.setNeedsLayout()
                cell.layoutIfNeeded()
                let width = layout.columnWidth(for: cv.bounds.width)
                if width > 0 {
                    let measured = cell.contentView.systemLayoutSizeFitting(
                        CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                        withHorizontalFittingPriority: .required,
                        verticalFittingPriority: .fittingSizeLevel
                    )
                    if measured.height.isFinite, measured.height > 0 {
                        _ = layout.applyMeasuredHeight(ceil(measured.height), forItemAt: idx, in: cv)
                    }
                }
            }
            cv.setNeedsLayout()
        }
        return true
    }

    func defaultEstimatedChromeHeight(for item: ReaderCollectionItem, columnWidth: CGFloat) -> CGFloat {
        switch item {
        case .masthead: return 68
        case .loadingSkeleton: return 460
        case .header: return 190
        case .summary: return 180
        case .hero: return ceil(columnWidth / 1.5)
        case .translationBanner: return 52
        case .accessBanner: return 132
        case .unavailableFallback: return 220
        case .paywallHandoff: return 340
        case .block: return 64
        }
    }

    static func buildItems(from snap: ReaderArticleCollectionSnapshot) -> [ReaderCollectionItem] {
        var result: [ReaderCollectionItem] = []
        if snap.showBrandMasthead {
            result.append(.masthead)
        }
        if snap.isAwaitingExtraction {
            result.append(.loadingSkeleton)
            return result
        }
        if snap.isPaywallHandoff {
            result.append(.header)
            if snap.heroBannerURL != nil && !snap.heroLoadFailed {
                result.append(.hero)
            }
            result.append(.paywallHandoff)
            return result
        }

        result.append(.header)
        if snap.isSummaryExpanded {
            result.append(.summary)
        }
        if snap.heroVideo != nil || (snap.heroBannerURL != nil && !snap.heroLoadFailed) {
            result.append(.hero)
        }
        if snap.showsTranslationBanner {
            result.append(.translationBanner)
        }
        if snap.showsAccessBanner {
            result.append(.accessBanner)
        }
        if snap.blocks.isEmpty && !snap.showsAccessBanner {
            result.append(.unavailableFallback)
        } else {
            result.reserveCapacity(result.count + snap.blocks.count)
            for block in snap.blocks where block.blockType != "cover" {
                result.append(.block(block))
            }
        }
        return result
    }

    static func structureSignature(
        for snap: ReaderArticleCollectionSnapshot,
        items: [ReaderCollectionItem]
    ) -> String {
        let blockFingerprint = snap.blocks.isEmpty
            ? "0"
            : "\(snap.blocks.count):\(snap.blocks.first?.locatorID ?? ""):\(snap.blocks.last?.locatorID ?? "")"
        let itemIDs = items.prefix(12).map(\.id).joined(separator: ",")
        return "\(snap.articleKey)|v\(snap.articleContentVersion)|\(snap.isAwaitingExtraction)|\(snap.isPaywallHandoff)|\(snap.showBrandMasthead)|\(snap.isSummaryExpanded)|\(snap.heroLoadFailed)|\(snap.showsTranslationBanner)|\(snap.showsAccessBanner)|\(blockFingerprint)|\(itemIDs)"
    }
}

// MARK: - SwiftUI Bridge (`UIViewControllerRepresentable`)

struct ReaderArticleCollectionHostView: UIViewControllerRepresentable {
    let snapshot: ReaderArticleCollectionSnapshot
    let callbacks: ReaderArticleCollectionCallbacks
    let scrollMetrics: ReaderScrollMetrics
    let bottomPillState: ReaderBottomPillState
    let audioFollowOverlayState: ReaderAudioFollowOverlayState
    let scrollController: ReaderCollectionScrollController

    func makeCoordinator() -> ReaderArticleCollectionCoordinator {
        let layout = ReaderArticleCollectionLayout()
        return ReaderArticleCollectionCoordinator(
            layout: layout,
            snapshot: snapshot,
            callbacks: callbacks,
            scrollMetrics: scrollMetrics,
            bottomPillState: bottomPillState,
            audioFollowOverlayState: audioFollowOverlayState
        )
    }

    func makeUIViewController(context: Context) -> ReaderArticleCollectionViewController {
        let controller = ReaderArticleCollectionViewController(layout: context.coordinator.layout)
        controller.coordinator = context.coordinator
        scrollController.coordinator = context.coordinator
        context.coordinator.performRepresentableUpdate {
            controller.loadViewIfNeeded()
            controller.updateTopScrollEdgeHidden(snapshot.hideTopScrollEdge)
            controller.updateSafeAreaInsets(snapshot.safeAreaInsets)
            context.coordinator.attach(to: controller.collectionView)
        }
        return controller
    }

    func updateUIViewController(
        _ uiViewController: ReaderArticleCollectionViewController,
        context: Context
    ) {
        scrollController.coordinator = context.coordinator
        context.coordinator.performRepresentableUpdate {
            uiViewController.updateTopScrollEdgeHidden(snapshot.hideTopScrollEdge)
            uiViewController.updateSafeAreaInsets(snapshot.safeAreaInsets)
            context.coordinator.applySnapshot(snapshot, callbacks: callbacks)
        }
    }
}
#endif
