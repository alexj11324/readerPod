import ReaderPodCore
import SwiftUI

// MARK: - Shared Folo-Style Ranked Feed Directory Row (Reused by AddSourcesView & Feeds Empty State)

/// Clean native content-layer feed discovery row (zero Liquid Glass, strict 4-Class Image Separation,
/// canonical DesignTokens, >= 44pt interactive Follow/Following toggle, zero fabricated subscriber counts).
struct FeedDirectoryRow: View {
    let item: FeedDirectoryItemDTO
    let rank: Int?
    let showLanguageBadge: Bool
    let isFollowing: Bool
    let isResolving: Bool
    let rsshubEnabled: Bool
    let onToggleFollow: () -> Void
    let onTapRow: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    init(
        item: FeedDirectoryItemDTO,
        rank: Int? = nil,
        showLanguageBadge: Bool = false,
        isFollowing: Bool,
        isResolving: Bool,
        rsshubEnabled: Bool,
        onToggleFollow: @escaping () -> Void,
        onTapRow: (() -> Void)? = nil
    ) {
        self.item = item
        self.rank = rank
        self.showLanguageBadge = showLanguageBadge
        self.isFollowing = isFollowing
        self.isResolving = isResolving
        self.rsshubEnabled = rsshubEnabled
        self.onToggleFollow = onToggleFollow
        self.onTapRow = onTapRow
    }

    private var isTopThreeRank: Bool {
        guard let rank else { return false }
        return (1...3).contains(rank)
    }

    private var effectiveSubtitleRoute: String {
        let effective = item.effectiveFeedURL(rsshubEnabled: rsshubEnabled)
        if FeedURLValidator.isRssHubScheme(effective) {
            return effective
        }
        let cleaned = effective
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "www.", with: "")
        return cleaned.hasSuffix("/") ? String(cleaned.dropLast()) : cleaned
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            if let onTapRow {
                Button(action: onTapRow) {
                    rowLabelContent
                }
                .buttonStyle(.plain)
            } else {
                rowLabelContent
            }

            Button(action: onToggleFollow) {
                Group {
                    if isResolving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(isFollowing ? "Following" : "Follow")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                    }
                }
                .foregroundStyle(isFollowing ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.accent)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(minWidth: 82, minHeight: 34)
                .background(
                    isFollowing
                        ? Color(.tertiarySystemFill)
                        : DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.20 : 0.12),
                    in: Capsule()
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isResolving)
            .accessibilityLabel(isFollowing ? "Unfollow \(item.title)" : "Follow \(item.title)")
            .accessibilityIdentifier("feedDirectory.followButton.\(item.id)")
        }
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    private var rowLabelContent: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            if let rank {
                Text("\(rank)")
                    .font(DesignTokens.Typography.subheadlineSemibold.monospacedDigit())
                    .foregroundStyle(isTopThreeRank ? DesignTokens.Colors.accent : DesignTokens.Colors.textSecondary)
                    .frame(width: 22, alignment: .center)
                    .accessibilityLabel("Rank \(rank)")
            }

            leadingIcon

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(DesignTokens.Typography.body.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .lineLimit(1)

                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .lineLimit(1)
                }

                HStack(spacing: DesignTokens.Spacing.xs) {
                    Text(effectiveSubtitleRoute)
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if showLanguageBadge {
                        Text(LanguagePreferences.shortDisplayName(for: item.language))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .fixedSize()
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if item.resolvedFollowedSourceKind == .writer {
            let resolvedAuthorID = item.authorID ?? AuthorIdentityMatcher.deterministicAuthorID(
                domain: item.siteDomain,
                authorName: item.title
            )
            AuthorPortraitAvatarView(
                authorName: item.title,
                domain: item.siteDomain,
                authorID: resolvedAuthorID,
                size: 42,
                cornerRadius: 21,
                isCircular: true
            )
        } else {
            SourceFaviconView(
                domain: item.siteDomain,
                fallbackTitle: item.title,
                size: 42,
                cornerRadius: DesignTokens.Radius.sm,
                preferSiteIconOnly: true
            )
        }
    }
}

