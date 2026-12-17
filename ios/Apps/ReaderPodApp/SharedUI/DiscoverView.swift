import ReaderPodCore
import SwiftUI

/// Matter-inspired, aspect-ratio-adaptive Discover feed:
/// - Clean top-right Profile button
/// - Strict visual quality gate (only displays articles with valid high-res artwork)
/// - Dynamic layout per section: wide panoramic covers (e.g. X Articles 2.5:1) get full-width wide cards,
///   while square & standard covers flow in crisp 2-column (iPhone) / 3-column (iPad) editorial grids
/// - Unobstructed artwork above typography (zero muddy gradient text overlays)
/// - Daily Cap footer ("Everything in moderation!")
public struct DiscoverView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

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

    @State private var revealedOriginalCardIDs: Set<String> = []
    @State private var failedCoverCardIDs: Set<String> = []
    @State private var pushedArticle: LibraryItemViewModel? = nil
    @State private var similarArticlesSeed: DiscoverCardItem? = nil
    @State private var feedbackToastMessage: String? = nil
    @State private var feedbackToastLease: LiveServicesManager.ProductReadLease?
    @State private var feedbackToastIsError: Bool = false
    @State private var rotationLease: LiveServicesManager.ProductReadLease?
    @State private var previousLeads: [String] = []

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var surfaceBackground: Color { ReaderPodPalette.surfaceBackground(for: colorScheme) }
    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var shouldShowTranslatedCards: Bool {
        store.languagePreferences.translateDiscoverCards && store.languagePreferences.preferredReadLanguage != .en
    }

    private func isQualifiedVisualCard(_ card: DiscoverCardItem) -> Bool {
        card.hasValidCoverImageURL && !failedCoverCardIDs.contains(card.id)
    }

    private var visibleLiveSections: [LiveDiscoverSectionModel] {
        guard store.hasCurrentDiscoverFeedLease else { return [] }
        return store.visibleLiveDiscoverSections
    }

    private var allVisibleCards: [DiscoverCardItem] {
        var seen: Set<String> = []
        return visibleLiveSections
            .flatMap(\.items)
            .filter { isQualifiedVisualCard($0) && seen.insert($0.id).inserted }
    }

    static func worthReadingCards(in sections: [LiveDiscoverSectionModel]) -> [DiscoverCardItem] {
        sections.first(where: { $0.slug == "top_picks" })?.items ?? []
    }

    private var visibleTopPicks: [DiscoverCardItem] {
        let raw = Self.worthReadingCards(in: visibleLiveSections)
        let eligible = raw.filter { isQualifiedVisualCard($0) && !store.isCardDismissed($0) }
        guard rotationLease == store.currentDiscoverLease, let last = previousLeads.last else { return eligible }
        guard let index = eligible.firstIndex(where: { !previousLeads.contains($0.id) })
                ?? eligible.firstIndex(where: { $0.id != last }), index > 0 else { return eligible }
        var reordered = eligible
        let lead = reordered.remove(at: index)
        reordered.insert(lead, at: 0)
        return reordered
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
            return "Timeless Classics"
        }
        let readableItems = store.items.filter {
            !$0.isTranscriptItem && !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let readItem = readableItems.first(where: { $0.progressRatio > 0.1 }) {
            return "Because you read \(readItem.title)"
        }
        if let savedItem = readableItems.first {
            return "Because you saved \(savedItem.title)"
        }
        return "Inspired by Your Queue"
    }

    public var body: some View {
        let lease = store.currentDiscoverLease
        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.xxxl) {
                    CurrentDiscoverPresentation(lease: lease, load: {
                        await store.fetchDiscoverFromCloud(forceRefresh: false)
                    }, waiting: {
                        discoverLoadingSkeleton
                    }) {
                        if store.hasCurrentDiscoverFeedLease && store.isLoadingDiscover && allVisibleCards.isEmpty {
                            discoverLoadingSkeleton
                        } else if store.hasCurrentDiscoverFeedLease,
                                  let errorMessage = store.discoverErrorMessage, allVisibleCards.isEmpty {
                            ContentUnavailableView {
                                Label("Unable to Load Discover", systemImage: "wifi.exclamationmark")
                            } description: {
                                Text(errorMessage)
                                    .onAppear { store.discoverRenderedLoadError?(errorMessage) }
                            } actions: {
                                primaryCapsuleButton("Try Again") {
                                    Task { await store.fetchDiscoverFromCloud() }
                                }
                            }
                            .padding(.top, 48)
                        } else if allVisibleCards.isEmpty {
                            ContentUnavailableView {
                                Label(
                                    store.discoverCatalog.isEmpty ? "Nothing New Right Now" : "You've Seen Today's Picks",
                                    systemImage: "safari"
                                )
                            } description: {
                                Text(
                                    store.discoverCatalog.isEmpty
                                        ? "Check back soon for fresh picks."
                                        : "You've hidden all of today's recommendations."
                                )
                            } actions: {
                                if store.discoverCatalog.isEmpty {
                                    primaryCapsuleButton("Try Again") {
                                        Task { await store.fetchDiscoverFromCloud() }
                                    }
                                } else {
                                    primaryCapsuleButton("Restore Hidden Picks") {
                                        store.resetPersonalization()
                                    }
                                }
                            }
                            .padding(.top, 48)
                        } else {
                            // 1. Worth Reading (Lead wide feature + adaptive 2-up / wide mix)
                            if !visibleTopPicks.isEmpty {
                                adaptiveSectionView(
                                    title: "Worth Reading",
                                    sectionSlug: "top_picks",
                                    cards: visibleTopPicks
                                )
                                #if DEBUG
                                .onChange(of: visibleTopPicks.first?.title, initial: true) { _, title in
                                    if let title { store.discoverRenderedLead?(title) }
                                }
                                #endif
                            }

                            // 2. Live Recommendation Sections (For You, Deep Reads, Quick Reads, Trending, Topics)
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
                }
                .padding(.top, DesignTokens.Spacing.sm)
                .padding(.bottom, 112)
                #if DEBUG
                .background {
                    if let receive = store.discoverRefreshActionObserved {
                        DiscoverRefreshActionWitness(receive: receive)
                    }
                }
                #endif
            }
            .refreshable {
                guard let lease, lease == store.currentDiscoverLease else { return }
                let previousLead = visibleTopPicks.first?.id
                await store.fetchDiscoverFromCloud(forceRefresh: true) {
                    if rotationLease != lease {
                        rotationLease = lease
                        previousLeads = []
                    }
                    if let previousLead {
                        previousLeads = Array((previousLeads + [previousLead]).suffix(2))
                    }
                    failedCoverCardIDs.removeAll()
                }
                guard !Task.isCancelled, lease == store.currentDiscoverLease else { return }
                if store.hasCurrentDiscoverFeedLease, let errorMessage = store.discoverErrorMessage, !errorMessage.isEmpty {
                    showFeedbackToast(errorMessage, isError: true)
                }
            }
            .readerPodSoftScrollEdges()

            let toastBottomClearance: CGFloat = store.audioPlayer.hasActiveSession ? 84 : 16
            if let message = feedbackToastMessage, feedbackToastLease == lease {
                DiscoverDarkToastBar(
                    systemImage: feedbackToastIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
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
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxl) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                Text("Worth Reading")
                    .font(.title2.weight(.bold))
                RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                    .aspectRatio(1.85, contentMode: .fit)
                HStack(spacing: DesignTokens.Spacing.md) {
                    ForEach(0..<2, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                                .fill(Color.primary.opacity(0.08))
                                .aspectRatio(1.0, contentMode: .fit)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(0.08))
                                .frame(height: 16)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                                .frame(width: 96, height: 12)
                        }
                    }
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
        }
        .redacted(reason: .placeholder)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading Discover")
    }

    // MARK: - Adaptive Editorial Section (Dynamic Wide + Matter 2-Up / 3-Up Grid)

    private func adaptiveSectionView(
        title: String,
        sectionSlug: String,
        cards: [DiscoverCardItem]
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
                            sectionSlug: sectionSlug
                        )

                    case .editorialPair(let left, let right, let tileAspectRatio):
                        HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                            cardView(
                                for: left,
                                style: .gridTile(aspectRatio: tileAspectRatio),
                                sectionSlug: sectionSlug
                            )
                            cardView(
                                for: right,
                                style: .gridTile(aspectRatio: tileAspectRatio),
                                sectionSlug: sectionSlug
                            )
                        }

                    case .editorialTrio(let first, let second, let third, let tileAspectRatio):
                        HStack(alignment: .top, spacing: DesignTokens.Spacing.lg) {
                            cardView(
                                for: first,
                                style: .gridTile(aspectRatio: tileAspectRatio),
                                sectionSlug: sectionSlug
                            )
                            cardView(
                                for: second,
                                style: .gridTile(aspectRatio: tileAspectRatio),
                                sectionSlug: sectionSlug
                            )
                            cardView(
                                for: third,
                                style: .gridTile(aspectRatio: tileAspectRatio),
                                sectionSlug: sectionSlug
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
        sectionSlug: String
    ) -> some View {
        DiscoverEditorialCardView(
            card: card,
            style: style,
            sectionSlug: sectionSlug,
            isSaved: store.isDiscoverCardSaved(card),
            showTranslation: shouldShowTranslatedCards && !revealedOriginalCardIDs.contains(card.id),
            canToggleTranslation: shouldShowTranslatedCards,
            targetLanguage: store.languagePreferences.preferredReadLanguage,
            onOpen: { openCard(card, section: sectionSlug) },
            onSave: {
                let saved = store.toggleDiscoverCardInQueue(card, section: sectionSlug, suppressBanner: true)
                showFeedbackToast(saved ? "Saved to Queue" : "Removed from Queue")
            },
            onToggleOriginal: { toggleOriginalReveal(for: card.id) },
            onLike: { recordPositiveFeedback(for: card, section: sectionSlug) },
            onShowSimilar: { similarArticlesSeed = card },
            onNotInterested: { target in
                feedbackToastMessage = nil
                withAnimation(.snappy) {
                    store.markNotInterested(target, itemURL: card.canonicalURL, section: sectionSlug)
                }
            },
            onCoverFailed: {
                failedCoverCardIDs.insert(card.id)
            }
        )
        .onAppear { store.discoverRenderedCard?(card.title) }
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
        case .article: return "Hid article"
        case .author(let name): return "Muted \(name)"
        case .source(let domain): return "Muted \(domain)"
        case .topic(let topic): return "Muted #\(topic)"
        }
    }

    private func recordPositiveFeedback(for card: DiscoverCardItem, section: String) {
        UserDefaults.standard.set("like", forKey: Self.feedbackPreferenceKey(for: card.id))
        store.sendDiscoverSignal(itemURL: card.canonicalURL, signal: "thumbs_up", section: section)
        showFeedbackToast("We'll show more like this")
    }

    private func showFeedbackToast(_ message: String, isError: Bool = false) {
        let lease = LiveServicesManager.productReadLease
        withAnimation(.snappy) {
            feedbackToastLease = lease
            feedbackToastIsError = isError
            feedbackToastMessage = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            if feedbackToastMessage == message, feedbackToastLease == lease {
                withAnimation(.snappy) {
                    feedbackToastMessage = nil
                    feedbackToastIsError = false
                }
            }
        }
    }

    private func toggleOriginalReveal(for cardID: String) {
        if revealedOriginalCardIDs.remove(cardID) == nil { revealedOriginalCardIDs.insert(cardID) }
    }

    private func primaryCapsuleButton(_ title: String, action: @escaping () -> Void) -> some View {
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
        store.sendDiscoverSignal(itemURL: card.canonicalURL, signal: "open", section: section)
        let item = store.makePreviewItem(from: card)
        if usesSplitDetailSelection, store.item(for: item.id) != nil { store.selectedArticleID = item.id } else { pushedArticle = item }
    }
}

