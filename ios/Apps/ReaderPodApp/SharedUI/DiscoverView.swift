import ReaderPodCore
import SwiftUI

/// Matter-style Editorial Discover feed:
/// Clean top-right Profile button only, per-card small gray eyebrow above rich full-bleed
/// editorial artwork cards with bottom gradient scrim, author, bold white serif title, and
/// 2-3 line excerpt, plus a full-width Staff Pick card with feedback menu and Similar Articles sheet.
public struct DiscoverView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var revealedOriginalCardIDs: Set<String> = []
    @State private var pushedArticle: LibraryItemViewModel? = nil
    @State private var similarArticlesSeed: DiscoverCardItem? = nil
    @State private var staffPickFeedback: StaffPickFeedback? = nil

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private enum StaffPickFeedback: String {
        case liked = "Liked"
        case loved = "Loved"
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var shouldShowTranslatedCards: Bool {
        store.languagePreferences.translateDiscoverCards
            && store.languagePreferences.preferredReadLanguage != .en
    }

    private var allVisibleCards: [DiscoverCardItem] {
        var seen: Set<String> = []
        var result: [DiscoverCardItem] = []
        for section in store.visibleDiscoverSections {
            for card in section.items where seen.insert(card.id).inserted {
                result.append(card)
            }
        }
        return result
    }

    private var staffPickCard: DiscoverCardItem? {
        if let classics = store.visibleDiscoverSections.first(where: { $0.key == .timelessClassics })?.items.first {
            return classics
        }
        if let trending = store.visibleDiscoverSections.first(where: { $0.key == .trending })?.items.first {
            return trending
        }
        let all = allVisibleCards
        return all.count > 1 ? all[1] : all.first
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 28) {
                    let sections = store.visibleDiscoverSections
                    if sections.isEmpty {
                        ContentUnavailableView {
                            Label("No Discover Items", systemImage: "safari")
                        } description: {
                            Text("You have hidden all current recommendations. Reset your feed to see fresh picks.")
                        } actions: {
                            Button("Reset Feed") {
                                store.resetPersonalization()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.top, 48)
                    } else {
                        ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                            discoverSectionView(section)

                            if index == 0, let staffPick = staffPickCard {
                                staffPickSectionView(staffPick)
                            }
                        }
                    }
                }
                .padding(.top, 8)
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
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $pushedArticle) { article in
            ArticleReaderView(item: article, store: store)
        }
        .sheet(item: $similarArticlesSeed) { seed in
            SimilarArticlesSheet(
                seedCard: seed,
                candidates: similarCards(for: seed),
                store: store,
                onOpen: { card in
                    similarArticlesSeed = nil
                    openCard(card)
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .toolbar {
            if #available(iOS 26.0, *) {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Discover")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Discover")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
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

    // MARK: - Section Carousel

    private func discoverSectionView(_ section: DiscoverSectionModel) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(section.key.title)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(section.items) { card in
                        DiscoverEditorialCardView(
                            card: card,
                            eyebrow: eyebrowText(for: card, in: section.key),
                            isSaved: store.isDiscoverCardSaved(card),
                            showTranslation: shouldShowTranslatedCards && !revealedOriginalCardIDs.contains(card.id),
                            targetLanguage: store.languagePreferences.preferredReadLanguage,
                            cardHeight: 325,
                            onOpen: { openCard(card) },
                            onSave: { _ = store.saveDiscoverCard(card) },
                            onToggleOriginal: { toggleOriginalReveal(for: card.id) },
                            onShowSimilar: { similarArticlesSeed = card },
                            onNotInterested: { target in
                                withAnimation(.snappy) {
                                    store.markNotInterested(target)
                                }
                            }
                        )
                        .containerRelativeFrame(
                            .horizontal,
                            count: horizontalSizeClass == .regular ? 12 : 10,
                            span: horizontalSizeClass == .regular ? 4 : 6,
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

    // MARK: - Full-Width Staff Pick

    private func staffPickSectionView(_ card: DiscoverCardItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Text("Staff Pick")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)

                if let feedback = staffPickFeedback {
                    Text(feedback.rawValue)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                }

                Spacer()

                Menu {
                    Button(role: .destructive) {
                        staffPickFeedback = nil
                        withAnimation(.snappy) {
                            store.markNotInterested(.article(card.id))
                        }
                    } label: {
                        Label("Not for me", systemImage: "hand.thumbsdown")
                    }

                    Button {
                        staffPickFeedback = .liked
                    } label: {
                        Label("Like", systemImage: "hand.thumbsup")
                    }

                    Button {
                        staffPickFeedback = .loved
                    } label: {
                        Label("Love", systemImage: "heart")
                    }

                    Divider()

                    Button {
                        similarArticlesSeed = card
                    } label: {
                        Label("Similar Articles", systemImage: "sparkles.rectangle.stack")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Staff Pick feedback")
            }
            .padding(.horizontal, 20)

            VStack(alignment: .leading, spacing: 10) {
                DiscoverEditorialCardView(
                    card: card,
                    eyebrow: nil,
                    isSaved: store.isDiscoverCardSaved(card),
                    showTranslation: shouldShowTranslatedCards && !revealedOriginalCardIDs.contains(card.id),
                    targetLanguage: store.languagePreferences.preferredReadLanguage,
                    cardHeight: 330,
                    onOpen: { openCard(card) },
                    onSave: { _ = store.saveDiscoverCard(card) },
                    onToggleOriginal: { toggleOriginalReveal(for: card.id) },
                    onShowSimilar: { similarArticlesSeed = card },
                    onNotInterested: { target in
                        withAnimation(.snappy) {
                            store.markNotInterested(target)
                        }
                    }
                )

                Button {
                    similarArticlesSeed = card
                } label: {
                    HStack(spacing: 6) {
                        Text("Similar Articles")
                            .font(.footnote.weight(.semibold))
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(.leading, 2)
            }
            .padding(.horizontal, 20)
        }
    }

    // MARK: - Helpers & Actions

    private func eyebrowText(for card: DiscoverCardItem, in sectionKey: DiscoverSectionKey) -> String {
        switch sectionKey {
        case .forYou, .becauseYouRead:
            return "Based on your history"
        case .favoriteAuthors:
            return "From your followed writers"
        case .trending:
            return "Popular this week"
        case .timelessClassics:
            return "Examined Life"
        case .topPicks:
            if let topic = card.topics.first, !topic.isEmpty {
                return topic.replacingOccurrences(of: "-", with: " ").capitalized
            }
            return card.sourceName
        }
    }

    private func similarCards(for seed: DiscoverCardItem) -> [DiscoverCardItem] {
        let seedTopics = Set(seed.topics.map { $0.lowercased() })
        return allVisibleCards
            .filter { $0.id != seed.id }
            .sorted { lhs, rhs in
                let lhsOverlap = Set(lhs.topics.map { $0.lowercased() }).intersection(seedTopics).count
                let rhsOverlap = Set(rhs.topics.map { $0.lowercased() }).intersection(seedTopics).count
                return lhsOverlap > rhsOverlap
            }
    }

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

// MARK: - Full-Bleed Editorial Artwork Card

public struct DiscoverEditorialCardView: View {
    public let card: DiscoverCardItem
    public let eyebrow: String?
    public let isSaved: Bool
    public let showTranslation: Bool
    public let targetLanguage: SupportedLanguage
    public let cardHeight: CGFloat
    public let onOpen: () -> Void
    public let onSave: () -> Void
    public let onToggleOriginal: () -> Void
    public let onShowSimilar: () -> Void
    public let onNotInterested: (NotInterestedTarget) -> Void

    public init(
        card: DiscoverCardItem,
        eyebrow: String? = nil,
        isSaved: Bool,
        showTranslation: Bool,
        targetLanguage: SupportedLanguage,
        cardHeight: CGFloat = 300,
        onOpen: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onToggleOriginal: @escaping () -> Void,
        onShowSimilar: @escaping () -> Void = {},
        onNotInterested: @escaping (NotInterestedTarget) -> Void
    ) {
        self.card = card
        self.eyebrow = eyebrow
        self.isSaved = isSaved
        self.showTranslation = showTranslation
        self.targetLanguage = targetLanguage
        self.cardHeight = cardHeight
        self.onOpen = onOpen
        self.onSave = onSave
        self.onToggleOriginal = onToggleOriginal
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
        if showTranslation && hasTranslationAvailable, targetLanguage == .zhHans, let zh = card.translatedSummary {
            return zh
        }
        return card.summary
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let eyebrow, !eyebrow.isEmpty {
                Text(eyebrow)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            ZStack(alignment: .bottomLeading) {
                artworkLayer

                // Smooth bottom legibility scrim
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: Color.black.opacity(0.24), location: 0.42),
                        .init(color: Color.black.opacity(0.68), location: 0.74),
                        .init(color: Color.black.opacity(0.88), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack(alignment: .leading, spacing: 6) {
                    Text(card.primaryAuthor)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.86))
                        .lineLimit(1)

                    Text(displayedTitle)
                        .font(.system(.title2, design: .serif).weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(displayedSummary)
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.84))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
                .padding(18)
            }
            .frame(height: cardHeight)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.10), radius: 12, x: 0, y: 6)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            onOpen()
        }
        .contextMenu {
            Button {
                onSave()
            } label: {
                Label(
                    isSaved ? "In Queue" : "Save to Queue",
                    systemImage: isSaved ? "checkmark.circle" : "square.3.layers.3d.top.filled"
                )
            }

            Button {
                onShowSimilar()
            } label: {
                Label("Similar Articles", systemImage: "sparkles.rectangle.stack")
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

    @ViewBuilder
    private var artworkLayer: some View {
        if let urlString = card.coverImageURL, let url = URL(string: urlString) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFill()
                default:
                    EditorialArtworkBackdrop(tone: card.editorialTone, seed: card.id)
                }
            }
        } else {
            EditorialArtworkBackdrop(tone: card.editorialTone, seed: card.id)
        }
    }
}

/// Atmospheric full-bleed editorial gradient backdrop used when an article has no remote cover photograph.
private struct EditorialArtworkBackdrop: View {
    let tone: EditorialCoverTone
    let seed: String

    private var palette: (top: Color, mid: Color, accent: Color, glow: Color) {
        switch tone {
        case .slate:
            return (
                Color(red: 0.16, green: 0.21, blue: 0.30),
                Color(red: 0.25, green: 0.31, blue: 0.42),
                Color(red: 0.46, green: 0.56, blue: 0.68),
                Color(red: 0.72, green: 0.78, blue: 0.86)
            )
        case .warmPaper:
            return (
                Color(red: 0.48, green: 0.39, blue: 0.30),
                Color(red: 0.66, green: 0.55, blue: 0.42),
                Color(red: 0.80, green: 0.69, blue: 0.54),
                Color(red: 0.94, green: 0.87, blue: 0.75)
            )
        case .deepInk:
            return (
                Color(red: 0.10, green: 0.12, blue: 0.18),
                Color(red: 0.18, green: 0.22, blue: 0.32),
                Color(red: 0.34, green: 0.38, blue: 0.52),
                Color(red: 0.58, green: 0.62, blue: 0.76)
            )
        case .sage:
            return (
                Color(red: 0.14, green: 0.27, blue: 0.23),
                Color(red: 0.24, green: 0.42, blue: 0.35),
                Color(red: 0.44, green: 0.60, blue: 0.50),
                Color(red: 0.74, green: 0.84, blue: 0.76)
            )
        case .terracotta:
            return (
                Color(red: 0.38, green: 0.18, blue: 0.16),
                Color(red: 0.58, green: 0.30, blue: 0.22),
                Color(red: 0.76, green: 0.48, blue: 0.32),
                Color(red: 0.92, green: 0.72, blue: 0.54)
            )
        case .navy:
            return (
                Color(red: 0.09, green: 0.17, blue: 0.31),
                Color(red: 0.16, green: 0.30, blue: 0.48),
                Color(red: 0.32, green: 0.49, blue: 0.66),
                Color(red: 0.64, green: 0.78, blue: 0.90)
            )
        }
    }

    var body: some View {
        let colors = palette
        let hash = abs(seed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) })
        let glowX: CGFloat = (hash % 2 == 0) ? 0.78 : 0.24

        ZStack {
            LinearGradient(
                colors: [colors.top, colors.mid, colors.top.opacity(0.95)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [colors.glow.opacity(0.55), colors.accent.opacity(0.22), .clear],
                center: UnitPoint(x: glowX, y: 0.22),
                startRadius: 12,
                endRadius: 210
            )

            RadialGradient(
                colors: [colors.accent.opacity(0.35), .clear],
                center: UnitPoint(x: 1.0 - glowX, y: 0.58),
                startRadius: 20,
                endRadius: 190
            )
        }
    }
}

// MARK: - Similar Articles Sheet

private struct SimilarArticlesSheet: View {
    let seedCard: DiscoverCardItem
    let candidates: [DiscoverCardItem]
    @Bindable var store: ReaderPodAppStore
    let onOpen: (DiscoverCardItem) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(candidates) { card in
                        HStack(alignment: .top, spacing: 12) {
                            EditorialArtworkBackdrop(tone: card.editorialTone, seed: card.id)
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                            VStack(alignment: .leading, spacing: 4) {
                                Text(card.title)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)

                                Text("\(card.primaryAuthor) · \(card.readingTimeMinutes) min")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 8)

                            Button {
                                _ = store.saveDiscoverCard(card)
                            } label: {
                                let saved = store.isDiscoverCardSaved(card)
                                Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                                    .font(.title3)
                                    .foregroundStyle(saved ? .green : .secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(store.isDiscoverCardSaved(card) ? "Saved in Queue" : "Save to Queue")
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            onOpen(card)
                        }
                        .listRowSeparator(.hidden)
                    }
                } header: {
                    Text("Related to \"\(seedCard.title)\"")
                        .textCase(nil)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme))
            .navigationTitle("Similar Articles")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("Close")
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        DiscoverView(store: ReaderPodAppStore.previewStore())
    }
}
