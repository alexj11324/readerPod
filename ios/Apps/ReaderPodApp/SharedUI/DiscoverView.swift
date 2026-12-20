import ReaderPodCore
import SwiftUI

/// Discover feed with layouts based on cover aspect ratio:
/// - Clean top-right Profile button
/// - Strict visual quality gate (only displays articles with valid high-res artwork)
/// - Dynamic layout per section: wide panoramic covers (e.g. X Articles 2.5:1) get full-width wide cards,
///   while square & standard covers flow in crisp 2-column (iPhone) / 3-column (iPad) editorial grids
/// - Unobstructed artwork above typography (zero muddy gradient text overlays)
/// - Daily Cap footer ("Everything in moderation!")
public struct DiscoverView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool
    public let forceProGatePreview: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    static func nonDuplicatedSummary(_ summary: String, title: String) -> String {
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSummary.isEmpty else { return "" }
        let lowerSummary = trimmedSummary.lowercased()
        let lowerTitle = trimmedTitle.lowercased()
        if lowerSummary == lowerTitle || lowerTitle.hasPrefix(lowerSummary) {
            return ""
        }
        return trimmedSummary
    }

    @State private var failedCoverCardIDs: Set<String> = []
    @State private var isRestoringHiddenPicks: Bool = false
    @State private var pushedArticle: LibraryItemViewModel? = nil
    @State private var similarArticlesSeed: DiscoverCardItem? = nil
    @State private var feedbackToastMessage: String? = nil
    @State private var feedbackToastIsError: Bool = false
    @State private var imagePrefetchCoordinator = ImagePrefetchCoordinator()
    @State private var isDiscoverVisible: Bool = false

    public init(
        store: ReaderPodAppStore,
        usesSplitDetailSelection: Bool = false,
        forceProGatePreview: Bool = false
    ) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.forceProGatePreview = forceProGatePreview
    }

    private var isDiscoverLocked: Bool {
        forceProGatePreview || !store.hasProAccess
    }

    private var surfaceBackground: Color { ReaderPodPalette.surfaceBackground(for: colorScheme) }
    private var isRegularWidth: Bool { horizontalSizeClass == .regular }

    private func isQualifiedVisualCard(_ card: DiscoverCardItem) -> Bool {
        card.hasValidCoverImageURL && !failedCoverCardIDs.contains(card.id)
    }

    private var visibleLiveSections: [LiveDiscoverSectionModel] { store.visibleLiveDiscoverSections }

    private var allVisibleCards: [DiscoverCardItem] {
        var seen: Set<String> = []
        return visibleLiveSections
            .flatMap(\.items)
            .filter { isQualifiedVisualCard($0) && seen.insert($0.id).inserted }
    }

    private var visibleTopPicks: [DiscoverCardItem] {
        let raw = visibleLiveSections.first(where: { $0.slug == "top_picks" })?.items ?? allVisibleCards
        return raw.filter { isQualifiedVisualCard($0) && !store.isCardDismissed($0) }
    }

    private var visibleSecondarySections: [LiveDiscoverSectionModel] {
        var excludedIDs = Set(visibleTopPicks.map(\.id))
        return visibleLiveSections.compactMap { section in
            guard section.slug != "top_picks" else { return nil }
            let filtered = section.items.filter {
                isQualifiedVisualCard($0) && !excludedIDs.contains($0.id) && !store.isCardDismissed($0)
            }
            guard !filtered.isEmpty else { return nil }
            for item in filtered { excludedIDs.insert(item.id) }
            let resolvedTitle = section.slug == "because_you_read" ? becauseYouReadTitle : section.title
            return LiveDiscoverSectionModel(
                slug: section.slug,
                title: resolvedTitle,
                subtitle: section.subtitle,
                isPersonalized: section.isPersonalized,
                items: filtered
            )
        }
    }

    private var becauseYouReadTitle: String {
        guard store.personalizationEnabled else {
            return String(localized: "Timeless Classics")
        }
        let readableItems = store.items.filter {
            !$0.isTranscriptItem && !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let readItem = readableItems.first(where: { $0.progressRatio > 0.1 }) {
            return String(localized: "Because you read \(readItem.title)")
        }
        if let savedItem = readableItems.first {
            return String(localized: "Because you saved \(savedItem.title)")
        }
        return String(localized: "Inspired by Your Queue")
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.xxxl) {
                    if store.isLoadingDiscover && allVisibleCards.isEmpty {
                        discoverLoadingSkeleton
                    } else if let errorMessage = store.discoverErrorMessage, allVisibleCards.isEmpty {
                        let presentation = store.discoverErrorCategory?.presentation(context: .discover)
                        ContentUnavailableView {
                            Label(
                                presentation?.title ?? String(localized: "Unable to Load Discover"),
                                systemImage: presentation?.systemImage ?? "exclamationmark.icloud"
                            )
                        } description: {
                            Text(errorMessage)
                        } actions: {
                            primaryCapsuleButton("Try Again") {
                                Task { await store.fetchDiscoverFromCloud(forceRefresh: true) }
                            }
                        }
                        .padding(.top, 48)
                    } else if allVisibleCards.isEmpty {
                        let hasHiddenPicks = !store.dismissedDiscoverTargets.isEmpty
                        ContentUnavailableView {
                            Label(
                                hasHiddenPicks
                                    ? String(localized: "You've Seen Today's Picks")
                                    : String(localized: "Nothing New Right Now"),
                                systemImage: "safari"
                            )
                        } description: {
                            Text(
                                hasHiddenPicks
                                    ? String(localized: "You've hidden all of today's recommendations.")
                                    : String(localized: "Check back soon for fresh picks.")
                            )
                        } actions: {
                            if hasHiddenPicks {
                                primaryCapsuleButton(isRestoringHiddenPicks ? "Restoring…" : "Restore Hidden Picks") {
                                    Task { await restoreHiddenPicks() }
                                }
                                .disabled(isRestoringHiddenPicks)
                            } else {
                                primaryCapsuleButton("Try Again") {
                                    Task { await store.fetchDiscoverFromCloud(forceRefresh: true) }
                                }
                            }
                        }
                        .padding(.top, 48)
                    } else {
                        // 1. Top Stories (Lead wide feature + adaptive 2-up / wide mix)
                        if !visibleTopPicks.isEmpty {
                            adaptiveSectionView(
                                title: String(localized: "Top Stories"),
                                sectionSlug: "top_picks",
                                cards: visibleTopPicks
                            )
                        }

                        // 2. Live Recommendation Sections (For You, Deep Reads, 5-Min Reads, Rising, Topics)
                        ForEach(visibleSecondarySections) { section in
                            adaptiveSectionView(
                                title: section.title,
                                sectionSlug: section.slug,
                                cards: section.items
                            )
                        }

                        // 3. Daily Cap Footer (Figma 03A)
                        dailyCapFooterView
                    }
                }
                .padding(.top, DesignTokens.Spacing.sm)
                .padding(.bottom, 112)
            }
            .task {
                if !isDiscoverLocked {
                    await store.refreshDiscoverIfStale()
                }
                imagePrefetchCoordinator.scheduleDiscoverLookahead(cards: allVisibleCards, lookaheadCount: 12)
            }
            .onAppear {
                isDiscoverVisible = true
                triggerStaleRefreshIfNeeded()
            }
            .onChange(of: allVisibleCards.count) { _, _ in
                imagePrefetchCoordinator.scheduleDiscoverLookahead(cards: allVisibleCards, lookaheadCount: 12)
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active && isDiscoverVisible {
                    triggerStaleRefreshIfNeeded()
                }
            }
            .onChange(of: store.selectedPrimaryTab) { _, newTab in
                if newTab == .discover {
                    triggerStaleRefreshIfNeeded()
                }
            }
            .onChange(of: store.selectedSidebarDestination) { _, newDestination in
                if newDestination == .primary(.discover) {
                    triggerStaleRefreshIfNeeded()
                }
            }
            .onChange(of: store.discoverTabReselectionRevision) { _, _ in
                if store.selectedPrimaryTab == .discover {
                    triggerStaleRefreshIfNeeded()
                }
            }
            .onChange(of: store.isOfflineMode) { wasOffline, isNowOffline in
                if wasOffline && !isNowOffline && isDiscoverVisible {
                    triggerStaleRefreshIfNeeded()
                }
            }
            .onDisappear {
                isDiscoverVisible = false
                imagePrefetchCoordinator.reset()
            }
            .refreshable {
                failedCoverCardIDs.removeAll()
                await store.fetchDiscoverFromCloud(forceRefresh: true)
                guard !Task.isCancelled else { return }
                if let errorMessage = store.discoverErrorMessage,
                   !errorMessage.isEmpty,
                   store.discoverErrorCategory?.shouldPresentToUser != false {
                    showFeedbackToast(errorMessage, isError: true)
                }
            }
            .readerPodSoftScrollEdges()

            let toastBottomClearance: CGFloat = store.audioPlayer.hasActiveSession ? 84 : 16
            if let message = feedbackToastMessage {
                let errorSymbol = store.discoverErrorCategory?.systemImage
                let resolvedErrorSymbol = (errorSymbol?.isEmpty == false ? errorSymbol! : "exclamationmark.triangle.fill")
                DiscoverDarkToastBar(
                    systemImage: feedbackToastIsError ? resolvedErrorSymbol : "checkmark.circle.fill",
                    message: message
                )
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.bottom, toastBottomClearance)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let dismissed = store.lastDismissedTarget {
                UndoToastBar(
                    message: dismissedToastMessage(for: dismissed),
                    onUndo: { store.undoLastNotInterested() },
                    onDismiss: { store.dismissNotInterestedToast() }
                )
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.bottom, toastBottomClearance)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .proFeatureGate(
            isLocked: isDiscoverLocked,
            title: String(localized: "Discover requires Plus or Pro"),
            subtitle: String(localized: "A daily feed of curated picks,\npersonalized recommendations, and more."),
            onUpgrade: { store.isPresentingProPaywall = true },
            onGoToQueue: {
                store.selectedPrimaryTab = .queue
                store.selectedSidebarDestination = .primary(.queue)
            }
        )
        .navigationTitle("Discover")
        .toolbarTitleDisplayMode(.inlineLarge)
        .navigationDestination(item: $pushedArticle) { article in
            ArticleReaderView(item: article, store: store)
                .toolbarVisibility(.hidden, for: .tabBar)
        }
        .sheet(item: $similarArticlesSeed) { seed in
            SimilarArticlesSheet(
                seedTitle: seed.title,
                seedURL: seed.canonicalURL,
                candidates: store.localSimilarDiscoverCards(for: seed),
                store: store,
                onOpen: { card in
                    similarArticlesSeed = nil
                    openCard(card, section: "related")
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    store.isPresentingProfileSheet = true
                } label: {
                    Label("Profile", systemImage: "person")
                }
                .accessibilityLabel("Profile and settings")
            }
        }
    }

    // MARK: - Loading Skeleton (Layout-Matched Redacted Placeholders)

    private var discoverLoadingSkeleton: some View {
        adaptiveSectionView(
            title: String(localized: "Top Stories"), sectionSlug: "top_picks",
            cards: Array(Self.loadingCards.prefix(isRegularWidth ? 4 : 3)), isLoading: true
        )
        .redacted(reason: .placeholder)
        .disabled(true)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading Discover")
        .accessibilityIdentifier("discover.loading")
    }

    private static let loadingCards = (0..<4).map { index in
        DiscoverCardItem(
            id: "placeholder-\(index)", articleID: "", canonicalURL: "",
            sourceName: "Publication", sourceDomain: "", authors: [],
            title: "Article title goes here", summary: "Article description will appear here.",
            detectedLanguage: "en", translatedTitle: nil, translatedSummary: nil,
            readingTimeMinutes: 0, coverImageURL: nil, editorialTone: .slate,
            topics: [], reasonKind: .editorialPick, reasonLabel: "",
            publishedAt: .distantPast, blocks: []
        )
    }

    // MARK: - Adaptive editorial section with wide cards and two- or three-column grids

    private func adaptiveSectionView(
        title: String,
        sectionSlug: String,
        cards: [DiscoverCardItem],
        isLoading: Bool = false
    ) -> some View {
        let rows = DiscoverAdaptiveLayoutPlanner.planRows(
            cards: cards,
            sectionSlug: sectionSlug,
            isRegularWidth: isRegularWidth
        )
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            Text(title)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)

            // Rows are already bounded to the section's visible card budget. A second lazy layout
            // inside the feed's outer LazyVStack can continuously invalidate placements while scrolling.
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxl) {
                ForEach(rows) { row in
                    switch row {
                    case .wideFeature(let card, let aspectRatio, let isLeadHero):
                        cardView(
                            for: card,
                            style: .wideFeature(aspectRatio: aspectRatio, isLeadHero: isLeadHero),
                            sectionSlug: sectionSlug, isLoading: isLoading
                        )

                    case .editorialPair(let left, let right, let tileAspectRatio):
                        HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                            cardView(
                                for: left,
                                style: .gridTile(aspectRatio: tileAspectRatio),
                                sectionSlug: sectionSlug, isLoading: isLoading
                            )
                            cardView(
                                for: right,
                                style: .gridTile(aspectRatio: tileAspectRatio),
                                sectionSlug: sectionSlug, isLoading: isLoading
                            )
                        }

                    case .editorialTrio(let first, let second, let third, let tileAspectRatio):
                        HStack(alignment: .top, spacing: DesignTokens.Spacing.lg) {
                            cardView(
                                for: first,
                                style: .gridTile(aspectRatio: tileAspectRatio),
                                sectionSlug: sectionSlug, isLoading: isLoading
                            )
                            cardView(
                                for: second,
                                style: .gridTile(aspectRatio: tileAspectRatio),
                                sectionSlug: sectionSlug, isLoading: isLoading
                            )
                            cardView(
                                for: third,
                                style: .gridTile(aspectRatio: tileAspectRatio),
                                sectionSlug: sectionSlug, isLoading: isLoading
                            )
                        }
                    }
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
    }

    private func cardView(
        for card: DiscoverCardItem,
        style: DiscoverEditorialCardView.PresentationStyle,
        sectionSlug: String,
        isLoading: Bool
    ) -> some View {
        DiscoverEditorialCardView(
            card: card,
            style: style,
            sectionSlug: sectionSlug,
            isSaved: !isLoading && store.isDiscoverCardSaved(card),
            onOpen: { openCard(card, section: sectionSlug) },
            onSave: {
                let saved = store.toggleDiscoverCardInQueue(card, section: sectionSlug, suppressBanner: true)
                showFeedbackToast(saved ? String(localized: "Saved to Queue") : String(localized: "Removed from Queue"))
            },
            onLike: { recordPositiveFeedback(for: card, section: sectionSlug) },
            onShowSimilar: { similarArticlesSeed = card },
            onNotInterested: { target in
                feedbackToastMessage = nil
                withAnimation(.snappy) {
                    store.markNotInterested(target, card: card, section: sectionSlug)
                }
            },
            onCoverFailed: {
                failedCoverCardIDs.insert(card.id)
            },
            isLoading: isLoading
        )
        .onAppear {
            guard !isLoading else { return }
            imagePrefetchCoordinator.scheduleDiscoverLookahead(cards: allVisibleCards, currentCardID: card.id)
        }
    }

    // MARK: - Daily Cap Footer (Figma 03A)

    private var dailyCapFooterView: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.seal")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.bottom, 2)
                .accessibilityHidden(true)

            Text("Everything in moderation!")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            Text("A new selection will be ready tomorrow.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.xxl)
        .padding(.horizontal, DesignTokens.Spacing.xl)
        .background(
            DesignTokens.Colors.groupedSurface.opacity(0.65),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        )
        .padding(.horizontal, DesignTokens.Spacing.lg)
    }

    // MARK: - Helpers & Actions

    private static func feedbackPreferenceKey(for cardID: String) -> String { "readerpod.discover.feedback.\(cardID)" }

    private func dismissedToastMessage(for target: NotInterestedTarget) -> String {
        switch target {
        case .article: return String(localized: "Hid article")
        case .author(let name): return String(localized: "Muted \(name)")
        case .source(let domain): return String(localized: "Muted \(domain)")
        case .topic(let topic): return String(localized: "Muted #\(topic)")
        }
    }

    private func triggerStaleRefreshIfNeeded() {
        guard !isDiscoverLocked else { return }
        Task {
            await store.refreshDiscoverIfStale()
        }
    }

    private func recordPositiveFeedback(for card: DiscoverCardItem, section: String) {
        UserDefaults.standard.set("like", forKey: Self.feedbackPreferenceKey(for: card.id))
        store.recordDiscoverSignal(.thumbsUp, card: card, section: section)
        showFeedbackToast(String(localized: "We'll show more like this"))
    }

    private func showFeedbackToast(_ message: String, isError: Bool = false) {
        withAnimation(.snappy) {
            feedbackToastIsError = isError
            feedbackToastMessage = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            if feedbackToastMessage == message {
                withAnimation(.snappy) {
                    feedbackToastMessage = nil
                    feedbackToastIsError = false
                }
            }
        }
    }

    private func restoreHiddenPicks() async {
        guard !isRestoringHiddenPicks else { return }
        isRestoringHiddenPicks = true
        defer { isRestoringHiddenPicks = false }

        failedCoverCardIDs.removeAll()
        store.resetPersonalization()
        store.bannerMessage = nil

        let resetSucceeded = await store.resetDiscoverHiddenPreferences()
        await store.fetchDiscoverFromCloud(forceRefresh: true)

        if let errorMessage = store.discoverErrorMessage, !errorMessage.isEmpty {
            showFeedbackToast(errorMessage, isError: true)
        } else if resetSucceeded {
            showFeedbackToast(String(localized: "Restored hidden picks"))
        } else {
            showFeedbackToast(String(localized: "Restored hidden picks locally"))
        }
    }

    private func primaryCapsuleButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(uiColor: .systemBackground))
                .padding(.horizontal, 22)
                .frame(minHeight: 44)
                .background(Color.primary, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func openCard(_ card: DiscoverCardItem, section: String? = nil) {
        let item = store.openDiscoverCardPreview(card, section: section)
        if usesSplitDetailSelection, store.item(for: item.id) != nil { store.selectedArticleID = item.id } else { pushedArticle = item }
    }
}

