import ReaderPodCore
import SwiftUI

/// Dual-Core Hacker News Reader view rendered cleanly inside `ArticleReaderView`
/// when the user toggles from **Article** to **HN (N)**.
///
/// Two modes:
/// - **Digest**: Editorial cards for Overview, Consensus, Key Debates, and Notable Insights,
///   with tappable cited comment badges that switch to Comments and scroll straight to the comment.
/// - **Comments**: Nested HN comment tree (2pt vertical depth rules via `DesignTokens`, collapsible
///   sub-threads) + crisp **Original / Bilingual** toggle powered by `/v1/hn/translate-comments`.
struct HackerNewsDiscussionView: View {
    @Bindable var hnStore: HackerNewsDiscussionStore
    let targetLanguage: SupportedLanguage
    let appearance: ReaderAppearanceSettings
    let isOffline: Bool
    let onOpenHNURL: (URL) -> Void
    let onViewPlans: (SubscriptionTier) -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var theme: ReaderTheme { appearance.theme }

    private var effectiveColorScheme: ColorScheme {
        theme == .matchSystem ? systemColorScheme : (theme.isDarkSwatch ? .dark : .light)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                    if let story = hnStore.story {
                        storyMetadataHeader(story: story)
                    }

                    Picker(String(localized: "Discussion view"), selection: $hnStore.activeTab) {
                        Text("Digest")
                            .tag(HackerNewsDiscussionStore.DiscussionTab.digest)
                        Text("Comments")
                            .tag(HackerNewsDiscussionStore.DiscussionTab.comments)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("reader.hn.tabPicker")

                    switch hnStore.activeTab {
                    case .digest:
                        HackerNewsDigestSectionView(
                            hnStore: hnStore,
                            targetLanguage: targetLanguage,
                            theme: theme,
                            effectiveColorScheme: effectiveColorScheme,
                            isOffline: isOffline,
                            onViewPlans: onViewPlans
                        )
                    case .comments:
                        HackerNewsCommentsSectionView(
                            hnStore: hnStore,
                            targetLanguage: targetLanguage,
                            appearance: appearance,
                            effectiveColorScheme: effectiveColorScheme,
                            isOffline: isOffline,
                            onViewPlans: onViewPlans
                        )
                    }
                }
                .padding(.horizontal, appearance.marginWidth.horizontalPadding)
                .padding(.top, DesignTokens.Spacing.md)
                .padding(.bottom, 120)
                .frame(maxWidth: 740, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .readerPodSoftScrollEdges(hideTopEdge: false)
            .onChange(of: hnStore.pendingScrollCommentID) { _, targetID in
                guard let targetID, hnStore.activeTab == .comments else { return }
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(.easeInOut(duration: 0.28)) {
                        proxy.scrollTo(commentScrollAnchor(targetID), anchor: .top)
                    }
                    hnStore.pendingScrollCommentID = nil
                }
            }
            .onChange(of: hnStore.activeTab) { _, newTab in
                guard newTab == .comments, let targetID = hnStore.pendingScrollCommentID else { return }
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(.easeInOut(duration: 0.28)) {
                        proxy.scrollTo(commentScrollAnchor(targetID), anchor: .top)
                    }
                    hnStore.pendingScrollCommentID = nil
                }
            }
        }
        .accessibilityIdentifier("reader.hn.discussionView")
    }

    private func storyMetadataHeader(story: HNStoryDTO) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Label("Hacker News", systemImage: "flame.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.warning)

                Spacer(minLength: DesignTokens.Spacing.sm)

                if let hnURL = URL(string: story.hnURL) {
                    Button {
                        onOpenHNURL(hnURL)
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            Text("Open on HN")
                            Image(systemName: "arrow.up.right")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.readableLink(for: effectiveColorScheme))
                        .padding(.horizontal, DesignTokens.Spacing.sm)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("reader.hn.openExternal")
                }
            }

            Text(story.title)
                .font(.headline)
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: DesignTokens.Spacing.md) {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "arrowtriangle.up.fill")
                    Text(verbatim: "\(story.points)")
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "\(story.points) points"))

                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "bubble.left")
                    Text(verbatim: "\(story.numComments)")
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "\(story.numComments) comments"))

                Text(verbatim: story.author)
                    .lineLimit(1)
                Text(verbatim: story.createdAt.formatted(.relative(presentation: .named)))
                    .lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DesignTokens.Colors.groupedSurface,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .strokeBorder(
                    DesignTokens.Colors.hairlineBorder(for: effectiveColorScheme, contrast: contrast),
                    lineWidth: contrast == .increased ? DesignTokens.Border.highContrast : DesignTokens.Border.hairline
                )
        )
    }
}

