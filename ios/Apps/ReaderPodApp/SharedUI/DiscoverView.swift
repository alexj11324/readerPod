import ReaderPodCore
import SwiftUI

/// Matter-style Editorial Discover feed (Figma `03A`):
/// - Clean top-right Profile button
/// - Top Picks horizontal portrait cards (~252×328, responsive 64% width) with real editorial cover art + category kickers
/// - Staff Pick 2-part split card (top full-bleed editorial art + clean white bottom card) with 3-item feedback menu & dark toast
/// - "Because you read ..." horizontal recommendation row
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
    private var visibleStaffPick: DiscoverCardItem? {
        rawTopPicks.first(where: { $0.coverImageURL != nil }) ?? rawTopPicks.first
    }
    private var visibleTopPicks: [DiscoverCardItem] {
        guard let staffPickID = visibleStaffPick?.id else { return rawTopPicks }
        return rawTopPicks.filter { $0.id != staffPickID }
    }
    private var visibleSecondarySections: [LiveDiscoverSectionModel] {
        var excludedIDs = Set(visibleTopPicks.map(\.id))
        if let staffPickID = visibleStaffPick?.id {
            excludedIDs.insert(staffPickID)
        }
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

                        // 2. Staff Pick (Figma 2-part Split Card)
                        if let staffPick = visibleStaffPick {
                            staffPickSectionView(staffPick)
                        }

                        // 3. Live Recommendation Sections (For You, Deep Reads, 5-Min Reads, Rising, Topics)
                        ForEach(visibleSecondarySections) { section in
                            carouselSectionView(title: section.title, sectionSlug: section.slug, cards: section.items, kickerForCard: \.reasonLabel)
                        }

                        // 4. Daily Cap Footer (Figma 03A)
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
        let surface = colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color.white
        return VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Top Picks")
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

            VStack(alignment: .leading, spacing: 12) {
                Text("Staff Pick")
                    .font(.title2.weight(.bold))
                    .padding(.horizontal, 20)
                VStack(alignment: .leading, spacing: 0) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(height: 196)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Editorial Author · 8 min")
                            .font(.caption)
                        Text("Featured long-form essay title placeholder")
                            .font(.title3.weight(.bold))
                            .lineLimit(2)
                        Text("Brief editorial summary placeholder copy for the staff pick card.")
                            .font(.subheadline)
                            .lineLimit(2)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(surface)
                }
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.horizontal, 20)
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

    // MARK: - Staff Pick (Figma 03A Two-Part Split Card)

    private func staffPickSectionView(_ card: DiscoverCardItem) -> some View {
        let targetLanguage = store.languagePreferences.preferredReadLanguage
        let showStaffTranslation = shouldShowTranslatedCards && !revealedOriginalCardIDs.contains(card.id)
        let hasStaffTranslation = card.detectedLanguage != targetLanguage.rawValue
            && (card.translatedTitle != nil || targetLanguage != .en)
        let staffDisplayedTitle: String = {
            if showStaffTranslation && hasStaffTranslation {
                if targetLanguage == .zhHans, let zh = card.translatedTitle {
                    return zh
                }
                return ArticleTranslationHelper.translatedTitle(card.title, targetLanguage: targetLanguage)
            }
            return card.title
        }()
        let staffDisplayedSummary: String = {
            let raw: String
            if showStaffTranslation && hasStaffTranslation, targetLanguage == .zhHans, let zh = card.translatedSummary {
                raw = zh
            } else {
                raw = card.summary
            }
            return Self.nonDuplicatedSummary(raw, title: staffDisplayedTitle)
        }()

        return VStack(alignment: .leading, spacing: 12) {
            let isStaffSaved = store.isDiscoverCardSaved(card)
            HStack(alignment: .center, spacing: 0) {
                Text("Staff Pick")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)

                Spacer()

                Button {
                    let saved = store.toggleDiscoverCardInQueue(card, section: "top_picks", suppressBanner: true)
                    showFeedbackToast(saved ? "Saved to Queue" : "Removed from Queue")
                } label: {
                    Image(systemName: isStaffSaved ? "bookmark.fill" : "bookmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isStaffSaved ? "Remove Staff Pick from Queue" : "Save Staff Pick to Queue")

                Menu {
                    Button {
                        let saved = store.toggleDiscoverCardInQueue(card, section: "top_picks", suppressBanner: true)
                        showFeedbackToast(saved ? "Saved to Queue" : "Removed from Queue")
                    } label: {
                        Label(
                            isStaffSaved ? "Remove from Queue" : "Save to Queue",
                            systemImage: isStaffSaved ? "bookmark.slash" : "bookmark"
                        )
                    }

                    Button {
                        recordPositiveFeedback(for: card, section: "top_picks")
                    } label: {
                        let isLiked = UserDefaults.standard.string(forKey: Self.feedbackPreferenceKey(for: card.id)) == "like"
                        Label("Recommend More Like This", systemImage: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                    }

                    Button {
                        similarArticlesSeed = card
                    } label: {
                        Label("Browse Similar Articles", systemImage: "square.stack")
                    }

                    if shouldShowTranslatedCards && hasStaffTranslation {
                        Button {
                            toggleOriginalReveal(for: card.id)
                        } label: {
                            Label(
                                showStaffTranslation ? "Show Original Title" : "Show Translated Title",
                                systemImage: "globe"
                            )
                        }
                    }

                    Divider()

                    Menu {
                        Button(role: .destructive) {
                            feedbackToastMessage = nil
                            UserDefaults.standard.removeObject(forKey: Self.feedbackPreferenceKey(for: card.id))
                            withAnimation(.snappy) {
                                store.markNotInterested(.article(card.id), itemURL: card.canonicalURL, section: "top_picks")
                            }
                        } label: {
                            Label("Hide This Article", systemImage: "hand.thumbsdown")
                        }

                        Button(role: .destructive) {
                            feedbackToastMessage = nil
                            withAnimation(.snappy) {
                                store.markNotInterested(.author(card.primaryAuthor), itemURL: card.canonicalURL, section: "top_picks")
                            }
                        } label: {
                            Label("Less from \(card.primaryAuthor)", systemImage: "person.slash")
                        }

                        Button(role: .destructive) {
                            feedbackToastMessage = nil
                            withAnimation(.snappy) {
                                store.markNotInterested(.source(card.sourceDomain), itemURL: card.canonicalURL, section: "top_picks")
                            }
                        } label: {
                            Label("Less from \(card.sourceDomain)", systemImage: "globe.badge.chevron.backward")
                        }
                    } label: {
                        Label("Not Interested", systemImage: "hand.thumbsdown")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Staff Pick feedback")
            }
            .padding(.horizontal, 20)

            // 2-Part Split Card: Top Full-Bleed Artwork + Clean White Bottom Body
            Button {
                openCard(card, section: "top_picks")
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    EditorialCardArtworkView(
                        coverImageURL: card.coverImageURL,
                        tone: card.editorialTone,
                        seed: card.id
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: 196)
                    .clipped()

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            SourceFaviconView(
                                domain: card.sourceDomain,
                                fallbackTitle: card.primaryAuthor,
                                size: 20,
                                cornerRadius: 5
                            )

                            Text(card.primaryAuthor)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Spacer()

                            Text("\(EditorialDateFormatter.shortLabel(for: card.publishedAt)) · \(card.readingTimeMinutes) min")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .layoutPriority(1)
                        }

                        Text(staffDisplayedTitle)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)

                        if !staffDisplayedSummary.isEmpty {
                            Text(staffDisplayedSummary)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color.white)
                }
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.08), radius: 14, x: 0, y: 6)
                .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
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
                    ZStack(alignment: .bottomLeading) {
                        Color.clear
                            .frame(height: cardHeight)
                            .overlay {
                                EditorialCardArtworkView(
                                    coverImageURL: card.coverImageURL,
                                    tone: card.editorialTone,
                                    seed: card.id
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
                                .font(.system(size: 19, weight: .bold))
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
                    .frame(height: cardHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                    )
                    .shadow(color: Color.black.opacity(0.10), radius: 12, x: 0, y: 6)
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
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.black.opacity(0.62), in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.5))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isSaved ? "Remove \(card.title) from Queue" : "Save \(card.title) to Queue")

                    Menu {
                        cardMenuItems
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.black.opacity(0.62), in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.5))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("More options for \(card.title)")
                }
                .padding(.top, 4)
                .padding(.trailing, 4)
            }
        }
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

