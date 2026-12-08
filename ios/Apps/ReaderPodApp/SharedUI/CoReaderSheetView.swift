import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Unified Folio AI Sheet — single source of truth for Article Summary, AI Key Entities,
/// Related Questions, and grounded multi-turn Q&A with passage citations.
///
/// Architectural guarantees (Nielsen H1–H10 + Apple iOS 26 HIG):
/// - Single `NavigationStack` sheet with native Close / Regenerate / Clear toolbar chrome
/// - Pure semantic `.systemGroupedBackground` & `.secondarySystemGroupedBackground` (zero content-layer glass)
/// - Unified `ArticleAISummaryCache` shared across all AI entry points (Summary pill, Menu, Highlight)
/// - Block-level Markdown renderer (headings, hanging-indent bullets, inline bold/italic)
/// - Context-preserving Retry & Stop, working citation jumps, and localized EN/ZH starter prompts
public struct CoReaderSheetView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore
    public let selectedBlock: ContentBlock?
    public let initialPrompt: String?
    public let onJumpToLocator: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var activeSelectedBlock: ContentBlock?
    @State private var lastSubmittedBlock: ContentBlock?
    @State private var promptText: String = ""
    @State private var didDispatchInitialPrompt: Bool = false
    @State private var isConfirmingClearConversation: Bool = false

    // Live Q&A State
    @State private var isSending: Bool = false
    @State private var sendingStatusText: String = "Reading article…"
    @State private var copiedMessageID: String? = nil
    @State private var activeSendTask: Task<Void, Never>? = nil
    @State private var activeRequestID: UUID? = nil
    @State private var activeBackendThreadID: String? = nil
    @State private var errorMessage: String? = nil
    @State private var failedPrompt: String? = nil

    // Unified AI Summary + Key Entities + Related Questions State
    @State private var aiSummaryText: String? = nil
    @State private var aiEntities: [String] = []
    @State private var aiFollowUps: [String] = []
    @State private var isGeneratingSummary: Bool = false
    @State private var summaryError: String? = nil
    @State private var summaryTask: Task<Void, Never>? = nil
    @State private var summaryRequestID: UUID? = nil
    @State private var isSummaryExpandedInChat: Bool = true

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

                        // Unified AI Summary Section (single source of truth)
                        summarySection

                        // AI Key Entities + Related Questions (shown before first question, or expandable)
                        if messages.isEmpty {
                            relatedQuestionsSection
                        }

                        // Live Multi-Turn Conversation Feed
                        if !messages.isEmpty || isSending || errorMessage != nil {
                            editorialAnswerFeed
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 20)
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
            .navigationTitle("Folio")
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
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !messages.isEmpty {
                        Button {
                            isConfirmingClearConversation = true
                        } label: {
                            Image(systemName: "trash")
                        }
                        .disabled(isSending)
                        .accessibilityLabel("Clear conversation")
                    }
                    Button {
                        startSummaryGeneration(force: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isGeneratingSummary || store.isOfflineMode)
                    .accessibilityLabel("Regenerate summary")
                }
            }
            .safeAreaInset(edge: .bottom) {
                composerPill
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .systemGroupedBackground))
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
        .task(id: "\(item.id)::\(targetLanguage.rawValue)") {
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
                isSummaryExpandedInChat = true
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
            HStack {
                Text("Summary")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
                Spacer()
                if !messages.isEmpty, aiSummaryText != nil {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            isSummaryExpandedInChat.toggle()
                        }
                    } label: {
                        Text(isSummaryExpandedInChat ? "Hide" : "Show")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color(uiColor: .systemBlue))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if isSummaryExpandedInChat || messages.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    if isGeneratingSummary {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text(aiSummaryText == nil
                                 ? (isChineseOutput ? "正在生成 AI 摘要…" : "Generating AI summary…")
                                 : (isChineseOutput ? "正在重新生成摘要…" : "Updating summary…"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Button {
                                cancelSummaryGeneration()
                            } label: {
                                Text("Stop")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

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

                    if let prose = aiSummaryText, !prose.isEmpty {
                        formattedMarkdownBlocks(prose)
                    } else if isGeneratingSummary {
                        VStack(alignment: .leading, spacing: 8) {
                            RoundedRectangle(cornerRadius: 4).fill(Color(.tertiarySystemFill)).frame(height: 14)
                            RoundedRectangle(cornerRadius: 4).fill(Color(.tertiarySystemFill)).frame(height: 14)
                            RoundedRectangle(cornerRadius: 4).fill(Color(.tertiarySystemFill)).frame(maxWidth: 220).frame(height: 14)
                        }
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
    }

    // MARK: - AI Key Entities + Related Questions

    private var relatedQuestionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Related questions")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)

            if !aiEntities.isEmpty {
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

    // MARK: - Editorial Q&A Conversation Feed

    private var editorialAnswerFeed: some View {
        let latestAssistantID = messages.last(where: { !$0.isUser })?.id
        return VStack(alignment: .leading, spacing: 18) {
            ForEach(messages) { message in
                Group {
                    if message.isUser {
                        VStack(alignment: .leading, spacing: 6) {
                            if let quote = message.selectedQuote, !quote.isEmpty {
                                Text("“\(quote)”")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Text(message.text)
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 4)
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            formattedMarkdownBlocks(message.text)

                            if !message.citations.isEmpty {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(message.citations) { citation in
                                            Button {
                                                dismiss()
                                                onJumpToLocator(citation.locatorID)
                                            } label: {
                                                HStack(spacing: 5) {
                                                    Image(systemName: "text.quote")
                                                        .font(.caption2.weight(.semibold))
                                                    Text("Passage \(citation.index)")
                                                        .font(.caption.weight(.semibold))
                                                }
                                                .foregroundStyle(.primary)
                                                .padding(.horizontal, 12)
                                                .frame(minHeight: 44)
                                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                                                .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 1))
                                                .contentShape(Capsule())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("Jump to passage \(citation.index)")
                                        }
                                    }
                                }
                            }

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

                            if !isSending && message.id == latestAssistantID {
                                assistantFooterActions(for: message)
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
                .id(message.id)
            }

            if isSending {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(sendingStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button {
                        cancelActiveSend(preserveFailedPrompt: true)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.caption2)
                            Text("Stop")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop generating answer")
                }
                .padding(.top, 2)
                .task(id: activeRequestID) {
                    sendingStatusText = isChineseOutput ? "正在阅读全文…" : "Reading article…"
                    try? await Task.sleep(for: .seconds(1.4))
                    guard !Task.isCancelled, isSending else { return }
                    sendingStatusText = isChineseOutput ? "正在整理回答…" : "Drafting answer…"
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

    private func assistantFooterActions(for message: CoReaderMessage) -> some View {
        let isCopied = copiedMessageID == message.id
        return HStack(spacing: 12) {
            Button {
                #if canImport(UIKit)
                UIPasteboard.general.string = message.text
                #endif
                copiedMessageID = message.id
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.8))
                    if copiedMessageID == message.id {
                        copiedMessageID = nil
                    }
                }
            } label: {
                Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy answer")

            Button {
                retryAssistantMessage(message)
            } label: {
                Label("Retry", systemImage: "arrow.clockwise")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.isOfflineMode || isSending)
            .opacity(store.isOfflineMode ? 0.45 : 1.0)
            .accessibilityLabel("Retry answer")

            Spacer(minLength: 0)
        }
        .padding(.top, -6)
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

    // MARK: - Shared Block-Level Markdown Renderer

    @ViewBuilder
    private func formattedMarkdownBlocks(_ markdown: String) -> some View {
        let lines = markdown
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                if let headingMatch = line.firstMatch(of: /^#{1,4}\s+(.+)$/) {
                    formattedInlineMarkdown(String(headingMatch.output.1))
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let bulletMatch = line.firstMatch(of: /^(?:[-*•]\s+|\d+[\.\)]\s+)(.+)$/) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.secondary)
                        formattedInlineMarkdown(String(bulletMatch.output.1).trimmingCharacters(in: .whitespacesAndNewlines))
                            .font(.body)
                            .lineSpacing(4)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    formattedInlineMarkdown(line)
                        .font(.body)
                        .lineSpacing(5)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func formattedInlineMarkdown(_ markdown: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: markdown,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(markdown)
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
                submit(promptText)
            } label: {
                ZStack {
                    Circle()
                        .fill(canSend ? Color.primary : Color(.tertiarySystemFill))
                        .frame(width: 32, height: 32)
                    Image(systemName: "arrow.up")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(canSend ? Color(.systemBackground) : Color.secondary)
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityLabel("Send question")
        }
        .padding(.leading, 18)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color(red: 0.24, green: 0.56, blue: 0.98),
                            Color(red: 0.62, green: 0.34, blue: 0.96),
                            Color(red: 0.92, green: 0.32, blue: 0.66)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .opacity(store.isOfflineMode ? 0.35 : 1.0),
                    lineWidth: 1.5
                )
        )
    }

    // MARK: - Live Summary Generation & Bilingual Parsing

    private func cancelSummaryGeneration() {
        summaryRequestID = nil
        summaryTask?.cancel()
        summaryTask = nil
        isGeneratingSummary = false
    }

    private func startSummaryGeneration(force: Bool) {
        if !force, let cached = ArticleAISummaryCache.shared.get(itemID: item.id, language: targetLanguage) {
            aiSummaryText = cached.text
            aiEntities = cached.entities
            aiFollowUps = cached.followUps
            summaryError = nil
            return
        }
        if store.isOfflineMode {
            summaryError = isChineseOutput ? "请联网后生成 AI 摘要。" : "Connect to the internet to generate an AI summary."
            return
        }

        summaryTask?.cancel()
        let reqID = UUID()
        summaryRequestID = reqID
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
                    aiSummaryText = parsed.summary
                    aiEntities = parsed.entities
                    aiFollowUps = parsed.questions
                    ArticleAISummaryCache.shared.set(
                        .init(text: parsed.summary, entities: parsed.entities, followUps: parsed.questions),
                        itemID: targetItem.id,
                        language: lang
                    )
                } else {
                    summaryError = isChineseOutput ? "暂时无法生成摘要，请重试。" : "Could not generate summary right now."
                }
            case .failure(let error):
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
        isSummaryExpandedInChat = false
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

    private func retryAssistantMessage(_ message: CoReaderMessage) {
        guard !store.isOfflineMode, !isSending else { return }
        let existing = store.coReaderThreads[item.id] ?? []
        guard let assistantIndex = existing.lastIndex(where: { $0.id == message.id }),
              let userIndex = existing[..<assistantIndex].lastIndex(where: { $0.isUser }) else {
            return
        }
        let prompt = existing[userIndex].text
        errorMessage = nil
        failedPrompt = nil
        store.coReaderThreads[item.id] = Array(existing.prefix(userIndex + 1))
        let priorHistory = Array(existing.prefix(userIndex))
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