private func commentScrollAnchor(_ commentID: Int) -> String {
    "hn_comment_\(commentID)"
}

// MARK: - Digest Tab

private struct HackerNewsDigestSectionView: View {
    @Bindable var hnStore: HackerNewsDiscussionStore
    let targetLanguage: SupportedLanguage
    let theme: ReaderTheme
    let effectiveColorScheme: ColorScheme
    let isOffline: Bool
    let onViewPlans: (SubscriptionTier) -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var digestTaskKey: String {
        "\(hnStore.story?.id ?? 0)|\(targetLanguage.rawValue)"
    }

    private var commentOrdinalByID: [Int: Int] {
        Dictionary(
            uniqueKeysWithValues: hnStore.comments.enumerated().map { ($1.id, $0 + 1) }
        )
    }

    private var commentAuthorByID: [Int: String] {
        Dictionary(
            uniqueKeysWithValues: hnStore.comments.map { ($0.id, $0.author) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            if hnStore.isLoadingDigest {
                digestLoadingSkeleton
            } else {
                if let errorMessage = hnStore.digestErrorMessage {
                    errorCard(message: errorMessage)
                }
                if let digest = hnStore.digest, digest.targetLang == targetLanguage.rawValue {
                    if digest.consensus.isEmpty && digest.debates.isEmpty && digest.notableInsights.isEmpty && hnStore.comments.isEmpty {
                        emptyDiscussionCard
                    } else {
                        overviewCard(digest.overview)
                        if !digest.consensus.isEmpty {
                            consensusCard(digest.consensus)
                        }
                        if !digest.debates.isEmpty {
                            debatesSection(digest.debates)
                        }
                        if !digest.notableInsights.isEmpty {
                            notableInsightsSection(digest.notableInsights)
                        }
                    }
                } else if hnStore.digestErrorMessage == nil {
                    digestLoadingSkeleton
                }
            }
        }
        .task(id: digestTaskKey) {
            await hnStore.loadDigestIfNeeded(
                targetLang: targetLanguage.rawValue,
                force: false,
                isOffline: isOffline
            )
        }
    }

    private var digestLoadingSkeleton: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            editorialCard {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    Text(verbatim: "Overview")
                        .font(.caption.weight(.semibold))
                    Text(verbatim: "Community consensus and core engineering tradeoffs are being synthesized from top Hacker News comments.")
                        .font(.subheadline)
                }
            }
            editorialCard {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    Text(verbatim: "Key Debates")
                        .font(.caption.weight(.semibold))
                    Text(verbatim: "First viewpoint summarizing practitioner tradeoffs.")
                        .font(.subheadline)
                    Text(verbatim: "Second viewpoint highlighting production edge cases.")
                        .font(.subheadline)
                }
            }
        }
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Loading Hacker News digest"))
    }

    private func errorCard(message: String) -> some View {
        let iconName = hnStore.digestErrorCategory?.systemImage
        let resolvedIcon = (iconName?.isEmpty == false ? iconName! : "exclamationmark.icloud")
        return editorialCard {
            HStack(spacing: DesignTokens.Spacing.md) {
                Image(systemName: resolvedIcon)
                    .font(.subheadline)
                    .foregroundStyle(DesignTokens.Colors.warning)
                    .accessibilityHidden(true)

                Text(message)
                    .font(.footnote)
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: DesignTokens.Spacing.sm)

                if let failure = hnStore.digestFailure {
                    ReaderAIRecoveryButton(failure: failure, isOffline: isOffline,
                                           color: DesignTokens.Colors.readableLink(for: effectiveColorScheme),
                                           identifier: "hn-digest") { action in
                        switch action {
                        case .retry:
                            Task {
                                await hnStore.loadDigestIfNeeded(targetLang: targetLanguage.rawValue, force: true, isOffline: isOffline)
                            }
                        case .viewPlans(let tier): onViewPlans(tier)
                        case .signIn: NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                        }
                    }
                }
            }
        }
    }

    private var emptyDiscussionCard: some View {
        editorialCard {
            Text("No comments on this thread yet.")
                .font(.subheadline)
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
        }
    }

    private func overviewCard(_ overview: String) -> some View {
        editorialCard {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                Label("Overview", systemImage: "text.alignleft")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))

                Text(overview)
                    .font(.body)
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func consensusCard(_ points: [String]) -> some View {
        editorialCard {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                Label("Community Consensus", systemImage: "checkmark.seal.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.success)

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    ForEach(points, id: \.self) { point in
                        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                            Circle()
                                .fill(DesignTokens.Colors.success.opacity(0.85))
                                .frame(width: 6, height: 6)
                                .padding(.top, 7)
                                .accessibilityHidden(true)

                            Text(point)
                                .font(.subheadline)
                                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                                .lineSpacing(3)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func debatesSection(_ debates: [HNDebatePointDTO]) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Label("Key Debates", systemImage: "arrow.left.arrow.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                .padding(.horizontal, DesignTokens.Spacing.xs)

            ForEach(debates) { debate in
                editorialCard {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                        Text(debate.topic)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                            .fixedSize(horizontal: false, vertical: true)

                        stanceRow(
                            label: String(localized: "Supporting"),
                            text: debate.pro,
                            tint: DesignTokens.Colors.success
                        )

                        stanceRow(
                            label: String(localized: "Counterpoint"),
                            text: debate.con,
                            tint: DesignTokens.Colors.warning
                        )

                        if !debate.citedCommentIDs.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: DesignTokens.Spacing.sm) {
                                    ForEach(debate.citedCommentIDs, id: \.self) { commentID in
                                        citedCommentChip(commentID: commentID)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func stanceRow(label: String, text: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(tint)
                .frame(width: 3)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(label)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(tint)

                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(DesignTokens.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DesignTokens.Colors.elevatedSurface,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        )
    }

    private func notableInsightsSection(_ insights: [HNNotableInsightDTO]) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Label("Notable Insights", systemImage: "lightbulb.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                .padding(.horizontal, DesignTokens.Spacing.xs)

            ForEach(insights) { insight in
                editorialCard {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        Text(insight.text)
                            .font(.subheadline)
                            .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)

                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Text(insight.author)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))

                            Spacer(minLength: DesignTokens.Spacing.sm)

                            citedCommentChip(commentID: insight.commentID)
                        }
                    }
                }
            }
        }
    }

    private func citedCommentChip(commentID: Int) -> some View {
        let ordinal = commentOrdinalByID[commentID]
        let author = commentAuthorByID[commentID]
        let chipText: String = {
            if let author, let ordinal {
                return "\(author) · #\(ordinal)"
            }
            if let ordinal {
                return "#\(ordinal)"
            }
            return "#\(commentID)"
        }()

        return Button {
            hnStore.jumpToComment(commentID)
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "bubble.left.fill")
                    .font(.caption2)
                Text(chipText)
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(DesignTokens.Colors.readableLink(for: effectiveColorScheme))
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, 6)
            .background(
                DesignTokens.Colors.elevatedSurface,
                in: Capsule()
            )
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Jump to comment by \(author ?? chipText)"))
        .accessibilityIdentifier("reader.hn.cite.\(commentID)")
    }

    private func editorialCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                DesignTokens.Colors.groupedSurface,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                    .strokeBorder(
                        DesignTokens.Colors.hairlineBorder(for: effectiveColorScheme, contrast: contrast),
                        lineWidth: contrast == .increased ? DesignTokens.Border.highContrast : DesignTokens.Border.hairline
                    )
            )
    }
}

