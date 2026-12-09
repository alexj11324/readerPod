import ReaderPodCore
import SwiftUI

/// Matter-style Editorial Discover feed:
/// - Clean top-right Profile button
/// - Top Picks horizontal portrait cards (~252×328, responsive 64% width) with real editorial cover art + category kickers
/// - Dynamic live recommendation carousels (For You, Deep Reads, 5-Min Reads, Rising, Topics)
/// - Daily Cap footer ("Everything in moderation!")
public struct DiscoverView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    fileprivate static func nonDuplicatedSummary(_ summary: String, title: String) -> String {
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
    @State private var pushedArticle: LibraryItemViewModel? = nil
    @State private var similarArticlesSeed: DiscoverCardItem? = nil
    @State private var feedbackToastMessage: String? = nil
    @State private var feedbackToastIsError: Bool = false

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var surfaceBackground: Color { ReaderPodPalette.surfaceBackground(for: colorScheme) }
    private var shouldShowTranslatedCards: Bool {
        store.languagePreferences.translateDiscoverCards && store.languagePreferences.preferredReadLanguage != .en
    }
    private var visibleLiveSections: [LiveDiscoverSectionModel] { store.visibleLiveDiscoverSections }
    private var allVisibleCards: [DiscoverCardItem] {
        var seen: Set<String> = []
        return visibleLiveSections.flatMap(\.items).filter { seen.insert($0.id).inserted }
    }
    private var rawTopPicks: [DiscoverCardItem] {
        visibleLiveSections.first(where: { $0.slug == "top_picks" })?.items ?? allVisibleCards
    }
    private var visibleTopPicks: [DiscoverCardItem] {
        rawTopPicks
    }
    private var visibleSecondarySections: [LiveDiscoverSectionModel] {
        let excludedIDs = Set(visibleTopPicks.map(\.id))
        return visibleLiveSections.compactMap { section in
            guard section.slug != "top_picks" else { return nil }
            let filtered = section.items.filter { !excludedIDs.contains($0.id) && !store.isCardDismissed($0) }
            guard !filtered.isEmpty else { return nil }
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
        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 28) {
                    if store.isLoadingDiscover && allVisibleCards.isEmpty {
                        discoverLoadingSkeleton
                    } else if let errorMessage = store.discoverErrorMessage, allVisibleCards.isEmpty {
                        ContentUnavailableView {
                            Label("Unable to Load Discover", systemImage: "wifi.exclamationmark")
                        } description: {
                            Text(errorMessage)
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
                        // 1. Top Picks Carousel
                        if !visibleTopPicks.isEmpty {
                            carouselSectionView(title: "Top Picks", sectionSlug: "top_picks", cards: visibleTopPicks, kickerForCard: \.reasonLabel)
                        }

                        // 2. Live Recommendation Sections (For You, Deep Reads, 5-Min Reads, Rising, Topics)
                        ForEach(visibleSecondarySections) { section in
                            carouselSectionView(title: section.title, sectionSlug: section.slug, cards: section.items, kickerForCard: \.reasonLabel)
                        }

                        // 3. Daily Cap Footer (Figma 03A)
                        dailyCapFooterView
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 112)
            }
            .task {
                if store.liveDiscoverSections.isEmpty {
                    await store.fetchDiscoverFromCloud(forceRefresh: false)
                }
            }
            .refreshable {
                // Shield pull-to-refresh from SwiftUI's transient scroll-bounce task cancellation.
                let refreshTask = Task {
                    await store.fetchDiscoverFromCloud(forceRefresh: true)
                }
                await refreshTask.value
                if let errorMessage = store.discoverErrorMessage, !errorMessage.isEmpty {
                    showFeedbackToast(errorMessage, isError: true)
                }
            }
            .readerPodSoftScrollEdges()

            let toastBottomClearance: CGFloat = store.audioPlayer.hasActiveSession ? 84 : 16
            if let message = feedbackToastMessage {
                DiscoverDarkToastBar(
                    systemImage: feedbackToastIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    message: message
                )
                .padding(.horizontal, 16)
                .padding(.bottom, toastBottomClearance)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let dismissed = store.lastDismissedTarget {
                UndoToastBar(
                    message: dismissedToastMessage(for: dismissed),
                    onUndo: { store.undoLastNotInterested() },
                    onDismiss: { store.dismissNotInterestedToast() }
                )
                .padding(.horizontal, 16)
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

    private static let genericCarouselEyebrows: Set<String> = ["top editorial pick", "editorial pick", "top pick", "top picks"]

    private func carouselCardWidth(containerWidth: CGFloat) -> CGFloat {
        horizontalSizeClass == .regular ? 280 : min(280, max(240, ((containerWidth + 40) * 0.64).rounded()))
    }

    private var discoverLoadingSkeleton: some View {
        VStack(alignment: .leading, spacing: 28) {
            ForEach(["Top Picks", "For You"], id: \.self) { heading in
                VStack(alignment: .leading, spacing: 12) {
                    Text(heading)
                        .font(.title2.weight(.bold))
                        .padding(.horizontal, 20)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(0..<2, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .fill(Color.primary.opacity(0.08))
                                    .frame(height: 328)
                                    .containerRelativeFrame(.horizontal) { width, _ in carouselCardWidth(containerWidth: width) }
                            }
                        }
                    }
                    .contentMargins(.horizontal, 20, for: .scrollContent)
                    .scrollDisabled(true)
                }
            }
        }
        .redacted(reason: .placeholder)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading Discover")
    }

    // MARK: - Section Carousel (~252×328 Responsive Portrait Cards)

    private func carouselSectionView(
        title: String,
        sectionSlug: String,
        cards: [DiscoverCardItem],
        kickerForCard: @escaping (DiscoverCardItem) -> String
    ) -> some View {
        let uniqueEyebrows = Set(cards.map { kickerForCard($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let hideGenericEyebrow = uniqueEyebrows.count == 1 && Self.genericCarouselEyebrows.contains(uniqueEyebrows.first ?? "")
        return VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(cards) { card in
                        DiscoverEditorialCardView(
                            card: card,
                            eyebrow: hideGenericEyebrow ? nil : kickerForCard(card),
                            isSaved: store.isDiscoverCardSaved(card),
                            showTranslation: shouldShowTranslatedCards && !revealedOriginalCardIDs.contains(card.id),
                            canToggleTranslation: shouldShowTranslatedCards,
                            targetLanguage: store.languagePreferences.preferredReadLanguage,
                            cardHeight: 328,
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
                            }
                        )
                        .containerRelativeFrame(.horizontal) { width, _ in carouselCardWidth(containerWidth: width) }
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
        }
    }

    // MARK: - Daily Cap Footer (Figma 03A)

    private var dailyCapFooterView: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.seal")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.bottom, 2)

            Text("Everything in moderation!")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            Text("A new selection will be ready tomorrow.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 20)
        .background(
            Color(.secondarySystemGroupedBackground).opacity(0.65),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .padding(.horizontal, 20)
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

// MARK: - Full-Bleed Editorial Artwork Card

public struct DiscoverEditorialCardView: View {
    public let card: DiscoverCardItem
    public let eyebrow: String?
    public let isSaved: Bool
    public let showTranslation: Bool
    public let canToggleTranslation: Bool
    public let targetLanguage: SupportedLanguage
    public let cardHeight: CGFloat
    public let onOpen: () -> Void
    public let onSave: () -> Void
    public let onToggleOriginal: () -> Void
    public let onLike: (() -> Void)?
    public let onShowSimilar: () -> Void
    public let onNotInterested: (NotInterestedTarget) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var coverLoadFailed: Bool = false

    public init(
        card: DiscoverCardItem,
        eyebrow: String? = nil,
        isSaved: Bool,
        showTranslation: Bool,
        canToggleTranslation: Bool = true,
        targetLanguage: SupportedLanguage,
        cardHeight: CGFloat = 328,
        onOpen: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onToggleOriginal: @escaping () -> Void,
        onLike: (() -> Void)? = nil,
        onShowSimilar: @escaping () -> Void = {},
        onNotInterested: @escaping (NotInterestedTarget) -> Void
    ) {
        self.card = card
        self.eyebrow = eyebrow
        self.isSaved = isSaved
        self.showTranslation = showTranslation
        self.canToggleTranslation = canToggleTranslation
        self.targetLanguage = targetLanguage
        self.cardHeight = cardHeight
        self.onOpen = onOpen
        self.onSave = onSave
        self.onToggleOriginal = onToggleOriginal
        self.onLike = onLike
        self.onShowSimilar = onShowSimilar
        self.onNotInterested = onNotInterested
    }

    private var hasTranslationAvailable: Bool {
        card.detectedLanguage != targetLanguage.rawValue
            && (card.translatedTitle != nil || targetLanguage != .en)
    }

    private var displayedTitle: String {
        if showTranslation && hasTranslationAvailable {
            if targetLanguage == .zhHans, let zh = card.translatedTitle {
                return zh
            }
            return ArticleTranslationHelper.translatedTitle(card.title, targetLanguage: targetLanguage)
        }
        return card.title
    }

    private var displayedSummary: String {
        let raw: String
        if showTranslation && hasTranslationAvailable, targetLanguage == .zhHans, let zh = card.translatedSummary {
            raw = zh
        } else {
            raw = card.summary
        }
        return DiscoverView.nonDuplicatedSummary(raw, title: displayedTitle)
    }

    private var hasDisplayablePhoto: Bool {
        guard !coverLoadFailed,
              let raw = card.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              URL(string: raw) != nil else {
            return false
        }
        return true
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let eyebrow, !eyebrow.isEmpty {
                Text(eyebrow)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            ZStack(alignment: .topTrailing) {
                Button(action: onOpen) {
                    Group {
                        if hasDisplayablePhoto {
                            photoCardBody
                        } else {
                            typographicCardBody
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: cardHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color.primary.opacity(hasDisplayablePhoto ? 0.06 : 0.09), lineWidth: 0.5)
                    )
                    .shadow(color: Color.black.opacity(hasDisplayablePhoto ? 0.10 : 0.06), radius: 12, x: 0, y: 6)
                    .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
                .buttonStyle(.plain)
                .contextMenu {
                    cardMenuItems
                }

                HStack(spacing: 6) {
                    Spacer(minLength: 0)

                    Button(action: onSave) {
                        Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(hasDisplayablePhoto ? .white : .primary)
                            .frame(width: 28, height: 28)
                            .background(
                                hasDisplayablePhoto ? Color.black.opacity(0.62) : Color(.tertiarySystemFill),
                                in: Circle()
                            )
                            .overlay(
                                Circle().strokeBorder(
                                    hasDisplayablePhoto ? Color.white.opacity(0.28) : Color.primary.opacity(0.08),
                                    lineWidth: 0.5
                                )
                            )
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isSaved ? "Remove \(card.title) from Queue" : "Save \(card.title) to Queue")

                    Menu {
                        cardMenuItems
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(hasDisplayablePhoto ? .white : .primary)
                            .frame(width: 28, height: 28)
                            .background(
                                hasDisplayablePhoto ? Color.black.opacity(0.62) : Color(.tertiarySystemFill),
                                in: Circle()
                            )
                            .overlay(
                                Circle().strokeBorder(
                                    hasDisplayablePhoto ? Color.white.opacity(0.28) : Color.primary.opacity(0.08),
                                    lineWidth: 0.5
                                )
                            )
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("More options for \(card.title)")
                }
                .padding(.top, 4)
                .padding(.trailing, 4)
            }
        }
        .onChange(of: card.coverImageURL) { _, _ in
            coverLoadFailed = false
        }
    }

    private var photoCardBody: some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear
                .frame(height: cardHeight)
                .overlay {
                    EditorialCardArtworkView(
                        coverImageURL: card.coverImageURL,
                        onFailure: { coverLoadFailed = true }
                    )
                }
                .clipped()

            // Crisp bottom legibility scrim
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: Color.black.opacity(0.18), location: 0.38),
                    .init(color: Color.black.opacity(0.68), location: 0.72),
                    .init(color: Color.black.opacity(0.88), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Text(card.primaryAuthor)
                        .lineLimit(1)
                    Text("·")
                        .accessibilityHidden(true)
                    Text(EditorialDateFormatter.shortLabel(for: card.publishedAt))
                        .lineLimit(1)
                        .layoutPriority(1)
                        .fixedSize()
                    Text("·")
                        .accessibilityHidden(true)
                    Text("\(max(1, card.readingTimeMinutes)) min")
                        .lineLimit(1)
                        .layoutPriority(1)
                        .fixedSize()
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.white.opacity(0.86))

                Text(displayedTitle)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                if !displayedSummary.isEmpty {
                    Text(displayedSummary)
                        .font(.footnote)
                        .foregroundStyle(Color.white.opacity(0.84))
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 1)
                }
            }
            .padding(16)
        }
    }

    /// Apple HIG / Matter-style typographic editorial card for articles with no cover photo
    /// (zero artificial geometric clip-art; relies on clean semantic surface, publication mark, and serif typography).
    private var typographicCardBody: some View {
        let cardSurface = colorScheme == .dark
            ? Color(.secondarySystemGroupedBackground)
            : Color(.systemBackground)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                SourceFaviconView(
                    domain: card.sourceDomain,
                    fallbackTitle: card.primaryAuthor,
                    size: 22,
                    cornerRadius: 5
                )

                Text(card.primaryAuthor)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 88)
            }
            .padding(.top, 4)

            Text(displayedTitle)
                .font(.system(.title3, design: .serif).weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(4)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

            if !displayedSummary.isEmpty {
                Text(displayedSummary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Text(EditorialDateFormatter.shortLabel(for: card.publishedAt))
                    .lineLimit(1)
                Text("·")
                    .accessibilityHidden(true)
                Text("\(max(1, card.readingTimeMinutes)) min")
                    .lineLimit(1)
                if let primaryTopic = card.topics.first, !primaryTopic.isEmpty {
                    Spacer(minLength: 4)
                    Text(primaryTopic.uppercased())
                        .font(.caption2.weight(.semibold))
                        .tracking(0.4)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cardSurface)
    }

    @ViewBuilder
    private var cardMenuItems: some View {
        Button {
            onSave()
        } label: {
            Label(
                isSaved ? "Remove from Queue" : "Save to Queue",
                systemImage: isSaved ? "bookmark.slash" : "bookmark"
            )
        }

        if let onLike {
            Button(action: onLike) {
                Label("Recommend More Like This", systemImage: "hand.thumbsup")
            }
        }

        Button(action: onShowSimilar) {
            Label("Browse Similar Articles", systemImage: "square.stack")
        }

        if canToggleTranslation && hasTranslationAvailable {
            Button(action: onToggleOriginal) {
                Label(
                    showTranslation ? "Show Original Title" : "Show Translated Title",
                    systemImage: "globe"
                )
            }
        }

        Divider()

        Menu {
            Button(role: .destructive) {
                onNotInterested(.article(card.id))
            } label: {
                Label("Hide This Article", systemImage: "hand.thumbsdown")
            }

            Button(role: .destructive) {
                onNotInterested(.author(card.primaryAuthor))
            } label: {
                Label("Less from \(card.primaryAuthor)", systemImage: "person.slash")
            }

            Button(role: .destructive) {
                onNotInterested(.source(card.sourceDomain))
            } label: {
                Label("Less from \(card.sourceDomain)", systemImage: "globe.badge.chevron.backward")
            }
        } label: {
            Label("Not Interested", systemImage: "hand.thumbsdown")
        }
    }
}

// MARK: - Editorial Photography + Native Apple HIG Shimmer Skeleton

public struct EditorialCardArtworkView: View {
    public let coverImageURL: String?
    public let onFailure: (() -> Void)?

    public init(coverImageURL: String?, onFailure: (() -> Void)? = nil) {
        self.coverImageURL = coverImageURL
        self.onFailure = onFailure
    }

    public var body: some View {
        FixedAspectImage(
            url: coverImageURL.flatMap(URL.init(string:)),
            fillsParentFrame: true,
            cornerRadius: 0,
            contentMode: .fill,
            onFailure: onFailure,
            placeholder: {
                EditorialImageSkeletonView()
            },
            failure: {
                Color(.secondarySystemGroupedBackground)
            }
        )
    }
}

/// Subtle Apple HIG image loading skeleton (system secondary fill + gentle linear sweep,
/// automatically reduced to a calm static fill when Reduce Motion is enabled).
private struct EditorialImageSkeletonView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shimmerPhase: CGFloat = -1.0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(.secondarySystemFill)

                if !reduceMotion {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: Color.white.opacity(0.14), location: 0.5),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .frame(width: max(120, geo.size.width * 0.75))
                    .offset(x: shimmerPhase * geo.size.width * 1.4)
                    .onAppear {
                        shimmerPhase = -1.0
                        withAnimation(.linear(duration: 1.25).repeatForever(autoreverses: false)) {
                            shimmerPhase = 1.0
                        }
                    }
                }
            }
            .clipped()
        }
    }
}

