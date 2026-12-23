import Foundation
import ReaderPodCore
import SwiftUI

// MARK: - Spec 011 Cloud-Sync Status Copy, Strong Attribution & Pro Manual Refresh UI

enum CloudFeedSyncCopy {
    static func lastSyncedLabel(date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 {
            return String(localized: "Last synced just now")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let relative = formatter.localizedString(for: date, relativeTo: now)
        return String(localized: "Last synced \(relative)")
    }

    static func remainingCooldownSeconds(nextAllowedAt: Date?, now: Date = Date()) -> Int {
        guard let nextAllowedAt else { return 0 }
        let delta = nextAllowedAt.timeIntervalSince(now)
        guard delta > 0 else { return 0 }
        return Int(ceil(delta))
    }

    static func isInCooldown(nextAllowedAt: Date?, now: Date = Date()) -> Bool {
        remainingCooldownSeconds(nextAllowedAt: nextAllowedAt, now: now) > 0
    }

    static func manualRefreshCooldownLabel(nextAllowedAt: Date?, now: Date = Date()) -> String? {
        let remaining = remainingCooldownSeconds(nextAllowedAt: nextAllowedAt, now: now)
        guard remaining > 0 else { return nil }
        if remaining >= 60 {
            let minutes = Int(ceil(Double(remaining) / 60.0))
            return String(localized: "Refresh in \(minutes)m")
        }
        return String(localized: "Refresh in \(remaining)s")
    }

    /// Returns the optimal refresh tick interval (1s during active cooldown so seconds count down
    /// smoothly and the button re-enables immediately upon expiry; 30s otherwise for "Last synced").
    static func timelineTickInterval(nextAllowedAt: Date?, now: Date = Date()) -> TimeInterval {
        isInCooldown(nextAllowedAt: nextAllowedAt, now: now) ? 1.0 : 30.0
    }
}

enum FeedDetailCloudArticlesConverter {
    /// Converts server-attributed `FeedSubscriptionArticleDTO` rows (`GET /v1/feeds/subscriptions/{id}/articles`)
    /// into `RSSFeedEntry` records consumed by `FeedDetailArticleListBuilder.build(...)`.
    static func previewEntries(from articles: [FeedSubscriptionArticleDTO]) -> [RSSFeedEntry] {
        articles.map { row in
            let art = row.article
            let authorDisplay = art.authors.joined(separator: ", ")
            return RSSFeedEntry(
                title: art.title,
                link: art.canonicalURL,
                summary: "",
                paragraphs: [],
                blocks: [],
                author: authorDisplay.isEmpty ? nil : authorDisplay,
                publishedAt: row.publishedAt ?? art.publishedAt ?? row.discoveredAt,
                coverImageURL: nil,
                bodyCompleteness: .summaryOnly,
                contentVersion: art.contentVersion
            )
        }
    }

    /// Builds a unified chronological `FeedDetailArticleListResult` combining strong server
    /// `FeedSourceArticle` attribution (`cloudArticles`) with local `libraryItems`.
    /// When `cloudArticles` is empty (offline or before first fetch), falls back cleanly to
    /// local matched items with zero blank screen.
    static func buildUnifiedList(
        target: FeedSubscriptionMatchTarget,
        libraryItems: [LibraryItemViewModel],
        cloudArticles: [FeedSubscriptionArticleDTO]
    ) -> FeedDetailArticleListResult {
        guard !cloudArticles.isEmpty else {
            return FeedDetailArticleListBuilder.build(
                target: target,
                libraryItems: libraryItems,
                previewEntries: []
            )
        }

        var byItemID: [String: LibraryItemViewModel] = [:]
        var byArticleID: [String: LibraryItemViewModel] = [:]
        var byURLKey: [String: LibraryItemViewModel] = [:]
        byItemID.reserveCapacity(libraryItems.count)
        byArticleID.reserveCapacity(libraryItems.count)
        byURLKey.reserveCapacity(libraryItems.count)
        for item in libraryItems {
            byItemID[item.id.lowercased()] = item
            if !item.articleID.isEmpty {
                byArticleID[item.articleID.lowercased()] = item
            }
            if !ReaderPodAppStore.isProtectedPrivateOrAuthorizedItem(item) {
                let urlKey = CanonicalURLNormalizer.normalizedKey(item.canonicalURL)
                if !urlKey.isEmpty, byURLKey[urlKey] == nil {
                    byURLKey[urlKey] = item
                }
            }
        }

        let sortedCloud = cloudArticles.sorted { lhs, rhs in
            let ld = lhs.publishedAt ?? lhs.article.publishedAt ?? lhs.discoveredAt
            let rd = rhs.publishedAt ?? rhs.article.publishedAt ?? rhs.discoveredAt
            if ld != rd { return ld > rd }
            return lhs.discoveredAt > rhs.discoveredAt
        }

        var rows: [FeedDetailArticleRow] = []
        var matchedLibrary: [LibraryItemViewModel] = []
        var seenItemIDs = Set<String>()
        var seenURLKeys = Set<String>()
        rows.reserveCapacity(sortedCloud.count)

        for (index, cloudRow) in sortedCloud.enumerated() {
            let urlKey = CanonicalURLNormalizer.normalizedKey(cloudRow.article.canonicalURL)
            if !urlKey.isEmpty, !seenURLKeys.insert(urlKey).inserted {
                continue
            }
            let sortDate = cloudRow.publishedAt ?? cloudRow.article.publishedAt ?? cloudRow.discoveredAt

            let hydrated: LibraryItemViewModel? = {
                if let libID = cloudRow.libraryItemID?.lowercased(), let found = byItemID[libID] {
                    return found
                }
                if let found = byArticleID[cloudRow.article.id.lowercased()] {
                    return found
                }
                if !urlKey.isEmpty, let found = byURLKey[urlKey] {
                    return found
                }
                return nil
            }()

            if let hydrated, seenItemIDs.insert(hydrated.id).inserted {
                matchedLibrary.append(hydrated)
                rows.append(.libraryItem(hydrated, sortDate: sortDate))
            } else {
                let entry = previewEntries(from: [cloudRow])[0]
                let uniqueID = cloudRow.article.id.isEmpty ? "cloud-\(index)" : cloudRow.article.id
                rows.append(.previewEntry(id: uniqueID, index: index, entry: entry, sortDate: sortDate))
            }
        }

        return FeedDetailArticleListResult(rows: rows, matchedLibraryItems: matchedLibrary)
    }
}

/// Compact header status + optional Phase 4 Pro manual refresh button for followed `FeedDetailView`.
struct FeedDetailCloudSyncControlsView: View {
    let lastSyncedDate: Date?
    let showManualRefreshButton: Bool
    let isTriggeringManualRefresh: Bool
    let manualRefreshNextAllowedAt: Date?
    let onTriggerManualRefresh: () -> Void

