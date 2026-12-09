import MarkdownUI
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// X-style inline gray Summary card displayed directly below the article title inside `ArticleReaderView`.
/// Pure Summary ONLY: 4–5 crisp single-sentence bullets, breathing skeleton while loading,
/// disk-cached in `ArticleAISummaryCache` (`folio_summaries_v2.json`), with zero Key Entities,
/// zero Related Questions, and zero inline chat chrome.
struct InlineArticleSummaryCard: View {
    let item: LibraryItemViewModel
    let store: ReaderPodAppStore
    let onCollapse: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("readerpod.lang.folioSummaryLanguageMode.v1")
    private var folioSummaryLanguageModeRaw: String = FolioSummaryLanguageMode.myLanguage.storageValue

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
            self._summaryText = State(initialValue: Self.extractPureSummary(from: cached.text))
        } else {
            self._summaryText = State(initialValue: nil)
        }
    }

    private var effectiveSummaryLanguageMode: FolioSummaryLanguageMode {
        FolioSummaryLanguageMode(storageValue: folioSummaryLanguageModeRaw)
    }

    private var targetLanguage: SupportedLanguage {
        switch effectiveSummaryLanguageMode {
        case .myLanguage:
            return languagePreferences.preferredReadingLanguage
        case .matchArticle:
            return LanguagePreferences.supportedLanguage(for: articleLanguage) ?? languagePreferences.preferredReadingLanguage
        case .pinned(let language):
            return language
        }
    }

    private var compactLanguageLabel: String {
        switch effectiveSummaryLanguageMode {
        case .myLanguage, .matchArticle:
            return "Auto"
        case .pinned(.en):
            return "English"
        case .pinned(.zhHans):
            return "简体中文"
        case .pinned(let lang):
            return lang.displayName
        }
    }

    private var isChineseOutput: Bool {
        targetLanguage == .zhHans
    }

    private func selectSummaryLanguageMode(_ mode: FolioSummaryLanguageMode) {
        folioSummaryLanguageModeRaw = mode.storageValue
        languagePreferences.folioSummaryLanguageMode = mode
    }

    @ViewBuilder
    private func summaryLanguageMenuItem(title: String, mode: FolioSummaryLanguageMode) -> some View {
        let isSelected: Bool = {
            if mode == .myLanguage {
                return effectiveSummaryLanguageMode == .myLanguage || effectiveSummaryLanguageMode == .matchArticle
            }
            return effectiveSummaryLanguageMode == mode
        }()
        Button {
            selectSummaryLanguageMode(mode)
        } label: {
            if isSelected {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Text("Summary")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                Menu {
                    summaryLanguageMenuItem(title: "Auto", mode: .myLanguage)
                    summaryLanguageMenuItem(title: "English", mode: .pinned(.en))
                    summaryLanguageMenuItem(title: "简体中文", mode: .pinned(.zhHans))
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                            .font(.caption2.weight(.semibold))
                        Text(compactLanguageLabel)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .padding(.vertical, -12)
                .accessibilityLabel("Summary language: \(compactLanguageLabel)")
                .accessibilityIdentifier("reader.summary.languageMenu")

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
        .onChange(of: languagePreferences.folioSummaryLanguageMode) { _, newMode in
            if folioSummaryLanguageModeRaw != newMode.storageValue {
                folioSummaryLanguageModeRaw = newMode.storageValue
            }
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
        if !force, let cached = ArticleAISummaryCache.shared.get(for: item, language: targetLanguage) {
            let pure = Self.extractPureSummary(from: cached.text)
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

        activeTask?.cancel()
        let reqID = UUID()
        activeRequestID = reqID
        summaryText = nil
        errorMessage = nil
        isLoading = true

        let targetItem = item
        let lang = targetLanguage
        let chinese = isChineseOutput

        activeTask = Task { @MainActor in
            let prompt = """
            Summarize this article in an ultra-crisp, one-glance X-style brief:
            - Output ONLY 4 to 5 razor-sharp, direct bullet points starting with "- ".
            - NO intro paragraph. NEVER start with filler like "This article discusses...", "In this piece...", "本文主要讲述了...", or "这篇文章介绍了...".
            - NO verbose bold-prefix sub-headings like "**Topic:** ...".
            - Each bullet MUST be 1 concise sentence (max ~20 words in English or ~38 characters in Chinese) with concrete facts, numbers, or key takeaways only.
            - Do NOT include Key Entities, Related Questions, section headings, or follow-up prompts.
            Respond in \(lang.humanName). Do not add preamble.
            """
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
                    let pure = Self.extractPureSummary(from: partial)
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
                let pure = Self.extractPureSummary(from: live.message.text)
                if !pure.isEmpty {
                    if summaryText == nil {
                        withAnimation(.easeOut(duration: 0.22)) {
                            summaryText = pure
                        }
                    } else {
                        summaryText = pure
                    }
                    ArticleAISummaryCache.shared.set(
                        .init(text: pure, entities: [], followUps: []),
                        for: targetItem,
                        language: lang
                    )
                } else {
                    errorMessage = chinese
                        ? "暂时无法生成摘要，请重试。"
                        : "Could not generate summary right now."
                }
            case .failure(let error):
                if error != .cancelled, (summaryText == nil || summaryText?.isEmpty == true) {
                    errorMessage = error.userFacingMessage(isChineseUI: chinese)
                }
            }
        }
    }

    /// Strips any legacy `### Key Entities` or `### Related Questions` sections from cached or model output.
    static func extractPureSummary(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let trailingSectionRegex = /#{1,3}\s*(?:Key Entities|Related Questions|关键实体|核心概念|关键词|相关问题|延伸问题)/.ignoresCase()
        if let match = trimmed.firstMatch(of: trailingSectionRegex) {
            return String(trimmed[..<match.range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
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
