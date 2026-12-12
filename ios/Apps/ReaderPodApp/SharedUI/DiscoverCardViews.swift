import ReaderPodCore
import SwiftUI

// MARK: - Dynamic Aspect-Ratio Editorial Row Planner

public enum DiscoverAdaptiveRow: Identifiable, Equatable, Sendable {
    case wideFeature(card: DiscoverCardItem, aspectRatio: CGFloat, isLeadHero: Bool)
    case editorialPair(left: DiscoverCardItem, right: DiscoverCardItem, tileAspectRatio: CGFloat)
    case editorialTrio(first: DiscoverCardItem, second: DiscoverCardItem, third: DiscoverCardItem, tileAspectRatio: CGFloat)

    public var id: String {
        switch self {
        case .wideFeature(let card, _, _):
            return "wide-\(card.id)"
        case .editorialPair(let left, let right, _):
            return "pair-\(left.id)-\(right.id)"
        case .editorialTrio(let first, let second, let third, _):
            return "trio-\(first.id)-\(second.id)-\(third.id)"
        }
    }
}

public enum DiscoverAdaptiveLayoutPlanner {
    /// Plans a dynamic, aspect-ratio-aware editorial layout for a section's cards:
    /// - Wide / panoramic covers (e.g. X Articles `2.5:1`, `2:1` editorial banners) get full-width wide cards
    ///   so horizontal artwork and embedded text are never sliced off in narrow boxes.
    /// - Square, standard, and portrait covers pair cleanly into Matter-style 2-column (iPhone) or 3-column (iPad) grids,
    ///   adapting tile aspect ratio per row (`0.85` portrait, `1.0` square, `1.28` landscape pair).
    /// - Never emits an orphaned single-column tile: any odd trailing card promotes to a balanced full-width feature.
    public static func planRows(
        cards: [DiscoverCardItem],
        sectionSlug: String,
        isRegularWidth: Bool
    ) -> [DiscoverAdaptiveRow] {
        guard !cards.isEmpty else { return [] }

        var remaining = cards
        var rows: [DiscoverAdaptiveRow] = []

        // Promote a lead hero feature at the top of Top Picks (preferring a wide standout if present among top 3)
        if sectionSlug == "top_picks", !remaining.isEmpty {
            let leadIndex = remaining.prefix(3).firstIndex(where: \.isWideBannerArtwork) ?? 0
            let leadCard = remaining.remove(at: leadIndex)
            let leadRatio = clampedWideAspectRatio(for: leadCard, minRatio: 1.55, maxRatio: 2.5)
            rows.append(.wideFeature(card: leadCard, aspectRatio: leadRatio, isLeadHero: true))
        }

        let groupSize = isRegularWidth ? 3 : 2
        var standardBuffer: [DiscoverCardItem] = []

        func flushBufferIfFull() {
            while standardBuffer.count >= groupSize {
                if groupSize == 3 {
                    let a = standardBuffer.removeFirst()
                    let b = standardBuffer.removeFirst()
                    let c = standardBuffer.removeFirst()
                    let ratio = adaptiveTileAspectRatio(for: [a, b, c])
                    rows.append(.editorialTrio(first: a, second: b, third: c, tileAspectRatio: ratio))
                } else {
                    let left = standardBuffer.removeFirst()
                    let right = standardBuffer.removeFirst()
                    let ratio = adaptiveTileAspectRatio(for: [left, right])
                    rows.append(.editorialPair(left: left, right: right, tileAspectRatio: ratio))
                }
            }
        }

        for card in remaining {
            if card.isWideBannerArtwork {
                flushBufferIfFull()
                let wideRatio = clampedWideAspectRatio(for: card, minRatio: 1.75, maxRatio: 2.5)
                rows.append(.wideFeature(card: card, aspectRatio: wideRatio, isLeadHero: false))
            } else {
                standardBuffer.append(card)
                flushBufferIfFull()
            }
        }

        // Flush any remaining buffered standard cards cleanly without creating a lonely orphan tile
        if standardBuffer.count == 2 {
            let left = standardBuffer[0]
            let right = standardBuffer[1]
            rows.append(.editorialPair(left: left, right: right, tileAspectRatio: adaptiveTileAspectRatio(for: [left, right])))
        } else if standardBuffer.count == 1 {
            let single = standardBuffer[0]
            let ratio = clampedWideAspectRatio(for: single, minRatio: 1.45, maxRatio: 1.85)
            rows.append(.wideFeature(card: single, aspectRatio: ratio, isLeadHero: false))
        }

        return rows
    }

    public static func clampedWideAspectRatio(
        for card: DiscoverCardItem,
        minRatio: CGFloat,
        maxRatio: CGFloat
    ) -> CGFloat {
        let natural = CGFloat(card.preferredArtworkAspectRatio)
        return min(maxRatio, max(minRatio, natural))
    }