// MARK: - Editorial Photography + Geometric Art Fallback (Zero Blank Gradients)

public struct EditorialCardArtworkView: View {
    public let coverImageURL: String?
    public let tone: EditorialCoverTone
    public let seed: String

    public init(coverImageURL: String?, tone: EditorialCoverTone, seed: String) {
        self.coverImageURL = coverImageURL
        self.tone = tone
        self.seed = seed
    }

    public var body: some View {
        FixedAspectImage(
            url: coverImageURL.flatMap(URL.init(string:)),
            fillsParentFrame: true,
            cornerRadius: 0,
            contentMode: .fill,
            placeholder: {
                EditorialGeometricFallbackArt(tone: tone, seed: seed)
            },
            failure: {
                EditorialGeometricFallbackArt(tone: tone, seed: seed)
            }
        )
    }
}

/// Rich mid-century editorial geometric illustration fallback matching Figma `03A`
/// so cards display crafted editorial artwork immediately before remote photography arrives.
private struct EditorialGeometricFallbackArt: View {
    let tone: EditorialCoverTone
    let seed: String

    private var palette: (bg: Color, primary: Color, secondary: Color, accent: Color) {
        switch tone {
        case .terracotta:
            return (Color(red: 0.54, green: 0.37, blue: 0.24), Color(red: 0.72, green: 0.57, blue: 0.42),
                    Color(red: 0.62, green: 0.22, blue: 0.16), Color(red: 0.85, green: 0.75, blue: 0.64))
        case .sage:
            return (Color(red: 0.68, green: 0.70, blue: 0.63), Color(red: 0.29, green: 0.42, blue: 0.38),
                    Color(red: 0.82, green: 0.80, blue: 0.72), Color(red: 0.96, green: 0.95, blue: 0.88))
        case .navy:
            return (Color(red: 0.16, green: 0.26, blue: 0.38), Color(red: 0.34, green: 0.50, blue: 0.64),
                    Color(red: 0.76, green: 0.83, blue: 0.88), Color(red: 0.90, green: 0.64, blue: 0.42))
        case .warmPaper:
            return (Color(red: 0.88, green: 0.85, blue: 0.79), Color(red: 0.64, green: 0.59, blue: 0.49),
                    Color(red: 0.36, green: 0.42, blue: 0.39), Color(red: 0.95, green: 0.93, blue: 0.88))
        case .slate:
            return (Color(red: 0.22, green: 0.31, blue: 0.38), Color(red: 0.48, green: 0.62, blue: 0.70),
                    Color(red: 0.78, green: 0.84, blue: 0.88), Color(red: 0.86, green: 0.52, blue: 0.38))
        case .deepInk:
            return (Color(red: 0.19, green: 0.34, blue: 0.28), Color(red: 0.46, green: 0.60, blue: 0.76),
                    Color(red: 0.74, green: 0.82, blue: 0.78), Color(red: 0.94, green: 0.86, blue: 0.68))
        }
    }

