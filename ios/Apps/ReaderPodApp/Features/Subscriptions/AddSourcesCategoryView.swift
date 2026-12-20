import ReaderPodCore
import SwiftUI

// MARK: - Add Sources Category Drill-Down (Strict Writer Portrait + AuthorDetailView Routing)

struct AddSourcesWriterCategoryView: View {
    let group: DynamicWriterGroup
    let rsshubEnabled: Bool
    @Bindable var store: ReaderPodAppStore

    @Environment(\.colorScheme) private var colorScheme
    @State private var resolvingIDs: Set<String> = []
    @State private var alertMessage: String? = nil

    var body: some View {
        List {
            ForEach(group.writers) { writer in
                let targetID = writer.canonicalAuthorID
                let effectiveFeedURL = writer.effectiveFeedURL(rsshubEnabled: rsshubEnabled)
                let existing = store.matchingSubscription(for: writer)
                let isFollowed = existing != nil
                let isResolving = resolvingIDs.contains(targetID)

                HStack(spacing: DesignTokens.Spacing.md) {
                    NavigationLink {
                        AuthorDetailView(
                            authorName: writer.title,
                            sourceDomain: writer.siteDomain,
                            authorID: targetID,
                            feedURLHint: effectiveFeedURL,
                            store: store
                        )
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            AuthorPortraitAvatarView(
                                authorName: writer.title,
                                domain: writer.siteDomain,
                                avatarURL: writer.resolvedIconURL,
                                authorID: targetID,
                                allowPersonalSiteIconFallback: true,
                                feedURL: effectiveFeedURL,
                                size: 44,
                                cornerRadius: 22,
                                isCircular: true
                            )

                            VStack(alignment: .leading, spacing: 2) {
                                Text(writer.title)
                                    .font(DesignTokens.Typography.body.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                                    .fixedSize(horizontal: false, vertical: true)

                                Text(writer.cleanDisplayDomain(rsshubEnabled: rsshubEnabled))
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                if let provenance = writer.provenanceMetadataLine {
                                    Text(provenance)
                                        .font(DesignTokens.Typography.caption)
                                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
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
                                    .fixedSize()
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
                    .accessibilityLabel(isFollowed ? "Unfollow \(writer.title)" : "Follow \(writer.title)")
                }
                .padding(.vertical, DesignTokens.Spacing.xs)
            }
        }
        .listStyle(.plain)
        .navigationTitle(group.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(group.id)-\(group.writers.count)") {
            _ = await AuthorDirectory.hydrateWritersBatch(group.writers.prefix(25).map(\.writerBatchLookupItem))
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

    private func toggleFollow(_ writer: FeedDirectoryItemDTO, existing: FeedSubscriptionItem?) {
        if let existing {
            store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
            return
        }
        let targetID = writer.canonicalAuthorID
        guard !resolvingIDs.contains(targetID) else { return }
        resolvingIDs.insert(targetID)
        let effectiveFeedURL = writer.effectiveFeedURL(rsshubEnabled: rsshubEnabled)
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: store.isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .rss,
            networkState: networkState
        )
        Task { @MainActor in
            defer { resolvingIDs.remove(targetID) }
            let cachedAvatar = writer.resolvedIconURL?.absoluteString ?? AuthorAvatarCache.url(
                authorID: targetID,
                authorName: writer.title,
                domain: writer.siteDomain
            )?.absoluteString
            let subscribed = store.subscribeFeed(
                urlString: effectiveFeedURL,
                title: writer.title,
                sourceKind: .writer,
                authorID: targetID,
                authorAvatarURL: cachedAvatar,
                siteDomainOverride: writer.siteDomain,
                fallbackFeedURL: writer.fallbackFeedURL,
                telemetryTimer: timer
            )
            if !subscribed {
                alertMessage = String(localized: "Couldn't subscribe to \"\(writer.title)\". Please verify the feed URL and try again.")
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
    let group: DynamicWriterGroup
    let rsshubEnabled: Bool
    @Bindable var store: ReaderPodAppStore
    let resolvingFeedKeys: Set<String>
    let matchingSubscription: (FeedDirectoryItemDTO) -> FeedSubscriptionItem?
    let onToggleFollow: (FeedDirectoryItemDTO, FeedSubscriptionItem?) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            NavigationLink {
                AddSourcesWriterCategoryView(
                    group: group,
                    rsshubEnabled: rsshubEnabled,
                    store: store
                )
            } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Text(group.title)
                        .font(DesignTokens.Typography.sectionHeader)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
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
            .accessibilityIdentifier("addSources.category.\(group.id)")

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                    ForEach(group.writers) { writer in
                        writerCard(writer)
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
            }
        }
        .task(id: "\(group.id)-\(group.writers.count)") {
            let candidates = group.writers.prefix(25).map(\.writerBatchLookupItem)
            guard !candidates.isEmpty else { return }
            _ = await AuthorDirectory.hydrateWritersBatch(candidates)
        }
    }

    private func writerCard(_ writer: FeedDirectoryItemDTO) -> some View {
        let matchedSub = matchingSubscription(writer)
        let isFollowed = matchedSub != nil
        let effectiveFeedURL = writer.effectiveFeedURL(rsshubEnabled: rsshubEnabled)
        let key = AuthorIdentityMatcher.normalizedFeedURL(effectiveFeedURL)
        let isResolving = resolvingFeedKeys.contains(key) || resolvingFeedKeys.contains(writer.canonicalAuthorID)

        return VStack(spacing: DesignTokens.Spacing.xs) {
            NavigationLink {
                AuthorDetailView(
                    authorName: writer.title,
                    sourceDomain: writer.siteDomain,
                    authorID: writer.canonicalAuthorID,
                    feedURLHint: effectiveFeedURL,
                    store: store
                )
            } label: {
                VStack(spacing: DesignTokens.Spacing.xs) {
                    AuthorPortraitAvatarView(
                        authorName: writer.title,
                        domain: writer.siteDomain,
                        avatarURL: writer.resolvedIconURL,
                        authorID: writer.canonicalAuthorID,
                        allowPersonalSiteIconFallback: true,
                        feedURL: effectiveFeedURL,
                        size: 86,
                        cornerRadius: 43,
                        isCircular: true
                    )

                    Text(writer.title)
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 112)

                    Text(writer.cleanDisplayDomain(rsshubEnabled: rsshubEnabled))
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 112)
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
                            .fixedSize()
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
            .accessibilityLabel(isFollowed ? "Unfollow \(writer.title)" : "Follow \(writer.title)")
        }
        .frame(width: 114)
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
    let matchingDirectoryWriters: [FeedDirectoryItemDTO]
    let matchingFollowedSources: [FeedSubscriptionItem]
    let matchingDirectorySubscription: (FeedDirectoryItemDTO) -> FeedSubscriptionItem?
    let onFollowCustomURL: (String, String) -> Void
    let onToggleDirectoryItem: (FeedDirectoryItemDTO, FeedSubscriptionItem?) -> Void
    let onOpenDirectoryItem: (FeedDirectoryItemDTO) -> Void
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

            if !matchingDirectoryWriters.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text("Writers")
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.horizontal, DesignTokens.Spacing.lg)

                    ForEach(matchingDirectoryWriters) { writer in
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
                && matchingDirectoryWriters.isEmpty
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

    private func writerSearchRow(_ writer: FeedDirectoryItemDTO) -> some View {
        let existing = matchingDirectorySubscription(writer)
        let isFollowed = existing != nil
        let effectiveFeedURL = writer.effectiveFeedURL(rsshubEnabled: rsshubEnabled)
        let key = AuthorIdentityMatcher.normalizedFeedURL(effectiveFeedURL)
        let isResolving = resolvingFeedKeys.contains(key) || resolvingFeedKeys.contains(writer.canonicalAuthorID)

        return HStack(spacing: DesignTokens.Spacing.md) {
            NavigationLink {
                AuthorDetailView(
                    authorName: writer.title,
                    sourceDomain: writer.siteDomain,
                    authorID: writer.canonicalAuthorID,
                    feedURLHint: effectiveFeedURL,
                    store: store
                )
            } label: {
                HStack(spacing: DesignTokens.Spacing.md) {
                    AuthorPortraitAvatarView(
                        authorName: writer.title,
                        domain: writer.siteDomain,
                        avatarURL: writer.resolvedIconURL,
                        authorID: writer.canonicalAuthorID,
                        allowPersonalSiteIconFallback: true,
                        feedURL: effectiveFeedURL,
                        size: 44,
                        cornerRadius: 22,
                        isCircular: true
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(writer.title)
                            .font(DesignTokens.Typography.body.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text("Writer · \(writer.cleanDisplayDomain(rsshubEnabled: rsshubEnabled))")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if let provenance = writer.provenanceMetadataLine {
                            Text(provenance)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                onToggleDirectoryItem(writer, existing)
            } label: {
                Group {
                    if isResolving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(isFollowed ? "Following" : "Follow")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .fixedSize()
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
            .accessibilityLabel(isFollowed ? "Unfollow \(writer.title)" : "Follow \(writer.title)")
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
                allowPersonalSiteIconFallback: true,
                feedURL: sub.feedURL,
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

// MARK: - Clean Empty-Language Direct-Subscribe Actions (Strict 宁缺毋滥 — Zero Error / Zero Fake Charts)

struct AddSourcesEmptyLanguageActionsView: View {
    let hasRouteBuilders: Bool
    let isShowingAllLanguages: Bool
    let onOpenRouteBuilder: () -> Void
    let onOpenNewsletters: () -> Void
    let onShowAllLanguages: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Add Sources")
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("Paste any blog, RSS/Atom URL, or rsshub:// route (for example, sspai.com/feed or rsshub://github/trending/daily/any) to subscribe directly.")
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: DesignTokens.Spacing.sm) {
                if hasRouteBuilders {
                    actionRow(
                        title: "Add Platform Channel",
                        systemImage: "plus.circle",
                        identifier: "addSources.emptyLanguage.routeBuilderButton",
                        action: onOpenRouteBuilder
                    )
                }

                actionRow(
                    title: "Newsletters",
                    systemImage: "envelope.badge",
                    identifier: "addSources.emptyLanguage.newslettersButton",
                    action: onOpenNewsletters
                )

                if !isShowingAllLanguages {
                    actionRow(
                        title: "Show All Languages",
                        systemImage: "globe",
                        identifier: "addSources.emptyLanguage.showAllLanguagesButton",
                        action: onShowAllLanguages
                    )
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.top, DesignTokens.Spacing.md)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("addSources.emptyLanguageActions")
    }

    private func actionRow(
        title: LocalizedStringKey,
        systemImage: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Spacing.md) {
                Image(systemName: systemImage)
                    .font(DesignTokens.Typography.body.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.readableLink(for: colorScheme))
                    .frame(width: 24)
                    .accessibilityHidden(true)

                Text(title)
                    .font(DesignTokens.Typography.subheadlineMedium)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: DesignTokens.Spacing.xs)

                Image(systemName: "chevron.right")
                    .font(DesignTokens.Typography.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .readerPodGroupedSurface(cornerRadius: DesignTokens.Radius.md)
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}