    public static func adaptiveTileAspectRatio(for group: [DiscoverCardItem]) -> CGFloat {
        guard !group.isEmpty else { return 1.0 }
        let ratios = group.map(\.preferredArtworkAspectRatio)
        if ratios.allSatisfy({ $0 < 0.92 }) {
            return 0.85
        }
        if ratios.allSatisfy({ $0 >= 1.38 }) {
            return 1.28
        }
        return 1.0
    }
}

// MARK: - Matter-Style Unobstructed Editorial Cards (Image Above Text)

public struct DiscoverEditorialCardView: View {
    public enum PresentationStyle: Sendable {
        case wideFeature(aspectRatio: CGFloat, isLeadHero: Bool)
        case gridTile(aspectRatio: CGFloat)
    }

    public let card: DiscoverCardItem
    public let style: PresentationStyle
    public let sectionSlug: String
    public let isSaved: Bool
    public let showTranslation: Bool
    public let canToggleTranslation: Bool
    public let targetLanguage: SupportedLanguage
    public let onOpen: () -> Void
    public let onSave: () -> Void
    public let onToggleOriginal: () -> Void
    public let onLike: (() -> Void)?
    public let onShowSimilar: () -> Void
    public let onNotInterested: (NotInterestedTarget) -> Void
    public let onCoverFailed: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public init(
        card: DiscoverCardItem,
        style: PresentationStyle,
        sectionSlug: String = "top_picks",
        isSaved: Bool,
        showTranslation: Bool,
        canToggleTranslation: Bool = true,
        targetLanguage: SupportedLanguage,
        onOpen: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onToggleOriginal: @escaping () -> Void,
        onLike: (() -> Void)? = nil,
        onShowSimilar: @escaping () -> Void = {},
        onNotInterested: @escaping (NotInterestedTarget) -> Void,
        onCoverFailed: (() -> Void)? = nil
    ) {
        self.card = card
        self.style = style
        self.sectionSlug = sectionSlug
        self.isSaved = isSaved
        self.showTranslation = showTranslation
        self.canToggleTranslation = canToggleTranslation
        self.targetLanguage = targetLanguage
        self.onOpen = onOpen
        self.onSave = onSave
        self.onToggleOriginal = onToggleOriginal
        self.onLike = onLike
        self.onShowSimilar = onShowSimilar
        self.onNotInterested = onNotInterested
        self.onCoverFailed = onCoverFailed
    }

    private var isWideFeature: Bool {
        if case .wideFeature = style { return true }
        return false
    }

    private var isLeadHero: Bool {
        if case .wideFeature(_, let lead) = style { return lead }
        return false
    }

    private var artworkAspectRatio: CGFloat {
        switch style {
        case .wideFeature(let ratio, _): return ratio
        case .gridTile(let ratio): return ratio
        }
    }

    private var artworkCornerRadius: CGFloat {
        isWideFeature ? DesignTokens.Radius.lg : DesignTokens.Radius.md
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

    nonisolated static func compactSourceLabel(for card: DiscoverCardItem) -> String {
        let author = card.authors.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let publisher = (card.publisherSiteName?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 }
        let source = publisher ?? card.sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = source.isEmpty ? card.sourceDomain.trimmingCharacters(in: .whitespacesAndNewlines) : source

        guard !author.isEmpty else {
            return resolvedSource.isEmpty ? card.primaryAuthor : resolvedSource
        }
        guard !resolvedSource.isEmpty,
              resolvedSource.caseInsensitiveCompare(author) != .orderedSame,
              !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: author, domain: card.sourceDomain)
        else {
            return author
        }
        return "\(resolvedSource) · \(author)"
    }

    private var compactSourceLabel: String {
        Self.compactSourceLabel(for: card)
    }

    // The feed may list two preferences. Show one that actually applies to this card.
    static func compactTopicReason(_ label: String, topics: [String]) -> String? {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prefix = ["Matches ", "In "].first(where: { trimmed.lowercased().hasPrefix($0.lowercased()) }) else {
            return nil
        }
        let parts = String(trimmed.dropFirst(prefix.count)).components(separatedBy: " & ")
        guard parts.count > 1 else { return trimmed }
        guard let match = parts.first(where: { part in
            topics.contains { $0.caseInsensitiveCompare(part) == .orderedSame }
        }) else { return nil }
        return prefix + match
    }

