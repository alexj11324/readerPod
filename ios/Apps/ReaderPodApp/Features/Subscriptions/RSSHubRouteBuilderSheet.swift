import ReaderPodCore
import SwiftUI

// MARK: - Shared Minimalist 2-Line Feed Directory Row (Reused by AddSourcesView & Feeds Empty State)

/// Clean native content-layer feed discovery row (zero Liquid Glass, zero fake rank numbers,
/// zero inline language pills, strict 4-Class Image Separation, canonical DesignTokens,
/// >= 44pt interactive Follow/Following toggle, zero fabricated subscriber counts).
struct FeedDirectoryRow: View {
    let item: FeedDirectoryItemDTO
    let isFollowing: Bool
    let isResolving: Bool
    let rsshubEnabled: Bool
    let onToggleFollow: () -> Void
    let onTapRow: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        item: FeedDirectoryItemDTO,
        isFollowing: Bool,
        isResolving: Bool,
        rsshubEnabled: Bool,
        onToggleFollow: @escaping () -> Void,
        onTapRow: (() -> Void)? = nil
    ) {
        self.item = item
        self.isFollowing = isFollowing
        self.isResolving = isResolving
        self.rsshubEnabled = rsshubEnabled
        self.onToggleFollow = onToggleFollow
        self.onTapRow = onTapRow
    }

    /// Source-compatibility initializer for unowned search subviews (`AddSourcesCategoryView`).
    /// Rank columns and inline language pills are intentionally removed across all directory rows.
    init(
        item: FeedDirectoryItemDTO,
        rank _: Int?,
        showLanguageBadge _: Bool,
        isFollowing: Bool,
        isResolving: Bool,
        rsshubEnabled: Bool,
        onToggleFollow: @escaping () -> Void,
        onTapRow: (() -> Void)? = nil
    ) {
        self.init(
            item: item,
            isFollowing: isFollowing,
            isResolving: isResolving,
            rsshubEnabled: rsshubEnabled,
            onToggleFollow: onToggleFollow,
            onTapRow: onTapRow
        )
    }

    private var cleanSubtitleDomain: String {
        item.cleanDisplayDomain(rsshubEnabled: rsshubEnabled)
    }

    private var rowAccessibilityLabel: String {
        var parts = [item.title, cleanSubtitleDomain]
        if let provenance = item.provenanceMetadataLine {
            parts.append(provenance)
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    rowTapSurface
                    followToggleButton
                }
            } else {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    rowTapSurface
                    followToggleButton
                }
            }
        }
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    @ViewBuilder
    private var rowTapSurface: some View {
        if let onTapRow {
            Button(action: onTapRow) {
                rowLabelContent
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(rowAccessibilityLabel)
            .accessibilityAddTraits(.isButton)
        } else {
            rowLabelContent
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(rowAccessibilityLabel)
        }
    }

    private var followToggleButton: some View {
        Button(action: onToggleFollow) {
            Group {
                if isResolving {
                    ProgressView().controlSize(.small)
                } else {
                    Text(isFollowing ? "Following" : "Follow")
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .fixedSize()
                }
            }
            .foregroundStyle(
                isFollowing
                    ? DesignTokens.Colors.textPrimary
                    : DesignTokens.Colors.readableLink(for: colorScheme)
            )
            .padding(.horizontal, DesignTokens.Spacing.md)
            .frame(minWidth: 74, minHeight: 32)
            .background(
                isFollowing
                    ? Color(.tertiarySystemFill)
                    : DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.24 : 0.12),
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

    private var rowLabelContent: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            leadingIcon

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(DesignTokens.Typography.body.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

                Text(cleanSubtitleDomain)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

                if let provenance = item.provenanceMetadataLine {
                    Text(provenance)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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
                size: 40,
                cornerRadius: 10,
                isCircular: false
            )
        } else {
            SourceFaviconView(
                domain: item.siteDomain,
                fallbackTitle: item.title,
                size: 40,
                cornerRadius: 10,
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
        var normalizedInput = handleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if builder.id == "reddit-subreddit" {
            if let parsed = URL(string: normalizedInput),
               let host = parsed.host?.lowercased(),
               host.contains("reddit.com") {
                let parts = parsed.path.split(separator: "/").map(String.init)
                if let rIdx = parts.firstIndex(where: { $0.lowercased() == "r" }), rIdx + 1 < parts.count {
                    normalizedInput = parts[rIdx + 1]
                }
            }
            if normalizedInput.lowercased().hasPrefix("/r/") {
                normalizedInput = String(normalizedInput.dropFirst(3))
            } else if normalizedInput.lowercased().hasPrefix("r/") {
                normalizedInput = String(normalizedInput.dropFirst(2))
            }
        }
        return builder.buildRouteURL(from: normalizedInput)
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
                onFollowed(String(localized: "Following \(sub.title)"))
                dismiss()
            case .failure(let error):
                errorMessage = ReaderPodAppStore.friendlyFeedErrorMessage(for: error)
            }
        }
    }
}

// MARK: - Shared Add Sources Discovery Subviews (Uniform Category Bar & Minimal Grouped Directory Card)

struct FeedDirectoryCategoryBar: View {
    @Binding var selectedCategory: FeedDirectoryCategory

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                ForEach(FeedDirectoryCategory.allCases) { category in
                    let isSelected = selectedCategory == category
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            selectedCategory = category
                        }
                    } label: {
                        Text(category.title)
                            .font(DesignTokens.Typography.footnote.weight(.semibold))
                            .fixedSize()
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
        .background(DesignTokens.Colors.canvas(for: colorScheme))
    }
}

