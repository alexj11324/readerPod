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
    let onCollapse: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let articleLanguage: ArticleLanguageCode
    private let languagePreferences: LanguagePreferences

    @State private var summaryText: String?
    @State private var isLoading: Bool = false
    @State private var errorMessage: String? = nil
    @State private var activeTask: Task<Void, Never>? = nil
    @State private var activeRequestID: UUID? = nil

    init(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        onCollapse: @escaping () -> Void
    ) {
        self.item = item
        self.store = store
        self.onCollapse = onCollapse
        let prefs = LanguagePreferences.shared
        let detected = LanguagePreferences.detectArticleLanguage(title: item.title, blocks: item.blocks)
        self.articleLanguage = detected
        self.languagePreferences = prefs
        let resolvedLang = prefs.resolvedSummaryLanguage(articleLanguage: detected)
        if let cached = ArticleAISummaryCache.shared.get(for: item, language: resolvedLang) {
            self._summaryText = State(initialValue: Self.normalizedSummaryText(cached.text))
        } else {
            self._summaryText = State(initialValue: nil)
        }
    }

    private var targetLanguage: SupportedLanguage {
        languagePreferences.preferredReadingLanguage
    }

    private var isChineseOutput: Bool {
        targetLanguage == .zhHans
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "text.alignleft")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Text("Summary")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                Button(action: onCollapse) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -12)
                .accessibilityLabel("Hide summary")
            }

            if isLoading {
                InlineSummarySkeletonLines(lineCount: 4, reduceMotion: reduceMotion)
                    .padding(.top, 2)
            } else if let summaryText, !summaryText.isEmpty {
                let normalized = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(summaryText)
                Markdown(normalized)
                    .markdownTheme(inlineSummaryTheme)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let errorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Button {
                        loadSummary(force: true)
                    } label: {
                        Text("Retry")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBlue))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isOfflineMode)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    Color.primary.opacity(systemColorScheme == .dark ? 0.12 : 0.08),
                    lineWidth: 0.5
                )
        )
        .task(id: ArticleAISummaryCache.cacheKey(for: item, language: targetLanguage)) {
            loadSummary(force: false)
        }
        .onDisappear {
            activeRequestID = nil
            activeTask?.cancel()
            activeTask = nil
            isLoading = false
        }
    }

    // MARK: - Markdown Theme

    private var inlineSummaryTheme: MarkdownUI.Theme {
        MarkdownUI.Theme()
            .text {
                ForegroundColor(Color(uiColor: .label))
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

    private func loadSummary(force: Bool) {
        // Invalidate old callbacks even for a cache hit / offline transition.
        activeTask?.cancel()
        activeTask = nil
        activeRequestID = nil
        summaryText = nil
        isLoading = false
        guard item.textScope.isCurrent else { return }
        if !force, let cached = ArticleAISummaryCache.shared.get(for: item, language: targetLanguage) {
            let pure = Self.normalizedSummaryText(cached.text)
            if !pure.isEmpty {
                summaryText = pure
                errorMessage = nil
                isLoading = false
                return
            }
        }
        if store.isOfflineMode {
            errorMessage = isChineseOutput
                ? "请联网后生成文章摘要。"
                : "Connect to the internet to generate a summary."
            isLoading = false
            return
        }

        let reqID = UUID()
        activeRequestID = reqID
        summaryText = nil
        errorMessage = nil
        isLoading = true

        let targetItem = item
        let lease = ReaderTextLease(
            scope: targetItem.textScope, permission: .init(.summarize, item: targetItem), sharing: .shared
        )
        let lang = targetLanguage
        let chinese = isChineseOutput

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
                    guard activeRequestID == reqID, lease.isAuthorized, !Task.isCancelled else { return }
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
                guard !Task.isCancelled, lease.isAuthorized else {
                    summaryText = nil
                    return
                }
                let pure = Self.normalizedSummaryText(live.message.text)
                if !pure.isEmpty {
                    if summaryText == nil {
                        withAnimation(.easeOut(duration: 0.22)) {
                            summaryText = pure
                        }
                    } else {
                        summaryText = pure
                    }
                    ArticleAISummaryCache.shared.set(
                        .init(text: pure),
                        for: targetItem,
                        language: lang
                    )
                } else {
                    errorMessage = chinese
                        ? "暂时无法生成摘要，请重试。"
                        : "Could not generate summary right now."
                }
            case .failure(let error):
                if error == .cancelled, !Task.isCancelled {
                    onCollapse()
                } else if error != .cancelled {
                    summaryText = nil
                    errorMessage = error.userFacingMessage(isChineseUI: chinese)
                }
            }
        }
    }

    static func normalizedSummaryText(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Subtle Apple-style breathing skeleton placeholder for the inline Summary card.
private struct InlineSummarySkeletonLines: View {
    let lineCount: Int
    let reduceMotion: Bool
    @State private var isPulsing: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(0..<lineCount, id: \.self) { idx in
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .frame(maxWidth: idx == lineCount - 1 ? 190 : .infinity, alignment: .leading)
                    .frame(height: 13)
            }
        }
        .opacity(reduceMotion ? 0.75 : (isPulsing ? 0.45 : 0.95))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.95).repeatForever(autoreverses: true), value: isPulsing)
        .onAppear {
            if !reduceMotion {
                isPulsing = true
            }
        }
        .accessibilityHidden(true)
    }
}
