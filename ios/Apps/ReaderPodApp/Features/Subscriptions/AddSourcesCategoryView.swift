import ReaderPodCore
import SwiftUI

// MARK: - Add Sources Category Drill-Down (Strict Writer Portrait + AuthorDetailView Routing)

struct AddSourcesWriterCategoryView: View {
    let category: WriterCategory
    @Bindable var store: ReaderPodAppStore

    @Environment(\.colorScheme) private var colorScheme
    @State private var resolvingIDs: Set<String> = []
    @State private var alertMessage: String? = nil

    private var categoryWriters: [SuggestedWriter] {
        DiscoverWritersCatalog.writers(in: category)
    }

    var body: some View {
        List {
            ForEach(categoryWriters) { writer in
                let targetID = writer.canonicalAuthorID
                let existing = store.subscriptions.first { sub in
                    sub.authorID?.lowercased() == targetID.lowercased()
                        || AuthorIdentityMatcher.normalizedFeedURL(sub.feedURL) == AuthorIdentityMatcher.normalizedFeedURL(writer.feedURL)
                }
                let isFollowed = existing != nil
                let isResolving = resolvingIDs.contains(targetID)

                HStack(spacing: DesignTokens.Spacing.md) {
                    NavigationLink {
                        AuthorDetailView(
                            authorName: writer.name,
                            sourceDomain: writer.domain,
                            authorID: targetID,
                            feedURLHint: writer.feedURL,
                            store: store
                        )
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            AuthorPortraitAvatarView(
                                authorName: writer.name,
                                domain: writer.domain,
                                authorID: targetID,
                                size: 44,
                                cornerRadius: 22,
                                isCircular: true
                            )

                            VStack(alignment: .leading, spacing: 2) {
                                Text(writer.name)
                                    .font(DesignTokens.Typography.body.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                                    .lineLimit(1)

                                Text(writer.domain)
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        toggleFollow(writer, existing: existing)
                    } label: {
                        Group {
                            if isResolving {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(isFollowed ? "Following" : "Follow")
                                    .font(DesignTokens.Typography.subheadlineSemibold)
                            }
                        }
                        .foregroundStyle(isFollowed ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.accent)
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .frame(minWidth: 82, minHeight: 34)
                        .background(
                            isFollowed
                                ? Color(.tertiarySystemFill)
                                : DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.20 : 0.12),
                            in: Capsule()
                        )
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isResolving)
                }
                .padding(.vertical, DesignTokens.Spacing.xs)
            }
        }
        .listStyle(.plain)
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: category.id) {
            _ = await AuthorDirectory.hydrateWritersBatch(categoryWriters.map(\.batchLookupItem))
        }
        .alert(
            "Couldn't Follow Writer",
            isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func toggleFollow(_ writer: SuggestedWriter, existing: FeedSubscriptionItem?) {
        if let existing {
            store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
            return
        }
        let targetID = writer.canonicalAuthorID
        guard !resolvingIDs.contains(targetID) else { return }
        resolvingIDs.insert(targetID)
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: store.isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .rss,
            networkState: networkState
        )
        Task { @MainActor in
            defer { resolvingIDs.remove(targetID) }
            do {
                let (_, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(
                    from: writer.feedURL,
                    maxEntries: 12
                )
                let cachedAvatar = AuthorAvatarCache.url(
                    authorID: targetID,
                    authorName: writer.name,
                    domain: writer.domain
                )?.absoluteString
                let subscribed = store.subscribeFeed(
                    urlString: resolvedURL.absoluteString,
                    title: writer.name,
                    sourceKind: .writer,
                    authorID: targetID,
                    authorAvatarURL: cachedAvatar,
                    telemetryTimer: timer
                )
                if !subscribed {
                    alertMessage = String(localized: "Couldn't subscribe to \"\(writer.name)\". Please verify the feed URL and try again.")
                }
            } catch {
                LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                    operationID: timer.operationID,
                    sourceType: .rss,
                    errorCategory: ReliabilityErrorCategory.classify(error),
                    durationMS: timer.elapsedMilliseconds(),
                    networkState: networkState
                )
                alertMessage = ReaderPodAppStore.friendlyFeedErrorMessage(for: error)
            }
        }
    }
}

// MARK: - Unified Email Forwarding Section (Authoritative `rp-*` Backend Alias Only)

struct AddSourcesEmailForwardingSection: View {
    let forwardingAddress: String?
    let isSignedIn: Bool
    let isLoadingAddress: Bool
    let addressStatusMessage: String?
    let copiedForwardingAddress: Bool
    let isCheckingForwarded: Bool
    let forwardingStatusMessage: String?
    let forwardingStatusIsNeutral: Bool
    @Binding var isInstructionsExpanded: Bool
    let onCopy: () -> Void
    let onRetryAddress: () -> Void
    let onCheckForwarded: () -> Void