struct FeedDirectoryListSection: View {
    let title: LocalizedStringKey?
    let emptyCategoryTitle: String
    let items: [FeedDirectoryItemDTO]
    let isLoading: Bool
    let rsshubEnabled: Bool
    let isFollowing: (FeedDirectoryItemDTO) -> Bool
    let isResolving: (FeedDirectoryItemDTO) -> Bool
    let onToggleFollow: (FeedDirectoryItemDTO) -> Void
    let onTapRow: (FeedDirectoryItemDTO) -> Void
    let onShowAllLanguages: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            if let title {
                HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                    Text(title)
                        .font(DesignTokens.Typography.sectionHeader)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: DesignTokens.Spacing.xs)

                    if isLoading && items.isEmpty {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
            } else if isLoading && items.isEmpty {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("Loading feeds…")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
            }

            if items.isEmpty && !isLoading {
                VStack(spacing: DesignTokens.Spacing.md) {
                    Text("No curated feeds match the selected languages in \(emptyCategoryTitle).")
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Button(action: onShowAllLanguages) {
                        Text("Show All Languages")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.readableLink(for: colorScheme))
                            .fixedSize()
                            .padding(.horizontal, DesignTokens.Spacing.lg)
                            .frame(minHeight: 44)
                            .background(
                                DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.24 : 0.12),
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, DesignTokens.Spacing.xl)
                .padding(.vertical, DesignTokens.Spacing.xl)
            } else if !items.isEmpty {
                LazyVStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        FeedDirectoryRow(
                            item: item,
                            isFollowing: isFollowing(item),
                            isResolving: isResolving(item),
                            rsshubEnabled: rsshubEnabled,
                            onToggleFollow: { onToggleFollow(item) },
                            onTapRow: { onTapRow(item) }
                        )
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("addSources.directoryRow.\(item.id)")

                        if index < items.count - 1 {
                            Divider()
                                .padding(.leading, 68)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Honest 2-State Offline Directory Views (State A Disk Cache Notice & State B Cold Start Unavailable)

/// Subtle, restrained stale-cache notice shown above last-refreshed real directory results (State A).
/// Shows `wifi.slash` + "Offline · Showing saved sources" ONLY when `category == .offline`;
/// uses honest server/timeout/auth icons and copy for all other failure categories.
struct FeedDirectoryOfflineCacheNotice: View {
    let category: AppNetworkErrorCategory
    let accessibilityPrefix: String
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let presentation = category.presentation(context: .directory)
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: presentation.systemImage)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .accessibilityHidden(true)

            Text(presentation.cachedNotice)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: DesignTokens.Spacing.xs)

            Button(action: onRetry) {
                Text("Retry")
                    .font(DesignTokens.Typography.captionSemibold)
                    .foregroundStyle(DesignTokens.Colors.readableLink(for: colorScheme))
                    .fixedSize()
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("\(accessibilityPrefix).offlineCache.retryButton")
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(accessibilityPrefix).offlineCacheNotice")
    }
}

/// Clean, Apple-native `ContentUnavailableView` for cold-start failure with no prior disk cache (State B).
struct FeedDirectoryColdStartUnavailableView: View {
    let category: AppNetworkErrorCategory
    let accessibilityPrefix: String
    let onRetry: () -> Void

