import ReaderPodCore
import SwiftUI

// MARK: - Starter Packs Horizontal Carousel (Reused in AddSourcesView & Feeds Empty State)

/// Calm, Apple-native horizontal carousel of curated Starter Packs.
/// Uses canonical `DesignTokens` and native grouped content surfaces (zero Liquid Glass on cards,
/// zero raw hex, crisp 4pt/8pt spatial rhythm, >= 44pt tap targets).
struct StarterPacksCarouselSection: View {
    @Bindable var store: ReaderPodAppStore
    let packs: [FeedStarterPackDTO]
    let rsshubEnabled: Bool
    let accessibilityPrefix: String
    let onSelectPack: (FeedStarterPackDTO) -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        if !packs.isEmpty {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                    Text("Starter Packs")
                        .font(DesignTokens.Typography.sectionHeader)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: DesignTokens.Spacing.xs)
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                        ForEach(packs) { pack in
                            let items = pack.availableItems(rsshubEnabled: rsshubEnabled)
                            let followed = items.reduce(0) { count, item in
                                count + (store.matchingSubscription(for: item) != nil ? 1 : 0)
                            }
                            StarterPackCardView(
                                pack: pack,
                                items: items,
                                followedCount: followed,
                                localeIdentifier: locale.identifier,
                                onTap: { onSelectPack(pack) }
                            )
                            .accessibilityIdentifier("\(accessibilityPrefix).starterPack.\(pack.id)")
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .padding(.vertical, DesignTokens.Spacing.xs)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("\(accessibilityPrefix).starterPacks")
        }
    }
}

// MARK: - Individual Starter Pack Card

private struct StarterPackCardView: View {
    let pack: FeedStarterPackDTO
    let items: [FeedDirectoryItemDTO]
    let followedCount: Int
    let localeIdentifier: String
    let onTap: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var accentColor: Color {
        DesignTokens.Colors.starterPackAccent(for: pack.accentToken)
    }

    private var localizedTitle: String {
        pack.localizedTitle(for: localeIdentifier)
    }

    private var localizedSubtitle: String {
        pack.localizedSubtitle(for: localeIdentifier)
    }

    private var isAllFollowed: Bool {
        !items.isEmpty && followedCount == items.count
    }

    private var statusBadgeText: String {
        if isAllFollowed {
            return String(localized: "Followed")
        }
        if followedCount > 0 {
            return "\(followedCount)/\(items.count)"
        }
        return String(localized: "\(items.count) sources")
    }

