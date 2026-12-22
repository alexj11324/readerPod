import Foundation
import ReaderPodCore
import SwiftUI

struct SoftBlueFollowPill: View {
    let isFollowing: Bool
    var isLoading: Bool = false

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .tint(Color(uiColor: .systemBackground))
            } else {
                Text(isFollowing ? "Following" : "Follow")
                    .font(.subheadline.weight(.semibold))
            }
        }
        .foregroundStyle(isFollowing ? Color.primary : Color(uiColor: .systemBackground))
        .padding(.horizontal, 16)
        .frame(minWidth: 82)
        .frame(height: 36)
        .background(isFollowing ? Color(.tertiarySystemFill) : Color.primary, in: Capsule())
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

enum FeedURLMatcher {
    static func normalize(_ urlString: String) -> String {
        CanonicalURLNormalizer.normalizedKey(urlString)
    }

    /// Defensively collapses duplicate library items sharing the same canonical URL key
    /// or `(domain, normalizedTitle)` key so `FeedDetailView` never renders side-by-side duplicates
    /// even if stale cache existed prior to store-level deduplication.
    static func deduplicatedMatchingItems(_ items: [LibraryItemViewModel]) -> [LibraryItemViewModel] {
        guard items.count > 1 else { return items }

        func richness(_ item: LibraryItemViewModel) -> (Int, Int, Int, Int, Double, TimeInterval) {
            let isVerifiedFull = (item.bodyCompleteness == .full && !item.blocks.isEmpty) ? 1 : 0
            let totalChars = item.blocks.reduce(0) { $0 + $1.plainText.count }
            return (
                isVerifiedFull,
                item.blocks.count,
                totalChars,
                item.estimatedMinutes,
                item.progressRatio,
                (item.publishedAt ?? item.savedAt).timeIntervalSince1970
            )
        }

        var kept: [LibraryItemViewModel] = []
        kept.reserveCapacity(items.count)
        var urlIndex: [String: Int] = [:]
        var titleIndex: [String: Int] = [:]

        for candidate in items {
            let urlKey = CanonicalURLNormalizer.normalizedKey(candidate.canonicalURL)
            let titleKey = ReaderPodAppStore.normalizedTitleDedupKey(
                title: candidate.title,
                domain: candidate.sourceDomain,
                sourceType: candidate.sourceType
            )
            let existingIdx = (!urlKey.isEmpty ? urlIndex[urlKey] : nil) ?? titleKey.flatMap { titleIndex[$0] }
            if let idx = existingIdx {
                if richness(candidate) > richness(kept[idx]) {
                    kept[idx] = candidate
                }
                if !urlKey.isEmpty { urlIndex[urlKey] = idx }
                if let titleKey { titleIndex[titleKey] = idx }
            } else {
                let newIdx = kept.count
                kept.append(candidate)
                if !urlKey.isEmpty { urlIndex[urlKey] = newIdx }
                if let titleKey { titleIndex[titleKey] = newIdx }
            }
        }
        return kept
    }

    static func deduplicatedPreviewEntries(
        _ previewEntries: [RSSFeedEntry],
        excluding matched: [LibraryItemViewModel],
        targetDomain: String
    ) -> [RSSFeedEntry] {
        var seenURLs = Set(matched.map { CanonicalURLNormalizer.normalizedKey($0.canonicalURL) }.filter { !$0.isEmpty })
        var seenTitles = Set(matched.compactMap { item -> String? in
            if let key = ReaderPodAppStore.normalizedTitleDedupKey(
                title: item.title,
                domain: item.sourceDomain,
                sourceType: item.sourceType
            ) {
                return key
            }
            let t = item.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return t.isEmpty ? nil : t
        })

        let sorted = previewEntries.sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
        var result: [RSSFeedEntry] = []
        result.reserveCapacity(sorted.count)
        for entry in sorted {
            let normLink = CanonicalURLNormalizer.normalizedKey(entry.link)
            let entryDomain = URL(string: entry.link)?.host.map(FeedURLMatcher.normalizeDomain) ?? targetDomain
            let normTitleKey = ReaderPodAppStore.normalizedTitleDedupKey(
                title: entry.title,
                domain: entryDomain,
                sourceType: .web
            )
            let rawTitleLower = entry.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normLink.isEmpty && seenURLs.contains(normLink) { continue }
            if let normTitleKey, seenTitles.contains(normTitleKey) { continue }
            if !rawTitleLower.isEmpty && seenTitles.contains(rawTitleLower) { continue }

            if !normLink.isEmpty { seenURLs.insert(normLink) }
            if let normTitleKey { seenTitles.insert(normTitleKey) }
            if !rawTitleLower.isEmpty { seenTitles.insert(rawTitleLower) }
            result.append(entry)
        }
        return result
    }

    static func normalizeDomain(_ domain: String) -> String {
        AuthorIdentityMatcher.normalizedDomain(from: domain)
    }

