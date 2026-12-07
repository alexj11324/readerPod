import ReaderPodCore
import SwiftUI

/// 2026-12-07 Section-based Editorial Layout for Discover:
/// Outer vertical ScrollView + LazyVStack with per-section horizontal carousels
/// (`scrollTargetBehavior(.viewAligned)` + partial next-item peek), truthful reason labels,
/// machine-translation disclosure + one-tap original title reveal, "Not Interested" context menu,
/// and one-tap Save to Queue. Zero fake popularity counts or synthetic AI scores.
public struct DiscoverView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var revealedOriginalCardIDs: Set<String> = []
    @State private var pushedArticle: LibraryItemViewModel? = nil

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var shouldShowTranslatedCards: Bool {
        store.languagePreferences.translateDiscoverCards
            && store.languagePreferences.preferredReadLanguage != .en
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 28) {
                    if store.isOfflineMode {
                        offlineSnapshotBanner
                            .padding(.horizontal, 20)
                    }

                    if !store.personalizationEnabled {
                        coldStartNoticeBanner
                            .padding(.horizontal, 20)
                    }

                    let sections = store.visibleDiscoverSections
                    if sections.isEmpty {
                        ContentUnavailableView {
                            Label("No Discover Items", systemImage: "safari")
                        } description: {
                            Text("You have dismissed all current candidates. Reset personalization to restore editorial picks.")
                        } actions: {
                            Button("Reset Personalization") {
                                store.resetPersonalization()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.top, 48)
                    } else {
                        ForEach(sections) { section in
                            discoverSectionView(section)
                        }
                    }
                }
                .padding(.top, 10)
                .padding(.bottom, store.audioPlayer.hasActiveSession ? 104 : 32)
            }

            if let dismissed = store.lastDismissedTarget {
                UndoToastBar(
                    message: "Hidden: \(dismissed.label)",
                    onUndo: { store.undoLastNotInterested() },
                    onDismiss: { store.dismissNotInterestedToast() }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, store.audioPlayer.hasActiveSession ? 84 : 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle("Discover")
        .navigationDestination(item: $pushedArticle) { article in
            ArticleReaderView(item: article, store: store)
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Toggle(
                        "Personalize Discover",
                        isOn: $store.personalizationEnabled
                    )

                    Toggle(
                        "Translate Card Titles (\(store.languagePreferences.preferredReadLanguage.shortCode))",
                        isOn: $store.languagePreferences.translateDiscoverCards
                    )

                    Divider()

                    Button(role: .destructive) {
                        store.resetPersonalization()
                    } label: {
                        Label("Reset Personalization", systemImage: "arrow.counterclockwise")
                    }

                    Button {
                        store.isPresentingSaveLinkSheet = true
                    } label: {
                        Label("Save a Link to Queue", systemImage: "plus")
                    }
                } label: {
                    Label("Discover Settings", systemImage: "slider.horizontal.3")
                }

                Button {
                    store.isPresentingProfileSheet = true
                } label: {
                    Label("Profile", systemImage: "person")
                }
                .accessibilityLabel("Profile, notebook, and settings")
            }
        }
    }

    // MARK: - Section Carousel

    private func discoverSectionView(_ section: DiscoverSectionModel) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(section.key.title)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(.isHeader)

                    Text(section.key.subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                NavigationLink {
                    DiscoverSectionDetailView(
                        section: section,
                        store: store,
                        usesSplitDetailSelection: usesSplitDetailSelection
                    )
                } label: {
                    Text("See All")
                        .font(.subheadline.weight(.medium))
                }
            }
            .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(section.items) { card in
                        DiscoverEditorialCardView(
                            card: card,
                            isSaved: store.isDiscoverCardSaved(card),
                            showTranslation: shouldShowTranslatedCards && !revealedOriginalCardIDs.contains(card.id),
                            targetLanguage: store.languagePreferences.preferredReadLanguage,
                            onOpen: { openCard(card) },
                            onSave: { _ = store.saveDiscoverCard(card) },
                            onToggleOriginal: { toggleOriginalReveal(for: card.id) },
                            onNotInterested: { target in
                                withAnimation(.snappy) {
                                    store.markNotInterested(target)
                                }
                            }
                        )
                        .containerRelativeFrame(
                            .horizontal,
                            count: horizontalSizeClass == .regular ? 12 : 10,
                            span: horizontalSizeClass == .regular ? 5 : 8,
                            spacing: 14
                        )
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
        }
    }

    // MARK: - Banners

    private var offlineSnapshotBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.slash")
                .foregroundStyle(.secondary)
            Text("Offline Snapshot — showing locally cached editorial sections. Saved links will sync when online.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var coldStartNoticeBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles.rectangle.stack")
                .foregroundStyle(.secondary)
            Text("Personalization paused — showing editorial picks, external trending, and timeless classics.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Actions

    private func toggleOriginalReveal(for cardID: String) {
        if revealedOriginalCardIDs.contains(cardID) {
            revealedOriginalCardIDs.remove(cardID)
        } else {
            revealedOriginalCardIDs.insert(cardID)
        }
    }

    private func openCard(_ card: DiscoverCardItem) {
        let item = store.saveDiscoverCard(card)
        if usesSplitDetailSelection {
            store.selectedArticleID = item.id
        } else {
            pushedArticle = item
        }
    }
}

