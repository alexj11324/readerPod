import MarkdownUI
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// X-style inline gray Summary card displayed directly below the article title inside `ArticleReaderView`.
/// Pure Summary ONLY: 4–5 crisp single-sentence bullets, breathing skeleton while loading,
/// disk-cached in `ArticleAISummaryCache` (`folio_summaries_v3.json`), with zero Key Entities,
/// zero Related Questions, and zero inline chat chrome.
struct InlineArticleSummaryCard: View {
    let item: LibraryItemViewModel
    let store: ReaderPodAppStore
    let sessionArticleKey: String
    let onCollapse: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    private let articleLanguage: ArticleLanguageCode
    private let languagePreferences: LanguagePreferences

    @State private var summaryText: String?
    @State private var isLoading: Bool = false
    @State private var failure: FolioError? = nil
    @State private var failureLanguage: SupportedLanguage?
    @State private var failureLease: LiveServicesManager.ProductReadLease?
    @State private var failureTier: SubscriptionTier?
    private var displayedFailure: FolioError? {
        guard let failure, failureLanguage == targetLanguage,
              failureLease == LiveServicesManager.productReadLease else { return nil }
        return failureTier == store.paidSubscriptionTier ? failure : .planChanged
    }
    private var errorMessage: String? { displayedFailure?.noticeText }
    @State private var activeTask: Task<Void, Never>? = nil
    @State private var activeRequestID: UUID? = nil

    init(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        sessionArticleKey: String? = nil,
        onCollapse: @escaping () -> Void
    ) {
        self.item = item
        self.store = store
        self.sessionArticleKey = sessionArticleKey ?? (item.articleID.isEmpty ? item.id : item.articleID)
        self.onCollapse = onCollapse
        let prefs = LanguagePreferences.shared
        let detected = LanguagePreferences.detectArticleLanguage(title: item.title, blocks: item.blocks)
        self.articleLanguage = detected
        self.languagePreferences = prefs
        let resolvedLang = Self.summaryLanguage(preferences: prefs, articleLanguage: detected)
        if let cached = ArticleAISummaryCache.shared.get(for: item, language: resolvedLang) {
            self._summaryText = State(initialValue: Self.normalizedSummaryText(cached.text))
        } else {
            self._summaryText = State(initialValue: nil)
        }
    }

    /// Single source of truth for the summary language used by `init` (cache seed),
    /// `.task(id:)` (cache key) and the network request, so a cached summary never
    /// misses, flashes the skeleton, or triggers a duplicate LLM call.
    private var targetLanguage: SupportedLanguage {
        Self.summaryLanguage(preferences: languagePreferences, articleLanguage: articleLanguage)
    }

    static func summaryLanguage(preferences: LanguagePreferences, articleLanguage: ArticleLanguageCode) -> SupportedLanguage {
        preferences.resolvedSummaryLanguage(articleLanguage: articleLanguage)
    }

    private var theme: ReaderTheme { store.appearance.theme }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.rectangle.portrait")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .accessibilityHidden(true)