// MARK: - Similar articles in a horizontal row

public struct SimilarArticlesSheet: View {
    public let seedTitle: String
    public let seedURL: String?
    public let candidates: [DiscoverCardItem]
    @Bindable var store: ReaderPodAppStore
    public let onOpen: (DiscoverCardItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var liveCandidates: [DiscoverCardItem]?

    private var activeCandidates: [DiscoverCardItem] {
        (liveCandidates ?? candidates).filter { $0.hasValidCoverImageURL && !store.isCardDismissed($0) }
    }

    private func displayedSummary(for card: DiscoverCardItem) -> String {
        DiscoverView.nonDuplicatedSummary(card.summary, title: card.title)
    }

    public init(seedTitle: String, seedURL: String? = nil, candidates: [DiscoverCardItem], store: ReaderPodAppStore, onOpen: @escaping (DiscoverCardItem) -> Void) {
        self.seedTitle = seedTitle
        self.seedURL = seedURL
        self.candidates = candidates
        self.store = store
        self.onOpen = onOpen
    }

    public var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text(seedTitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 18)

                if activeCandidates.isEmpty {
                    ContentUnavailableView(
                        "No Similar Articles Yet",
                        systemImage: "square.stack",
                        description: Text("There are no other matching articles in your Discover feed right now.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(activeCandidates) { card in
                                SimilarArticleTileButton(
                                    card: card,
                                    title: card.title,
                                    summary: displayedSummary(for: card),
                                    isSaved: store.isDiscoverCardSaved(card),
                                    onOpen: { onOpen(card) },
                                    onToggleSave: {
                                        _ = store.toggleDiscoverCardInQueue(card, section: "related", suppressBanner: true)
                                    },
                                    onDismiss: {
                                        withAnimation(.snappy) {
                                            store.markNotInterested(.article(card.id), card: card, section: "related")
                                        }
                                    }
                                )
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .contentMargins(.horizontal, 18, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned)
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("More Like This")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .task(id: seedURL ?? seedTitle) {
                let related = await store.fetchRelatedDiscoverCards(url: seedURL, title: seedTitle)
                if !related.isEmpty { liveCandidates = related }
            }
        }
    }
}

private struct SimilarArticleTileButton: View {
    let card: DiscoverCardItem
    let title: String
    let summary: String
    let isSaved: Bool
    let onOpen: () -> Void
    let onToggleSave: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var tileAspectRatio: CGFloat {
        card.isWideBannerArtwork ? 1.8 : 1.35
    }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                FixedAspectImage(
                    url: card.coverImageURL.flatMap(URL.init(string:)),
                    refererURL: ImageRefererPolicy.originReferer(forArticleURLString: card.canonicalURL),
                    aspectRatio: tileAspectRatio,
                    cornerRadius: DesignTokens.Radius.md,
                    contentMode: .fill,
                    placeholder: {
                        DiscoverImageSkeletonView()
                    },
                    failure: {
                        DesignTokens.Colors.groupedSurface
                    }
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.hairlineBorder(for: colorScheme), lineWidth: DesignTokens.Border.hairline)
                )

                Text(title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if !summary.isEmpty {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                HStack(spacing: 6) {
                    let resolvedTileAvatarURL = card.authorAvatarURL.flatMap(URL.init(string:))
                        ?? AuthorAvatarCache.url(
                            authorID: card.primaryAuthorID,
                            itemID: card.articleID,
                            authorName: card.primaryAuthor,
                            domain: card.sourceDomain
                        )
                    let isPublisherBrandByline = AuthorIdentityMatcher.authorMatchesSiteDomain(
                        authorName: card.primaryAuthor,
                        domain: card.sourceDomain
                    ) && resolvedTileAvatarURL == nil
                    if isPublisherBrandByline {
                        SourceFaviconView(
                            domain: card.sourceDomain,
                            fallbackTitle: card.primaryAuthor,
                            artworkURL: nil,
                            size: 16,
                            cornerRadius: 4,
                            isCircular: false,
                            preferSiteIconOnly: true
                        )
                    } else {
                        AuthorPortraitAvatarView(
                            authorName: card.primaryAuthor,
                            domain: card.sourceDomain,
                            avatarURL: resolvedTileAvatarURL,
                            authorID: card.primaryAuthorID,
                            size: 16,
                            cornerRadius: 8,
                            isCircular: true
                        )
                    }
                    Text(card.readingTimeMinutes > 0
                        ? String(localized: "\(card.primaryAuthor) · \(card.readingTimeMinutes) min")
                        : card.primaryAuthor)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: 240, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(action: onToggleSave) {
                Label(
                    isSaved ? "Remove from Queue" : "Save to Queue",
                    systemImage: isSaved ? "bookmark.slash" : "bookmark"
                )
            }
            Button(role: .destructive, action: onDismiss) {
                Label("Hide This Article", systemImage: "hand.thumbsdown")
            }
        }
    }
}

// MARK: - Shared Dark Bottom Toast (Figma 03B / 03C)

public struct DiscoverDarkToastBar: View {
    public let systemImage: String?
    public let message: String
    public let undoTitle: String?
    public let onUndo: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(systemImage: String? = "checkmark.circle.fill", message: String, undoTitle: String? = nil, onUndo: (() -> Void)? = nil) {
        self.systemImage = systemImage; self.message = message; self.undoTitle = undoTitle; self.onUndo = onUndo
    }

    public var body: some View {
        let accessibilitySize = dynamicTypeSize.isAccessibilitySize
        let layout = accessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            HStack(alignment: accessibilitySize ? .firstTextBaseline : .center, spacing: 10) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                }

                Text(message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(accessibilitySize ? nil : 1)
                    .fixedSize(horizontal: false, vertical: accessibilitySize)
                    .layoutPriority(accessibilitySize ? 1 : 0)

                Spacer(minLength: accessibilitySize ? 0 : 8)
            }

            if let undoTitle, let onUndo {
                Button(action: onUndo) {
                    Text(undoTitle)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(DesignTokens.Colors.toastAction)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, accessibilitySize ? 0 : -10)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(DesignTokens.Colors.toastSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.24), radius: 12, y: 4)
    }
}

#Preview { NavigationStack { DiscoverView(store: ReaderPodAppStore.previewStore()) } }
