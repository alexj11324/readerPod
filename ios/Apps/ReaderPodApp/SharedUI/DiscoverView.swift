import Foundation
import ReaderPodCore
import SwiftUI

/// Matter-inspired, aspect-ratio-adaptive Discover feed:
/// - Clean top-right Profile button
/// - Strict visual quality gate (only displays articles with valid high-res artwork)
/// - Dynamic layout per section: wide panoramic covers (e.g. X Articles 2.5:1) get full-width wide cards,
///   while square & standard covers flow in crisp 2-column (iPhone) / 3-column (iPad) editorial grids
/// - Unobstructed artwork above typography (zero muddy gradient text overlays)
/// - Daily Cap footer ("End of this selection")
public struct DiscoverView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool
    private let isSelected: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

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
    @State private var pushedArticle: LibraryItemViewModel? = nil
    @State private var similarArticlesSeed: DiscoverCardItem? = nil
    @State private var feedbackToastMessage: String? = nil
    @State private var feedbackToastIsError: Bool = false
    @State private var discoverTabVisible = false

    public init(
        store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false, isSelected: Bool = true
    ) {
        self.isSelected = isSelected
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var surfaceBackground: Color { ReaderPodPalette.surfaceBackground(for: colorScheme) }
    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var shouldShowTranslatedCards: Bool {
        store.languagePreferences.translateDiscoverCards && store.languagePreferences.preferredReadLanguage != .en
    }

    public var body: some View {
        let sections = store.visibleLiveDiscoverSections
        let visibleTopPicks = sections.first(where: { $0.slug == "top_picks" })?.items ?? []
        let visibleSecondarySections = sections.filter { $0.slug != "top_picks" }
        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            // List installs the system pull-to-refresh action alongside the
            // scroll container. Keep each editorial spread as one native row
            // so the adaptive pairs and independent card actions stay intact.
            ScrollViewReader { proxy in
                List {
                    Group {
                        HiddenItemsFeedback(store: store)
                        if store.findingDiscoverSelection && sections.isEmpty {
                            VStack(spacing: 14) {
                                ProgressView("Looking for more recommendations…")
                                    .accessibilityIdentifier("discover.findingSelection")
                                Button("Stop") { store.stopFindingDiscoverSelection() }
                                    .buttonStyle(.bordered)
                                    .accessibilityIdentifier("discover.stopFinding")
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                        } else if store.isLoadingDiscover && sections.isEmpty {
                            discoverLoadingSkeleton
                        } else if sections.isEmpty && store.discoverAvailability == .signInRequired {
                            ContentUnavailableView {
                                Label("Sign In to Discover", systemImage: "person.crop.circle")
                            } description: {
                                Text("Sign in to see your recommendations.")
                            } actions: {
                                Button(store.isAuthenticated ? "Sign In Again" : "Sign In") {
                                    guard store.discoverAvailability == .signInRequired else { return }
                                    NotificationCenter.default.post(
                                        name: Notification.Name("app.readerpod.presentSignIn"), object: nil,
                                        userInfo: ["reauthenticate": store.isAuthenticated]
                                    )
                                }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("discover.reauthenticate")
                            }
                            .padding(.top, 48)
                        } else if sections.isEmpty && store.discoverAvailability == .insufficientDiversity {
                            ContentUnavailableView {
                                Label("Not Enough New Recommendations Yet", systemImage: "text.magnifyingglass")
                                    .accessibilityAddTraits(.isHeader)
                            } description: {
                                Text("ReaderPod couldn’t put together a varied selection right now. Check back later for more.")
                                    .accessibilityIdentifier("discover.diversityLimited")
                            }
                            .padding(.top, 48)
                        } else if let issue = store.discoverReloadIssue, sections.isEmpty {
                            ContentUnavailableView {
                                Label(issue.title, systemImage: issue.symbol)
                                    .accessibilityLabel(Text(issue.title))
                                    .accessibilityAddTraits(.isHeader)
                            } description: {
                                Text(issue.message(showingLast: false))
                                    .accessibilityIdentifier("discover.reloadStatus")
                            } actions: {
                                primaryCapsuleButton("Try Again") {
                                    Task { await store.retryDiscoverSelection() }
                                }
                            }
                            .padding(.top, 48)
                        } else if sections.isEmpty && store.canAdvanceDiscover {
                            ContentUnavailableView {
                                Label("More to Check", systemImage: "text.magnifyingglass")
                            } description: {
                                Text(store.discoverContinuationIsManual
                                    ? "ReaderPod hasn’t finished checking this selection. Check more when you’re ready."
                                    : "No new items in this group. You can keep looking.")
                            } actions: {
                                checkNextSelection(using: proxy)
                            }
                            .padding(.top, 48)
                        } else if sections.isEmpty && store.discoverAvailability == .selectionEnded {
                            ContentUnavailableView {
                                Label("No New Recommendations", systemImage: "checkmark.circle")
                            } description: {
                                Text("You’ve reached the end of this selection. Check back later for more.")
                            } actions: {
                                Button("Check for New Items") {
                                    Task { await store.fetchDiscoverFromCloud(forceRefresh: true) }
                                }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("discover.checkForNew")
                            }
                            .padding(.top, 48)
                        } else if sections.isEmpty {
                            ContentUnavailableView {
                                Label("Nothing New Right Now", systemImage: "safari")
                            } description: {
                                Text("No more recommendations are available right now.")
                            } actions: {
                                primaryCapsuleButton("Try Again") {
                                    Task { await store.fetchDiscoverFromCloud(forceRefresh: true) }
                                }
                            }
                            .padding(.top, 48)
                        } else {
                            if let issue = store.discoverReloadIssue {
                                let errorMessage = issue.message(showingLast: true)
                                Label(errorMessage, systemImage: issue.symbol)
                                    .accessibilityLabel(Text(errorMessage))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, DesignTokens.Spacing.lg)
                                    .accessibilityIdentifier("discover.refreshStatus")
                                    .id("discover-refresh-error")
                            }

                            // 1. Top Picks (Lead wide feature + adaptive 2-up / wide mix)
                            if !visibleTopPicks.isEmpty {
                                adaptiveSectionView(
                                    title: "Top Picks",
                                    sectionSlug: "top_picks",
                                    cards: visibleTopPicks
                                )
                                .id("top_picks")
                            }

                            // 2. Live Recommendation Sections (For You, Deep Reads, 5-Min Reads, Rising, Topics)
                            ForEach(visibleSecondarySections) { section in
                                adaptiveSectionView(
                                    title: section.slug == "because_you_read" ? "Related Reading" : section.title,
                                    sectionSlug: section.slug,
                                    cards: section.items
                                )
                                .id(section.slug)
                            }

                            if store.canAdvanceDiscover && store.discoverReloadIssue == nil {
                                checkNextSelection(using: proxy).frame(maxWidth: .infinity)
                            } else if store.discoverAvailability == .selectionEnded && store.discoverReloadIssue == nil {
                                selectionEndView
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                }
                .accessibilityIdentifier("discover.feed")
                .listStyle(.plain)
                .listRowSpacing(DesignTokens.Spacing.xxxl)
                .buttonStyle(.plain)
                .scrollContentBackground(.hidden)
                .contentMargins(.top, DesignTokens.Spacing.sm, for: .scrollContent)
                .contentMargins(.bottom, 112, for: .scrollContent)
                .onAppear { discoverTabVisible = true }
                .onDisappear {
                    discoverTabVisible = false
                    store.stopFindingDiscoverSelection()
                }
                .onChange(of: isSelected) { _, selected in
                    if !selected { store.stopFindingDiscoverSelection() }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase != .active { store.stopFindingDiscoverSelection() }
                }
                .task {
                    if store.needsFirstDiscoverLoad {
                        await store.fetchDiscoverFromCloud(forceRefresh: false)
                    }
                }
                .refreshable {
                    guard store.discoverAvailability != .signInRequired else { return }
                    #if DEBUG
                    store.discoverPullProbe?()
                    #endif
                    await store.fetchDiscoverFromCloud(forceRefresh: true)
                }
                .readerPodSoftScrollEdges()
            }

            let toastBottomClearance: CGFloat = store.audioPlayer.hasActiveSession ? 84 : 16
            if let message = feedbackToastMessage {
                DiscoverDarkToastBar(
                    systemImage: feedbackToastIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    message: message
                )
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.bottom, toastBottomClearance)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let hidden = store.discoverHidden.lastHidden {
                UndoToastBar(
                    message: "Item hidden in Discover",
                    onUndo: {
                        if let undo = store.discoverHidden.undo(hidden) {
                            store.sendHiddenItemChange(undo)
                        }
                    },
                    onDismiss: { store.discoverHidden.dismiss(hidden) }
                )
                .id(hidden.id)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.bottom, toastBottomClearance)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle("Discover")
        .toolbarTitleDisplayMode(.inlineLarge)
        .navigationDestination(item: $pushedArticle) { article in
            ReaderContentDestination(item: article, store: store)
                .toolbarVisibility(.hidden, for: .tabBar)
        }
        .sheet(item: $similarArticlesSeed) { seed in
            SimilarArticlesSheet(
                seed: DiscoverRelatedSeed(card: seed),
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
                    Task {
                        if store.discoverReloadIssue != nil {
                            await store.retryDiscoverSelection()
                        } else {
                            await store.fetchDiscoverFromCloud(forceRefresh: true)
                        }
                    }
                } label: {
                    if store.requestingDiscover && !store.findingDiscoverSelection {
                        ProgressView()
                    } else if store.discoverErrorMessage != nil && !sections.isEmpty {
                        Text("Retry")
                    } else {
                        Label("Refresh Discover", systemImage: "arrow.clockwise")
                    }
                }
                .accessibilityLabel(store.requestingDiscover ? "Refreshing Discover" :
                    store.discoverErrorMessage != nil && !sections.isEmpty ? "Retry Discover refresh" : "Refresh Discover")
                .accessibilityIdentifier("discover.refresh")
                .disabled((store.requestingDiscover && !store.findingDiscoverSelection) ||
                          store.discoverAvailability == .signInRequired)
            }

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
                Text("Top Picks")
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
        let viewport = store.discoverTrialViewport
        let lease = store.relatedSession
        let wasSaved = store.isDiscoverCardSaved(card)
        return DiscoverEditorialCardView(
            card: card,
            style: style,
            sectionSlug: sectionSlug,
            isSaved: wasSaved,
            showTranslation: shouldShowTranslatedCards && !revealedOriginalCardIDs.contains(card.id),
            canToggleTranslation: shouldShowTranslatedCards,
            targetLanguage: store.languagePreferences.preferredReadLanguage,
            onOpen: { openCard(card, section: sectionSlug) },
            onSave: {
                guard let lease, lease == store.relatedSession,
                      wasSaved == store.isDiscoverCardSaved(card) else { return }
                let saved = store.toggleDiscoverCardInQueue(card, section: sectionSlug, suppressBanner: true)
                guard saved != wasSaved else {
                    showFeedbackToast("Couldn’t update your Queue. Please try again.", isError: true)
                    return
                }
                showFeedbackToast(store.queueChangeMessage(for: card, saved: saved))
            },
            onToggleOriginal: { toggleOriginalReveal(for: card.id) },
            onLike: { recordPositiveFeedback(for: card, section: sectionSlug) },
            onShowSimilar: { similarArticlesSeed = card },
            onHide: store.hideAction(for: card).map { write in
                {
                    feedbackToastMessage = nil
                    store.sendHiddenItemChange(write)
                }
            }
        )
        .modifier(DiscoverCardExposure(
            cardID: card.id, viewport: viewport,
            isPresented: isSelected && discoverTabVisible && scenePhase == .active &&
                pushedArticle == nil && similarArticlesSeed == nil && !store.isPresentingProfileSheet
        ))
    }

    private func checkNextSelection(using proxy: ScrollViewProxy) -> some View {
        let title = store.discoverContinuationIsManual ? "Check More" : "Check Next Selection"
        return primaryCapsuleButton(store.requestingDiscover ? "Checking…" : title) {
            Task {
                await store.advanceDiscoverSelection()
                guard !Task.isCancelled else { return }
                let sections = store.visibleLiveDiscoverSections
                if store.discoverErrorMessage != nil {
                    proxy.scrollTo("discover-refresh-error", anchor: .top)
                } else if let first = sections.first(where: { $0.slug == "top_picks" && !$0.items.isEmpty }) ?? sections.first {
                    proxy.scrollTo(first.slug, anchor: .top)
                }
            }
        }
        .disabled(store.requestingDiscover)
        .accessibilityIdentifier("discover.nextSelection")
    }

    private var selectionEndView: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.seal")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.bottom, 2)
                .accessibilityHidden(true)

            Text("End of this selection")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            Text("Refresh to check for more recommendations.")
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

    private func recordPositiveFeedback(for card: DiscoverCardItem, section: String) {
        store.sendDiscoverSignal(itemURL: card.canonicalURL, signal: "thumbs_up", section: section)
        showFeedbackToast("More like this requested")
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

// MARK: - Similar Articles Sheet (Matter-Style Unobstructed Horizontal Tiles)

struct SimilarArticlesSheet: View {
    let seed: DiscoverRelatedSeed
    @Bindable var store: ReaderPodAppStore
    let onOpen: (DiscoverCardItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var openedAs: DiscoverRelatedSession?
    @State private var attempt = 0
    @State private var fulfilled: Request?
    @State private var response: DiscoverResult<[LiveDiscoverCard]>?

    private struct Request: Equatable {
        let seed: DiscoverRelatedSeed
        let session: DiscoverRelatedSession
        let attempt: Int
    }

    private var request: Request? {
        guard let openedAs, openedAs == store.relatedSession, seed.url != nil else { return nil }
        return Request(seed: seed, session: openedAs, attempt: attempt)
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

    init(seed: DiscoverRelatedSeed, store: ReaderPodAppStore, onOpen: @escaping (DiscoverCardItem) -> Void) {
        self.seed = seed
        self.store = store
        self.onOpen = onOpen
        _openedAs = State(initialValue: store.relatedSession)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                if let request {
                    Text(seed.title)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 18)
                    if fulfilled == request, let response {
                        results(response, for: request)
                    } else {
                        ProgressView("Finding similar articles…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if seed.url == nil {
                    ContentUnavailableView("Related Articles Unavailable", systemImage: "lock",
                        description: Text("This article doesn’t have a shareable public link."))
                } else {
                    ContentUnavailableView("Session Changed", systemImage: "person.crop.circle",
                        description: Text("Close this sheet and reopen it from your current account."))
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("More Like This")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task(id: request) {
                guard let active = request else {
                    response = nil
                    fulfilled = nil
                    return
                }
                let result = await LiveDiscoverService.shared.fetchRelated(seed: active.seed, session: active.session)
                guard !Task.isCancelled, active == request else { return }
                if case let .loaded(rows, _) = result {
                    AuthorDirectory.hydrateDiscoverCards(store.visibleRelatedCards(rows, seed: active.seed))
                }
                response = result
                fulfilled = active
            }
        }
    }

    @ViewBuilder
    private func results(_ result: DiscoverResult<[LiveDiscoverCard]>, for active: Request) -> some View {
        switch result {
        case let .loaded(rows, _):
            let cards = store.visibleRelatedCards(rows, seed: active.seed)
            if cards.isEmpty {
                ContentUnavailableView("No Similar Articles Yet", systemImage: "square.stack",
                    description: Text("There are no other matching articles in your Discover feed right now."))
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(cards) { card in
                            SimilarArticleTileButton(
                                card: card,
                                title: displayedTitle(for: card),
                                summary: displayedSummary(for: card),
                                onOpen: {
                                    guard request == active,
                                          store.visibleRelatedCards(rows, seed: active.seed).contains(where: {
                                              $0.id == card.id && $0.articleID == card.articleID
                                          }) else { return }
                                    onOpen(card)
                                }
                            )
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, 18, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
            }
        case .signInRequired, .accessDenied:
            ContentUnavailableView("Access Unavailable", systemImage: "lock",
                description: Text("Check your sign-in and article access."))
        case .offline, .timedOut, .transportUnavailable, .serviceUnavailable, .invalidResponse, .selectionChanged, .insufficientDiversity, .cancelled:
            let issue = result.reloadIssue ?? .invalid
            ContentUnavailableView {
                Label("Couldn’t Load Similar Articles", systemImage: issue.symbol)
            } description: {
                Text(issue == .offline ? "Connect to the internet and try again." : "Please try again.")
            } actions: {
                Button("Try Again") { attempt += 1 }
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

private struct HiddenItemsFeedback: View {
    @Bindable var store: ReaderPodAppStore

    var body: some View {
        if let message = store.discoverHidden.message {
            VStack(alignment: .leading, spacing: 8) {
                Text(message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("discover.hiddenItemStatus")
                if let unconfirmed = store.discoverHidden.uncertain {
                    Button("Retry Same Change") {
                        store.sendHiddenItemChange(unconfirmed)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("Dismiss") { store.discoverHidden.dismissStatus(message) }
                        .buttonStyle(.borderless)
                }
            }
        }
    }
}

// MARK: - General > Discover
struct DiscoverPreferenceSection: View {
    @Bindable var store: ReaderPodAppStore
    @State private var resetRequest: DiscoverHiddenItems.Write?

    var body: some View {
        if store.isAuthenticated {
            Section {
                if let error = store.discoverPreferenceError {
                    Text(error).foregroundStyle(.secondary)
                    Button("Try Again") {
                        Task { await store.confirmDiscoverPreference() }
                    }
                    .disabled(store.changingDiscoverPreference)
                } else if let confirmed = store.discoverPreference {
                    Toggle(isOn: Binding(
                        get: { confirmed },
                        set: { enabled in Task { await store.confirmDiscoverPreference(setting: enabled) } }
                    )) {
                        SettingsIconLabel(icon: "newspaper", title: "Personalized Recommendations")
                    }
                    .disabled(store.changingDiscoverPreference)
                    .accessibilityIdentifier("settings.discover.personalization")
                }
                if store.changingDiscoverPreference {
                    ProgressView("Checking preference…")
                }
                HiddenItemsFeedback(store: store)
                if let confirmed = store.discoverHidden.makeWrite({ .resetDismissals(expected: $0) }) {
                    Button("Reset Hidden Items") {
                        resetRequest = confirmed
                    }
                    .accessibilityIdentifier("settings.discover.resetHidden")
                }
            } header: {
                Text("Discover")
            } footer: {
                Text("Turn this off to keep general recommendations without personalized suggestions.")
            }
            .confirmationDialog(
                "Reset hidden items?",
                isPresented: Binding(get: { resetRequest != nil }, set: { if !$0 { resetRequest = nil } }),
                titleVisibility: .visible,
                presenting: resetRequest
            ) { request in
                Button("Reset Hidden Items", role: .destructive) { store.sendHiddenItemChange(request) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Items you hid may appear in Discover again. Your reading history and library won’t change.")
            }
            .task(id: store.discoverAccountID) {
                resetRequest = nil
                await store.confirmDiscoverPreference()
                store.checkHiddenItemSupport()
            }
        }
    }
}

/// In-memory presentation hook. The matched fixture supplies an immutable
/// generation and a live actor/filter/tab guard in record; normal app init is off.
struct DiscoverTrialViewport {
    let generation: UUID
    let record: (String, UUID) -> Void
}

/// Geometry, account-scoped selection and foreground activity have independent
/// lifetimes. The scroll callback may fire *before* onAppear / activation, and
/// is not repeated merely because the scene becomes active.
private struct DiscoverCardExposure: ViewModifier {
    let cardID: String
    let viewport: DiscoverTrialViewport?
    let isPresented: Bool
    @State private var inViewport = false

    private struct ObservationKey: Equatable {
        let id: String
        let generation: UUID
    }

    private var visibleKey: ObservationKey? {
        guard isPresented, inViewport, let viewport else { return nil }
        return ObservationKey(id: cardID, generation: viewport.generation)
    }

    func body(content: Content) -> some View {
        content
            .onScrollVisibilityChange(threshold: 0.5) { inViewport = $0 }
            .onChange(of: visibleKey, initial: true) { _, key in
                guard let key, let viewport, viewport.generation == key.generation else { return }
                viewport.record(key.id, key.generation)
            }
    }
}