                Text("Summary")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))

                Spacer(minLength: 8)

                Button(action: onCollapse) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -12)
                .accessibilityLabel("Hide summary")
                .accessibilityIdentifier("reader.summary.collapse")
            }

            if isLoading {
                summaryLayout("- First article summary point loading.\n- Second article summary point loading.\n- Third article summary point loading.")
                    .redacted(reason: .placeholder)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Loading summary")
            } else if let summaryText, !summaryText.isEmpty {
                let normalized = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(summaryText)
                summaryLayout(normalized)
                    .textSelection(.enabled)
            }
            if let errorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    if let failure = displayedFailure {
                        ReaderAIRecoveryButton(failure: failure, isOffline: store.isOfflineMode,
                                               color: .accentColor, identifier: "folio-summary") { action in
                            switch action {
                            case .retry: loadSummary(force: true)
                            case .viewPlans(let tier): store.openSubscriptionPaywall(preferredTier: tier)
                            case .signIn: NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            theme.secondarySurfaceColor(for: systemColorScheme),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    theme.primaryTextColor(for: systemColorScheme).opacity(isDarkSurface ? 0.12 : 0.08),
                    lineWidth: 0.5
                )
        )
        .onChange(of: store.isOfflineMode) { wasOffline, isOffline in
            if wasOffline, !isOffline, displayedFailure == .offline { setFailure(.connectivityRestored) }
        }
        .task(id: "\(sessionArticleKey)::\(targetLanguage.rawValue)") {
            loadSummary(force: false)
        }
        .onDisappear {
            activeRequestID = nil
            activeTask?.cancel()
            activeTask = nil
            isLoading = false
        }
    }

    private var isDarkSurface: Bool {
        theme.preferredColorScheme.map { $0 == .dark } ?? (systemColorScheme == .dark)
    }

    private func summaryLayout(_ text: String) -> some View {
        Markdown(text)
            .markdownTheme(inlineSummaryTheme)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Markdown Theme

    private var inlineSummaryTheme: MarkdownUI.Theme {
        MarkdownUI.Theme()
            .text {
                ForegroundColor(theme.primaryTextColor(for: systemColorScheme))
                FontSize(15)
            }
            .strong {
                FontWeight(.semibold)
            }
            .paragraph { configuration in
                configuration.label
                    .fixedSize(horizontal: false, vertical: true)
                    .relativeLineSpacing(.em(0.32))
                    .markdownMargin(top: .zero, bottom: .em(0.5))
            }
            .list { configuration in
                configuration.label
                    .markdownMargin(top: 2, bottom: 0)
            }
            .listItem { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.32))
                    .markdownMargin(top: 6, bottom: 0)
            }
    }

    // MARK: - Pure Summary Fetch & Cache

    private func setFailure(_ error: FolioError) {
        failure = error
        failureLanguage = targetLanguage
        failureLease = LiveServicesManager.productReadLease
        failureTier = store.paidSubscriptionTier
    }

    private func loadSummary(force: Bool) {
        if !force, let cached = ArticleAISummaryCache.shared.get(for: item, language: targetLanguage) {
            let pure = Self.normalizedSummaryText(cached.text)
            if !pure.isEmpty {
                summaryText = pure
                failure = nil
                isLoading = false
                return
            }
        }
        if let failure = displayedFailure, failure.requiresExplicitRecovery,
           !force || failure.recoveryAction(at: Date(), isOffline: store.isOfflineMode) != .retry { return }
        if store.isOfflineMode {
            setFailure(.offline)
            isLoading = false
            return
        }

        activeTask?.cancel()
        let reqID = UUID()
        activeRequestID = reqID
        if !force { summaryText = nil }
        failure = nil
        isLoading = true

        let targetItem = item
        let lang = targetLanguage
        let requestLease = LiveServicesManager.productReadLease
        let requestTier = store.paidSubscriptionTier

        activeTask = Task { @MainActor in
            // Summary mode is server-authoritative; this compatibility string is ignored by the Edge handler.
            let prompt = "Summarize this article."
            let result = await FolioLiveClient.sendPrompt(
                prompt: prompt,
                item: targetItem,
                selectedBlock: nil,
                allowExternalContext: false,
                responseLanguage: lang,
                existingThreadID: nil,
                history: [],
                mode: "summary",
                onDelta: { partial in
                    guard activeRequestID == reqID else { return }
                    let pure = Self.normalizedSummaryText(partial)
                    guard !pure.isEmpty else { return }
                    if isLoading {
                        isLoading = false
                    }
                    summaryText = pure
                }
            )
            guard activeRequestID == reqID else { return }
            isLoading = false
            activeRequestID = nil
            activeTask = nil

            switch result {
            case .success(let live):
                let pure = Self.normalizedSummaryText(live.message.text)
                if !pure.isEmpty {
                    if summaryText == nil {
                        withAnimation(.easeOut(duration: 0.22)) {
                            summaryText = pure
                        }
                    } else {
                        summaryText = pure
                    }
                    let resolvedTarget = store.resolvedLibraryItem(for: targetItem)
                    ArticleAISummaryCache.shared.set(
                        .init(text: pure),
                        for: resolvedTarget,
                        language: lang
                    )
                    if resolvedTarget.canonicalURL != targetItem.canonicalURL
                        || resolvedTarget.articleID != targetItem.articleID
                        || resolvedTarget.id != targetItem.id {
                        ArticleAISummaryCache.shared.set(
                            .init(text: pure),
                            for: targetItem,
                            language: lang
                        )
                    }
                } else {
                    setFailure(.serverError(204))
                }
            case .failure(let error):
                if error != .cancelled, LiveServicesManager.productReadLease == requestLease,
                   store.paidSubscriptionTier == requestTier, targetLanguage == lang {
                    setFailure(error)
                }
            }
        }
    }

    static func normalizedSummaryText(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