    private var instructionTarget: String {
        forwardingAddress ?? String(localized: "your personal ReaderPod email")
    }

    var body: some View {
        Section {
            HStack(spacing: DesignTokens.Spacing.xs) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(copiedForwardingAddress ? "Copied to clipboard" : "Your ReaderPod email")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(copiedForwardingAddress ? DesignTokens.Colors.success : DesignTokens.Colors.textSecondary)

                    if let address = forwardingAddress {
                        Text(address)
                            .font(DesignTokens.Typography.subheadlineMedium.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    } else if isLoadingAddress {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            ProgressView().controlSize(.small)
                            Text("Loading your forwarding email…")
                                .font(DesignTokens.Typography.subheadline)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                        }
                    } else if !isSignedIn {
                        Text("Sign in to get your personal @mail.getreaderpod.app address")
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(addressStatusMessage ?? String(localized: "Forwarding email unavailable right now."))
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: DesignTokens.Spacing.xs)

                Button {
                    onCopy()
                } label: {
                    Image(systemName: copiedForwardingAddress ? "checkmark" : "doc.on.doc")
                        .font(DesignTokens.Typography.subheadlineSemibold)
                        .foregroundStyle(
                            copiedForwardingAddress
                                ? DesignTokens.Colors.success
                                : (forwardingAddress == nil
                                    ? DesignTokens.Colors.textSecondary.opacity(0.45)
                                    : DesignTokens.Colors.textPrimary)
                        )
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(forwardingAddress == nil)
                .accessibilityLabel("Copy ReaderPod forwarding email")
                .accessibilityIdentifier("addSources.newsletters.copyForwardingButton")

                if let address = forwardingAddress {
                    ShareLink(item: address) {
                        Image(systemName: "square.and.arrow.up")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Share ReaderPod forwarding email")
                }
            }

            if forwardingAddress == nil && isSignedIn && !isLoadingAddress && addressStatusMessage != nil {
                Button {
                    onRetryAddress()
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "arrow.clockwise")
                        Text("Retry Loading Email")
                            .font(DesignTokens.Typography.subheadlineMedium)
                    }
                    .foregroundStyle(DesignTokens.Colors.accent)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("addSources.newsletters.retryAliasButton")
            }

            Button {
                onCheckForwarded()
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if isCheckingForwarded {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "tray.and.arrow.down")
                    }
                    Text(isCheckingForwarded ? "Checking Forwarded Issues…" : "Check for Forwarded Issues")
                        .font(DesignTokens.Typography.subheadlineMedium)
                }
                .foregroundStyle(
                    forwardingAddress == nil
                        ? DesignTokens.Colors.textSecondary.opacity(0.55)
                        : DesignTokens.Colors.textPrimary
                )
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isCheckingForwarded || forwardingAddress == nil)
            .accessibilityIdentifier("addSources.newsletters.checkForwardedButton")

            if let forwardingStatusMessage {
                Label(
                    forwardingStatusMessage,
                    systemImage: forwardingStatusIsNeutral ? "info.circle" : "checkmark.circle.fill"
                )
                .font(DesignTokens.Typography.footnote)
                .foregroundStyle(forwardingStatusIsNeutral ? DesignTokens.Colors.textSecondary : DesignTokens.Colors.success)
            }