// MARK: - Editorial Card View

public struct DiscoverEditorialCardView: View {
    public let card: DiscoverCardItem
    public let isSaved: Bool
    public let showTranslation: Bool
    public let targetLanguage: SupportedLanguage
    public let onOpen: () -> Void
    public let onSave: () -> Void
    public let onToggleOriginal: () -> Void
    public let onNotInterested: (NotInterestedTarget) -> Void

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
        if showTranslation && hasTranslationAvailable, targetLanguage == .zhHans, let zh = card.translatedSummary {
            return zh
        }
        return card.summary
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            coverArtwork

            VStack(alignment: .leading, spacing: 10) {
                // Truthful recommendation reason row (zero fake scores)
                HStack(spacing: 6) {
                    Image(systemName: card.reasonKind.iconName)
                        .font(.caption2.weight(.semibold))
                    Text(card.reasonLabel)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)

                // Title
                Text(displayedTitle)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                // Machine-translation disclosure + one-tap original reveal
                if hasTranslationAvailable {
                    Button {
                        onToggleOriginal()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "globe")
                                .font(.caption2)
                            Text(
                                showTranslation
                                    ? "Translated from \(card.detectedLanguage.uppercased()) · Show Original"
                                    : "Showing Original (\(card.detectedLanguage.uppercased())) · Show \(targetLanguage.shortCode)"
                            )
                            .font(.caption2.weight(.medium))
                        }
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showTranslation ? "Reveal original title and summary" : "Show translated title and summary")
                }

                // Summary
                Text(displayedSummary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 2)

                // Metadata + One-tap Save to Queue
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.sourceName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("\(card.primaryAuthor) · \(card.readingTimeMinutes) min")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Button {
                        onSave()
                    } label: {
                        Label(
                            isSaved ? "Saved" : "Save",
                            systemImage: isSaved ? "checkmark.circle.fill" : "plus.circle"
                        )
                        .font(.caption.weight(.semibold))
                        .labelStyle(.titleAndIcon)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            isSaved
                                ? Color.green.opacity(0.14)
                                : Color.accentColor.opacity(0.12),
                            in: Capsule()
                        )
                        .foregroundStyle(isSaved ? .green : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isSaved ? "Saved to Queue" : "Save \(card.title) to Queue")
                }
            }
            .padding(14)
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture {
            onOpen()
        }
        .contextMenu {
            Button {
                onSave()
            } label: {
                Label(isSaved ? "In Queue" : "Save to Queue", systemImage: isSaved ? "checkmark.circle" : "books.vertical")
            }

            if hasTranslationAvailable {
                Button {
                    onToggleOriginal()
                } label: {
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
                    Label("This Article", systemImage: "hand.thumbsdown")
                }

                Button(role: .destructive) {
                    onNotInterested(.author(card.primaryAuthor))
                } label: {
                    Label("Author: \(card.primaryAuthor)", systemImage: "person.slash")
                }

                Button(role: .destructive) {
                    onNotInterested(.source(card.sourceDomain))
                } label: {
                    Label("Source: \(card.sourceDomain)", systemImage: "globe.badge.chevron.backward")
                }

                if let firstTopic = card.topics.first {
                    Button(role: .destructive) {
                        onNotInterested(.topic(firstTopic))
                    } label: {
                        Label("Topic: #\(firstTopic)", systemImage: "tag.slash")
                    }
                }
            } label: {
                Label("Not Interested", systemImage: "hand.thumbsdown")
            }
        }
    }

    /// Real artwork when `coverImageURL` is present, or restrained typographic publication masthead fallback.
    private var coverArtwork: some View {
        ZStack(alignment: .bottomLeading) {
            if let urlString = card.coverImageURL, let url = URL(string: urlString) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        typographicFallbackCover
                    }
                }
            } else {
                typographicFallbackCover
            }

            // Minimal legibility scrim only at bottom edge
            LinearGradient(
                colors: [.clear, Color.black.opacity(0.28)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 44)

            HStack {
                Text(card.sourceDomain.uppercased())
                    .font(.caption2.weight(.semibold))
                    .tracking(0.8)
                    .foregroundStyle(card.editorialTone.foregroundColor.opacity(0.9))
                Spacer()
                Text(card.detectedLanguage.uppercased())
                    .font(.caption2.monospaced().weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.22), in: Capsule())
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
        .frame(height: 112)
        .clipped()
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: 16,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: 16,
                style: .continuous
            )
        )
    }

    private var typographicFallbackCover: some View {
        ZStack(alignment: .topLeading) {
            card.editorialTone.backgroundColor
            Text(card.sourceName)
                .font(.system(.title3, design: .serif).weight(.semibold))
                .foregroundStyle(card.editorialTone.foregroundColor.opacity(0.88))
                .lineLimit(2)
                .padding(.horizontal, 14)
                .padding(.top, 14)
        }
    }
}