    static func isMultiAuthorFeedURL(_ feedURL: String) -> Bool {
        let lower = feedURL.lowercased()
        return lower.contains("/author/")
            || lower.contains("/authors/")
            || lower.contains("/profile/")
            || lower.contains("/column/")
    }

    static func isMultiAuthorSource(domain: String, feedURL: String, title: String = "") -> Bool {
        if isMultiAuthorFeedURL(feedURL) || AuthorIdentityMatcher.isSharedHostingDomain(domain) {
            return true
        }
        if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: title, domain: domain)
        }
        return false
    }

    static func authorSlug(from feedURL: String) -> String? {
        guard let url = URL(string: feedURL) else { return nil }
        let components = url.pathComponents
            .map { $0.lowercased() }
            .filter { $0 != "/" && !$0.isEmpty }
        if let idx = components.firstIndex(of: "author"), idx + 1 < components.count {
            return components[idx + 1]
        }
        if let idx = components.firstIndex(of: "column"), idx + 1 < components.count {
            return components[idx + 1]
        }
        return nil
    }
}

// MARK: - Dynamic Writer Group Drill-Down List

struct WriterCategoryListView: View {
    let group: DynamicWriterGroup
    let rsshubEnabled: Bool
    @Bindable var store: ReaderPodAppStore
    let usesSplitDetailSelection: Bool
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var feedErrorAlertMessage: String?
    @State private var localToastMessage: String?
    @State private var localToastUndoAction: (() -> Void)?
    @State private var localToastDismissTask: Task<Void, Never>?

    init(
        group: DynamicWriterGroup,
        rsshubEnabled: Bool,
        store: ReaderPodAppStore,
        usesSplitDetailSelection: Bool = false,
        onToast: @escaping (String) -> Void
    ) {
        self.group = group
        self.rsshubEnabled = rsshubEnabled
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.onToast = onToast
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView(.vertical) {
                LazyVStack(spacing: 16) {
                    ForEach(group.writers) { writer in
                        let existing = store.matchingSubscription(for: writer)
                        let effectiveFeedURL = writer.effectiveFeedURL(rsshubEnabled: rsshubEnabled)

                        HStack(spacing: 12) {
                            NavigationLink {
                                AuthorDetailView(
                                    authorName: writer.title,
                                    sourceDomain: writer.siteDomain,
                                    authorID: writer.canonicalAuthorID,
                                    feedURLHint: effectiveFeedURL,
                                    store: store
                                )
                            } label: {
                                HStack(spacing: 12) {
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
                                }
                            }
                            .buttonStyle(.plain)

                            Spacer(minLength: 8)

                            Button {
                                if let existing {
                                    store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                                    showLocalToast(String(localized: "Unfollowed \(writer.title)")) { store.restoreSubscription(existing) }
                                } else if store.subscribeFeed(
                                    urlString: effectiveFeedURL,
                                    title: writer.title,
                                    sourceKind: .writer,
                                    authorID: writer.canonicalAuthorID,
                                    authorAvatarURL: writer.resolvedIconURL?.absoluteString ?? AuthorAvatarCache.url(
                                        authorID: writer.canonicalAuthorID,
                                        authorName: writer.title,
                                        domain: writer.siteDomain
                                    )?.absoluteString,
                                    siteDomainOverride: writer.siteDomain,
                                    fallbackFeedURL: writer.fallbackFeedURL
                                ) {
                                    showLocalToast(String(localized: "Following \(writer.title)"))
                                } else {
                                    feedErrorAlertMessage = String(localized: "Couldn't subscribe to \"\(writer.title)\". Please verify the feed URL and try again.")
                                }
                            } label: {
                                SoftBlueFollowPill(isFollowing: existing != nil)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 72)
            }
            .readerPodSoftScrollEdges()
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())

            if let localToastMessage {
                DiscoverDarkToastBar(
                    message: localToastMessage,
                    undoTitle: localToastUndoAction != nil ? String(localized: "Undo") : nil,
                    onUndo: localToastUndoAction.map { undo in
                        {
                            self.localToastDismissTask?.cancel()
                            undo()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                self.localToastMessage = nil
                                self.localToastUndoAction = nil
                            }
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, store.audioPlayer.hasActiveSession ? 84 : 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle(group.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)
        .task(id: group.id) {
            _ = await AuthorDirectory.hydrateWritersBatch(group.writers.prefix(25).map(\.writerBatchLookupItem))
        }
        .alert(
            "Unable to Follow Feed",
            isPresented: Binding(get: { feedErrorAlertMessage != nil }, set: { if !$0 { feedErrorAlertMessage = nil } })
        ) {
            Button("OK", role: .cancel) { feedErrorAlertMessage = nil }
        } message: {
            Text(feedErrorAlertMessage ?? "")
        }
    }

    private func showLocalToast(_ message: String, undoAction: (() -> Void)? = nil) {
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
