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
        var normalized = urlString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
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
                    },
                    onDismiss: {
                        self.localToastDismissTask?.cancel()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            self.localToastMessage = nil
                            self.localToastUndoAction = nil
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