// MARK: - Section "See All" Drill-Down

private struct DiscoverSectionDetailView: View {
    let section: DiscoverSectionModel
    @Bindable var store: ReaderPodAppStore
    let usesSplitDetailSelection: Bool

    @State private var revealedOriginalIDs: Set<String> = []
    @State private var pushedArticle: LibraryItemViewModel? = nil

    private var shouldTranslate: Bool {
        store.languagePreferences.translateDiscoverCards
            && store.languagePreferences.preferredReadLanguage != .en
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                ForEach(section.items) { card in
                    DiscoverEditorialCardView(
                        card: card,
                        isSaved: store.isDiscoverCardSaved(card),
                        showTranslation: shouldTranslate && !revealedOriginalIDs.contains(card.id),
                        targetLanguage: store.languagePreferences.preferredReadLanguage,
                        onOpen: {
                            let item = store.saveDiscoverCard(card)
                            if usesSplitDetailSelection {
                                store.selectedArticleID = item.id
                            } else {
                                pushedArticle = item
                            }
                        },
                        onSave: { _ = store.saveDiscoverCard(card) },
                        onToggleOriginal: {
                            if revealedOriginalIDs.contains(card.id) {
                                revealedOriginalIDs.remove(card.id)
                            } else {
                                revealedOriginalIDs.insert(card.id)
                            }
                        },
                        onNotInterested: { target in
                            store.markNotInterested(target)
                        }
                    )
                }
            }
            .padding(20)
        }
        .navigationTitle(section.key.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $pushedArticle) { article in
            ArticleReaderView(item: article, store: store)
        }
    }
}

#Preview {
    NavigationStack {
        DiscoverView(store: ReaderPodAppStore.previewStore())
    }
}