// MARK: - Comments Tab

private struct HackerNewsCommentsSectionView: View {
    @Bindable var hnStore: HackerNewsDiscussionStore
    let targetLanguage: SupportedLanguage
    let appearance: ReaderAppearanceSettings
    let effectiveColorScheme: ColorScheme
    let isOffline: Bool
    let onViewPlans: (SubscriptionTier) -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var theme: ReaderTheme { appearance.theme }

    private var visibleComments: [HNCommentDTO] {
        HackerNewsURLDetector.visibleComments(
            from: hnStore.comments,
            collapsedIDs: hnStore.collapsedCommentIDs
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            commentsControlBar

            if let errorMessage = hnStore.translationErrorMessage, hnStore.commentLanguageMode == .bilingual {
                let iconName = hnStore.translationErrorCategory?.systemImage
                let resolvedIcon = (iconName?.isEmpty == false ? iconName! : "exclamationmark.icloud")
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: resolvedIcon)
                        .font(.footnote)
                        .foregroundStyle(DesignTokens.Colors.warning)
                        .accessibilityHidden(true)

                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: DesignTokens.Spacing.xs)

                    if let failure = hnStore.translationFailure {
                        ReaderAIRecoveryButton(failure: failure, isOffline: isOffline,
                                               color: DesignTokens.Colors.readableLink(for: effectiveColorScheme),
                                               identifier: "hn-comments") { action in
                            switch action {
                            case .retry:
                                Task {
                                    await hnStore.translateLoadedCommentsIfNeeded(targetLang: targetLanguage.rawValue, isOffline: isOffline, retry: true)
                                }
                            case .viewPlans(let tier): onViewPlans(tier)
                            case .signIn: NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                            }
                        }
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.vertical, DesignTokens.Spacing.xs)
                .background(
                    DesignTokens.Colors.groupedSurface,
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                )
            }

