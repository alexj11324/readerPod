import MarkdownUI
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Unified Folio AI Sheet — single source of truth for Article Summary, AI Key Entities,
/// Related Questions, and calm ElevenLabs-inspired multi-turn Q&A.
///
/// Architectural guarantees (Nielsen H1–H10 + Apple iOS 26 HIG):
/// - Single `NavigationStack` sheet with native Close / Article Title / `...` Menu toolbar chrome
/// - Pure semantic `.systemGroupedBackground` & `.secondarySystemFill` bubbles (zero content-layer glass)
/// - Unified disk-persisted `ArticleAISummaryCache` shared across all AI entry points
/// - Block-level Markdown renderer with native `.textSelection(.enabled)` long-press copy
/// - Calm conversational bubbles with error-only retry and localized EN/ZH starter prompts
public struct CoReaderSheetView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore
    public let selectedBlock: ContentBlock?
    public let initialPrompt: String?
    public let onJumpToLocator: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var activeSelectedBlock: ContentBlock?
    @State private var lastSubmittedBlock: ContentBlock?
    @State private var promptText: String = ""
    @State private var didDispatchInitialPrompt: Bool = false
    @State private var isConfirmingClearConversation: Bool = false

    // Live Q&A State
    @State private var isSending: Bool = false
    @State private var activeSendTask: Task<Void, Never>? = nil
    @State private var activeRequestID: UUID? = nil
    @State private var activeBackendThreadID: String? = nil
    @State private var errorMessage: String? = nil
    @State private var failedPrompt: String? = nil

    // Unified AI Summary + Key Entities + Related Questions State
    @State private var aiSummaryText: String?
    @State private var aiEntities: [String]
    @State private var aiFollowUps: [String]
    @State private var fallbackSummary: ArticleAISummaryCache.CachedSummary? = nil
    @State private var isGeneratingSummary: Bool = false
    @State private var summaryError: String? = nil
    @State private var summaryTask: Task<Void, Never>? = nil
    @State private var summaryRequestID: UUID? = nil

    public init(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        selectedBlock: ContentBlock? = nil,
        initialPrompt: String? = nil,
        onJumpToLocator: @escaping (String) -> Void
    ) {
        self.item = item
        self.store = store
        self.selectedBlock = selectedBlock
        self._activeSelectedBlock = State(initialValue: selectedBlock)
        self.initialPrompt = initialPrompt
        self.onJumpToLocator = onJumpToLocator
        let cached = ArticleAISummaryCache.shared.get(
            for: item,
            language: store.languagePreferences.preferredReadLanguage
        )
        self._aiSummaryText = State(initialValue: cached?.text)
        self._aiEntities = State(initialValue: cached?.entities ?? [])
        self._aiFollowUps = State(initialValue: cached?.followUps ?? [])
    }

    private var navigationHeaderTitle: String {
        let trimmed = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Folio" : trimmed
    }

    private var userBubbleFill: Color {
        colorScheme == .dark
            ? Color(red: 0.173, green: 0.173, blue: 0.18)
            : Color(red: 0.11, green: 0.11, blue: 0.118)
    }

    private var targetLanguage: SupportedLanguage {
        store.languagePreferences.preferredReadLanguage
    }

    private var isChineseOutput: Bool {
        targetLanguage == .zhHans
    }

    private var messages: [CoReaderMessage] {
        store.coReaderMessages(for: item.id)
    }

    private var suggestedQuestions: [String] {
        if !aiFollowUps.isEmpty {
            return Array(aiFollowUps.prefix(4))
        }
        if isChineseOutput {
            return [
                "这篇文章的核心观点是什么？",
                "文章中最关键的论据和事实有哪些？",
                "有哪些值得思考的反面观点或局限性？",
                "这些内容对现实或日常工作有什么启发？"
            ]
        }
        return [
            "What is the author's central argument in this piece?",
            "How do the key ideas connect to everyday practice?",
            "Which assumptions or counterpoints stand out most?",
            "Explain the main concepts and terminology used here."
        ]
    }

    public var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        // Offline Banner
                        if store.isOfflineMode {
                            HStack(spacing: 8) {
                                Image(systemName: "wifi.slash")
                                    .foregroundStyle(.orange)
                                Text(isChineseOutput ? "当前处于离线状态，联网后可生成摘要或继续提问。" : "Connect to the internet to generate summaries or ask Folio.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        // Selected Passage Pill (when asking from a highlight/selection)
                        if let activeSelectedBlock {
                            selectedPassageBanner(activeSelectedBlock)
                        }

                        // Unified AI Summary Section (always visible at the top of the continuous canvas)
                        summarySection

                        // AI Key Entities (always visible below summary when available)
                        if !aiEntities.isEmpty {
                            keyEntitiesSection
                        }

                        // Related Questions (shown before first question)
                        if messages.isEmpty {
                            relatedQuestionsSection
                        }

                        // Live Multi-Turn Conversation Feed
                        if !messages.isEmpty || isSending || errorMessage != nil {
                            editorialAnswerFeed
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 48)
                }
                .scrollDismissesKeyboard(.interactively)
                .background(Color(uiColor: .systemGroupedBackground))
                .onChange(of: messages.count) { _, _ in
                    if let lastID = messages.last?.id {
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: isSending) { _, sending in
                    if sending {
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("coReaderStatusAnchor", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: errorMessage) { _, newError in
                    if newError != nil {
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("coReaderStatusAnchor", anchor: .bottom)
                        }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close")
                }
                ToolbarItem(placement: .principal) {
                    Text(navigationHeaderTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            if isGeneratingSummary {
                                cancelSummaryGeneration()
                            } else {
                                startSummaryGeneration(force: true)
                            }
                        } label: {
                            Label(
                                isGeneratingSummary ? "Stop Summary" : "Regenerate Summary",
                                systemImage: isGeneratingSummary ? "stop.circle" : "arrow.clockwise"
                            )
                        }
                        .disabled(store.isOfflineMode && !isGeneratingSummary)

                        if !messages.isEmpty {
                            Divider()
                            Button(role: .destructive) {
                                isConfirmingClearConversation = true
                            } label: {
                                Label("Clear Conversation", systemImage: "trash")
                            }
                            .disabled(isSending)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("Folio options")
                }
            }
            .safeAreaInset(edge: .bottom) {
                composerPill
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
        .task(id: ArticleAISummaryCache.cacheKey(for: item, language: targetLanguage)) {
            startSummaryGeneration(force: false)
        }
        .task(id: initialPrompt) {
            if let initialPrompt, !initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !didDispatchInitialPrompt {
                didDispatchInitialPrompt = true
                if store.isOfflineMode {
                    errorMessage = isChineseOutput ? "离线状态下无法发送问题，请联网后重试。" : "You're offline. Connect to the internet to ask Folio."
                    failedPrompt = initialPrompt
                } else {
                    submit(initialPrompt)
                }
            } else if !isSending,
                      errorMessage == nil,
                      failedPrompt == nil,
                      let lastMessage = messages.last,
                      lastMessage.isUser {
                failedPrompt = lastMessage.text
                errorMessage = isChineseOutput ? "上一条提问未完成，点击重试继续。" : "Your previous question didn't finish. Tap Retry to try again."
            }
        }
        .onDisappear {
            cancelActiveSend()
            cancelSummaryGeneration()
        }
        .confirmationDialog(
            "Clear conversation?",
            isPresented: $isConfirmingClearConversation,
            titleVisibility: .visible
        ) {
            Button("Clear Conversation", role: .destructive) {
                cancelActiveSend()
                store.clearCoReaderThread(for: item.id)
                activeBackendThreadID = nil
                errorMessage = nil
                failedPrompt = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears all Folio questions and answers for this article.")
        }
    }

    // MARK: - Selected Passage Context Banner

    private func selectedPassageBanner(_ block: ContentBlock) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.accentColor)
                .frame(width: 3, height: 28)
            Text(block.plainText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                activeSelectedBlock = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear selected passage")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Unified AI Summary Section

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Summary")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)

            VStack(alignment: .leading, spacing: 12) {
                if let summaryError {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(summaryError)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        Button {
                            startSummaryGeneration(force: true)
                        } label: {
                            Text("Try Again")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBlue))
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isOfflineMode)
                    }
                }

                if isGeneratingSummary {
                    FolioSkeletonLines(lineCount: 4)
                } else if let prose = aiSummaryText, !prose.isEmpty {
                    formattedMarkdownBlocks(prose)
                        .textSelection(.enabled)
                } else if summaryError == nil {
                    Button {
                        startSummaryGeneration(force: true)
                    } label: {
                        Label(isChineseOutput ? "生成本文摘要" : "Generate Summary", systemImage: "sparkles")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBlue))
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isOfflineMode)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    // MARK: - AI Key Entities + Related Questions

    private var keyEntitiesSection: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(aiEntities.prefix(5), id: \.self) { entity in
                    Button {
                        let prompt = isChineseOutput
                            ? "结合这篇文章，详细介绍一下「\(entity)」。"
                            : "Tell me more about \"\(entity)\" in the context of this article."
                        submit(prompt)
                    } label: {
                        Text(entity)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                            .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 1))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isOfflineMode || isSending)
                    .opacity((store.isOfflineMode || isSending) ? 0.45 : 1.0)
                }
            }
        }
    }

    private var relatedQuestionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Related questions")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(suggestedQuestions.enumerated()), id: \.offset) { index, question in
                    Button {
                        submit(question)
                    } label: {
                        HStack(spacing: 10) {
                            Text(question)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "arrow.up.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isOfflineMode || isSending)
                    .opacity((store.isOfflineMode || isSending) ? 0.45 : 1.0)

                    if index < suggestedQuestions.count - 1 {
                        Divider()
                            .padding(.horizontal, 16)
                    }
                }
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    // MARK: - ElevenLabs-Style Minimal Conversation Feed

    private var editorialAnswerFeed: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(messages) { message in
                Group {
                    if message.isUser {
                        HStack(alignment: .top, spacing: 0) {
                            Spacer(minLength: 56)
                            VStack(alignment: .leading, spacing: 6) {
                                if let quote = message.selectedQuote, !quote.isEmpty {
                                    Text("“\(quote)”")
                                        .font(.caption)
                                        .foregroundStyle(Color.white.opacity(0.72))
                                        .lineLimit(2)
                                }
                                Text(message.text)
                                    .font(.system(size: 15.5, weight: .regular))
                                    .foregroundStyle(.white)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(userBubbleFill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                    } else {
                        HStack(alignment: .top, spacing: 0) {
                            VStack(alignment: .leading, spacing: 10) {
                                formattedMarkdownBlocks(message.text, fontSize: 15.5)
                                    .textSelection(.enabled)

                                if !message.externalSources.isEmpty {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text("External context")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                        ForEach(message.externalSources) { source in
                                            if let url = URL(string: source.url) {
                                                Link(destination: url) {
                                                    externalSourceRow(source, isLink: true)
                                                }
                                                .buttonStyle(.plain)
                                            } else {
                                                externalSourceRow(source, isLink: false)
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 15)
                            .padding(.vertical, 12)
                            .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            Spacer(minLength: 32)
                        }
                    }
                }
                .id(message.id)
            }

            if isSending {
                HStack(alignment: .top, spacing: 0) {
                    FolioThinkingDots()
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    Spacer(minLength: 32)
                }
            } else if let errorMessage {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if failedPrompt != nil, !store.isOfflineMode {
                        Button {
                            retryFailedPrompt()
                        } label: {
                            Text("Retry")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBlue))
                                .padding(.horizontal, 12)
                                .frame(minHeight: 44)
                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Retry question")
                    }
                }
                .padding(12)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Color.clear
                .frame(height: 1)
                .id("coReaderStatusAnchor")
        }
    }

    private func externalSourceRow(_ source: CoReaderExternalSource, isLink: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(source.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Text(source.disclaimer)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 4)
            if isLink {
                Image(systemName: "arrow.up.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - MarkdownUI Renderer (CommonMark + GFM + CJK Flanking Fix)

    @ViewBuilder
    private func formattedMarkdownBlocks(_ markdown: String, fontSize: CGFloat? = nil) -> some View {
        let normalized = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(markdown)
        Markdown(normalized)
            .markdownTheme(folioMarkdownTheme(fontSize: fontSize ?? 16))
    }

    private func folioMarkdownTheme(fontSize: CGFloat) -> MarkdownUI.Theme {
        MarkdownUI.Theme()
            .text {
                ForegroundColor(.primary)
                FontSize(fontSize)
            }
            .strong {
                FontWeight(.semibold)
            }
            .code {
                FontFamilyVariant(.monospaced)
                FontSize(.em(0.9))
                BackgroundColor(Color(uiColor: .tertiarySystemFill))
            }
            .link {
                ForegroundColor(Color(uiColor: .systemBlue))
            }
            .heading1 { configuration in
                configuration.label
                    .markdownMargin(top: 10, bottom: 5)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(fontSize + 2)
                    }
            }
            .heading2 { configuration in
                configuration.label
                    .markdownMargin(top: 8, bottom: 4)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(fontSize + 1)
                    }
            }
            .heading3 { configuration in
                configuration.label
                    .markdownMargin(top: 6, bottom: 4)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(fontSize)
                    }
            }
            .paragraph { configuration in
                configuration.label
                    .fixedSize(horizontal: false, vertical: true)
                    .relativeLineSpacing(.em(0.28))
                    .markdownMargin(top: 0, bottom: 8)
            }
            .listItem { configuration in
                configuration.label
                    .markdownMargin(top: .em(0.22))
            }
            .blockquote { configuration in
                HStack(spacing: 0) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Color.secondary.opacity(0.35))
                        .frame(width: 3)
                    configuration.label
                        .markdownTextStyle {
                            ForegroundColor(.secondary)
                        }
                        .padding(.leading, 10)
                }
                .markdownMargin(top: 4, bottom: 8)
            }
            .codeBlock { configuration in
                ScrollView(.horizontal, showsIndicators: false) {
                    configuration.label
                        .relativeLineSpacing(.em(0.2))
                        .markdownTextStyle {
                            FontFamilyVariant(.monospaced)
                            FontSize(.em(0.85))
                        }
                        .padding(10)
                }
                .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .markdownMargin(top: 4, bottom: 8)
            }
    }

    // MARK: - Unified Bottom Input Pill ("Ask Folio...")

    private var composerPill: some View {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSend = !store.isOfflineMode && !isSending && !trimmed.isEmpty

        return HStack(alignment: .bottom, spacing: 8) {
            TextField(
                store.isOfflineMode ? "Offline" : "Ask Folio...",
                text: $promptText,
                axis: .vertical
            )
            .font(.body)
            .lineLimit(1...4)
            .submitLabel(.send)
            .padding(.vertical, 10)
            .disabled(store.isOfflineMode)
            .onSubmit {
                submit(promptText)
            }

            Button {
                if isSending {
                    cancelActiveSend(preserveFailedPrompt: true)
                } else {
                    submit(promptText)
                }
            } label: {
                ZStack {
                    Circle()
                        .fill((isSending || canSend) ? Color.primary : Color(.tertiarySystemFill))
                        .frame(width: 32, height: 32)
                    Image(systemName: isSending ? "stop.fill" : "arrow.up")
                        .font(.caption.weight(.bold))
                        .foregroundStyle((isSending || canSend) ? Color(.systemBackground) : Color.secondary)
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isSending && !canSend)
            .accessibilityLabel(isSending ? "Stop generating answer" : "Send question")
        }
        .padding(.leading, 18)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .readerPodGlassCapsule(interactive: true)
    }

    // MARK: - Live Summary Generation & Bilingual Parsing

    private func cancelSummaryGeneration() {
        summaryRequestID = nil
        summaryTask?.cancel()
        summaryTask = nil
        isGeneratingSummary = false
        if aiSummaryText == nil, let fallback = fallbackSummary {
            aiSummaryText = fallback.text
            aiEntities = fallback.entities
            aiFollowUps = fallback.followUps
        }
        fallbackSummary = nil
    }

    private func startSummaryGeneration(force: Bool) {
        if !force, let cached = ArticleAISummaryCache.shared.get(for: item, language: targetLanguage) {
            aiSummaryText = cached.text
            aiEntities = cached.entities
            aiFollowUps = cached.followUps
            fallbackSummary = nil
            summaryError = nil
            isGeneratingSummary = false
            return
        }
        if store.isOfflineMode {
            summaryError = isChineseOutput ? "请联网后生成 AI 摘要。" : "Connect to the internet to generate an AI summary."
            return
        }

        let previousSummary: ArticleAISummaryCache.CachedSummary? = {
            if let existingText = aiSummaryText, !existingText.isEmpty {
                return ArticleAISummaryCache.CachedSummary(
                    text: existingText,
                    entities: aiEntities,
                    followUps: aiFollowUps
                )
            }
            return ArticleAISummaryCache.shared.get(for: item, language: targetLanguage)
        }()

        summaryTask?.cancel()
        let reqID = UUID()
        summaryRequestID = reqID
        fallbackSummary = force ? previousSummary : nil
        aiSummaryText = nil
        aiEntities = []
        aiFollowUps = []
        isGeneratingSummary = true
        summaryError = nil
        let targetItem = item
        let lang = targetLanguage

        summaryTask = Task { @MainActor in
            let prompt = """
            Summarize this article clearly and concisely in 1 short overview paragraph followed by 3 to 5 concise bullet points of the most important takeaways.
            Then add a heading "### Key Entities" followed by 3 to 5 key people, events, organizations, or concepts mentioned in the article (one short phrase per line starting with "- ", do NOT list the website domain or author name unless they are the subject).
            Then add a heading "### Related Questions" followed by 3 short, specific follow-up questions about this article (one per line starting with "- ").
            Respond in \(lang.humanName). Do not add preamble.
            """
            let result = await CoReaderLiveClient.sendPrompt(
                prompt: prompt,
                item: targetItem,
                selectedBlock: nil,
                allowExternalContext: false,
                responseLanguage: lang,
                existingThreadID: nil,
                history: []
            )
            guard summaryRequestID == reqID else { return }
            isGeneratingSummary = false
            summaryRequestID = nil
            summaryTask = nil

            switch result {
            case .success(let live):
                let raw = live.message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    let parsed = parseSummaryEntitiesAndQuestions(from: raw)
                    fallbackSummary = nil
                    aiSummaryText = parsed.summary
                    aiEntities = parsed.entities
                    aiFollowUps = parsed.questions
                    ArticleAISummaryCache.shared.set(
                        .init(text: parsed.summary, entities: parsed.entities, followUps: parsed.questions),
                        for: targetItem,
                        language: lang
                    )
                } else {
                    if let fallback = fallbackSummary {
                        aiSummaryText = fallback.text
                        aiEntities = fallback.entities
                        aiFollowUps = fallback.followUps
                    }
                    fallbackSummary = nil
                    summaryError = isChineseOutput ? "暂时无法生成摘要，请重试。" : "Could not generate summary right now."
                }
            case .failure(let error):
                if let fallback = fallbackSummary {
                    aiSummaryText = fallback.text
                    aiEntities = fallback.entities
                    aiFollowUps = fallback.followUps
                }
                fallbackSummary = nil
                if error != .cancelled {
                    summaryError = error.userFacingMessage
                }
            }
        }
    }

    private func parseSummaryEntitiesAndQuestions(from raw: String) -> (summary: String, entities: [String], questions: [String]) {
        let entitiesRegex = #/#{1,3}\s*(?:Key Entities|关键实体|核心概念|关键词)/#.ignoresCase()
        let questionsRegex = #/#{1,3}\s*(?:Related Questions|相关问题|延伸问题)/#.ignoresCase()

        let eMatch = raw.firstMatch(of: entitiesRegex)
        let qMatch = raw.firstMatch(of: questionsRegex)

        let summaryEnd = eMatch?.range.lowerBound ?? qMatch?.range.lowerBound ?? raw.endIndex
        let summaryPart = String(raw[..<summaryEnd]).trimmingCharacters(in: .whitespacesAndNewlines)

        func parseBulletLines(_ slice: String, minLength: Int, limit: Int) -> [String] {
            Array(
                slice
                    .components(separatedBy: .newlines)
                    .map { line in
                        line.trimmingCharacters(in: .whitespacesAndNewlines)
                            .replacingOccurrences(of: #"^(?:[-*•]\s+|\d+[\.\)]\s+)"#, with: "", options: .regularExpression)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    .filter { $0.count >= minLength && !$0.hasPrefix("#") }
                    .prefix(limit)
            )
        }

        var entities: [String] = []
        if let eRange = eMatch?.range {
            let eEnd = (qMatch?.range.lowerBound).flatMap { $0 > eRange.upperBound ? $0 : nil } ?? raw.endIndex
            entities = parseBulletLines(String(raw[eRange.upperBound..<eEnd]), minLength: 2, limit: 5)
        }

        var questions: [String] = []
        if let qRange = qMatch?.range {
            questions = parseBulletLines(String(raw[qRange.upperBound...]), minLength: 6, limit: 4)
        }

        return (summaryPart.isEmpty ? raw : summaryPart, entities, questions)
    }

    // MARK: - Live Q&A Submission & Retry

    private func submit(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !store.isOfflineMode, !isSending else { return }
        promptText = ""
        errorMessage = nil
        failedPrompt = nil

        let submittedBlock = activeSelectedBlock
        lastSubmittedBlock = submittedBlock
        var priorHistory = store.coReaderThreads[item.id] ?? []
        if priorHistory.last?.isUser == true {
            priorHistory.removeLast()
        }
        var history = priorHistory
        history.append(
            CoReaderMessage(
                isUser: true,
                text: clean,
                selectedQuote: submittedBlock.map { String($0.plainText.prefix(120)) }
            )
        )
        store.coReaderThreads[item.id] = history
        activeSelectedBlock = nil
        sendToBackend(prompt: clean, priorHistory: priorHistory, selectedBlock: submittedBlock)
    }

    private func retryFailedPrompt() {
        guard let prompt = failedPrompt, !store.isOfflineMode, !isSending else { return }
        errorMessage = nil
        failedPrompt = nil
        let existing = store.coReaderThreads[item.id] ?? []
        let priorHistory = existing.last?.isUser == true ? Array(existing.dropLast()) : existing
        sendToBackend(prompt: prompt, priorHistory: priorHistory, selectedBlock: lastSubmittedBlock ?? activeSelectedBlock)
    }

    private func cancelActiveSend(preserveFailedPrompt: Bool = false) {
        activeRequestID = nil
        activeSendTask?.cancel()
        activeSendTask = nil
        if isSending {
            isSending = false
            if preserveFailedPrompt, let lastUser = messages.last, lastUser.isUser {
                failedPrompt = lastUser.text
                errorMessage = isChineseOutput ? "已停止生成，点击重试可重新提问。" : "Generation stopped. Tap Retry to ask again."
            }
        }
    }

    private func sendToBackend(
        prompt: String,
        priorHistory: [CoReaderMessage],
        selectedBlock: ContentBlock?
    ) {
        activeSendTask?.cancel()
        let requestID = UUID()
        activeRequestID = requestID
        isSending = true
        let targetItem = item
        let targetBlock = selectedBlock
        let responseLanguage = targetLanguage
        let existingThreadID = activeBackendThreadID

        activeSendTask = Task { @MainActor in
            let result = await CoReaderLiveClient.sendPrompt(
                prompt: prompt,
                item: targetItem,
                selectedBlock: targetBlock,
                allowExternalContext: true,
                responseLanguage: responseLanguage,
                existingThreadID: existingThreadID,
                history: priorHistory
            )

            guard activeRequestID == requestID else { return }

            guard !Task.isCancelled else {
                activeRequestID = nil
                isSending = false
                activeSendTask = nil
                return
            }

            switch result {
            case .success(let liveResult):
                activeBackendThreadID = liveResult.threadID
                var updated = store.coReaderThreads[targetItem.id] ?? []
                updated.append(liveResult.message)
                store.coReaderThreads[targetItem.id] = updated
            case .failure(let error):
                if error != .cancelled {
                    errorMessage = error.userFacingMessage
                    failedPrompt = prompt
                }
            }
            activeRequestID = nil
            isSending = false
            activeSendTask = nil
        }
    }
}

/// Clean Apple-style breathing skeleton placeholder for Folio Summary loading states.
private struct FolioSkeletonLines: View {
    let lineCount: Int
    @State private var isPulsing: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(0..<lineCount, id: \.self) { idx in
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(.tertiarySystemFill))
                    .frame(maxWidth: idx == lineCount - 1 ? 190 : .infinity, alignment: .leading)
                    .frame(height: 14)
            }
        }
        .opacity(isPulsing ? 0.45 : 0.95)
        .animation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true), value: isPulsing)
        .onAppear { isPulsing = true }
        .accessibilityHidden(true)
    }
}

/// Subtle 3-dot pulsing indicator inside an assistant chat bubble while waiting for a reply.
private struct FolioThinkingDots: View {
    @State private var isAnimating: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { idx in
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 6.5, height: 6.5)
                    .scaleEffect(isAnimating ? 1.0 : 0.65)
                    .opacity(isAnimating ? 0.85 : 0.3)
                    .animation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true).delay(Double(idx) * 0.16), value: isAnimating)
            }
        }
        .onAppear { isAnimating = true }
        .accessibilityLabel("Folio is thinking")
    }
}