    var body: some View {
        let presentation = category.presentation(context: .directory)
        ContentUnavailableView {
            Label(
                presentation.title,
                systemImage: presentation.systemImage
            )
        } description: {
            Text(presentation.message)
        } actions: {
            Button(action: onRetry) {
                Text("Try Again")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .fixedSize()
                    .foregroundStyle(DesignTokens.Colors.systemBackground)
                    .padding(.horizontal, DesignTokens.Spacing.xl)
                    .frame(minHeight: 44)
                    .background(DesignTokens.Colors.textPrimary, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("\(accessibilityPrefix).offline.retryButton")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(accessibilityPrefix).offlineUnavailable")
    }
}

// MARK: - Compact Popular Section for Feeds Empty State (Zero-Subscription Discovery)

/// Shown inside `InboxListView` when the user is entitled to Feeds and follows zero feeds/writers.
/// Reuses `FeedDirectoryService` + `FeedDirectoryRow` directly — zero duplicate row clones,
/// zero `.readerPodGlass*` on content cards, zero fabricated subscriber counts, strict language isolation.
struct FeedsEmptyPopularSection: View {
    @Bindable var store: ReaderPodAppStore
    @Bindable var preferences: LanguagePreferences
    @Bindable var directory: FeedDirectoryService
    let onTapSeeAll: () -> Void
    let onSelectFeed: (FeedDirectoryItemDTO) -> Void
    let onFollowError: (String) -> Void
    let onFollowSuccess: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var resolvingKeys: Set<String> = []

    private var directoryReloadTaskID: String {
        FeedDirectoryService.canonicalLangsKey(for: preferences.activeFeedDiscoveryFilterCodes)
    }

    private var popularItems: [FeedDirectoryItemDTO] {
        directory.popularItems(languages: preferences.activeFeedDiscoveryFilterCodes, limit: 6)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                Text("Popular")
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .fixedSize()

                Spacer(minLength: DesignTokens.Spacing.xs)

                Button(action: onTapSeeAll) {
                    Text("See All")
                        .font(DesignTokens.Typography.subheadlineSemibold)
                        .foregroundStyle(DesignTokens.Colors.readableLink(for: colorScheme))
                        .fixedSize()
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("feeds.empty.trending.see_all")
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)

            if let staleCategory = directory.staleNoticeCategory, staleCategory.shouldPresentToUser, !popularItems.isEmpty {
                FeedDirectoryOfflineCacheNotice(category: staleCategory, accessibilityPrefix: "feeds.empty") {
                    Task {
                        await directory.loadDirectoryIfNeeded(
                            languages: preferences.activeFeedDiscoveryFilterCodes,
                            forceRefresh: true,
                            isDeviceOffline: store.isOfflineMode
                        )
                    }
                }
            }

            if popularItems.isEmpty && directory.isLoadingDirectory {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("Loading popular feeds…")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)
            } else if directory.isColdStartUnavailable, let errorCategory = directory.lastErrorCategory, errorCategory.shouldPresentToUser {
                FeedDirectoryColdStartUnavailableView(
                    category: errorCategory,
                    accessibilityPrefix: "feeds.empty"
                ) {
                    Task {
                        await directory.loadDirectoryIfNeeded(
                            languages: preferences.activeFeedDiscoveryFilterCodes,
                            forceRefresh: true,
                            isDeviceOffline: store.isOfflineMode
                        )
                    }
                }
                .padding(.top, DesignTokens.Spacing.sm)
            } else if popularItems.isEmpty && !preferences.feedDiscoveryShowAllLanguages {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text("No \(preferences.feedDiscoveryPillLabel) feeds yet")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: DesignTokens.Spacing.xs)

                    Button {
                        preferences.feedDiscoveryShowAllLanguages = true
                    } label: {
                        Text("Show All Languages")
                            .font(DesignTokens.Typography.footnote.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.readableLink(for: colorScheme))
                            .fixedSize()
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("feeds.empty.popular.show_all_languages")
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
            } else if !popularItems.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(popularItems.enumerated()), id: \.element.id) { index, item in
                        let existing = matchingSubscription(for: item)
                        let effectiveURL = item.effectiveFeedURL(rsshubEnabled: directory.rsshubEnabled)
                        let key = AuthorIdentityMatcher.normalizedFeedURL(effectiveURL)
                        FeedDirectoryRow(
                            item: item,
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
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("feeds.empty.popular.row.\(item.id)")

                        if index < popularItems.count - 1 {
                            Divider()
                                .padding(.leading, 68)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("feeds.empty.trending")
        .task(id: directoryReloadTaskID) {
            await directory.loadDirectoryIfNeeded(languages: preferences.activeFeedDiscoveryFilterCodes)
        }
    }

    private func matchingSubscription(for item: FeedDirectoryItemDTO) -> FeedSubscriptionItem? {
        store.matchingSubscription(for: item)
    }

    private func toggleFollow(_ item: FeedDirectoryItemDTO, existing: FeedSubscriptionItem?) {
        if let existing {
            withAnimation(.snappy) {
                store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
            }
            onFollowSuccess(String(localized: "Unfollowed \(item.title)"))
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
            onFollowSuccess(String(localized: "Following \(item.title)"))
        } else {
            onFollowError(String(localized: "Couldn't subscribe to \"\(item.title)\". Please verify the feed URL and try again."))
        }
    }
}

/// Complete zero-subscription empty state for the Feeds tab (`InboxListView`):
/// concise intro + primary Add Feeds/Newsletters triggers + calm Popular discovery list.
struct FeedsZeroSubscriptionsEmptyView: View {
    @Bindable var store: ReaderPodAppStore
    @Bindable var preferences: LanguagePreferences
    @Bindable var directory: FeedDirectoryService
    let gmailHealth: GmailConnectionHealth
    let onSelectFeed: (FeedDirectoryItemDTO) -> Void
    let onFollowError: (String) -> Void
    let onFollowSuccess: (String) -> Void

    @State private var selectedStarterPack: FeedStarterPackDTO? = nil

    private var visibleStarterPacks: [FeedStarterPackDTO] {
        directory.visibleStarterPacks(languages: preferences.activeFeedDiscoveryFilterCodes)
    }

    private var introTitle: String {
        let count = store.subscriptions.count
        if count > 0 {
            return String(localized: "Following \(count) Sources")
        }
        return String(localized: "No Feed Updates")
    }

    private var introSubtitle: String {
        if !store.subscriptions.isEmpty {
            return String(localized: "Fetching your followed feeds — keep picking below while new articles load.")
        }
        return String(localized: "Follow writers, newsletters, or RSS feeds to receive new issues here.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xl) {
            VStack(spacing: DesignTokens.Spacing.md) {
                VStack(spacing: DesignTokens.Spacing.xs) {
                    Text(introTitle)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(introSubtitle)
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, DesignTokens.Spacing.xl)
                }

                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button {
                        store.sourceAddCoordinator.presentAddSources(
                            tab: .feedsAndWriters,
                            from: .inboxEmptyState
                        )
                    } label: {
                        Text("Add Source")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .fixedSize()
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
                            .fixedSize()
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

            StarterPacksCarouselSection(
                store: store,
                packs: visibleStarterPacks,
                rsshubEnabled: directory.rsshubEnabled,
                accessibilityPrefix: "feeds.empty",
                onSelectPack: { selectedStarterPack = $0 }
            )

            FeedsEmptyPopularSection(
                store: store,
                preferences: preferences,
                directory: directory,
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
        .sheet(item: $selectedStarterPack) { pack in
            StarterPackDetailSheet(
                store: store,
                pack: pack,
                rsshubEnabled: directory.rsshubEnabled,
                onBatchFollowed: onFollowSuccess
            )
        }
    }
}