    private var activeTickInterval: TimeInterval {
        CloudFeedSyncCopy.timelineTickInterval(nextAllowedAt: manualRefreshNextAllowedAt)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: activeTickInterval)) { context in
            let now = context.date
            let syncedText = CloudFeedSyncCopy.lastSyncedLabel(date: lastSyncedDate, now: now)
            let cooldownLabel = CloudFeedSyncCopy.manualRefreshCooldownLabel(
                nextAllowedAt: manualRefreshNextAllowedAt,
                now: now
            )
            let isInCooldown = cooldownLabel != nil

            VStack(spacing: 8) {
                if let syncedText {
                    Text(syncedText)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .accessibilityIdentifier("feed.detail.lastSyncedLabel")
                }

                if showManualRefreshButton {
                    Button(action: onTriggerManualRefresh) {
                        HStack(spacing: 6) {
                            if isTriggeringManualRefresh {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: isInCooldown ? "clock" : "arrow.clockwise")
                                    .font(.caption.weight(.semibold))
                            }
                            Text(
                                isTriggeringManualRefresh
                                    ? String(localized: "Refreshing…")
                                    : (cooldownLabel ?? String(localized: "Refresh from source"))
                            )
                            .font(.footnote.weight(.medium))
                        }
                        .foregroundStyle(isInCooldown ? DesignTokens.Colors.textSecondary : DesignTokens.Colors.textPrimary)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isTriggeringManualRefresh || isInCooldown)
                    .opacity((isTriggeringManualRefresh || isInCooldown) ? 0.65 : 1.0)
                    .accessibilityIdentifier("feed.detail.manualRefreshButton")
                }
            }
        }
    }
}

// MARK: - FeedDetailView Cloud-Sync & Preview Actions

extension FeedDetailView {
    @MainActor
    func cancelPendingFeedDetailTasks() {
        localToastDismissTask?.cancel()
        localToastDismissTask = nil
        manualRefreshTask?.cancel()
        manualRefreshTask = nil
        retryFeedTask?.cancel()
        retryFeedTask = nil
        isTriggeringManualRefresh = false
        isRetryingFeed = false
    }

    @MainActor
    func syncFollowedFeedFromCloud(subscription: FeedSubscriptionItem, trigger: String) async {
        guard !store.isOfflineMode else {
            showLocalToast(String(localized: "You're offline · Showing saved articles"))
            return
        }
        async let syncTask: CloudFeedSyncResult = store.syncFeedsFromCloudDetailed(trigger: trigger)
        async let articlesTask: Void = loadCloudFeedSubscriptionArticles(for: subscription)
        let (outcome, _) = await (syncTask, articlesTask)
        guard !Task.isCancelled else { return }
        if outcome.newItemsCount > 0 {
            showLocalToast(String(localized: "\(outcome.newItemsCount) new articles added"))
        } else if outcome.failed {
            showLocalToast(String(localized: "Couldn't sync feeds right now"))
        }
    }

