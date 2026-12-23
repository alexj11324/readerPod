import ReaderPodCore
import SwiftUI

// MARK: - Dynamic Aspect-Ratio Editorial Row Planner

public enum DiscoverAdaptiveRow: Identifiable, Equatable, Sendable {
    case wideFeature(card: DiscoverCardItem, aspectRatio: CGFloat, isLeadHero: Bool)
    case editorialPair(left: DiscoverCardItem, right: DiscoverCardItem, tileAspectRatio: CGFloat)
    case editorialTrio(first: DiscoverCardItem, second: DiscoverCardItem, third: DiscoverCardItem, tileAspectRatio: CGFloat)
    case editorialText(card: DiscoverCardItem)

    public var id: String {
        switch self {
        case .wideFeature(let card, _, _):
            return "wide-\(card.id)"
        case .editorialPair(let left, let right, _):
            return "pair-\(left.id)-\(right.id)"
        case .editorialTrio(let first, let second, let third, _):
            return "trio-\(first.id)-\(second.id)-\(third.id)"
        case .editorialText(let card):
            return "text-\(card.id)"
        }
    }
}

public enum DiscoverAdaptiveLayoutPlanner {
    /// Plans a dynamic, aspect-ratio-aware mixed editorial layout for a section's cards:
    /// - Hero wide feature & 2-up/3-up photo grid slots prioritize cards with a valid `coverImageURL`
    ///   so visual slots retain crisp magazine photography without fake colored placeholder boxes.
    /// - Wide / panoramic covers (e.g. X Articles `2.5:1`, `2:1` editorial banners) get full-width wide cards
    ///   so horizontal artwork and embedded text are never sliced off in narrow boxes.
    /// - Coverless articles (`!card.hasValidCoverImageURL`) are NEVER dropped and NEVER placed into
    ///   photo grid boxes — they route to full-width `.editorialText` rows (NYT / Substack editorial pattern).
    /// - Never emits an orphaned single-column photo tile: any odd trailing visual card promotes cleanly.
    public static func planRows(
        cards: [DiscoverCardItem],
        sectionSlug: String,
        isRegularWidth: Bool,
        isAccessibilitySize: Bool = false
    ) -> [DiscoverAdaptiveRow] {
        guard !cards.isEmpty else { return [] }

        var visualRemaining = cards.filter(\.hasValidCoverImageURL)
        let textOnlyCards = cards.filter { !$0.hasValidCoverImageURL }
        var rows: [DiscoverAdaptiveRow] = []

        // Promote a lead hero feature at the top of Top Picks from visual cards
        // (preferring a wide standout if present among the top 3 visual cards).
        if sectionSlug == "top_picks", !visualRemaining.isEmpty {
            let leadIndex = visualRemaining.prefix(3).firstIndex(where: \.isWideBannerArtwork) ?? 0
            let leadCard = visualRemaining.remove(at: leadIndex)
            let leadRatio = clampedWideAspectRatio(for: leadCard, minRatio: 1.55, maxRatio: 2.5)
            rows.append(.wideFeature(card: leadCard, aspectRatio: leadRatio, isLeadHero: true))
        }

        // Collapse compact multi-column grids to single-column under Accessibility Dynamic Type (AX1–AX5)
        // so headlines, publisher names, and badges never crush to 1–2 characters; cap regular-width iPad grids at 2-up.
        if isAccessibilitySize && !isRegularWidth {
            for card in visualRemaining {
                let ratio = card.isWideBannerArtwork
                    ? clampedWideAspectRatio(for: card, minRatio: 1.75, maxRatio: 2.5)
                    : clampedWideAspectRatio(for: card, minRatio: 1.45, maxRatio: 1.85)
                rows.append(.wideFeature(card: card, aspectRatio: ratio, isLeadHero: false))
            }
            for textCard in textOnlyCards {
                rows.append(.editorialText(card: textCard))
            }
            return rows
        }

        let groupSize = isRegularWidth ? (isAccessibilitySize ? 2 : 3) : 2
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

        for card in visualRemaining {
            if card.isWideBannerArtwork {
                flushBufferIfFull()
                let wideRatio = clampedWideAspectRatio(for: card, minRatio: 1.75, maxRatio: 2.5)
                rows.append(.wideFeature(card: card, aspectRatio: wideRatio, isLeadHero: false))
            } else {
                standardBuffer.append(card)
                flushBufferIfFull()
            }
        }

        // Flush any remaining buffered standard visual cards cleanly without creating a lonely orphan tile.
        if standardBuffer.count == 2 {
            let left = standardBuffer[0]
            let right = standardBuffer[1]
            rows.append(.editorialPair(left: left, right: right, tileAspectRatio: adaptiveTileAspectRatio(for: [left, right])))
        } else if standardBuffer.count == 1 {
            let single = standardBuffer[0]
            let ratio = clampedWideAspectRatio(for: single, minRatio: 1.45, maxRatio: 1.85)
            rows.append(.wideFeature(card: single, aspectRatio: ratio, isLeadHero: false))
        }

        // Route coverless articles to full-width editorial text rows (zero empty image boxes).
        for textCard in textOnlyCards {
            rows.append(.editorialText(card: textCard))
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

// MARK: - Editorial cards with artwork above the text

public struct DiscoverEditorialCardView: View {
    public enum PresentationStyle: Sendable {
        case wideFeature(aspectRatio: CGFloat, isLeadHero: Bool)
        case gridTile(aspectRatio: CGFloat)
        case editorialText
    }

    public let card: DiscoverCardItem
    public let style: PresentationStyle
    public let sectionSlug: String
    public let isSaved: Bool
    public let onOpen: () -> Void
    public let onSave: () -> Void
    public let onLike: (() -> Void)?
    public let onShowSimilar: () -> Void
    public let onNotInterested: (NotInterestedTarget) -> Void
    public let onCoverFailed: (() -> Void)?
    public let coverRetryEpoch: Int
    private let isLoading: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(
        card: DiscoverCardItem,
        style: PresentationStyle,
        sectionSlug: String = "top_picks",
        isSaved: Bool,
        onOpen: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onLike: (() -> Void)? = nil,
        onShowSimilar: @escaping () -> Void = {},
        onNotInterested: @escaping (NotInterestedTarget) -> Void,
        onCoverFailed: (() -> Void)? = nil,
        coverRetryEpoch: Int = 0,
        isLoading: Bool = false
    ) {
        self.card = card
        self.style = style
        self.sectionSlug = sectionSlug
        self.isSaved = isSaved
        self.onOpen = onOpen
        self.onSave = onSave
        self.onLike = onLike
        self.onShowSimilar = onShowSimilar
        self.onNotInterested = onNotInterested
        self.onCoverFailed = onCoverFailed
        self.coverRetryEpoch = coverRetryEpoch
        self.isLoading = isLoading
    }

    private var isWideFeature: Bool {
        if case .wideFeature = style { return true }
        return false
    }

    private var isEditorialText: Bool {
        if case .editorialText = style { return true }
        return false
    }

    private var isGridTile: Bool {
        if case .gridTile = style { return true }
        return false
    }

    private var isLeadHero: Bool {
        if case .wideFeature(_, let lead) = style { return lead }
        return false
    }

    nonisolated static func showsInlineMoreOptionsButton(for style: PresentationStyle) -> Bool {
        switch style {
        case .wideFeature, .editorialText:
            return true
        case .gridTile:
            return false
        }
    }

    nonisolated static func headlineToMetadataSpacing(for style: PresentationStyle) -> CGFloat {
        switch style {
        case .gridTile:
            return DesignTokens.Spacing.xs
        case .wideFeature, .editorialText:
            return DesignTokens.Spacing.sm
        }
    }

    static func gridTileAccessibilityActionTitles(
        for card: DiscoverCardItem,
        isSaved: Bool,
        hasLikeAction: Bool
    ) -> [String] {
        var titles = [
            isSaved ? String(localized: "Remove from Queue") : String(localized: "Save to Queue")
        ]
        if hasLikeAction {
            titles.append(String(localized: "Recommend More Like This"))
        }
        titles.append(String(localized: "Browse Similar Articles"))
        titles.append(String(localized: "Hide This Article"))
        if !card.authors.isEmpty {
            titles.append(String(localized: "Less from \(card.primaryAuthor)"))
        }
        titles.append(String(localized: "Less from \(card.sourceDomain)"))
        return titles
    }

    private var artworkAspectRatio: CGFloat {
        switch style {
        case .wideFeature(let ratio, _): return ratio
        case .gridTile(let ratio): return ratio
        case .editorialText: return 1.6
        }
    }

    private var artworkCornerRadius: CGFloat {
        isWideFeature ? DesignTokens.Radius.lg : DesignTokens.Radius.md
    }

    private var displayedTitle: String {
        card.title
    }

    private var displayedSummary: String {
        DiscoverView.nonDuplicatedSummary(card.summary, title: displayedTitle)
    }

    nonisolated static func compactSourceLabel(for card: DiscoverCardItem) -> String {
        let author = card.authors.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let publisher = (card.publisherSiteName?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 }
        let source = publisher ?? card.sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = source.isEmpty ? card.sourceDomain.trimmingCharacters(in: .whitespacesAndNewlines) : source

        return resolvedSource.isEmpty ? (author.isEmpty ? card.primaryAuthor : author) : resolvedSource
    }

    private var compactSourceLabel: String {
        Self.compactSourceLabel(for: card)
    }

    private var cardAccessibilityLabel: String {
        if card.readingTimeMinutes > 0 {
            return String(localized: "\(displayedTitle), \(compactSourceLabel), \(card.readingTimeMinutes) min")
        }
        return "\(displayedTitle), \(compactSourceLabel)"
    }

    private var badgeDescriptor: (icon: String, text: String, tint: Color)? {
        let trimmed = card.reasonLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let host = AuthorIdentityMatcher.normalizedDomain(from: card.sourceDomain)

        if AuthorIdentityMatcher.isXHost(host), card.reasonKind == .externalTrending {
            return ("flame", String(localized: "Trending on X"), .indigo)
        }
        if card.isPodcast {
            return ("headphones", String(localized: "Podcast Episode"), .purple)
        }
        if sectionSlug == "deep_reads" || card.reasonKind == .timelessClassic {
            return ("book.pages", String(localized: "Deep Read"), .teal)
        }
        if (sectionSlug == "five_min_reads" || lower.contains("5-min")), card.qualifiesForFiveMinuteReads {
            return ("bolt", String(localized: "5-Min Read"), .orange)
        }
        if sectionSlug == "rising" || card.reasonKind == .externalTrending {
            return ("flame.fill", String(localized: "Fresh Pick"), .orange)
        }
        if (card.reasonKind == .topicMatch && !trimmed.isEmpty) || lower.hasPrefix("matches ") || lower.hasPrefix("in ") {
            return ("sparkle", trimmed, .purple)
        }
        if sectionSlug == "top_picks" && isLeadHero {
            return ("star.fill", String(localized: "Top Story"), .purple)
        }
        return nil
    }

    public var body: some View {
        if isEditorialText {
            editorialTextCardBody
        } else if isGridTile {
            gridTileCardBody
        } else {
            wideFeatureCardBody
        }
    }

    /// Full-width NYT / Substack editorial text card for coverless articles (zero fake image boxes).
    private var editorialTextCardBody: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                SourceFaviconView(
                    domain: card.sourceDomain,
                    fallbackTitle: compactSourceLabel,
                    artworkURL: card.publisherIconURL.flatMap(AuthorDirectory.validHTTPURL)
                        ?? card.publisherLogoURL.flatMap(AuthorDirectory.validHTTPURL),
                    size: 20,
                    cornerRadius: 5,
                    preferSiteIconOnly: false
                )

                VStack(alignment: .leading, spacing: 1) {
                    Text(compactSourceLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let author = card.authors.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !author.isEmpty,
                       author.caseInsensitiveCompare(compactSourceLabel) != .orderedSame {
                        Text(
                            card.readingTimeMinutes > 0
                                ? String(localized: "\(author) · \(card.readingTimeMinutes) min")
                                : author
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    } else if card.readingTimeMinutes > 0 {
                        Text("\(card.readingTimeMinutes) min")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: DesignTokens.Spacing.xs)

                bookmarkActionButton
                moreOptionsMenuButton
            }

            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    Text(displayedTitle)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !displayedSummary.isEmpty {
                        Text(displayedSummary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if let badge = badgeDescriptor {
                        badgePill(badge)
                            .padding(.top, DesignTokens.Spacing.xs)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(cardAccessibilityLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("discover.card.\(card.id)")
            .contextMenu { cardMenuItems }

            Divider()
                .padding(.top, DesignTokens.Spacing.sm)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// Compact 2-up / 3-up photo grid tile: full card is one tappable button with natural-height
    /// metadata (~16pt), long-press context menu, and VoiceOver custom actions so publication names
    /// use full card width and vertical rhythm stays tight on the 4/8pt grid.
    private var gridTileCardBody: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: Self.headlineToMetadataSpacing(for: style)) {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    artworkView
                    headlineStack
                }

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        metadataIdentityItems
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if let badge = badgeDescriptor {
                        badgePill(badge)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(cardAccessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("discover.card.\(card.id)")
        .modifier(
            DiscoverGridTileAccessibilityActionsModifier(
                card: card,
                isSaved: isSaved,
                onSave: onSave,
                onLike: onLike,
                onShowSimilar: onShowSimilar,
                onNotInterested: onNotInterested
            )
        )
        .contextMenu { cardMenuItems }
    }

    private var wideFeatureCardBody: some View {
        VStack(alignment: .leading, spacing: Self.headlineToMetadataSpacing(for: style)) {
            // Single merged VoiceOver button covering artwork + headline + summary (no double-focus).
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    artworkView
                    headlineStack
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(cardAccessibilityLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("discover.card.\(card.id)")
            .contextMenu { cardMenuItems }

            // Publication identity, reading time, and >= 44x44pt actions (no negative padding overlap)
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                if dynamicTypeSize.isAccessibilitySize {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        metadataIdentityItems
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            if let badge = badgeDescriptor {
                                badgePill(badge)
                            }

                            Spacer(minLength: DesignTokens.Spacing.xs)

                            bookmarkActionButton
                            moreOptionsMenuButton
                        }

                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                            if let badge = badgeDescriptor {
                                badgePill(badge)
                            }

                            HStack(spacing: DesignTokens.Spacing.xs) {
                                bookmarkActionButton
                                moreOptionsMenuButton
                                Spacer(minLength: 0)
                            }
                        }
                    }
                } else {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        metadataIdentityItems

                        Spacer(minLength: 2)

                        bookmarkActionButton
                        moreOptionsMenuButton
                    }

                    // Tinted category badge below the article metadata
                    if let badge = badgeDescriptor {
                        badgePill(badge)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var artworkView: some View {
        Group {
            if isLoading {
                RoundedRectangle(cornerRadius: artworkCornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                    .aspectRatio(artworkAspectRatio, contentMode: .fit)
            } else {
                FixedAspectImage(
                    url: card.coverImageURL.flatMap(URL.init(string:)),
                    refererURL: ImageRefererPolicy.originReferer(forArticleURLString: card.canonicalURL),
                    aspectRatio: artworkAspectRatio,
                    cornerRadius: artworkCornerRadius,
                    contentMode: .fill,
                    onFailure: onCoverFailed,
                    placeholder: {
                        DiscoverImageSkeletonView()
                    },
                    failure: {
                        DiscoverRuntimeCoverFallbackView(
                            card: card,
                            sourceLabel: compactSourceLabel,
                            isWide: isWideFeature
                        )
                    }
                )
                .id(coverRetryEpoch)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: artworkCornerRadius, style: .continuous)
                .strokeBorder(
                    DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: colorSchemeContrast),
                    lineWidth: colorSchemeContrast == .increased
                        ? DesignTokens.Border.highContrast
                        : DesignTokens.Border.hairline
                )
        )
        .accessibilityHidden(true)
    }

    private var headlineStack: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(displayedTitle)
                .font(isWideFeature ? .title3.weight(.bold) : .subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 3)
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
    }

    @ViewBuilder
    private var metadataIdentityItems: some View {
        if isLoading {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.primary.opacity(0.08))
                .frame(width: 16, height: 16)
        } else {
            SourceFaviconView(
                domain: card.sourceDomain,
                fallbackTitle: compactSourceLabel,
                artworkURL: card.publisherIconURL.flatMap(AuthorDirectory.validHTTPURL)
                    ?? card.publisherLogoURL.flatMap(AuthorDirectory.validHTTPURL),
                size: 16,
                cornerRadius: 4,
                preferSiteIconOnly: false
            )
            .padding(.trailing, 2)
        }

        Text(compactSourceLabel)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)

        if card.readingTimeMinutes > 0 {
            Text(verbatim: "·")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text("\(card.readingTimeMinutes) min")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .layoutPriority(1)
                .fixedSize()
        }
    }

    private var bookmarkActionButton: some View {
        Button(action: onSave) {
            Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSaved ? .primary : .secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("discover.card.save.\(card.id)")
        .accessibilityLabel(isSaved ? "Remove \(card.title) from Queue" : "Save \(card.title) to Queue")
    }

    private var moreOptionsMenuButton: some View {
        Menu {
            cardMenuItems
        } label: {
            Image(systemName: "ellipsis")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("discover.card.moreOptions")
        .accessibilityLabel("More options for \(card.title)")
    }

    private func badgePill(_ badge: (icon: String, text: String, tint: Color)) -> some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: badge.icon)
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
            Text(badge.text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(badge.tint)
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(
            badge.tint.opacity(colorScheme == .dark ? 0.18 : 0.11),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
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
                Label("Less from \(card.sourceDomain)", systemImage: "minus.circle")
            }
        } label: {
            Label("Not Interested", systemImage: "hand.thumbsdown")
        }
    }
}

private struct DiscoverGridTileAccessibilityActionsModifier: ViewModifier {
    let card: DiscoverCardItem
    let isSaved: Bool
    let onSave: () -> Void
    let onLike: (() -> Void)?
    let onShowSimilar: () -> Void
    let onNotInterested: (NotInterestedTarget) -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityAction(
                named: isSaved ? String(localized: "Remove from Queue") : String(localized: "Save to Queue"),
                onSave
            )
            .optionalAccessibilityAction(
                named: String(localized: "Recommend More Like This"),
                action: onLike
            )
            .accessibilityAction(
                named: String(localized: "Browse Similar Articles"),
                onShowSimilar
            )
            .accessibilityAction(named: String(localized: "Hide This Article")) {
                onNotInterested(.article(card.id))
            }
            .optionalAccessibilityAction(
                named: String(localized: "Less from \(card.primaryAuthor)"),
                action: card.authors.isEmpty ? nil : { onNotInterested(.author(card.primaryAuthor)) }
            )
            .accessibilityAction(named: String(localized: "Less from \(card.sourceDomain)")) {
                onNotInterested(.source(card.sourceDomain))
            }
    }
}

private extension View {
    @ViewBuilder
    func optionalAccessibilityAction(named name: String, action: (() -> Void)?) -> some View {
        if let action {
            accessibilityAction(named: name, action)
        } else {
            self
        }
    }
}

// MARK: - Restrained Runtime Cover Fallback (When Remote Image Fails Offline / CDN Blocked)

public struct DiscoverRuntimeCoverFallbackView: View {
    public let card: DiscoverCardItem
    public let sourceLabel: String
    public let isWide: Bool

    @Environment(\.colorScheme) private var colorScheme

    public init(card: DiscoverCardItem, sourceLabel: String, isWide: Bool = false) {
        self.card = card
        self.sourceLabel = sourceLabel
        self.isWide = isWide
    }

    private var surfacePalette: (background: Color, foreground: Color) {
        let candidateHex: String? = colorScheme == .dark
            ? (card.publisherDarkSurfaceColor ?? card.publisherBrandColor)
            : card.publisherBrandColor
        if let hex = candidateHex,
           let brandColor = DesignTokens.Colors.color(fromVerifiedHex: hex),
           let luminance = EditorialMastheadPolicy.relativeLuminance(ofHex: hex) {
            let ink: Color = luminance > 0.42 ? DesignTokens.Colors.obsidianCanvas : .white
            return (brandColor.opacity(colorScheme == .dark ? 0.88 : 0.92), ink)
        }
        return (card.editorialTone.backgroundColor, card.editorialTone.foregroundColor)
    }

    public var body: some View {
        let palette = surfacePalette
        ZStack {
            palette.background

            VStack(spacing: DesignTokens.Spacing.sm) {
                SourceFaviconView(
                    domain: card.sourceDomain,
                    fallbackTitle: sourceLabel,
                    artworkURL: card.publisherIconURL.flatMap(AuthorDirectory.validHTTPURL)
                        ?? card.publisherLogoURL.flatMap(AuthorDirectory.validHTTPURL),
                    size: isWide ? 34 : 28,
                    cornerRadius: DesignTokens.Radius.sm,
                    preferSiteIconOnly: false
                )

                Text(sourceLabel)
                    .font(isWide ? .footnote.weight(.semibold) : .caption.weight(.semibold))
                    .foregroundStyle(palette.foreground.opacity(0.92))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DesignTokens.Spacing.md)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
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