    var body: some View {
        Button(action: onTap) {
            cardContent
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            followedCount > 0
                ? String(localized: "\(localizedTitle), \(followedCount) of \(items.count) followed")
                : String(localized: "\(localizedTitle), \(items.count) sources")
        )
        .accessibilityHint(localizedSubtitle)
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                Image(systemName: pack.icon)
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(accentColor)
                    .frame(width: 36, height: 36)
                    .background(
                        accentColor.opacity(colorScheme == .dark ? 0.22 : 0.12),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .accessibilityHidden(true)

                Spacer(minLength: DesignTokens.Spacing.xs)

                HStack(spacing: DesignTokens.Spacing.xs) {
                    if isAllFollowed {
                        Image(systemName: "checkmark.circle.fill")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.success)
                            .accessibilityHidden(true)
                    }
                    Text(statusBadgeText)
                        .font(DesignTokens.Typography.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(isAllFollowed ? DesignTokens.Colors.success : DesignTokens.Colors.textSecondary)
                        .fixedSize()
                }
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(localizedTitle)
                    .font(DesignTokens.Typography.cardTitle)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                Text(localizedSubtitle)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DesignTokens.Spacing.xs)

            HStack(spacing: DesignTokens.Spacing.xs) {
                ForEach(Array(items.prefix(4))) { item in
                    starterPackPreviewIcon(for: item)
                }
                Spacer(minLength: DesignTokens.Spacing.xs)
                Image(systemName: "chevron.right")
                    .font(DesignTokens.Typography.captionSemibold)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(width: 260, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .readerPodGroupedSurface(cornerRadius: DesignTokens.Radius.lg)
        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
    }

    @ViewBuilder
    private func starterPackPreviewIcon(for item: FeedDirectoryItemDTO) -> some View {
        if item.resolvedFollowedSourceKind == .writer {
            AuthorPortraitAvatarView(
                authorName: item.title,
                domain: item.siteDomain,
                avatarURL: item.resolvedIconURL,
                authorID: item.canonicalAuthorID,
                allowPersonalSiteIconFallback: true,
                feedURL: item.feedURL,
                size: 22,
                cornerRadius: 6,
                isCircular: false
            )
        } else {
            SourceFaviconView(
                domain: item.siteDomain,
                fallbackTitle: item.title,
                artworkURL: item.resolvedIconURL,
                size: 22,
                cornerRadius: 6,
                preferSiteIconOnly: item.resolvedIconURL == nil
            )
        }
    }
}

// MARK: - Starter Pack Detail Sheet (Checklist + Bounded-Concurrency Batch Follow)

public struct StarterPackDetailSheet: View {
    @Bindable var store: ReaderPodAppStore
    let pack: FeedStarterPackDTO
    let rsshubEnabled: Bool
    let onBatchFollowed: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale

    @State private var coordinator: StarterPackBatchCoordinator
    @State private var batchTask: Task<Void, Never>? = nil

    public init(
        store: ReaderPodAppStore,
        pack: FeedStarterPackDTO,
        rsshubEnabled: Bool,
        onBatchFollowed: @escaping (String) -> Void = { _ in }
    ) {
        self.store = store
        self.pack = pack
        self.rsshubEnabled = rsshubEnabled
        self.onBatchFollowed = onBatchFollowed
        self._coordinator = State(
            initialValue: StarterPackBatchCoordinator(
                pack: pack,
                rsshubEnabled: rsshubEnabled,
                isAlreadyFollowed: { store.matchingSubscription(for: $0) != nil }
            )
        )
    }

    private var accentColor: Color {
        DesignTokens.Colors.starterPackAccent(for: pack.accentToken)
    }

    private var localizedTitle: String {
        pack.localizedTitle(for: locale.identifier)
    }

    private var localizedSubtitle: String {
        pack.localizedSubtitle(for: locale.identifier)
    }

    private var primaryCTALabel: String {
        if coordinator.isSubscribing {
            return String(localized: "Following \(coordinator.completedInBatch) of \(coordinator.totalInBatch)…")
        }
        if coordinator.allFollowed {
            return String(localized: "All Followed")
        }
        let selectedCount = coordinator.selectedItemsToFollow.count
        if selectedCount == 0 {
            return String(localized: "Select Sources to Follow")
        }
        if coordinator.hasOnlyFailedSelected {
            return String(localized: "Retry Failed (\(selectedCount))")
        }
        if coordinator.allUnfollowedSelected {
            return String(localized: "Follow All (\(selectedCount))")
        }
        return String(localized: "Follow \(selectedCount) Selected")
    }

    private var isPrimaryCTADisabled: Bool {
        coordinator.isSubscribing || coordinator.allFollowed || coordinator.selectedItemsToFollow.isEmpty
    }

    public var body: some View {
        NavigationStack {
            List {
                headerSection

                if let result = coordinator.lastBatchResult, result.failedCount > 0 {
                    failureNoticeSection(result: result)
                }

                sourcesSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Starter Pack")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("starterPack.detail.doneButton")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomActionBar
            }
            .onChange(of: store.subscriptions.count) { _, _ in
                coordinator.syncExternalFollowedState { store.matchingSubscription(for: $0) != nil }
            }
            .onDisappear {
                batchTask?.cancel()
                batchTask = nil
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var headerSection: some View {
        Section {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                Image(systemName: pack.icon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .frame(width: 48, height: 48)
                    .background(
                        accentColor.opacity(colorScheme == .dark ? 0.22 : 0.12),
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text(localizedTitle)
                        .font(DesignTokens.Typography.sectionHeader)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(localizedSubtitle)
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: DesignTokens.Spacing.xs) {
                        if coordinator.allFollowed {
                            Image(systemName: "checkmark.circle.fill")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.success)
                        }
                        Text(String(localized: "\(coordinator.followedCount) of \(coordinator.totalCount) followed"))
                            .font(DesignTokens.Typography.footnote.weight(.medium).monospacedDigit())
                            .foregroundStyle(
                                coordinator.allFollowed
                                    ? DesignTokens.Colors.success
                                    : DesignTokens.Colors.textSecondary
                            )
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.vertical, DesignTokens.Spacing.xs)
        }
    }

    private func failureNoticeSection(result: StarterPackBatchResult) -> some View {
        Section {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(result.isPartialFailure ? DesignTokens.Colors.warning : DesignTokens.Colors.destructive)
                    .accessibilityHidden(true)

                Text(failureBannerCopy(for: result))
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, DesignTokens.Spacing.xs)
            .accessibilityIdentifier("starterPack.detail.failureNotice")
        }
    }

    private func failureBannerCopy(for result: StarterPackBatchResult) -> String {
        if result.isPartialFailure {
            return String(localized: "Followed \(result.succeededCount) of \(result.attemptedCount) sources. \(result.failedCount) couldn't be added.")
        }
        if result.primaryFailureCategory == .offline || store.isOfflineMode {
            return String(localized: "You're offline. Connect to the internet to follow these sources.")
        }
        return String(localized: "Couldn't follow \(result.failedCount) sources right now. Tap to try again.")
    }

    private var sourcesSection: some View {
        Section {
            ForEach(coordinator.items) { item in
                starterPackSourceRow(item: item)
            }
        } header: {
            HStack {
                Text("Sources")
                Spacer()
                if !coordinator.unfollowedItems.isEmpty && !coordinator.isSubscribing {
                    Button {
                        if coordinator.allUnfollowedSelected {
                            coordinator.deselectAllUnfollowed()
                        } else {
                            coordinator.selectAllUnfollowed()
                        }
                    } label: {
                        Text(coordinator.allUnfollowedSelected ? "Deselect All" : "Select All")
                            .font(DesignTokens.Typography.captionSemibold)
                            .foregroundStyle(DesignTokens.Colors.readableLink(for: colorScheme))
                            .textCase(nil)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("starterPack.detail.toggleSelectAll")
                }
            }
        }
    }

    private func starterPackSourceRow(item: FeedDirectoryItemDTO) -> some View {
        let rowState = coordinator.state(for: item.id)
        let isToggleable = !rowState.isFollowed && rowState != .subscribing && !coordinator.isSubscribing

        return Button {
            coordinator.toggleSelection(for: item.id)
        } label: {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                sourceLeadingIcon(for: item)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(DesignTokens.Typography.body.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(item.cleanDisplayDomain(rsshubEnabled: rsshubEnabled))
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

                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let errorMessage = rowState.errorMessage {
                        HStack(alignment: .top, spacing: DesignTokens.Spacing.xs) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(DesignTokens.Colors.warning)
                                .padding(.top, 2)
                                .accessibilityHidden(true)
                            Text(errorMessage)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.warning)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                trailingIndicator(for: rowState)
            }
            .padding(.vertical, DesignTokens.Spacing.xs)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isToggleable)
        .accessibilityAddTraits(rowState.isSelected ? .isSelected : [])
        .accessibilityIdentifier("starterPack.detail.row.\(item.id)")
    }

    @ViewBuilder
    private func sourceLeadingIcon(for item: FeedDirectoryItemDTO) -> some View {
        if item.resolvedFollowedSourceKind == .writer {
            AuthorPortraitAvatarView(
                authorName: item.title,
                domain: item.siteDomain,
                avatarURL: item.resolvedIconURL,
                authorID: item.canonicalAuthorID,
                allowPersonalSiteIconFallback: true,
                feedURL: item.effectiveFeedURL(rsshubEnabled: rsshubEnabled),
                size: 40,
                cornerRadius: 10,
                isCircular: false
            )
        } else {
            SourceFaviconView(
                domain: item.siteDomain,
                fallbackTitle: item.title,
                artworkURL: item.resolvedIconURL,
                size: 40,
                cornerRadius: 10,
                preferSiteIconOnly: item.resolvedIconURL == nil
            )
        }
    }

    @ViewBuilder
    private func trailingIndicator(for rowState: StarterPackRowState) -> some View {
        switch rowState {
        case .alreadyFollowed:
            Text("Following")
                .font(DesignTokens.Typography.captionSemibold)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .fixedSize()
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, DesignTokens.Spacing.xs)
                .background(Color(.tertiarySystemFill), in: Capsule())
        case .followed:
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(DesignTokens.Colors.success)
                .accessibilityLabel("Followed")
        case .subscribing:
            ProgressView()
                .controlSize(.small)
                .frame(width: 24, height: 24)
        case .idle(let selected):
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(
                    selected
                        ? DesignTokens.Colors.accent
                        : DesignTokens.Colors.textSecondary.opacity(0.45)
                )
                .accessibilityHidden(true)
        case .failed(_, let selected):
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(
                    selected
                        ? DesignTokens.Colors.warning
                        : DesignTokens.Colors.textSecondary.opacity(0.45)
                )
                .accessibilityHidden(true)
        }
    }

    private var bottomActionBar: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                startBatchFollow()
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if coordinator.isSubscribing {
                        ProgressView()
                            .controlSize(.small)
                            .tint(DesignTokens.Colors.textSecondary)
                    } else if coordinator.allFollowed {
                        Image(systemName: "checkmark")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.success)
                    }
                    Text(primaryCTALabel)
                        .font(DesignTokens.Typography.subheadlineSemibold)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(
                    isPrimaryCTADisabled
                        ? (coordinator.allFollowed ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
                        : DesignTokens.Colors.systemBackground
                )
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(
                    isPrimaryCTADisabled
                        ? Color(.tertiarySystemFill)
                        : DesignTokens.Colors.textPrimary,
                    in: Capsule()
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isPrimaryCTADisabled)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.top, DesignTokens.Spacing.md)
            .padding(.bottom, DesignTokens.Spacing.md)
            .accessibilityIdentifier("starterPack.detail.followButton")
        }
        .background(DesignTokens.Colors.canvas(for: colorScheme))
    }

    private func startBatchFollow() {
        guard !coordinator.isSubscribing else { return }
        let packTitle = localizedTitle
        let rsshubEnabledFlag = rsshubEnabled
        let appStore = store

        batchTask?.cancel()
        batchTask = Task { @MainActor in
            let outcome = await coordinator.followSelected(
                maxConcurrency: StarterPackBatchCoordinator.defaultMaxConcurrency
            ) { item in
                let result = await appStore.followDirectorySource(item, rsshubEnabled: rsshubEnabledFlag)
                return result.map { _ in () }
            }
            guard !Task.isCancelled else { return }
            if outcome.succeededCount > 0 {
                appStore.sourceAddCoordinator.notifySourceAdded(title: packTitle, kind: .feed)
            }
            if outcome.isCompleteSuccess {
                onBatchFollowed(String(localized: "Followed \(outcome.succeededCount) sources from \(packTitle)"))
            }
        }
    }
}
