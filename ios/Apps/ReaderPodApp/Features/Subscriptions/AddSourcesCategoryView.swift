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
                let existing = FollowActionIdentity.match(
                    store.subscriptions, urls: [writer.feedURL], author: targetID
                )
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
        guard let lease = store.currentFeedLease, !resolvingIDs.contains(targetID) else { return }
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
            guard store.acceptsFeedResult(lease) else { return }
            do {
                let (_, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(
                    from: writer.feedURL,
                    maxEntries: 12
                )
                guard store.acceptsFeedResult(lease) else { return }
                let cachedAvatar = AuthorAvatarCache.url(
                    authorID: targetID,
                    authorName: writer.name,
                    domain: writer.domain
                )?.absoluteString
                _ = store.subscribeFeed(
                    urlString: resolvedURL.absoluteString,
                    title: writer.name,
                    sourceKind: .writer,
                    authorID: targetID,
                    authorAvatarURL: cachedAvatar,
                    telemetryTimer: timer
                )
            } catch {
                guard store.acceptsFeedResult(lease) else { return }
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