            if hnStore.comments.isEmpty {
                Text("No comments on this thread yet.")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .padding(.vertical, DesignTokens.Spacing.xl)
            } else {
                LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    ForEach(visibleComments) { comment in
                        let isCollapsed = hnStore.collapsedCommentIDs.contains(comment.id)
                        let hiddenDescendants = HackerNewsURLDetector.hiddenDescendantCount(
                            for: comment.id,
                            in: hnStore.comments
                        )
                        HackerNewsCommentRowView(
                            comment: comment,
                            translatedText: hnStore.commentLanguageMode == .bilingual
                                ? hnStore.translationsByCommentID[comment.id]
                                : nil,
                            isTranslationLoading: hnStore.commentLanguageMode == .bilingual
                                && hnStore.isTranslatingComments
                                && hnStore.translationsByCommentID[comment.id] == nil,
                            isCollapsed: isCollapsed,
                            hiddenDescendantCount: hiddenDescendants,
                            isHighlighted: hnStore.highlightedCommentID == comment.id,
                            theme: theme,
                            effectiveColorScheme: effectiveColorScheme,
                            onToggleCollapse: {
                                withAnimation(.snappy(duration: 0.2)) {
                                    hnStore.toggleCollapse(commentID: comment.id)
                                }
                            }
                        )
                        .id(commentScrollAnchor(comment.id))
                    }
                }
            }
        }
        .onChange(of: targetLanguage) { _, newLang in
            guard hnStore.commentLanguageMode == .bilingual else { return }
            Task {
                await hnStore.translateLoadedCommentsIfNeeded(
                    targetLang: newLang.rawValue,
                    isOffline: isOffline
                )
            }
        }
    }

    private var commentsControlBar: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text("\(hnStore.comments.count) top comments")
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))

            Spacer(minLength: DesignTokens.Spacing.sm)

            HStack(spacing: 2) {
                commentModeSegment(
                    title: String(localized: "Original"),
                    mode: .original,
                    isLoading: false
                )
                commentModeSegment(
                    title: String(localized: "Bilingual"),
                    mode: .bilingual,
                    isLoading: hnStore.isTranslatingComments && hnStore.commentLanguageMode == .bilingual
                )
            }
            .padding(2)
            .background(DesignTokens.Colors.groupedSurface, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    DesignTokens.Colors.hairlineBorder(for: effectiveColorScheme, contrast: contrast),
                    lineWidth: contrast == .increased ? DesignTokens.Border.highContrast : DesignTokens.Border.hairline
                )
            )
            .accessibilityIdentifier("reader.hn.commentLanguageToggle")
        }
    }

    private func commentModeSegment(
        title: String,
        mode: HackerNewsDiscussionStore.CommentLanguageMode,
        isLoading: Bool
    ) -> some View {
        let isSelected = hnStore.commentLanguageMode == mode
        return Button {
            Task {
                await hnStore.setCommentLanguageMode(
                    mode,
                    targetLang: targetLanguage.rawValue,
                    isOffline: isOffline
                )
            }
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(
                isSelected
                    ? DesignTokens.Colors.systemBackground
                    : theme.secondaryTextColor(for: systemColorScheme)
            )
            .padding(.horizontal, DesignTokens.Spacing.md)
            .frame(minWidth: 44, minHeight: 44)
            .background(
                isSelected ? Color.primary : Color.clear,
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Single Nested Comment Row

private struct HackerNewsCommentRowView: View {
    let comment: HNCommentDTO
    let translatedText: String?
    let isTranslationLoading: Bool
    let isCollapsed: Bool
    let hiddenDescendantCount: Int
    let isHighlighted: Bool
    let theme: ReaderTheme
    let effectiveColorScheme: ColorScheme
    let onToggleCollapse: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var clampedDepth: Int {
        min(max(comment.depth, 0), 3)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if clampedDepth > 0 {
                HStack(spacing: 12) {
                    ForEach(0..<clampedDepth, id: \.self) { level in
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(
                                level == clampedDepth - 1
                                    ? DesignTokens.Colors.hairlineBorder(for: effectiveColorScheme, contrast: contrast).opacity(1.6)
                                    : DesignTokens.Colors.hairlineBorder(for: effectiveColorScheme, contrast: contrast)
                            )
                            .frame(width: 2)
                    }
                }
                .padding(.trailing, DesignTokens.Spacing.md)
                .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                headerRow

                if !isCollapsed {
                    commentParagraphs(comment.text, isTranslated: false)

                    if let translatedText, !translatedText.isEmpty {
                        bilingualTranslationBlock(translatedText)
                    } else if isTranslationLoading {
                        Text(verbatim: "Translating comment into your reading language...")
                            .font(.subheadline)
                            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            .redacted(reason: .placeholder)
                            .allowsHitTesting(false)
                    }
                }
            }
            .padding(DesignTokens.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                commentBackgroundColor,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .strokeBorder(
                        isHighlighted
                            ? DesignTokens.Colors.warning.opacity(0.65)
                            : DesignTokens.Colors.hairlineBorder(for: effectiveColorScheme, contrast: contrast),
                        lineWidth: isHighlighted
                            ? 1.25
                            : (contrast == .increased ? DesignTokens.Border.highContrast : DesignTokens.Border.hairline)
                    )
            )
            .animation(.easeInOut(duration: 0.25), value: isHighlighted)
        }
    }

    private var commentBackgroundColor: Color {
        if isHighlighted {
            return DesignTokens.Colors.warning.opacity(effectiveColorScheme == .dark ? 0.16 : 0.10)
        }
        return DesignTokens.Colors.groupedSurface
    }

    private var headerRow: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Text(verbatim: comment.author)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .lineLimit(1)

            Text(verbatim: "·")
                .font(.footnote)
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                .accessibilityHidden(true)

            Text(verbatim: comment.createdAt.formatted(.relative(presentation: .named)))
                .font(.caption)
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                .lineLimit(1)

            Spacer(minLength: DesignTokens.Spacing.xs)

            if hiddenDescendantCount > 0 || isCollapsed {
                Button(action: onToggleCollapse) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        if isCollapsed && hiddenDescendantCount > 0 {
                            Text(verbatim: "+\(hiddenDescendantCount)")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                        }
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    isCollapsed
                        ? String(localized: "Expand replies")
                        : String(localized: "Collapse replies")
                )
            }
        }
    }

    private func bilingualTranslationBlock(_ translated: String) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(DesignTokens.Colors.warning.opacity(0.38))
                .frame(width: 2)
                .accessibilityHidden(true)

            commentParagraphs(translated, isTranslated: true)
        }
        .padding(.top, DesignTokens.Spacing.xs)
    }

    private func commentParagraphs(_ rawText: String, isTranslated: Bool) -> some View {
        let segments = parseCommentSegments(rawText)
        let inkColor = isTranslated
            ? theme.translationTextColor(for: systemColorScheme)
            : theme.primaryTextColor(for: systemColorScheme)

        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            ForEach(segments) { segment in
                switch segment.kind {
                case .code:
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(segment.text)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                            .textSelection(.enabled)
                            .padding(DesignTokens.Spacing.sm)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        DesignTokens.Colors.elevatedSurface,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                    )
                case .quote:
                    HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(theme.secondaryTextColor(for: systemColorScheme).opacity(0.45))
                            .frame(width: 2)
                            .accessibilityHidden(true)
                        Text(segment.text)
                            .font(.subheadline)
                            .italic()
                            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                case .prose:
                    Text(segment.text)
                        .font(.subheadline)
                        .foregroundStyle(inkColor)
                        .lineSpacing(3.5)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }
}