// MARK: - Quick Platform Route Builder Sheet (YouTube, GitHub, Telegram, Bilibili, Substack, etc.)

/// Lets users follow platform channels/repos/handles via `rsshub://` or native feed templates
/// without needing to remember route syntax — with 1-tap Preview and Follow.
public struct RSSHubRouteBuilderSheet: View {
    @Bindable var store: ReaderPodAppStore
    let builders: [PlatformRouteBuilderDTO]
    let initialBuilderID: String?
    let onFollowed: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedBuilderID: String
    @State private var handleInput: String = ""
    @State private var isSubscribing: Bool = false
    @State private var previewTarget: FeedDetailTarget? = nil
    @State private var errorMessage: String? = nil

    public init(
        store: ReaderPodAppStore,
        builders: [PlatformRouteBuilderDTO],
        initialBuilderID: String? = nil,
        onFollowed: @escaping (String) -> Void = { _ in }
    ) {
        self.store = store
        self.builders = builders
        self.initialBuilderID = initialBuilderID
        self.onFollowed = onFollowed
        let firstID = initialBuilderID ?? builders.first?.id ?? ""
        self._selectedBuilderID = State(initialValue: firstID)
    }

    private var selectedBuilder: PlatformRouteBuilderDTO? {
        builders.first(where: { $0.id == selectedBuilderID }) ?? builders.first
    }

    private var builtFeedURL: String? {
        guard let builder = selectedBuilder else { return nil }
        return builder.buildRouteURL(from: handleInput)
    }