    @MainActor
    func loadCloudFeedSubscriptionArticles(for subscription: FeedSubscriptionItem) async {
        guard !store.isOfflineMode, UUID(uuidString: subscription.id) != nil, !isLoadingCloudArticles else { return }
        isLoadingCloudArticles = true
        defer { isLoadingCloudArticles = false }
        if let response = try? await store.fetchCloudFeedSubscriptionArticles(subscriptionID: subscription.id, limit: 50),
           !Task.isCancelled {
            cloudAttributedArticles = response.articles
            rebuildDerivedSnapshotIfNeeded()
        }
    }

    @MainActor
    func handleProManualRefresh(for subscription: FeedSubscriptionItem) async {
        guard !isTriggeringManualRefresh else { return }
        guard !store.isOfflineMode else {
            showLocalToast(String(localized: "You're offline · Connect to refresh from source"))
            return
        }
        isTriggeringManualRefresh = true
        defer { isTriggeringManualRefresh = false }
        do {
            let outcome = try await store.triggerManualFeedRefresh(subscriptionID: subscription.id)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .queued(let accepted):
                manualRefreshNextAllowedAt = accepted.nextAllowedAt ?? Date().addingTimeInterval(900)
                showLocalToast(String(localized: "Refresh queued · New posts will sync shortly"))
            case .rateLimited(let retryAfterSeconds, let nextAllowedAt, _):
                let nextAt = nextAllowedAt ?? Date().addingTimeInterval(TimeInterval(retryAfterSeconds))
                manualRefreshNextAllowedAt = nextAt
                let mins = max(1, Int(ceil(Double(retryAfterSeconds) / 60.0)))
                showLocalToast(String(localized: "Refreshed recently · Try again in \(mins)m"))
            case .tierRequired:
                store.openSubscriptionPaywall(preferredTier: .pro)
            case .featureDisabled, .notFound, .serviceUnavailable:
                showLocalToast(String(localized: "Manual refresh is currently unavailable"))
            }
        } catch {
            if !Task.isCancelled { showLocalToast(String(localized: "Manual refresh is currently unavailable")) }
        }
    }

    func previewMetadataLine(for entry: RSSFeedEntry) -> String {
        var parts: [String] = []
        if let author = entry.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            parts.append(author)
        }
        if let pubDate = entry.publishedAt {
            parts.append(EditorialDateFormatter.shortLabel(for: pubDate))
        }
        let mins = entry.estimatedReadingMinutes
        if mins > 0 {
            parts.append(String(localized: "\(mins) min"))
        }
        return parts.joined(separator: " · ")
    }

    func isPreviewEntrySaved(_ entry: RSSFeedEntry, index: Int) -> Bool {
        if !entry.link.isEmpty {
            return store.isCanonicalURLSaved(entry.link)
        }
        return store.isArticleIDSaved("feed-\(target.domain)-\(index)")
    }

    func makePreviewCard(for entry: RSSFeedEntry, index: Int) -> DiscoverCardItem {
        let blocks = entry.contentBlocks(idPrefix: "feed-\(index)")
        let coverImageURL = entry.coverImageURL ?? entry.blocks.first(where: { $0.blockType == "image" })?.mediaRef
        let author = entry.author?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAuthor = (author?.isEmpty == false) ? author! : effectiveTitle
        let stableID = entry.link.isEmpty ? "feed-\(target.domain)-\(index)" : "feed-\(entry.link)"
        return DiscoverCardItem(
            id: stableID,
            articleID: stableID,
            canonicalURL: entry.link,
            sourceName: effectiveTitle,
            sourceDomain: target.domain,
            authors: [resolvedAuthor],
            title: entry.title,
            summary: entry.summary,
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: entry.estimatedReadingMinutes,
            coverImageURL: coverImageURL,
            editorialTone: .slate,
            topics: [],
            reasonKind: .favoriteAuthor,
            reasonLabel: String(localized: "From \(effectiveTitle)"),
            publishedAt: entry.publishedAt ?? .distantPast,
            blocks: blocks,
            bodyCompleteness: entry.bodyCompleteness,
            contentVersion: entry.contentVersion
        )
    }

    func quickSavePreviewEntry(_ entry: RSSFeedEntry, index: Int) {
        let card = makePreviewCard(for: entry, index: index)
        let saved = store.toggleDiscoverCardInQueue(card)
        showLocalToast(saved ? String(localized: "Saved to Queue") : String(localized: "Removed from Queue"))
    }

    func openPreviewEntry(_ entry: RSSFeedEntry, index: Int) {
        let card = makePreviewCard(for: entry, index: index)
        let preview = store.makePreviewItem(from: card)
        openLibraryItem(preview)
    }

    func openLibraryItem(_ item: LibraryItemViewModel) {
        if usesSplitDetailSelection, store.item(for: item.id) != nil {
            store.selectedArticleID = item.id
        } else {
            activeReaderItem = item
        }
    }

    func showLocalToast(_ message: String, undoAction: (() -> Void)? = nil) {
        localToastDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            localToastMessage = message
            localToastUndoAction = undoAction
        }
        let duration: Duration = undoAction != nil ? .seconds(3.5) : .seconds(2.4)
        localToastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                localToastMessage = nil
                localToastUndoAction = nil
            }
        }
    }
}