    private var badgeDescriptor: (icon: String, text: String, tint: Color)? {
        let trimmed = card.reasonLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let host = AuthorIdentityMatcher.normalizedDomain(from: card.sourceDomain)

        if AuthorIdentityMatcher.isXHost(host) {
            return ("flame", "Trending on X", .indigo)
        }
        if host == "podcasts.apple.com" || host == "open.spotify.com" {
            return ("headphones", "Podcast Episode", .purple)
        }
        if sectionSlug == "deep_reads" || card.reasonKind == .timelessClassic {
            return ("book.pages", "Deep Read", .teal)
        }
        if sectionSlug == "five_min_reads" || lower.contains("5-min") {
            return ("bolt", "5-Min Read", .orange)
        }
        if sectionSlug == "rising" || card.reasonKind == .externalTrending {
            return ("flame.fill", "Fresh Pick", .orange)
        }
        if let topic = Self.compactTopicReason(trimmed, topics: card.topics) {
            return ("sparkle", topic, .purple)
        }
        if sectionSlug == "top_picks" && isLeadHero {
            return ("star.fill", "Top Pick", .purple)
        }
        return nil
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            // 1. Unobstructed artwork framed cleanly to its natural orientation
            Button(action: onOpen) {
                FixedAspectImage(
                    url: card.coverImageURL.flatMap(URL.init(string:)),
                    aspectRatio: artworkAspectRatio,
                    cornerRadius: artworkCornerRadius,
                    contentMode: .fill,
                    onFailure: onCoverFailed,
                    placeholder: {
                        DiscoverImageSkeletonView()
                    },
                    failure: {
                        DesignTokens.Colors.groupedSurface
                    }
                )
                .overlay(
                    RoundedRectangle(cornerRadius: artworkCornerRadius, style: .continuous)
                        .strokeBorder(
                            DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: colorSchemeContrast),
                            lineWidth: colorSchemeContrast == .increased
                                ? DesignTokens.Border.highContrast
                                : DesignTokens.Border.hairline
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: artworkCornerRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(displayedTitle)")
            .contextMenu { cardMenuItems }

            // 2. Clean typography directly below artwork (zero muddy gradient overlays)
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Button(action: onOpen) {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Text(displayedTitle)
                            .font(isWideFeature ? .title3.weight(.bold) : .subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(isWideFeature ? 3 : 3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if isWideFeature && !displayedSummary.isEmpty {
                            Text(displayedSummary)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { cardMenuItems }

                // 3. Matter-style Frame-0 author portrait / source favicon + reading time + compact actions row
                HStack(spacing: 4) {
                    let resolvedCardAvatarURL = card.authorAvatarURL.flatMap(URL.init(string:))
                        ?? AuthorAvatarCache.url(
                            authorID: card.primaryAuthorID,
                            itemID: card.articleID,
                            authorName: card.primaryAuthor,
                            domain: card.sourceDomain
                        )
                    let isIndividualWriterByline = resolvedCardAvatarURL != nil
                        || (!card.authors.isEmpty
                            && !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: card.primaryAuthor, domain: card.sourceDomain))
                    if isIndividualWriterByline {
                        AuthorPortraitAvatarView(
                            authorName: card.primaryAuthor,
                            domain: card.sourceDomain,
                            avatarURL: resolvedCardAvatarURL,
                            authorID: card.primaryAuthorID,
                            size: 16,
                            cornerRadius: 8,
                            isCircular: true
                        )
                        .padding(.trailing, 2)
                    } else {
                        SourceFaviconView(
                            domain: card.sourceDomain,
                            fallbackTitle: compactSourceLabel,
                            artworkURL: nil,
                            size: 16,
                            cornerRadius: 4,
                            isCircular: false,
                            preferSiteIconOnly: true
                        )
                        .padding(.trailing, 2)
                    }

                    Text(compactSourceLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text("· \(max(1, card.readingTimeMinutes)) min")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .fixedSize()

                    Spacer(minLength: 2)

                    if isWideFeature {
                        Button(action: onSave) {
                            Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isSaved ? .primary : .secondary)
                                .frame(minWidth: 36, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, -12)
                        .accessibilityLabel(isSaved ? "Remove \(card.title) from Queue" : "Save \(card.title) to Queue")
                    }

                    Menu {
                        cardMenuItems
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 32, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .padding(.vertical, -12)
                    .padding(.trailing, -4)
                    .accessibilityIdentifier("discover.card.moreOptions")
                    .accessibilityLabel("More options for \(card.title)")
                }
                .padding(.top, 2)

                // 4. Restrained semantic editorial pill (Matter-style tinted badge below metadata)
                if let badge = badgeDescriptor {
                    HStack(spacing: 4) {
                        Image(systemName: badge.icon)
                            .font(.caption2.weight(.semibold))
                            .accessibilityHidden(true)
                        Text(badge.text)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(badge.tint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        badge.tint.opacity(colorScheme == .dark ? 0.18 : 0.11),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .padding(.top, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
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

            if !card.authors.isEmpty {
                Button(role: .destructive) {
                    onNotInterested(.author(card.primaryAuthor))
                } label: {
                    Label("Less from \(card.primaryAuthor)", systemImage: "person.slash")
                }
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

// MARK: - Subtle Apple HIG Shimmer Skeleton

public struct DiscoverImageSkeletonView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shimmerPhase: CGFloat = -1.0

    public init() {}

    public var body: some View {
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
