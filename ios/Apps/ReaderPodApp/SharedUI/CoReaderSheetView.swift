import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Matter / Figma `03E · Asking Co-Reader` & `Co-Reader Answer`:
/// - Zero extra header chrome (rely on native sheet drag indicator)
/// - Clean neutral sheet background (prevents highlight bleed-through)
/// - Horizontal entity chips strip
/// - 5 contextual starter prompts grouped into 1 hairline-divided rounded container
/// - Editorial Q&A document view for answers with Passage jump pills
/// - Glowing gradient-bordered bottom pill with `"Ask Co-Reader..."` placeholder
public struct CoReaderSheetView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore
    public let selectedBlock: ContentBlock?
    public let initialPrompt: String?
    public let onJumpToLocator: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var activeSelectedBlock: ContentBlock?
    @State private var promptText: String = ""
    @State private var didDispatchInitialPrompt: Bool = false
    @State private var isConfirmingClearConversation: Bool = false
    @State private var isSending: Bool = false
    @State private var sendingStatusText: String = "Reading article…"
    @State private var copiedMessageID: String? = nil
    @State private var activeSendTask: Task<Void, Never>? = nil
    @State private var activeRequestID: UUID? = nil
    @State private var activeBackendThreadID: String? = nil
    @State private var errorMessage: String? = nil
    @State private var failedPrompt: String? = nil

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

    private var sheetBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.14, green: 0.14, blue: 0.15)
            : Color(red: 0.95, green: 0.95, blue: 0.96)
    }

    private var groupedCardBackground: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.07)
            : Color.black.opacity(0.045)
    }

    private var messages: [CoReaderMessage] {
        store.coReaderMessages(for: item.id)
    }

    private var suggestedQuestions: [String] {
        [
            "What is the author's central argument in this piece?",
            "How do the key ideas connect to everyday practice?",
            "Which assumptions or counterpoints stand out most?",
            "Explain the main concepts and terminology used here.",
            "What historical or broader context frames this essay?"
        ]
    }

    private var entityChips: [String] {
        var chips: [String] = []
        for author in item.authors where !author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !chips.contains(author) {
                chips.append(author)
            }
        }
        let source = item.sourceDomain
            .replacingOccurrences(of: "www.", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !source.isEmpty && !chips.contains(source) {
            chips.append(source)
        }
        for tag in item.tags.prefix(3) {
            let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !chips.contains(clean) {
                chips.append(clean)
            }
        }
        return Array(chips.prefix(5))
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Offline Banner
            if store.isOfflineMode {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.slash")
                        .foregroundStyle(.orange)
                    Text("Connect to the internet to ask new questions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10))
            }

            // Entity Chips Strip (directly under grabber, matching Figma 03E_coreader_suggested)
            if !entityChips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(entityChips, id: \.self) { entity in
                            Button {
                                submit("Tell me more about \(entity) in the context of this article.")
                            } label: {
                                Text(entity)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 44)
                                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(store.isOfflineMode || isSending)
                            .opacity((store.isOfflineMode || isSending) ? 0.45 : 1.0)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 20)
                    .padding(.bottom, 10)
                }
            }

            // Selected Passage Context Banner
            if let activeSelectedBlock {
                HStack(alignment: .top, spacing: 10) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.accentColor)
                        .frame(width: 3)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Selected passage")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(activeSelectedBlock.plainText)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }

                    Spacer(minLength: 4)

                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            self.activeSelectedBlock = nil
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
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
                .background(groupedCardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            // Main Content: Single Hairline-Divided Suggested Prompt Container OR Editorial Q&A
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if messages.isEmpty {
                            suggestedQuestionsCard
                        } else {
                            editorialAnswerFeed
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 14)
                }
                .scrollDismissesKeyboard(.interactively)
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

            // Glowing Gradient-Bordered Bottom Input Pill ("Ask Co-Reader...")
            composerPill
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 14)
        }
        .background(sheetBackground.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(sheetBackground)
        .onAppear {
            if let initialPrompt, !initialPrompt.isEmpty, !didDispatchInitialPrompt {
                didDispatchInitialPrompt = true
                submit(initialPrompt)
            } else if !isSending,
                      errorMessage == nil,
                      failedPrompt == nil,
                      let lastMessage = messages.last,
                      lastMessage.isUser {
                failedPrompt = lastMessage.text
                errorMessage = "Your previous question didn't finish. Tap Retry to try again."
            }
        }
        .onDisappear {
            cancelActiveSend()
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
            Text("This clears all Co-Reader questions and answers for this article.")
        }
    }

    // MARK: - Single Hairline-Divided Prompt Container (Figma 03E_coreader_suggested)

    private var suggestedQuestionsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestedQuestions.enumerated()), id: \.offset) { index, question in
                Button {
                    submit(question)
                } label: {
                    Text(question)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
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
        .background(
            groupedCardBackground,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    // MARK: - Editorial Q&A Document Feed (Figma 03E 32:3381)

    private var editorialAnswerFeed: some View {
        let latestAssistantID = messages.last(where: { !$0.isUser })?.id
        return VStack(alignment: .leading, spacing: 18) {
            ForEach(messages) { message in
                Group {
                    if message.isUser {
                        VStack(alignment: .leading, spacing: 6) {
                            if let quote = message.selectedQuote?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !quote.isEmpty {
                                HStack(alignment: .top, spacing: 8) {
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(Color.accentColor.opacity(0.75))
                                        .frame(width: 2.5)
                                    Text(quote)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(groupedCardBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }

                            Text(message.text)
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 4)
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            formattedAssistantText(message.text)
                                .font(.system(.body, design: .serif))
                                .lineSpacing(5)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)

                            if !message.citations.isEmpty {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(message.citations) { citation in
                                            Button {
                                                dismiss()
                                                onJumpToLocator(citation.locatorID)
                                            } label: {
                                                VStack(alignment: .leading, spacing: 2) {
                                                    HStack(spacing: 5) {
                                                        Image(systemName: "text.quote")
                                                            .font(.caption2.weight(.semibold))
                                                        Text("Passage \(citation.index)")
                                                            .font(.caption.weight(.semibold))
                                                    }
                                                    .foregroundStyle(.primary)

                                                    let snippet = citation.quotedSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
                                                    if !snippet.isEmpty {
                                                        Text(snippet)
                                                            .font(.caption2)
                                                            .foregroundStyle(.secondary)
                                                            .lineLimit(1)
                                                    }
                                                }
                                                .frame(maxWidth: 220, minHeight: 44, alignment: .leading)
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .background(
                                                    Color(uiColor: .tertiarySystemFill),
                                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                )
                                                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("Jump to Passage \(citation.index): \(citation.quotedSnippet)")
                                        }
                                    }
                                }
                            }

                            let validExternalSources = message.externalSources.filter { source in
                                source.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                    != item.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            }
                            if !validExternalSources.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(validExternalSources) { source in
                                        if let sourceURL = URL(string: source.url) {
                                            Link(destination: sourceURL) {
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
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(groupedCardBackground, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop generating answer")
                }
                .padding(.top, 2)
                .task(id: activeRequestID) {
                    sendingStatusText = "Reading article…"
                    try? await Task.sleep(for: .seconds(1.4))
                    guard !Task.isCancelled, isSending else { return }
                    sendingStatusText = "Drafting answer…"
                }
            } else if let errorMessage {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if failedPrompt != nil {
                        Button {
                            retryFailedPrompt()
                        } label: {
                            Text("Retry")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .background(groupedCardBackground, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isOfflineMode)
                        .opacity(store.isOfflineMode ? 0.45 : 1.0)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(groupedCardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Color.clear
                .frame(height: 1)
                .id("coReaderStatusAnchor")

            HStack {
                Spacer()
                Button("Clear conversation") {
                    isConfirmingClearConversation = true
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .padding(.top, 4)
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
                    .padding(.horizontal, 10)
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
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.isOfflineMode || isSending)
            .opacity(store.isOfflineMode ? 0.45 : 1.0)
            .accessibilityLabel("Retry answer")

            Spacer(minLength: 0)
        }
        .padding(.top, -4)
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
        sendToBackend(prompt: prompt, priorHistory: priorHistory, selectedBlock: activeSelectedBlock)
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
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            groupedCardBackground,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    // MARK: - Glowing Gradient-Bordered Input Pill ("Ask Co-Reader...")

    private var composerPill: some View {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSend = !store.isOfflineMode && !isSending && !trimmed.isEmpty

        return HStack(alignment: .bottom, spacing: 8) {
            TextField(
                store.isOfflineMode ? "Offline" : "Ask Co-Reader...",
                text: $promptText,
                axis: .vertical
            )
            .font(.body)
            .lineLimit(1...4)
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
                    lineWidth: 1.75
                )
        )
    }

    private func formattedAssistantText(_ markdown: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: markdown,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(markdown)
    }

    private func submit(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !store.isOfflineMode, !isSending else { return }
        promptText = ""
        errorMessage = nil
        failedPrompt = nil

        let submittedBlock = activeSelectedBlock
        let priorHistory = store.coReaderThreads[item.id] ?? []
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
        sendToBackend(prompt: prompt, priorHistory: priorHistory, selectedBlock: activeSelectedBlock)
    }

    private func cancelActiveSend(preserveFailedPrompt: Bool = false) {
        activeRequestID = nil
        activeSendTask?.cancel()
        activeSendTask = nil
        if isSending {
            isSending = false
            if preserveFailedPrompt, let lastUser = messages.last, lastUser.isUser {
                failedPrompt = lastUser.text
                errorMessage = "Generation stopped. Tap Retry to ask again."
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
        let responseLanguage = store.languagePreferences.preferredReadLanguage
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