private struct CommentDisplaySegment: Identifiable {
    enum Kind {
        case prose
        case quote
        case code
    }

    let id: Int
    let kind: Kind
    let text: String
}

private func parseCommentSegments(_ rawText: String) -> [CommentDisplaySegment] {
    let lines = rawText.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
    var segments: [CommentDisplaySegment] = []
    var buffer: [String] = []
    var insideCode = false

    func flushProseOrQuote() {
        let joined = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        buffer.removeAll(keepingCapacity: true)
        guard !joined.isEmpty else { return }
        if joined.hasPrefix(">") {
            let cleaned = joined
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { line -> String in
                    let str = String(line).trimmingCharacters(in: .whitespaces)
                    if str.hasPrefix(">") {
                        return String(str.dropFirst()).trimmingCharacters(in: .whitespaces)
                    }
                    return str
                }
                .joined(separator: "\n")
            if !cleaned.isEmpty {
                segments.append(CommentDisplaySegment(id: segments.count, kind: .quote, text: cleaned))
            }
        } else {
            segments.append(CommentDisplaySegment(id: segments.count, kind: .prose, text: joined))
        }
    }

    for subline in lines {
        let line = String(subline)
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed == "```" {
            if insideCode {
                let code = buffer.joined(separator: "\n").trimmingCharacters(in: .newlines)
                buffer.removeAll(keepingCapacity: true)
                if !code.isEmpty {
                    segments.append(CommentDisplaySegment(id: segments.count, kind: .code, text: code))
                }
                insideCode = false
            } else {
                flushProseOrQuote()
                insideCode = true
            }
            continue
        }
        if insideCode {
            buffer.append(line)
        } else if trimmed.isEmpty {
            flushProseOrQuote()
        } else if trimmed.hasPrefix(">") != (buffer.first?.trimmingCharacters(in: .whitespaces).hasPrefix(">") ?? trimmed.hasPrefix(">")) {
            flushProseOrQuote()
            buffer.append(line)
        } else {
            buffer.append(line)
        }
    }

    if insideCode {
        let code = buffer.joined(separator: "\n").trimmingCharacters(in: .newlines)
        if !code.isEmpty {
            segments.append(CommentDisplaySegment(id: segments.count, kind: .code, text: code))
        }
    } else {
        flushProseOrQuote()
    }

    return segments
}