    private var isAlreadyFollowed: Bool {
        guard let built = builtFeedURL else { return false }
        let key = AuthorIdentityMatcher.normalizedFeedURL(built)
        return store.subscriptions.contains { AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) == key }
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Platform") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            ForEach(builders) { builder in
                                let isSelected = builder.id == selectedBuilder?.id
                                Button {
                                    selectedBuilderID = builder.id
                                    handleInput = ""
                                    errorMessage = nil
                                } label: {
                                    HStack(spacing: DesignTokens.Spacing.xs) {
                                        Image(systemName: builder.icon)
                                            .font(DesignTokens.Typography.caption)
                                        Text(builder.platform)
                                            .font(DesignTokens.Typography.footnote.weight(.semibold))
                                    }
                                    .foregroundStyle(isSelected ? DesignTokens.Colors.systemBackground : DesignTokens.Colors.textPrimary)
                                    .padding(.horizontal, DesignTokens.Spacing.md)
                                    .frame(minHeight: 36)
                                    .background(
                                        isSelected ? DesignTokens.Colors.textPrimary : Color(.tertiarySystemFill),
                                        in: Capsule()
                                    )
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("routeBuilder.platform.\(builder.id)")
                            }
                        }
                        .padding(.vertical, DesignTokens.Spacing.xs)
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                }

                if let builder = selectedBuilder {
                    Section {
                        TextField(builder.placeholder, text: $handleInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.go)
                            .onSubmit {
                                followBuiltRoute()
                            }
                            .accessibilityIdentifier("routeBuilder.inputField")

                        if let builtFeedURL {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Feed Route")
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                Text(builtFeedURL)
                                    .font(DesignTokens.Typography.footnote.monospaced())
                                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                                    .textSelection(.enabled)
                            }
                        } else {
                            Button {
                                handleInput = builder.example
                            } label: {
                                HStack {
                                    Text("Try example: \(builder.example)")
                                        .font(DesignTokens.Typography.footnote)
                                        .foregroundStyle(DesignTokens.Colors.accent)
                                    Spacer()
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text(builder.hint)
                    } footer: {
                        Text("You can enter just the handle/slug or paste the full \(builder.platform) link.")
                    }

                    Section {
                        Button {
                            followBuiltRoute()
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                if isSubscribing {
                                    ProgressView().controlSize(.small)
                                }
                                Text(isAlreadyFollowed ? "Already Following" : (isSubscribing ? "Adding Feed…" : "Follow Feed"))
                                    .font(DesignTokens.Typography.subheadlineSemibold)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(
                                (builtFeedURL == nil || isSubscribing || isAlreadyFollowed)
                                    ? DesignTokens.Colors.textSecondary
                                    : DesignTokens.Colors.systemBackground
                            )
                            .background(
                                (builtFeedURL == nil || isSubscribing || isAlreadyFollowed)
                                    ? Color(.tertiarySystemFill)
                                    : DesignTokens.Colors.textPrimary,
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(builtFeedURL == nil || isSubscribing || isAlreadyFollowed)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        .accessibilityIdentifier("routeBuilder.followButton")

            if let builtFeedURL {
                Button {
                    previewTarget = .customURL(
                        domain: builder.siteDomain,
                        feedURL: builtFeedURL
                    )
                } label: {
                    HStack {
                        Label("Preview Latest Posts", systemImage: "doc.text.magnifyingglass")
                            .font(DesignTokens.Typography.subheadlineMedium)
                            .foregroundStyle(DesignTokens.Colors.accent)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(DesignTokens.Typography.caption.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("routeBuilder.previewButton")
            }
                    }
                }
            }
            .navigationTitle("Add Platform Channel")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        dismiss()
                    }
                }
            }
            .navigationDestination(item: $previewTarget) { target in
                FeedDetailView(store: store, target: target, onToast: { onFollowed($0) })
            }
            .alert(
                "Couldn't Follow Channel",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func followBuiltRoute() {
        guard let builder = selectedBuilder,
              let feedURL = builtFeedURL,
              !isSubscribing else {
            return
        }
        isSubscribing = true
        let displayTitle = "\(builder.platform) · \(handleInput.trimmingCharacters(in: .whitespacesAndNewlines))"
        Task { @MainActor in
            defer { isSubscribing = false }
            switch await store.validateAndSubscribeFeed(urlString: feedURL, title: displayTitle) {
            case .success(let sub):
                store.sourceAddCoordinator.notifySourceAdded(title: sub.title, kind: sub.sourceKind)
                onFollowed("Following \(sub.title)")
                dismiss()
            case .failure(let error):
                errorMessage = ReaderPodAppStore.friendlyFeedErrorMessage(for: error)
            }
        }
    }
}

// MARK: - Shared Add Sources Discovery Subviews (Language + Category Bar, Route Builder Strip, Ranked Directory Section)

struct FeedDirectoryLanguageAndCategoryBar: View {
    let languagePillLabel: String
    @Binding var selectedCategory: FeedDirectoryCategory
    let onTapLanguagePicker: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Button(action: onTapLanguagePicker) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Image(systemName: "globe")
                            .font(DesignTokens.Typography.captionSemibold)
                        Text(languagePillLabel)
                            .font(DesignTokens.Typography.footnote.weight(.semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(DesignTokens.Colors.accent)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .frame(minHeight: 34)
                    .background(
                        DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.20 : 0.12),
                        in: Capsule()
                    )
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Feed languages: \(languagePillLabel)")
                .accessibilityIdentifier("add_sources.language_picker")

                ForEach(FeedDirectoryCategory.allCases) { category in
                    let isSelected = selectedCategory == category
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            selectedCategory = category
                        }
                    } label: {
                        Text(category.title)
                            .font(DesignTokens.Typography.footnote.weight(.semibold))
                            .foregroundStyle(isSelected ? DesignTokens.Colors.systemBackground : DesignTokens.Colors.textPrimary)
                            .padding(.horizontal, DesignTokens.Spacing.md)
                            .frame(minHeight: 34)
                            .background(
                                isSelected ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.groupedSurface,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(
                                        isSelected ? Color.clear : DesignTokens.Colors.hairlineBorder(for: colorScheme),
                                        lineWidth: DesignTokens.Border.hairline
                                    )
                            )
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("addSources.categoryChip.\(category.rawValue)")
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
        }
        .padding(.bottom, DesignTokens.Spacing.xs)
        .background(DesignTokens.Colors.groupedSurface)
    }
}

struct FeedRouteBuilderQuickStrip: View {
    let builders: [PlatformRouteBuilderDTO]
    let onSelectBuilder: (String?) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack {
                Text("Follow by Platform Handle")
                    .font(DesignTokens.Typography.footnote.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Spacer()
                Button {
                    onSelectBuilder(nil)
                } label: {
                    Text("Custom")
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("addSources.routeBuilder.openAll")
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ForEach(builders) { builder in
                        Button {
                            onSelectBuilder(builder.id)
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.xs) {
                                Image(systemName: builder.icon)
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                Text(builder.platform)
                                    .font(DesignTokens.Typography.footnote.weight(.medium))
                                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                            }
                            .padding(.horizontal, DesignTokens.Spacing.md)
                            .frame(minHeight: 36)
                            .background(DesignTokens.Colors.groupedSurface, in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(
                                        DesignTokens.Colors.hairlineBorder(for: colorScheme),
                                        lineWidth: DesignTokens.Border.hairline
                                    )
                            )
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("addSources.routeBuilder.\(builder.id)")
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
            }
        }
    }
}

struct FeedDirectoryRankedListSection: View {
    let title: String
    let emptyCategoryTitle: String
    let items: [FeedDirectoryItemDTO]
    let showRank: Bool
    let showLanguageBadge: Bool
    let isLoading: Bool
    let rsshubEnabled: Bool
    let isFollowing: (FeedDirectoryItemDTO) -> Bool
    let isResolving: (FeedDirectoryItemDTO) -> Bool
    let onToggleFollow: (FeedDirectoryItemDTO) -> Void
    let onTapRow: (FeedDirectoryItemDTO) -> Void
    let onShowAllLanguages: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack {
                Text(title)
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                Spacer()
                if isLoading && items.isEmpty {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)

            if items.isEmpty {
                VStack(spacing: DesignTokens.Spacing.md) {
                    Text("No curated feeds match the selected languages in \(emptyCategoryTitle).")
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                    Button(action: onShowAllLanguages) {
                        Text("Show All Languages")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.accent)
                            .padding(.horizontal, DesignTokens.Spacing.lg)
                            .frame(minHeight: 44)
                            .background(
                                DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.20 : 0.12),
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, DesignTokens.Spacing.xl)
                .padding(.vertical, DesignTokens.Spacing.xl)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        FeedDirectoryRow(
                            item: item,
                            rank: showRank ? (index + 1) : nil,
                            showLanguageBadge: showLanguageBadge,
                            isFollowing: isFollowing(item),
                            isResolving: isResolving(item),
                            rsshubEnabled: rsshubEnabled,
                            onToggleFollow: { onToggleFollow(item) },
                            onTapRow: { onTapRow(item) }
                        )
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .accessibilityIdentifier("addSources.directoryRow.\(item.id)")

                        if index < items.count - 1 {
                            Divider()
                                .padding(.leading, showRank ? 96 : 70)
                        }
                    }
                }
                .padding(.vertical, DesignTokens.Spacing.xs)
                .background(
                    DesignTokens.Colors.groupedSurface,
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                        .strokeBorder(
                            DesignTokens.Colors.hairlineBorder(for: colorScheme),
                            lineWidth: DesignTokens.Border.hairline
                        )
                )
                .padding(.horizontal, DesignTokens.Spacing.lg)
            }
        }
    }
}