// MARK: - Similar Articles Sheet (Figma `03A` Horizontal Match Carousel)

public struct SimilarArticlesSheet: View {
    public let seedTitle: String
    public let seedURL: String?
    public let candidates: [DiscoverCardItem]
    @Bindable var store: ReaderPodAppStore
    public let onOpen: (DiscoverCardItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var liveCandidates: [DiscoverCardItem]?

    private var activeCandidates: [DiscoverCardItem] { liveCandidates ?? candidates }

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
    @State private var coverLoadFailed: Bool = false

    private var hasPhoto: Bool {
        guard !coverLoadFailed,
              let raw = card.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              URL(string: raw) != nil else {
            return false
        }
        return true
    }

    var body: some View {
        Button(action: onOpen) {
            Group {
                if hasPhoto {
                    ZStack(alignment: .bottomLeading) {
                        EditorialCardArtworkView(
                            coverImageURL: card.coverImageURL,
                            onFailure: { coverLoadFailed = true }
                        )

                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: Color.black.opacity(0.22), location: 0.38),
                                .init(color: Color.black.opacity(0.76), location: 0.74),
                                .init(color: Color.black.opacity(0.92), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )

                        VStack(alignment: .leading, spacing: 6) {
                            Text(card.primaryAuthor)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.white.opacity(0.84))
                                .lineLimit(1)

                            Text(title)
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            Text(summary.isEmpty ? "\(max(1, card.readingTimeMinutes)) min" : "\(max(1, card.readingTimeMinutes)) min · \(summary)")
                                .font(.caption)
                                .foregroundStyle(Color.white.opacity(0.82))
                                .lineLimit(3)
                                .multilineTextAlignment(.leading)

                            Text(card.reasonLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                                .padding(.top, 2)
                        }
                        .padding(16)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            SourceFaviconView(
                                domain: card.sourceDomain,
                                fallbackTitle: card.primaryAuthor,
                                size: 20,
                                cornerRadius: 5
                            )
                            Text(card.primaryAuthor)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Text(title)
                            .font(.system(.headline, design: .serif).weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)

                        if !summary.isEmpty {
                            Text(summary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(4)
                                .multilineTextAlignment(.leading)
                        }

                        Spacer(minLength: 0)

                        Text("\(max(1, card.readingTimeMinutes)) min · \(card.reasonLabel)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground))
                }
            }
            .frame(width: 248, height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.primary.opacity(hasPhoto ? 0.06 : 0.09), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(hasPhoto ? 0.12 : 0.06), radius: 10, y: 5)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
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