            DisclosureGroup("Setup Instructions (Gmail, Apple Mail, Outlook)", isExpanded: $isInstructionsExpanded) {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    forwardingInstructionRow(
                        provider: "Gmail",
                        steps: "Settings → Forwarding and POP/IMAP → Add \(instructionTarget), then create a filter forwarding your newsletters."
                    )
                    forwardingInstructionRow(
                        provider: "Apple Mail / iCloud",
                        steps: "icloud.com/mail → Settings → Rules → Add a Rule matching newsletter senders and forward to \(instructionTarget)."
                    )
                    forwardingInstructionRow(
                        provider: "Outlook",
                        steps: "Settings → Mail → Rules → Add new rule → Action: Forward to \(instructionTarget)."
                    )
                }
                .padding(.vertical, DesignTokens.Spacing.xs)
            }
            .font(DesignTokens.Typography.subheadline)
        } header: {
            Text("Forward via Email")
        } footer: {
            Text("Subscribe to any newsletter using your ReaderPod email or set up automatic forwarding rules from your mail provider.")
        }
    }

    private func forwardingInstructionRow(provider: LocalizedStringKey, steps: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(provider)
                .font(DesignTokens.Typography.footnote.weight(.semibold))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
            Text(steps)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Extracted Add Sources Search & Writer Carousel Subviews (Rule 6 Decomposition)

struct AddSourcesWriterCarouselSection: View {
    let category: WriterCategory
    @Bindable var store: ReaderPodAppStore
    let resolvingFeedKeys: Set<String>
    let matchingSubscription: (SuggestedWriter) -> FeedSubscriptionItem?
    let onToggleFollow: (SuggestedWriter, FeedSubscriptionItem?) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let categoryWriters = DiscoverWritersCatalog.writers(in: category)
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            NavigationLink {
                AddSourcesWriterCategoryView(category: category, store: store)
            } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Text(category.title)
                        .font(DesignTokens.Typography.sectionHeader)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                    Image(systemName: "chevron.right")
                        .font(DesignTokens.Typography.footnote.weight(.bold))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("addSources.category.\(category.id)")

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                    ForEach(categoryWriters) { writer in
                        writerCard(writer)
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
            }
        }
    }

    private func writerCard(_ writer: SuggestedWriter) -> some View {
        let matchedSub = matchingSubscription(writer)
        let isFollowed = matchedSub != nil
        let isResolving = resolvingFeedKeys.contains(writer.canonicalAuthorID)

        return VStack(spacing: DesignTokens.Spacing.xs) {
            NavigationLink {
                AuthorDetailView(
                    authorName: writer.name,
                    sourceDomain: writer.domain,
                    authorID: writer.canonicalAuthorID,
                    feedURLHint: writer.feedURL,
                    store: store
                )
            } label: {
                VStack(spacing: DesignTokens.Spacing.xs) {
                    AuthorPortraitAvatarView(
                        authorName: writer.name,
                        domain: writer.domain,
                        authorID: writer.canonicalAuthorID,
                        size: 86,
                        cornerRadius: 43,
                        isCircular: true
                    )

                    Text(writer.name)
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .lineLimit(1)
                        .frame(width: 108)

                    Text(writer.domain)
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .lineLimit(1)
                        .frame(width: 108)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("addSources.writerCard.\(writer.canonicalAuthorID)")

            Button {
                onToggleFollow(writer, matchedSub)
            } label: {
                Group {
                    if isResolving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(isFollowed ? "Following" : "Follow")
                            .font(DesignTokens.Typography.caption.weight(.semibold))
                    }
                }
                .foregroundStyle(isFollowed ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.accent)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(minWidth: 84, minHeight: 34)
                .background(
                    isFollowed
                        ? Color(.tertiarySystemFill)
                        : DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.20 : 0.12),
                    in: Capsule()
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isResolving)
            .accessibilityLabel(isFollowed ? "Unfollow \(writer.name)" : "Follow \(writer.name)")
        }
        .frame(width: 110)
    }
}

struct AddSourcesSearchResultsView: View {
    @Bindable var store: ReaderPodAppStore
    let looksLikeURLInput: Bool
    let normalizedEnteredFeedURL: String
    let enteredHostDisplay: String
    let isResolvingSearch: Bool
    let rsshubEnabled: Bool
    let resolvingFeedKeys: Set<String>
    let remoteResolveCandidates: [FeedResolveCandidateDTO]
    let matchingDirectoryItems: [FeedDirectoryItemDTO]
    let matchingSuggestedWriters: [SuggestedWriter]
    let matchingFollowedSources: [FeedSubscriptionItem]
    let matchingDirectorySubscription: (FeedDirectoryItemDTO) -> FeedSubscriptionItem?
    let matchingWriterSubscription: (SuggestedWriter) -> FeedSubscriptionItem?
    let onFollowCustomURL: (String, String) -> Void
    let onToggleDirectoryItem: (FeedDirectoryItemDTO, FeedSubscriptionItem?) -> Void
    let onOpenDirectoryItem: (FeedDirectoryItemDTO) -> Void
    let onToggleWriter: (SuggestedWriter, FeedSubscriptionItem?) -> Void
    let onUnfollowSubscription: (FeedSubscriptionItem) -> Void
    let onShowToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            if looksLikeURLInput {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    Text(FeedURLValidator.isRssHubScheme(normalizedEnteredFeedURL) ? "Direct RSSHub Route" : "Direct Feed / Website URL")
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.horizontal, DesignTokens.Spacing.lg)