// MARK: - Similar Articles Sheet (Matter-Style Unobstructed Horizontal Tiles)

public struct SimilarArticlesSheet: View {
    public let seedTitle: String
    public let seedURL: String?
    public let candidates: [DiscoverCardItem]
    @Bindable var store: ReaderPodAppStore
    public let onOpen: (DiscoverCardItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var liveCandidates: [DiscoverCardItem]?

    private var activeCandidates: [DiscoverCardItem] {
        (liveCandidates ?? candidates).filter(\.hasValidCoverImageURL)
    }

    private var shouldTranslate: Bool {
        store.languagePreferences.translateDiscoverCards
            && store.languagePreferences.preferredReadLanguage != .en
    }

    private func displayedTitle(for card: DiscoverCardItem) -> String {
        let targetLanguage = store.languagePreferences.preferredReadLanguage
        let hasTranslation = card.detectedLanguage != targetLanguage.rawValue
            && (card.translatedTitle != nil || targetLanguage != .en)
        guard shouldTranslate && hasTranslation else { return card.title }
        if targetLanguage == .zhHans, let zh = card.translatedTitle {
            return zh
        }
        return ArticleTranslationHelper.translatedTitle(card.title, targetLanguage: targetLanguage)
    }

    private func displayedSummary(for card: DiscoverCardItem) -> String {
        let targetLanguage = store.languagePreferences.preferredReadLanguage
        let hasTranslation = card.detectedLanguage != targetLanguage.rawValue
            && (card.translatedTitle != nil || targetLanguage != .en)
        let raw: String
        if shouldTranslate && hasTranslation, targetLanguage == .zhHans, let zh = card.translatedSummary {
            raw = zh
        } else {
            raw = card.summary
        }
        return DiscoverView.nonDuplicatedSummary(raw, title: displayedTitle(for: card))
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
                                    title: displayedTitle(for: card),
                                    summary: displayedSummary(for: card),
                                    onOpen: { onOpen(card) }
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
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var tileAspectRatio: CGFloat {
        card.isWideBannerArtwork ? 1.8 : 1.35
    }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                FixedAspectImage(
                    url: card.coverImageURL.flatMap(URL.init(string:)),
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
                    Text("\(card.primaryAuthor) · \(max(1, card.readingTimeMinutes)) min")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: 240, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Shared Dark Bottom Toast (Figma 03B / 03C)

public struct DiscoverDarkToastBar: View {
    public let systemImage: String?
    public let message: String
    public let undoTitle: String?
    public let onUndo: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    public init(systemImage: String? = "checkmark.circle.fill", message: String, undoTitle: String? = nil, onUndo: (() -> Void)? = nil) {
        self.systemImage = systemImage; self.message = message; self.undoTitle = undoTitle; self.onUndo = onUndo
    }

    public var body: some View {
        HStack(spacing: 10) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            }

            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(1)

            Spacer(minLength: 8)

            if let undoTitle, let onUndo {
                Button(action: onUndo) {
                    Text(undoTitle)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(DesignTokens.Colors.toastAction)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -10)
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

@MainActor
struct CurrentDiscoverPresentation<Waiting: View, Content: View>: View {
    let lease: LiveServicesManager.ProductReadLease?
    let load: () async -> Void
    @ViewBuilder let waiting: () -> Waiting
    @ViewBuilder let content: () -> Content
    @State private var settled = false
    @State private var settledLease: LiveServicesManager.ProductReadLease?

    init(
        lease: LiveServicesManager.ProductReadLease?,
        load: @escaping () async -> Void,
        @ViewBuilder waiting: @escaping () -> Waiting,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.lease = lease
        self.load = load
        self.waiting = waiting
        self.content = content
    }

    var body: some View {
        Group {
            if settled && settledLease == lease { content() } else { waiting() }
        }
        .task(id: lease) {
            settled = false
            await load()
            guard !Task.isCancelled else { return }
            settledLease = lease
            settled = true
        }
        .onDisappear { settled = false }
    }
}

#if DEBUG
@MainActor
private struct DiscoverRefreshActionWitness: View {
    @Environment(\.refresh) private var refresh
    let receive: (@escaping @MainActor () async -> Void) -> Void

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear {
                if let refresh { receive { await refresh() } }
            }
    }
}
#endif