// MARK: - Compact Trending Section for Feeds Empty State (Zero-Subscription Discovery)

/// Shown inside `InboxListView` when the user is entitled to Feeds and follows zero feeds/writers.
/// Reuses `FeedDirectoryService` + `FeedDirectoryRow` directly — zero duplicate row clones,
/// zero `.readerPodGlass*` on content cards, zero fabricated subscriber counts.
struct FeedsEmptyTrendingSection: View {
    @Bindable var store: ReaderPodAppStore
    @Bindable var preferences: LanguagePreferences
    @Bindable var directory: FeedDirectoryService
    let onTapLanguagePicker: () -> Void
    let onTapSeeAll: () -> Void
    let onSelectFeed: (FeedDirectoryItemDTO) -> Void
    let onFollowError: (String) -> Void
    let onFollowSuccess: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var resolvingKeys: Set<String> = []

    private var trendingItems: [FeedDirectoryItemDTO] {
        directory.trendingItems(languages: preferences.activeFeedDiscoveryFilterCodes, limit: 8)
    }

    private var showLanguageBadge: Bool {
        preferences.feedDiscoveryShowAllLanguages || preferences.feedDiscoveryLanguages.count > 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text("Trending")
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)

                Button(action: onTapLanguagePicker) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Image(systemName: "globe")
                            .font(.caption2.weight(.semibold))
                        Text(preferences.feedDiscoveryPillLabel)
                            .font(DesignTokens.Typography.captionSemibold)
                            .lineLimit(1)
                    }
                    .foregroundStyle(DesignTokens.Colors.accent)
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                    .frame(minHeight: 28)
                    .background(
                        DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.20 : 0.12),
                        in: Capsule()
                    )
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Trending feed languages: \(preferences.feedDiscoveryPillLabel)")
                .accessibilityIdentifier("feeds.empty.trending.language_picker")

                Spacer(minLength: DesignTokens.Spacing.xs)

                Button(action: onTapSeeAll) {
                    Text("See All")
                        .font(DesignTokens.Typography.subheadlineSemibold)
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("feeds.empty.trending.see_all")
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)

            if trendingItems.isEmpty && directory.isLoadingDirectory {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("Loading trending feeds…")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)
            } else if !trendingItems.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(trendingItems.enumerated()), id: \.element.id) { index, item in
                        let existing = matchingSubscription(for: item)
                        let effectiveURL = item.effectiveFeedURL(rsshubEnabled: directory.rsshubEnabled)
                        let key = AuthorIdentityMatcher.normalizedFeedURL(effectiveURL)
                        FeedDirectoryRow(
                            item: item,
                            rank: index + 1,
                            showLanguageBadge: showLanguageBadge,
                            isFollowing: existing != nil,
                            isResolving: resolvingKeys.contains(key),
                            rsshubEnabled: directory.rsshubEnabled,
                            onToggleFollow: {
                                toggleFollow(item, existing: existing)
                            },
                            onTapRow: {
                                onSelectFeed(item)
                            }
                        )
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .accessibilityIdentifier("feeds.empty.trending.row.\(item.id)")

                        if index < trendingItems.count - 1 {
                            Divider()
                                .padding(.leading, 88)
                        }
                    }
                }
                .padding(.vertical, DesignTokens.Spacing.xs)
                .background(
                    DesignTokens.Colors.groupedSurface,
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                        .strokeBorder(
                            DesignTokens.Colors.hairlineBorder(for: colorScheme),
                            lineWidth: DesignTokens.Border.hairline
                        )
                )
                .padding(.horizontal, DesignTokens.Spacing.lg)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("feeds.empty.trending")
        .task {
            await directory.loadDirectoryIfNeeded()
        }
    }

    private func matchingSubscription(for item: FeedDirectoryItemDTO) -> FeedSubscriptionItem? {
        let primaryKey = AuthorIdentityMatcher.normalizedFeedURL(item.feedURL)
        let fallbackKey = item.fallbackFeedURL.map(AuthorIdentityMatcher.normalizedFeedURL)
        return store.subscriptions.first { sub in
            let subKey = AuthorIdentityMatcher.normalizedFeedURL(sub.feedURL)
            if subKey == primaryKey { return true }
            if let fallbackKey, !fallbackKey.isEmpty, subKey == fallbackKey { return true }
            return false
        }
    }

    private func toggleFollow(_ item: FeedDirectoryItemDTO, existing: FeedSubscriptionItem?) {
        if let existing {
            withAnimation(.snappy) {
                store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
            }
            onFollowSuccess("Unfollowed \(item.title)")
            return
        }
        let targetURL = item.effectiveFeedURL(rsshubEnabled: directory.rsshubEnabled)
        let key = AuthorIdentityMatcher.normalizedFeedURL(targetURL)
        guard !key.isEmpty, !resolvingKeys.contains(key) else { return }
        resolvingKeys.insert(key)
        defer { resolvingKeys.remove(key) }

        let subscribed = store.subscribeFeed(
            urlString: targetURL,
            title: item.title,
            sourceKind: item.resolvedFollowedSourceKind,
            authorID: item.authorID,
            siteDomainOverride: item.siteDomain,
            fallbackFeedURL: item.fallbackFeedURL
        )
        if subscribed {
            store.sourceAddCoordinator.notifySourceAdded(title: item.title, kind: item.resolvedFollowedSourceKind)
            onFollowSuccess("Following \(item.title)")
        } else {
            onFollowError("Couldn't subscribe to \"\(item.title)\". Please verify the feed URL and try again.")
        }
    }
}