                    directURLFeedRow(urlString: normalizedEnteredFeedURL, host: enteredHostDisplay)
                }
            }

            if isResolvingSearch {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("Discovering feeds…")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
            }

            if !remoteResolveCandidates.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text("Discovered Feeds")
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.horizontal, DesignTokens.Spacing.lg)

                    ForEach(remoteResolveCandidates) { candidate in
                        let dirItem = candidate.toDirectoryItemDTO()
                        let existing = matchingDirectorySubscription(dirItem)
                        let effectiveURL = dirItem.effectiveFeedURL(rsshubEnabled: rsshubEnabled)
                        let key = AuthorIdentityMatcher.normalizedFeedURL(effectiveURL)
                        FeedDirectoryRow(
                            item: dirItem,
                            rank: nil,
                            showLanguageBadge: candidate.language != nil,
                            isFollowing: existing != nil,
                            isResolving: resolvingFeedKeys.contains(key),
                            rsshubEnabled: rsshubEnabled,
                            onToggleFollow: { onToggleDirectoryItem(dirItem, existing) },
                            onTapRow: { onOpenDirectoryItem(dirItem) }
                        )
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                    }
                }
            }

            if !matchingDirectoryItems.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text("Feeds")
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.horizontal, DesignTokens.Spacing.lg)

                    ForEach(matchingDirectoryItems) { item in
                        let existing = matchingDirectorySubscription(item)
                        let effectiveURL = item.effectiveFeedURL(rsshubEnabled: rsshubEnabled)
                        let key = AuthorIdentityMatcher.normalizedFeedURL(effectiveURL)
                        FeedDirectoryRow(
                            item: item,
                            rank: nil,
                            showLanguageBadge: true,
                            isFollowing: existing != nil,
                            isResolving: resolvingFeedKeys.contains(key),
                            rsshubEnabled: rsshubEnabled,
                            onToggleFollow: { onToggleDirectoryItem(item, existing) },
                            onTapRow: { onOpenDirectoryItem(item) }
                        )
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                    }
                }
            }

            if !matchingSuggestedWriters.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text("Writers")
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.horizontal, DesignTokens.Spacing.lg)

                    ForEach(matchingSuggestedWriters) { writer in
                        writerSearchRow(writer)
                    }
                }
            }

            if !matchingFollowedSources.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text("Your Followed Sources")
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.horizontal, DesignTokens.Spacing.lg)

                    ForEach(matchingFollowedSources) { sub in
                        followedSourceSearchRow(sub)
                    }
                }
            }

            if !looksLikeURLInput
                && !isResolvingSearch
                && remoteResolveCandidates.isEmpty
                && matchingDirectoryItems.isEmpty
                && matchingSuggestedWriters.isEmpty
                && matchingFollowedSources.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Feeds or Writers", systemImage: "magnifyingglass")
                } description: {
                    Text("Paste any blog, RSS/Atom URL, or rsshub:// route (for example, sspai.com/feed or rsshub://github/trending/daily/any) to subscribe directly.")
                }
                .padding(.top, DesignTokens.Spacing.xxxl)
            }
        }
    }

    private func directURLFeedRow(urlString: String, host: String) -> some View {
        let normalizedTarget = AuthorIdentityMatcher.normalizedFeedURL(urlString)
        let existing = store.subscriptions.first {
            AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) == normalizedTarget
        }
        let isFollowed = existing != nil
        let isResolving = resolvingFeedKeys.contains(normalizedTarget)

        return HStack(spacing: DesignTokens.Spacing.md) {
            NavigationLink {
                FeedDetailView(
                    store: store,
                    target: .customURL(domain: host.isEmpty ? urlString : host, feedURL: urlString),
                    onToast: onShowToast
                )
            } label: {
                HStack(spacing: DesignTokens.Spacing.md) {
                    SourceFaviconView(
                        domain: host,
                        fallbackTitle: host,
                        size: 44,
                        cornerRadius: DesignTokens.Radius.md,
                        preferSiteIconOnly: true
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(host.isEmpty ? urlString : host)
                            .font(DesignTokens.Typography.body.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .lineLimit(1)

                        Text("Feed · \(urlString)")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("addSources.directURLRow")

            Button {
                if let existing {
                    onUnfollowSubscription(existing)
                } else {
                    onFollowCustomURL(urlString, host)
                }
            } label: {
                Group {
                    if isResolving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(isFollowed ? "Following" : "Follow")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                    }
                }
                .foregroundStyle(isFollowed ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.accent)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(minWidth: 82, minHeight: 34)
                .background(
                    isFollowed
                        ? Color(.tertiarySystemFill)
                        : DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.20 : 0.12),
                    in: Capsule()
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isResolving)
            .accessibilityIdentifier("addSources.directURLFollowButton")
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    private func writerSearchRow(_ writer: SuggestedWriter) -> some View {
        let existing = matchingWriterSubscription(writer)
        let isFollowed = existing != nil
        let isResolving = resolvingFeedKeys.contains(writer.canonicalAuthorID)

        return HStack(spacing: DesignTokens.Spacing.md) {
            NavigationLink {
                AuthorDetailView(
                    authorName: writer.name,
                    sourceDomain: writer.domain,
                    authorID: writer.canonicalAuthorID,
                    feedURLHint: writer.feedURL,
                    store: store
                )
            } label: {
                HStack(spacing: DesignTokens.Spacing.md) {
                    AuthorPortraitAvatarView(
                        authorName: writer.name,
                        domain: writer.domain,
                        authorID: writer.canonicalAuthorID,
                        size: 44,
                        cornerRadius: 22,
                        isCircular: true
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(writer.name)
                            .font(DesignTokens.Typography.body.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .lineLimit(1)

                        Text("Writer · \(writer.domain)")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                onToggleWriter(writer, existing)
            } label: {
                Group {
                    if isResolving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(isFollowed ? "Following" : "Follow")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                    }
                }
                .foregroundStyle(isFollowed ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.accent)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(minWidth: 82, minHeight: 34)
                .background(
                    isFollowed
                        ? Color(.tertiarySystemFill)
                        : DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.20 : 0.12),
                    in: Capsule()
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isResolving)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    private func followedSourceSearchRow(_ sub: FeedSubscriptionItem) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            NavigationLink {
                if sub.sourceKind == .writer {
                    AuthorDetailView(
                        authorName: sub.title,
                        sourceDomain: sub.siteDomain,
                        authorID: sub.authorID ?? AuthorIdentityMatcher.deterministicAuthorID(domain: sub.siteDomain, authorName: sub.title),
                        authorAvatarURL: sub.authorAvatarURL,
                        feedURLHint: sub.feedURL,
                        store: store
                    )
                } else {
                    FeedDetailView(
                        store: store,
                        target: .subscription(sub),
                        onToast: onShowToast
                    )
                }
            } label: {
                HStack(spacing: DesignTokens.Spacing.md) {
                    followedSourceIcon(for: sub)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(sub.title)
                            .font(DesignTokens.Typography.body.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .lineLimit(1)

                        Text(verbatim: "\(sub.sourceKind.singularLabel) · \(sub.siteDomain)")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                onUnfollowSubscription(sub)
            } label: {
                Text("Following")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .frame(minWidth: 82, minHeight: 34)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Unfollow \(sub.title)")
            .accessibilityIdentifier("addSources.followedSource.unfollowButton.\(sub.id)")
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    @ViewBuilder
    private func followedSourceIcon(for sub: FeedSubscriptionItem) -> some View {
        switch sub.sourceKind {
        case .writer:
            AuthorPortraitAvatarView(
                authorName: sub.title,
                domain: sub.siteDomain,
                avatarURL: sub.authorAvatarURL.flatMap(URL.init(string:)),
                authorID: sub.authorID,
                size: 44,
                cornerRadius: 22,
                isCircular: true
            )
        case .newsletter:
            NewsletterSenderBadgeView(
                senderName: sub.title,
                domain: sub.siteDomain,
                size: 44,
                cornerRadius: DesignTokens.Radius.md
            )
        case .feed:
            SourceFaviconView(
                domain: sub.siteDomain,
                fallbackTitle: sub.title,
                size: 44,
                cornerRadius: DesignTokens.Radius.md,
                preferSiteIconOnly: true
            )
        }
    }
}
