import ReaderPodCore
import SwiftUI

extension ArticleReaderView {
    var hnLookupTaskKey: String {
        "\(readerArticleTaskKey)|\(liveItem.canonicalURL)|\(store.isOfflineMode)"
    }

    var isPrivateLocalDocumentForHN: Bool {
        liveItem.sourceType == .pdf || liveItem.sourceType == .epub
    }

    func runHNLookupIfEligible() async {
        await hnStore.lookupIfEligible(
            url: liveItem.canonicalURL,
            isOffline: store.isOfflineMode,
            isPrivateLocalDocument: isPrivateLocalDocumentForHN
        )
    }

    /// Subtle native iOS 26 Liquid Glass pill toggle (`Article | HN (N)`), rendered strictly when
    /// an authentic Hacker News discussion exists for the open article.
    @ViewBuilder
    var hnDualCoreHeaderSwitcher: some View {
        if hnStore.hasDiscussion {
            HStack(spacing: DesignTokens.Spacing.xs) {
                hnDualCoreSegmentButton(
                    mode: .article,
                    title: String(localized: "Article"),
                    badgeCount: nil,
                    accessibilityID: "reader.hn.modeToggle.article"
                )
                hnDualCoreSegmentButton(
                    mode: .hn,
                    title: "HN",
                    badgeCount: hnStore.displayedCommentCount,
                    accessibilityID: "reader.hn.modeToggle.hn"
                )
            }
            .padding(DesignTokens.Spacing.xs)
            .readerPodGlassCapsule(prominent: false, interactive: false)
            .padding(.top, DesignTokens.Spacing.xs)
            .padding(.bottom, DesignTokens.Spacing.xs)
            .transition(.opacity.combined(with: .move(edge: .top)))
            .accessibilityIdentifier("reader.hn.modeSwitcher")
        }
    }

    private func hnDualCoreSegmentButton(
        mode: HackerNewsDiscussionStore.ReaderCoreMode,
        title: String,
        badgeCount: Int?,
        accessibilityID: String
    ) -> some View {
        let isSelected = hnStore.readerMode == mode
        return Button {
            withAnimation(.snappy(duration: 0.22)) {
                hnStore.readerMode = mode
            }
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                if mode == .hn {
                    Circle()
                        .fill(DesignTokens.Colors.warning)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
                Text(verbatim: title)
                    .font(.footnote.weight(.semibold))
                if let badgeCount, badgeCount > 0 {
                    Text(verbatim: "(\(badgeCount))")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(
                isSelected
                    ? DesignTokens.Colors.systemBackground
                    : Color.primary.opacity(0.78)
            )
            .padding(.horizontal, DesignTokens.Spacing.md)
            .frame(minHeight: 32)
            .background(
                isSelected ? Color.primary : Color.clear,
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(accessibilityID)
    }

    @ViewBuilder
    var hackerNewsDiscussionContent: some View {
        HackerNewsDiscussionView(
            hnStore: hnStore,
            targetLanguage: targetLanguage,
            appearance: store.appearance,
            isOffline: store.isOfflineMode,
            onOpenHNURL: { url in
                activeSheet = .safari(url)
            },
            onViewPlans: { store.openSubscriptionPaywall(preferredTier: $0) }
        )
        .safeAreaPadding(.top, hnStore.hasDiscussion ? 48 : 0)
        .onChange(of: store.paidSubscriptionTier) { _, _ in hnStore.notePlanChanged() }
        .onChange(of: store.isOfflineMode) { wasOffline, isOffline in
            if wasOffline, !isOffline { hnStore.noteConnectivityRestored() }
        }
    }
}
