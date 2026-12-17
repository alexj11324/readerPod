import AuthenticationServices
import ReaderPodCore
import SwiftUI
#if DEBUG && targetEnvironment(simulator)
import Darwin
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Unified Add Sources Sheet (Issues #12 & #48)

/// Single unified Add Sources experience shared by Inbox (`+`), Following (`+`), empty states,
/// and Gmail session-expired banners — hosted ONCE at `ReaderPodApp` root via `SourceAddCoordinator`.
///
/// Architectural guarantees:
/// - Zero duplicated menus, zero duplicated Gmail/Forwarding sheets, zero stacked sheet-on-sheet modals.
/// - Strict 4-Class Image Separation: Writers use `AuthorPortraitAvatarView` (portrait or initials,
///   NEVER publisher logos), Feeds use `SourceFaviconView(preferSiteIconOnly: true)`, Newsletters use
///   `NewsletterSenderBadgeView`.
/// - Selecting a Writer pushes `AuthorDetailView` keyed by canonical `author_id`; selecting a
///   Publisher/RSS URL pushes `FeedDetailView` keyed by canonical `feed_id` / `feedURL`.
public struct AddSourcesView: View {
    @Bindable var store: ReaderPodAppStore
    let initialRoute: SourceAddRoute

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    private enum AddSourcesAlertAction {
        case none
        case retryConnectGmail
        case retryForwardingCheck
    }

    @State private var selectedTab: SourceAddTab
    @State private var searchText: String = ""
    @State private var resolvingFeedKeys: Set<String> = []
    @State private var gmailHealth: GmailConnectionHealth? = nil
    @State private var gmailAccountEmail: String? = nil
    @State private var gmailRefreshID = UUID()
    @State private var isConnectingGmail: Bool = false
    @State private var isPushingGmailManagement: Bool = false
    @State private var oauthCoordinator = GmailOAuthSessionCoordinator()
    @State private var copiedForwardingAddress: Bool = false
    @State private var isInstructionsExpanded: Bool = false
    @State private var isCheckingForwarded: Bool = false
    @State private var forwardingStatusMessage: String? = nil
    @State private var forwardingStatusIsNeutral: Bool = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String? = nil
    @State private var alertAction: AddSourcesAlertAction = .none
    @State private var statusBanner: String? = nil
    @State private var statusBannerTask: Task<Void, Never>? = nil

    public init(store: ReaderPodAppStore, initialRoute: SourceAddRoute) {
        self.store = store
        self.initialRoute = initialRoute
        self._selectedTab = State(initialValue: initialRoute.initialTab)
        self._isPushingGmailManagement = State(initialValue: initialRoute.openGmailManagement)
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var looksLikeURLInput: Bool {
        let lower = trimmedQuery.lowercased()
        guard !lower.isEmpty, !lower.contains(" ") else { return false }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return lower.contains(".")
        }
        return lower.contains(".") && lower.count >= 4
    }

    private var normalizedEnteredFeedURL: String {
        guard looksLikeURLInput else { return "" }
        if trimmedQuery.lowercased().hasPrefix("http://") || trimmedQuery.lowercased().hasPrefix("https://") {
            return trimmedQuery
        }
        return "https://\(trimmedQuery)"
    }

    private var enteredHostDisplay: String {
        AuthorIdentityMatcher.normalizedDomain(from: normalizedEnteredFeedURL)
    }

    private var matchingSuggestedWriters: [SuggestedWriter] {
        guard !trimmedQuery.isEmpty else { return [] }
        let needle = trimmedQuery.lowercased()
        return DiscoverWritersCatalog.all.filter { writer in
            writer.name.lowercased().contains(needle)
                || writer.domain.lowercased().contains(needle)
                || writer.feedURL.lowercased().contains(needle)
        }
    }

    private var matchingFollowedSources: [FeedSubscriptionItem] {
        guard !trimmedQuery.isEmpty else { return [] }
        let needle = trimmedQuery.lowercased()
        let matchedWriterFeedKeys = Set(matchingSuggestedWriters.map { AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) })
        return store.subscriptions.filter { sub in
            guard !matchedWriterFeedKeys.contains(AuthorIdentityMatcher.normalizedFeedURL(sub.feedURL)) else {
                return false
            }
            return sub.title.lowercased().contains(needle)
                || sub.siteDomain.lowercased().contains(needle)
                || sub.feedURL.lowercased().contains(needle)
        }
    }

    private var visibleHydrationCandidates: [AuthorBatchLookupItem] {
        if !trimmedQuery.isEmpty {
            return matchingSuggestedWriters.prefix(25).map(\.batchLookupItem)
        }
        return DiscoverWritersCatalog.all.prefix(25).map(\.batchLookupItem)
    }

    private var hydrationBatchTaskID: String {
        guard selectedTab == .feedsAndWriters else { return "newsletters" }
        return trimmedQuery.isEmpty ? "catalog-default" : "search:\(trimmedQuery.lowercased())"
    }

    private var isShowingAlert: Binding<Bool> {
        Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil; alertAction = .none } }
        )
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Source category", selection: $selectedTab) {
                    ForEach(SourceAddTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .accessibilityIdentifier("addSources.tabPicker")

                Group {
                    if selectedTab == .feedsAndWriters {
                        feedsAndWritersContent
                    } else {
                        newslettersContent
                    }
                }
            }
            .background(DesignTokens.Colors.groupedSurface.ignoresSafeArea())
            .navigationTitle("Add Sources")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        store.sourceAddCoordinator.dismiss()
                        dismiss()
                    }
                    .accessibilityIdentifier("addSources.doneButton")
                }
            }
            .navigationDestination(isPresented: $isPushingGmailManagement) {
                GmailConnectionDetailView(
                    store: store,
                    forwardingAddress: store.newsletterForwardingAddress
                )
            }
            .overlay(alignment: .bottom) {
                if let statusBanner {
                    DiscoverDarkToastBar(
                        systemImage: "checkmark.circle.fill",
                        message: statusBanner
                    )
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .padding(.bottom, DesignTokens.Spacing.lg)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: statusBanner)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.gmailAuthDidChange"))) { _ in
            gmailHealth = nil
            gmailAccountEmail = nil
            gmailRefreshID = UUID()
        }
        .task(id: selectedTab == .newsletters ? gmailRefreshID : nil) {
            guard selectedTab == .newsletters else { return }
            await refreshGmailConnectionState(for: gmailRefreshID)
        }
        .onChange(of: store.sourceAddCoordinator.presentationRevision) { _, _ in
            if let route = store.sourceAddCoordinator.activeRoute {
                selectedTab = route.initialTab
                if route.openGmailManagement {
                    isPushingGmailManagement = true
                }
            }
        }
        .onAppear {
            #if DEBUG && targetEnvironment(simulator)
            AddSourcesSnapshotWitness.signal("surface-appeared")
            #endif
        }
        .task(id: hydrationBatchTaskID) {
            guard selectedTab == .feedsAndWriters else { return }
            if !trimmedQuery.isEmpty {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            let candidates = visibleHydrationCandidates
            guard !candidates.isEmpty else { return }
            #if DEBUG && targetEnvironment(simulator)
            AddSourcesSnapshotWitness.signal("hydrate-begin")
            defer { AddSourcesSnapshotWitness.signal("hydrate-finished") }
            #endif
            _ = await AuthorDirectory.hydrateWritersBatch(candidates)
        }
        .alert(alertTitle, isPresented: isShowingAlert) {
            switch alertAction {
            case .retryConnectGmail:
                Button("Try Again") {
                    alertAction = .none
                    connectGmail()
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .retryForwardingCheck:
                Button("Try Again") {
                    alertAction = .none
                    checkForwardedIssues()
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .none:
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - Tab 1: Feeds & Writers (Search, Direct RSS/URL, Category Carousels)

    private var feedsAndWritersContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.xl) {
                if trimmedQuery.isEmpty {
                    ForEach(WriterCategory.allCases) { category in
                        categoryCarouselSection(category)
                    }
                } else {
                    searchResultsContent
                }
            }
            .padding(.top, DesignTokens.Spacing.sm)
            .padding(.bottom, DesignTokens.Spacing.xxxl)
        }
        .background(DesignTokens.Colors.canvas(for: colorScheme))
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search writers, feeds, or paste URL"
        )
        .onSubmit(of: .search) {
            if looksLikeURLInput {
                followCustomFeedURL(normalizedEnteredFeedURL, host: enteredHostDisplay)
            }
        }
        .accessibilityIdentifier("addSources.feedsAndWritersContent")
    }

    private func categoryCarouselSection(_ category: WriterCategory) -> some View {
        let categoryWriters = DiscoverWritersCatalog.writers(in: category)
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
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
                        writerCarouselCard(writer)
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
            }
        }
    }

    private func writerCarouselCard(_ writer: SuggestedWriter) -> some View {
        let matchedSub = matchingSubscription(for: writer)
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
                toggleFollowWriter(writer, existing: matchedSub)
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

    @ViewBuilder
    private var searchResultsContent: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            if looksLikeURLInput {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    Text("Direct Feed / Website URL")
                        .font(DesignTokens.Typography.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.horizontal, DesignTokens.Spacing.lg)

                    directURLFeedRow(urlString: normalizedEnteredFeedURL, host: enteredHostDisplay)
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

            if !looksLikeURLInput && matchingSuggestedWriters.isEmpty && matchingFollowedSources.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Writers or Feeds", systemImage: "magnifyingglass")
                } description: {
                    Text("Paste any blog, Substack, or RSS feed URL (for example, sspai.com/feed) to subscribe directly.")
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
                    onToast: { showStatusBanner($0) }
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
                    store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                    showStatusBanner("Unsubscribed from \(existing.title)")
                } else {
                    followCustomFeedURL(urlString, host: host)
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
        let existing = matchingSubscription(for: writer)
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
                toggleFollowWriter(writer, existing: existing)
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
                        onToast: { showStatusBanner($0) }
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

                        Text("\(sub.sourceKind.singularLabel) · \(sub.siteDomain)")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text("Following")
                .font(DesignTokens.Typography.caption.weight(.semibold))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.vertical, DesignTokens.Spacing.xs)
                .background(Color(.tertiarySystemFill), in: Capsule())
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

    // MARK: - Tab 2: Newsletters (Gmail Connection Management + Email Forwarding)

    private var newslettersContent: some View {
        List {
            // Section 1: Account-level Gmail OAuth Connection (strictly separated from sender subscriptions)
            Section {
                HStack(spacing: DesignTokens.Spacing.md) {
                    GmailBrandIcon(size: 40)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Gmail Sync")
                            .font(DesignTokens.Typography.cardTitle)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)

                        Text(gmailStatusDescription)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(gmailHealth == .sessionExpired ? DesignTokens.Colors.warning : DesignTokens.Colors.textSecondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, DesignTokens.Spacing.xs)

                switch gmailHealth {
                case .some(.disconnected):
                    Button {
                        connectGmail()
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            if isConnectingGmail {
                                ProgressView().tint(DesignTokens.Colors.systemBackground)
                            }
                            Text(isConnectingGmail ? "Connecting Gmail…" : "Connect Gmail")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                        }
                        .foregroundStyle(DesignTokens.Colors.systemBackground)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(DesignTokens.Colors.textPrimary, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isConnectingGmail)
                    .accessibilityIdentifier("addSources.newsletters.connectGmailButton")
                    .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.sm, leading: DesignTokens.Spacing.lg, bottom: DesignTokens.Spacing.sm, trailing: DesignTokens.Spacing.lg))

                case .some(.connected):
                    Button {
                        isPushingGmailManagement = true
                    } label: {
                        HStack {
                            Label("Choose Newsletters & Manage Connection", systemImage: "envelope.badge")
                                .font(DesignTokens.Typography.subheadlineMedium)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(DesignTokens.Typography.caption.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("addSources.newsletters.manageGmailButton")

                case .some(.sessionExpired):
                    Button {
                        connectGmail()
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            if isConnectingGmail {
                                ProgressView().tint(DesignTokens.Colors.systemBackground)
                            }
                            Text(isConnectingGmail ? "Reconnecting Gmail…" : "Reconnect Gmail")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                        }
                        .foregroundStyle(DesignTokens.Colors.systemBackground)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(DesignTokens.Colors.textPrimary, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isConnectingGmail)
                    .accessibilityIdentifier("addSources.newsletters.reconnectGmailButton")

                    Button {
                        isPushingGmailManagement = true
                    } label: {
                        HStack {
                            Label("Manage Gmail Connection", systemImage: "gearshape")
                                .font(DesignTokens.Typography.subheadline)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(DesignTokens.Typography.caption.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                case nil:
                    EmptyView()
                }
            } header: {
                Text("Gmail Connection")
            } footer: {
                Text("Connect your Gmail account to discover and choose which newsletter senders arrive in your Inbox. You stay in control of every sender.")
            }

            // Section 2: Dedicated Email Forwarding (Inline steps — zero stacked sheet)
            Section {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(copiedForwardingAddress ? "Copied to clipboard" : "Your ReaderPod email")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(copiedForwardingAddress ? DesignTokens.Colors.success : DesignTokens.Colors.textSecondary)

                        Text(store.newsletterForwardingAddress)
                            .font(DesignTokens.Typography.subheadlineMedium.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }

                    Spacer(minLength: DesignTokens.Spacing.xs)

                    Button {
                        copyForwardingAddress()
                    } label: {
                        Image(systemName: copiedForwardingAddress ? "checkmark" : "doc.on.doc")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(copiedForwardingAddress ? DesignTokens.Colors.success : DesignTokens.Colors.textPrimary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy ReaderPod forwarding email")
                    .accessibilityIdentifier("addSources.newsletters.copyForwardingButton")

                    ShareLink(item: store.newsletterForwardingAddress) {
                        Image(systemName: "square.and.arrow.up")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Share ReaderPod forwarding email")
                }

                Button {
                    checkForwardedIssues()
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
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isCheckingForwarded)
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
                            steps: "Settings → Forwarding and POP/IMAP → Add \(store.newsletterForwardingAddress), then create a filter forwarding your newsletters."
                        )
                        forwardingInstructionRow(
                            provider: "Apple Mail / iCloud",
                            steps: "icloud.com/mail → Settings → Rules → Add a Rule matching newsletter senders and forward to \(store.newsletterForwardingAddress)."
                        )
                        forwardingInstructionRow(
                            provider: "Outlook",
                            steps: "Settings → Mail → Rules → Add new rule → Action: Forward to \(store.newsletterForwardingAddress)."
                        )
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                }
                .font(DesignTokens.Typography.subheadline)
            } header: {
                Text("Email Forwarding")
            } footer: {
                Text("Subscribe to any newsletter using your ReaderPod email or set up automatic forwarding rules from your mail provider.")
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("addSources.newslettersContent")
    }

    private func forwardingInstructionRow(provider: String, steps: String) -> some View {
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

    private var gmailStatusDescription: String {
        switch gmailHealth {
        case .some(.connected):
            if let email = gmailAccountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                return "Connected as \(email)"
            }
            return "Connected"
        case .some(.sessionExpired):
            if let email = gmailAccountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                return "Session expired for \(email) — reconnect to sync"
            }
            return "Session expired — reconnect to resume syncing"
        case .some(.disconnected):
            return "Not connected · Sync newsletters straight to Inbox"
        case nil:
            return "Checking Gmail connection…"
        }
    }

    // MARK: - Canonical Subscription Matching & Actions

    private func matchingSubscription(for writer: SuggestedWriter) -> FeedSubscriptionItem? {
        let targetAuthorID = writer.canonicalAuthorID.lowercased()
        let targetFeedKey = AuthorIdentityMatcher.normalizedFeedURL(writer.feedURL)
        return store.subscriptions.first { sub in
            if let subAuthorID = sub.authorID?.lowercased(), subAuthorID == targetAuthorID {
                return true
            }
            return AuthorIdentityMatcher.normalizedFeedURL(sub.feedURL) == targetFeedKey
        }
    }

    private func toggleFollowWriter(_ writer: SuggestedWriter, existing: FeedSubscriptionItem?) {
        if let existing {
            withAnimation(.snappy) {
                store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
            }
            showStatusBanner("Unfollowed \(writer.name)")
            return
        }

        let key = writer.canonicalAuthorID
        guard !resolvingFeedKeys.contains(key) else { return }
        resolvingFeedKeys.insert(key)
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: store.isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .rss,
            networkState: networkState
        )

        Task { @MainActor in
            defer { resolvingFeedKeys.remove(key) }
            do {
                let (_, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(
                    from: writer.feedURL,
                    maxEntries: 12
                )
                let cachedAvatar = AuthorAvatarCache.url(
                    authorID: writer.canonicalAuthorID,
                    authorName: writer.name,
                    domain: writer.domain
                )?.absoluteString
                if store.subscribeFeed(
                    urlString: resolvedURL.absoluteString,
                    title: writer.name,
                    sourceKind: .writer,
                    authorID: writer.canonicalAuthorID,
                    authorAvatarURL: cachedAvatar,
                    telemetryTimer: timer
                ) {
                    store.sourceAddCoordinator.notifySourceAdded(title: writer.name, kind: .writer)
                    showStatusBanner("Following \(writer.name)")
                }
            } catch {
                LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                    operationID: timer.operationID,
                    sourceType: .rss,
                    errorCategory: ReliabilityErrorCategory.classify(error),
                    durationMS: timer.elapsedMilliseconds(),
                    networkState: networkState
                )
                alertTitle = "Couldn't Follow \(writer.name)"
                alertMessage = ReaderPodAppStore.friendlyFeedErrorMessage(for: error)
                alertAction = .none
            }
        }
    }

    private func followCustomFeedURL(_ urlString: String, host: String) {
        let key = AuthorIdentityMatcher.normalizedFeedURL(urlString)
        guard !key.isEmpty, !resolvingFeedKeys.contains(key) else { return }
        resolvingFeedKeys.insert(key)
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: store.isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .rss,
            networkState: networkState
        )

        Task { @MainActor in
            defer { resolvingFeedKeys.remove(key) }
            do {
                let (parsed, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(
                    from: urlString,
                    maxEntries: 12
                )
                let title = parsed.feedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedTitle = title.flatMap { $0.isEmpty ? nil : $0 }
                    ?? (host.isEmpty ? resolvedURL.host ?? urlString : host)
                let inferredKind = AuthorIdentityMatcher.inferSourceKind(
                    feedURL: resolvedURL.absoluteString,
                    siteDomain: AuthorIdentityMatcher.normalizedDomain(from: resolvedURL.absoluteString),
                    title: resolvedTitle
                )
                if store.subscribeFeed(
                    urlString: resolvedURL.absoluteString,
                    title: resolvedTitle,
                    sourceKind: inferredKind,
                    telemetryTimer: timer
                ) {
                    store.sourceAddCoordinator.notifySourceAdded(title: resolvedTitle, kind: inferredKind)
                    showStatusBanner("Subscribed to \(resolvedTitle)")
                }
            } catch {
                LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                    operationID: timer.operationID,
                    sourceType: .rss,
                    errorCategory: ReliabilityErrorCategory.classify(error),
                    durationMS: timer.elapsedMilliseconds(),
                    networkState: networkState
                )
                alertTitle = "Couldn't Add Feed"
                alertMessage = ReaderPodAppStore.friendlyFeedErrorMessage(for: error)
                alertAction = .none
            }
        }
    }

    @MainActor
    private func refreshGmailConnectionState(for request: UUID) async {
        guard !Task.isCancelled, selectedTab == .newsletters, gmailRefreshID == request else { return }
        gmailHealth = nil
        gmailAccountEmail = nil
        let connection = await IntegrationsService.shared.gmailConnectionSnapshot()
        guard !Task.isCancelled, selectedTab == .newsletters, gmailRefreshID == request else { return }
        gmailHealth = connection.health
        gmailAccountEmail = connection.email
    }

    private func connectGmail() {
        guard !isConnectingGmail else { return }
        isConnectingGmail = true
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: store.isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .newsletter,
            networkState: networkState
        )
        Task { @MainActor in
            defer { isConnectingGmail = false }
            do {
                guard let connectURL = try await IntegrationsService.shared.fetchGmailConnectURL() else {
                    LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                        operationID: timer.operationID,
                        sourceType: .newsletter,
                        errorCategory: .http5xx,
                        durationMS: timer.elapsedMilliseconds(),
                        networkState: networkState
                    )
                    alertTitle = "Gmail Sync Unavailable"
                    alertMessage = "Gmail OAuth isn't available right now. Use Email Forwarding below to receive your newsletters in Inbox."
                    alertAction = .none
                    return
                }
                do {
                    let callbackURL = try await oauthCoordinator.startOAuth(url: connectURL)
                    switch GmailOAuthCallbackParser.parse(callbackURL) {
                    case .token(let token):
                        if let payload = GmailOAuthCallbackParser.parseTokenPayload(callbackURL) {
                            IntegrationsService.storeGmailTokens(payload)
                            gmailAccountEmail = payload.accountEmail
                        } else {
                            IntegrationCredentialStore.save(token, for: .gmailAccessToken)
                            IntegrationsService.setGmailSessionExpired(false)
                        }
                        gmailHealth = .connected
                        LiveServicesManager.reliabilityTelemetry.recordSourceAddCompleted(
                            operationID: timer.operationID,
                            sourceType: .newsletter,
                            durationMS: timer.elapsedMilliseconds(),
                            itemsAdded: 1,
                            networkState: networkState
                        )
                        isPushingGmailManagement = true
                    case .error, .missingToken:
                        LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                            operationID: timer.operationID,
                            sourceType: .newsletter,
                            errorCategory: .http4xx,
                            durationMS: timer.elapsedMilliseconds(),
                            networkState: networkState
                        )
                        alertTitle = "Couldn't Connect Gmail"
                        alertMessage = "Google authorization didn't finish. Please try again."
                        alertAction = .retryConnectGmail
                    }
                } catch let authError as ASWebAuthenticationSessionError where authError.code == .canceledLogin {
                    LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                        operationID: timer.operationID,
                        sourceType: .newsletter,
                        errorCategory: .cancelled,
                        durationMS: timer.elapsedMilliseconds(),
                        networkState: networkState
                    )
                    return
                } catch {
                    openURL(connectURL)
                }
            } catch {
                LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                    operationID: timer.operationID,
                    sourceType: .newsletter,
                    errorCategory: ReliabilityErrorCategory.classify(error),
                    durationMS: timer.elapsedMilliseconds(),
                    networkState: networkState
                )
                alertTitle = "Couldn't Connect Gmail"
                alertMessage = "We couldn't reach Gmail right now. Please check your connection and try again."
                alertAction = .retryConnectGmail
            }
        }
    }

    private func copyForwardingAddress() {
        #if canImport(UIKit)
        UIPasteboard.general.string = store.newsletterForwardingAddress
        ClipboardLinkPromptModifier.markInternalCopyHandled()
        #endif
        withAnimation(.easeInOut(duration: 0.18)) {
            copiedForwardingAddress = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeInOut(duration: 0.18)) {
                copiedForwardingAddress = false
            }
        }
    }

    private func checkForwardedIssues() {
        guard !isCheckingForwarded else { return }
        isCheckingForwarded = true
        forwardingStatusMessage = nil
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: store.isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .newsletter,
            networkState: networkState
        )
        Task { @MainActor in
            defer { isCheckingForwarded = false }
            do {
                let forwarded = try await IntegrationsService.shared.fetchForwardedNewsletters(
                    forwardingAddress: store.newsletterForwardingAddress
                )
                let added = forwarded.isEmpty ? 0 : store.ingestGmailNewsletters(forwarded)
                LiveServicesManager.reliabilityTelemetry.recordSourceAddCompleted(
                    operationID: timer.operationID,
                    sourceType: .newsletter,
                    durationMS: timer.elapsedMilliseconds(),
                    itemsAdded: added,
                    networkState: networkState
                )
                if forwarded.isEmpty {
                    forwardingStatusIsNeutral = true
                    forwardingStatusMessage = "No new forwarded issues yet."
                } else {
                    forwardingStatusIsNeutral = (added == 0)
                    forwardingStatusMessage = added > 0
                        ? "Added \(added) new forwarded \(added == 1 ? "issue" : "issues") to Inbox."
                        : "All forwarded issues are already in your Inbox."
                }
            } catch {
                LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                    operationID: timer.operationID,
                    sourceType: .newsletter,
                    errorCategory: ReliabilityErrorCategory.classify(error),
                    durationMS: timer.elapsedMilliseconds(),
                    networkState: networkState
                )
                alertTitle = "Couldn't Check Forwarded Issues"
                alertMessage = "We couldn't reach your forwarding inbox right now. Please try again."
                alertAction = .retryForwardingCheck
            }
        }
    }

    private func showStatusBanner(_ message: String) {
        statusBannerTask?.cancel()
        withAnimation(.snappy) { statusBanner = message }
        statusBannerTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { statusBanner = nil }
        }
    }
}


#if DEBUG && targetEnvironment(simulator)
/// Payload-free liveness witness for existing synthetic XCTest routes. No normal or Release runtime.
@MainActor
enum AddSourcesSnapshotWitness {
    private static let prefix: String? = {
        let process = ProcessInfo.processInfo
        guard let raw = process.environment["READERPOD_TEST_ADD_SOURCES_HEARTBEAT"],
              let id = UUID(uuidString: raw),
              let screen = process.arguments.firstIndex(of: "--acceptance-screen"),
              screen + 1 < process.arguments.count,
              ["add_sources", "inbox"].contains(process.arguments[screen + 1]) else { return nil }
        return "app.readerpod.test.addsources." + id.uuidString.lowercased()
    }()
    private static var started = false

    static func signal(_ event: String) {
        guard let prefix else { return }
        _ = (prefix + "." + event).withCString { notify_post($0) }
    }

    static func startRootHeartbeat() {
        guard prefix != nil, !started else { return }
        started = true
        signal("root-appeared")
        Task { @MainActor in
            for _ in 0..<100 {
                guard !Task.isCancelled else { return }
                signal("main-beat")
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
            }
        }
    }
}
#endif