    var body: some View {
        let colors = palette
        let hash = abs(seed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) })
        let isEven = hash.isMultiple(of: 2)

        Canvas { context, size in
            let w = size.width
            let h = size.height

            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(colors.bg))

            // Large soft editorial circle top-right
            let d1 = w * 0.78
            let c1 = CGPoint(
                x: w * 0.5 + (isEven ? w * 0.26 : -w * 0.24),
                y: h * 0.5 - h * 0.22
            )
            let rect1 = CGRect(x: c1.x - d1 / 2, y: c1.y - d1 / 2, width: d1, height: d1)
            context.fill(Path(ellipseIn: rect1), with: .color(colors.primary.opacity(0.75)))

            // Mid editorial stem / arch
            let rw = w * 0.42
            let rh = h * 0.34
            let c2 = CGPoint(
                x: w * 0.5 + (isEven ? -w * 0.16 : w * 0.18),
                y: h * 0.5 - h * 0.04
            )
            let rect2 = CGRect(x: c2.x - rw / 2, y: c2.y - rh / 2, width: rw, height: rh)
            context.fill(
                Path(roundedRect: rect2, cornerRadius: 16, style: .continuous),
                with: .color(colors.secondary.opacity(0.68))
            )

            // Crisp foreground geometric accent
            let d3 = w * 0.34
            let c3 = CGPoint(
                x: w * 0.5 + (isEven ? -w * 0.22 : w * 0.20),
                y: h * 0.5 + h * 0.12
            )
            let rect3 = CGRect(x: c3.x - d3 / 2, y: c3.y - d3 / 2, width: d3, height: d3)
            context.fill(Path(ellipseIn: rect3), with: .color(colors.accent.opacity(0.85)))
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
                                Button {
                                    onOpen(card)
                                } label: {
                                    ZStack(alignment: .bottomLeading) {
                                        EditorialCardArtworkView(
                                            coverImageURL: card.coverImageURL,
                                            tone: card.editorialTone,
                                            seed: card.id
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

                                            Text(displayedTitle(for: card))
                                                .font(.headline.weight(.bold))
                                                .foregroundStyle(.white)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)

                                            let summary = displayedSummary(for: card)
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
                                    .frame(width: 248, height: 300)
                                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                                    .shadow(color: Color.black.opacity(0.12), radius: 10, y: 5)
                                    .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                                }
                                .buttonStyle(.plain)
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