/// Complete zero-subscription empty state for the Feeds tab (`InboxListView`):
/// concise intro + primary Add Feeds/Newsletters triggers + compact Trending discovery list.
struct FeedsZeroSubscriptionsEmptyView: View {
    @Bindable var store: ReaderPodAppStore
    @Bindable var preferences: LanguagePreferences
    @Bindable var directory: FeedDirectoryService
    let gmailHealth: GmailConnectionHealth
    let onTapLanguagePicker: () -> Void
    let onSelectFeed: (FeedDirectoryItemDTO) -> Void
    let onFollowError: (String) -> Void
    let onFollowSuccess: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xl) {
            VStack(spacing: DesignTokens.Spacing.md) {
                VStack(spacing: DesignTokens.Spacing.xs) {
                    Text("No Feed Updates")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)

                    Text("Follow writers, newsletters, or RSS feeds to receive new issues here.")
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, DesignTokens.Spacing.xl)
                }

                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button {
                        store.sourceAddCoordinator.presentAddSources(
                            tab: .feedsAndWriters,
                            from: .inboxEmptyState
                        )
                    } label: {
                        Text("Add Feeds")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.systemBackground)
                            .padding(.horizontal, DesignTokens.Spacing.lg)
                            .frame(minHeight: 44)
                            .background(DesignTokens.Colors.textPrimary, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("inbox.emptyState.addFeedsButton")

                    Button {
                        if gmailHealth == .sessionExpired {
                            store.sourceAddCoordinator.presentGmailConnectionManagement(from: .inboxEmptyState)
                        } else {
                            store.sourceAddCoordinator.presentAddSources(
                                tab: .newsletters,
                                from: .inboxEmptyState
                            )
                        }
                    } label: {
                        Text(gmailHealth == .sessionExpired ? "Reconnect Gmail" : "Newsletters")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .padding(.horizontal, DesignTokens.Spacing.lg)
                            .frame(minHeight: 44)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("inbox.emptyState.connectNewslettersButton")
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, DesignTokens.Spacing.xl)

            FeedsEmptyTrendingSection(
                store: store,
                preferences: preferences,
                directory: directory,
                onTapLanguagePicker: onTapLanguagePicker,
                onTapSeeAll: {
                    store.sourceAddCoordinator.presentAddSources(
                        tab: .feedsAndWriters,
                        from: .inboxEmptyState
                    )
                },
                onSelectFeed: onSelectFeed,
                onFollowError: onFollowError,
                onFollowSuccess: onFollowSuccess
            )
        }
        .padding(.bottom, DesignTokens.Spacing.xxxl)
    }
}
