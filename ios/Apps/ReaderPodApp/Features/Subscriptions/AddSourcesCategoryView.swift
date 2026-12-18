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
                _ = store.subscribeFeed(
                    urlString: resolvedURL.absoluteString,
                    title: writer.name,
                    sourceKind: .writer,
                    authorID: targetID,
                    authorAvatarURL: cachedAvatar,
                    telemetryTimer: timer
                )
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
        forwardingAddress ?? "your personal ReaderPod email"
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
                        Text(addressStatusMessage ?? "Forwarding email unavailable right now.")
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
}
