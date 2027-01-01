import MarkdownUI
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Folio Chat Sheet — calm Claude / ChatGPT / Vercel-style multi-turn AI reading assistant canvas.
///
/// Architectural guarantees (Nielsen H1–H10 + Apple iOS 26 HIG):
/// - Single `NavigationStack` sheet with native Close / Article Title / `...` Menu toolbar chrome
/// - Full-width bubble-less AI replies + right-aligned soft gray user pill + contextual follow-up pills
/// - Block-level Markdown renderer with native `.textSelection(.enabled)` long-press copy
/// - Quiet Stop button (stopping generation never surfaces an orange error banner)
/// - Consistent app UI locale chrome (never mixes Chinese body chrome with hardcoded English menus)
public struct FolioSheetView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore
    public let selectedBlock: ContentBlock?
    public let initialPrompt: String?
    public let onJumpToLocator: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .body) private var markdownBaseFontSize: CGFloat = 16
    private let articleLanguage: ArticleLanguageCode
    private let languagePreferences: LanguagePreferences
    @State private var activeSelectedBlock: ContentBlock?
    @State private var lastSubmittedBlock: ContentBlock?
    @State private var promptText: String = ""
    @State private var didDispatchInitialPrompt: Bool = false
    @State private var isConfirmingClearConversation: Bool = false
    @State private var isPresentingReadingMemory: Bool = false

    // Live Q&A State
    @State private var isSending: Bool = false
    @State private var streamingMessageID: String? = nil
    @State private var activeSendTask: Task<Void, Never>? = nil
    @State private var activeRequestID: UUID? = nil
    @State private var activeBackendThreadID: String? = nil
    @State private var failure: FolioError? = nil
    @State private var failureLease: LiveServicesManager.ProductReadLease?
    @State private var failureTier: SubscriptionTier?
    private var displayedFailure: FolioError? {
        guard let failure, failureLease == LiveServicesManager.productReadLease else { return nil }
        return failureTier == store.paidSubscriptionTier ? failure : .planChanged
    }
    private var errorMessage: String? { displayedFailure?.noticeText }

    // A concrete offline refusal already has its own notice near the question.
    // Keep the contextual banner only when it communicates a distinct state.
    static func showsOfflineContextBanner(isOffline: Bool, displayedFailure: FolioError?) -> Bool {
        isOffline && displayedFailure != .offline
    }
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
        let prefs = LanguagePreferences.shared
        let detectedLang = LanguagePreferences.detectArticleLanguage(title: item.title, blocks: item.blocks)
        self.articleLanguage = detectedLang
        self.languagePreferences = prefs
    }

    private var navigationHeaderTitle: String {
        let trimmed = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Folio" : trimmed
    }

    private var targetLanguage: SupportedLanguage {
        languagePreferences.resolvedSummaryLanguage(articleLanguage: articleLanguage)
    }

    private var messages: [FolioMessage] {
        store.folioMessages(for: item.id)
    }

    public var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if Self.showsOfflineContextBanner(isOffline: store.isOfflineMode, displayedFailure: displayedFailure) {
                            HStack(spacing: 8) {
                                Image(systemName: "wifi.slash")
                                    .foregroundStyle(.orange)
                                Text("Connect to the internet to ask Folio about this article.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if let activeSelectedBlock {
                            selectedPassageBanner(activeSelectedBlock)
                        }

                        if messages.isEmpty && !isSending && errorMessage == nil {
                            emptyChatPrompt
                        } else {
                            editorialAnswerFeed
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, 64)
                }
                .scrollDismissesKeyboard(.interactively)
                .background(Color(uiColor: .systemBackground))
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
                            proxy.scrollTo("folioStatusAnchor", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: errorMessage) { _, newError in
                    if newError != nil {
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("folioStatusAnchor", anchor: .bottom)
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
                        Menu {
                            Button {
                                languagePreferences.folioSummaryLanguageMode = .myLanguage
                            } label: {
                                responseLanguageMenuLabel(
                                    title: String(localized: "Reading Language (\(languagePreferences.preferredReadingLanguage.displayName))"),
                                    isSelected: languagePreferences.folioSummaryLanguageMode == .myLanguage
                                )
                            }

                            Button {
                                languagePreferences.folioSummaryLanguageMode = .matchArticle
                            } label: {
                                responseLanguageMenuLabel(
                                    title: String(localized: "Article Language (\(LanguagePreferences.displayName(for: articleLanguage)))"),
                                    isSelected: languagePreferences.folioSummaryLanguageMode == .matchArticle
                                )
                            }

                            Divider()

                            ForEach(SupportedLanguage.allCases) { lang in
                                Button {
                                    languagePreferences.folioSummaryLanguageMode = .pinned(lang)
                                } label: {
                                    responseLanguageMenuLabel(
                                        title: lang.displayName,
                                        isSelected: languagePreferences.folioSummaryLanguageMode == .pinned(lang)
                                    )
                                }
                            }
                        } label: {
                            Label("Answer Language", systemImage: "globe")
                        }

                        Button {
                            isPresentingReadingMemory = true
                        } label: {
                            Label("Folio Memory", systemImage: "brain.head.profile")
                        }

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
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composerPill
                    .padding(.horizontal, 16)
                    .padding(.top, 24)
                    .padding(.bottom, 8)
                    .background(
                        LinearGradient(
                            stops: [
                                .init(color: Color(uiColor: .systemBackground).opacity(0), location: 0.0),
                                .init(color: Color(uiColor: .systemBackground), location: 0.34),
                                .init(color: Color(uiColor: .systemBackground), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .ignoresSafeArea(edges: .bottom)
                    )
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: .systemBackground))
        .task(id: initialPrompt) {
            if let initialPrompt,
               !initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !didDispatchInitialPrompt {
                didDispatchInitialPrompt = true
                if store.isOfflineMode {
                    setFailure(.offline)
                    failedPrompt = initialPrompt
                } else {
                    submit(initialPrompt)
                }
            }
        }
        .onChange(of: store.isOfflineMode) { wasOffline, isOffline in
            if wasOffline, !isOffline, displayedFailure == .offline { setFailure(.connectivityRestored) }
        }
        .onDisappear {
            cancelActiveSend()
        }
        .alert(
            "Clear conversation?",
            isPresented: $isConfirmingClearConversation
        ) {
            Button("Clear Conversation", role: .destructive) {
                cancelActiveSend()
                store.clearFolioThread(for: item.id)
                activeBackendThreadID = nil
                failure = nil
                failedPrompt = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears all Folio questions and answers for this article.")
        }
        .sheet(isPresented: $isPresentingReadingMemory) {
            NavigationStack {
                FolioMemorySettingsView(store: store, showsCloseButton: true)
            }
        }
    }

    // MARK: - Calm Empty Chat State

    private var emptyChatPrompt: some View {
        VStack(spacing: 10) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text("Ask Folio")
                .font(.headline)
                .foregroundStyle(.primary)

            Text("Ask Folio about this article, its arguments, or related context.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 36)
        .padding(.bottom, 24)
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
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func responseLanguageMenuLabel(title: String, isSelected: Bool) -> some View {
        if isSelected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    // MARK: - Claude / ChatGPT-Style Bubble-Less Editorial Conversation Feed

    private var editorialAnswerFeed: some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(messages) { message in
                Group {
                    if message.isUser {
                        HStack(alignment: .top, spacing: 0) {
                            Spacer(minLength: 48)
                            VStack(alignment: .leading, spacing: 6) {
                                if let quote = message.selectedQuote, !quote.isEmpty {
                                    Text("“\(quote)”")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Text(message.text)
                                    .font(.body)
                                    .foregroundStyle(Color(uiColor: .label))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            .padding(.horizontal, 15)
                            .padding(.vertical, 10)
                            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            formattedMarkdownBlocks(message.text, fontSize: markdownBaseFontSize, lineSpacingEm: 0.45)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if !message.citations.isEmpty {
                                citationJumpChips(message.citations)
                            }

                            if !message.externalSources.isEmpty {
                                externalSourcesSection(for: message.externalSources)
                            }

                            if !isSending,
                               message.id == messages.last?.id,
                               !message.suggestedFollowUps.isEmpty {
                                followUpSuggestionPills(Array(message.suggestedFollowUps.prefix(3)))
                                    .transition(.opacity)
                            }
                        }
                    }
                }
                .id(message.id)
            }

            if isSending && streamingMessageID == nil {
                HStack(alignment: .center, spacing: 0) {
                    FolioThinkingDots()
                        .padding(.vertical, 6)
                    Spacer(minLength: 0)
                }
            } else if !isSending, let errorMessage {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if failedPrompt != nil, let failure = displayedFailure {
                        ReaderAIRecoveryButton(
                            failure: failure, isOffline: store.isOfflineMode,
                            color: Color(uiColor: .systemBlue), identifier: "folio-question"
                        ) { action in
                            switch action {
                            case .retry: retryFailedPrompt()
                            case .viewPlans(let tier):
                                dismiss()
                                store.openSubscriptionPaywall(preferredTier: tier)
                            case .signIn:
                                dismiss()
                                NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                            }
                        }
                    }
                }
                .padding(12)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Color.clear
                .frame(height: 1)
                .id("folioStatusAnchor")
        }
    }

    private func citationJumpChips(_ citations: [FolioCitation]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                ForEach(citations) { citation in
                    let snippet = citation.quotedSnippet
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacing(/\s+/, with: " ")
                    let chipTitle: String = {
                        if snippet.isEmpty {
                            return String(localized: "\(citation.index) · Jump to passage")
                        }
                        let preview = snippet.count > 44 ? "\(snippet.prefix(44))…" : snippet
                        return String(localized: "\(citation.index) · “\(preview)”")
                    }()

                    Button {
                        dismiss()
                        onJumpToLocator(citation.locatorID)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "text.quote")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(chipTitle)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "arrow.up.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .frame(minHeight: 44)
                        .frame(maxWidth: 280, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        snippet.isEmpty
                            ? String(localized: "Jump to cited passage \(citation.index)")
                            : String(localized: "Jump to cited passage \(citation.index): \(snippet)")
                    )
                    .accessibilityHint("Closes Folio and jumps to this paragraph in the article")
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func followUpSuggestionPills(_ suggestions: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(suggestions.enumerated()), id: \.offset) { _, suggestion in
                Button {
                    submit(suggestion)
                } label: {
                    HStack(spacing: 8) {
                        Text(suggestion)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.up.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background(
                        Color(uiColor: .secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(store.isOfflineMode || isSending)
                .opacity((store.isOfflineMode || isSending) ? 0.45 : 1.0)
            }
        }
    }

    private struct VerifiedExternalSource: Identifiable, Sendable {
        let id: String
        let title: String
        let url: URL
        let disclaimer: String
    }

    @ViewBuilder
    private func externalSourcesSection(for sources: [FolioExternalSource]) -> some View {
        let webSources = verifiedExternalSources(from: sources)
        if !webSources.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Web Sources")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(webSources) { source in
                    Link(destination: source.url) {
                        externalSourceRow(source)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// Fail-closed gate for Web Sources chrome (`ADR-0107 §7`):
    /// Migrated `/compat` Folio Q&A currently emits zero web-search `source-url` parts (`grounding_used: false`).
    /// Render the Web Sources section strictly when verified `http`/`https` retrieval sources are present,
    /// suppressing empty headers and non-navigable rows.
    private func verifiedExternalSources(from sources: [FolioExternalSource]) -> [VerifiedExternalSource] {
        let defaultEnglishDisclaimer = "External background — not stated in the article."
        var seenURLs: Set<String> = []
        return sources.compactMap { source in
            let rawURL = source.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawURL.isEmpty,
                  let parsedURL = URL(string: rawURL),
                  let scheme = parsedURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = parsedURL.host,
                  !host.isEmpty else {
                return nil
            }
            let dedupeKey = parsedURL.absoluteString.lowercased()
            guard seenURLs.insert(dedupeKey).inserted else {
                return nil
            }
            let trimmedTitle = source.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = trimmedTitle.isEmpty ? host : trimmedTitle
            let rawDisclaimer = source.disclaimer.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedDisclaimer: String
            if rawDisclaimer.isEmpty || rawDisclaimer == defaultEnglishDisclaimer {
                resolvedDisclaimer = String(localized: "External background — not stated in the article.")
            } else {
                resolvedDisclaimer = rawDisclaimer
            }
            return VerifiedExternalSource(
                id: source.id,
                title: resolvedTitle,
                url: parsedURL,
                disclaimer: resolvedDisclaimer
            )
        }
    }

    private func externalSourceRow(_ source: VerifiedExternalSource) -> some View {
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
            Image(systemName: "arrow.up.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - MarkdownUI Renderer (CommonMark + GFM + CJK Flanking Fix)

    @ViewBuilder
    private func formattedMarkdownBlocks(
        _ markdown: String,
        fontSize: CGFloat = 16,
        lineSpacingEm: Double = 0.45
    ) -> some View {
        let normalized = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(markdown)
        Markdown(normalized)
            .markdownTheme(askMarkdownTheme(fontSize: fontSize, lineSpacingEm: lineSpacingEm))
    }

    private func askMarkdownTheme(fontSize: CGFloat, lineSpacingEm: Double) -> MarkdownUI.Theme {
        MarkdownUI.Theme()
            .text {
                ForegroundColor(Color(uiColor: .label))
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
                    .markdownMargin(top: 18, bottom: 6)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(fontSize + 2)
                    }
            }
            .heading2 { configuration in
                configuration.label
                    .markdownMargin(top: 18, bottom: 6)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(fontSize + 1)
                    }
            }
            .heading3 { configuration in
                configuration.label
                    .markdownMargin(top: 16, bottom: 6)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(fontSize + 0.5)
                    }
            }
            .paragraph { configuration in
                configuration.label
                    .fixedSize(horizontal: false, vertical: true)
                    .relativeLineSpacing(.em(lineSpacingEm))
                    .markdownMargin(top: .zero, bottom: .em(0.95))
            }
            .list { configuration in
                configuration.label
                    .markdownMargin(top: 14, bottom: 14)
            }
            .listItem { configuration in
                configuration.label
                    .relativeLineSpacing(.em(lineSpacingEm))
                    .markdownMargin(top: 8, bottom: 0)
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
                .markdownMargin(top: 6, bottom: 12)
            }
            .codeBlock { configuration in
                ScrollView(.horizontal, showsIndicators: false) {
                    configuration.label
                        .relativeLineSpacing(.em(0.24))
                        .markdownTextStyle {
                            FontFamilyVariant(.monospaced)
                            FontSize(.em(0.85))
                        }
                        .padding(12)
                }
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .markdownMargin(top: 6, bottom: 12)
            }
    }

    // MARK: - Unified Bottom Input Pill ("Ask...")

    private var composerPill: some View {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSend = !store.isOfflineMode && !isSending && !trimmed.isEmpty

        return HStack(alignment: .bottom, spacing: 8) {
            TextField(
                store.isOfflineMode
                    ? String(localized: "Available when online")
                    : String(localized: "Ask Folio..."),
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
                    cancelActiveSend()
                } else {
                    submit(promptText)
                }
            } label: {
                ZStack {
                    Circle()
                        .fill((isSending || canSend) ? Color.primary : Color(uiColor: .tertiarySystemFill))
                        .frame(width: 32, height: 32)
                    Image(systemName: isSending ? "stop.fill" : "arrow.up")
                        .font(.caption.weight(.bold))
                        .foregroundStyle((isSending || canSend) ? Color(uiColor: .systemBackground) : Color.secondary)
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isSending && !canSend)
            .accessibilityLabel(
                isSending
                    ? String(localized: "Stop generating answer")
                    : String(localized: "Send question")
            )
        }
        .padding(.leading, 18)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        // Multi-control container (TextField + Send Button): keep glass non-interactive so it never steals touches (Rule 70).
        .readerPodGlassRoundedRect(cornerRadius: 26, interactive: false)
    }

    // MARK: - Live Q&A Submission & Retry

    private func setFailure(_ error: FolioError) {
        failure = error
        failureLease = LiveServicesManager.productReadLease
        failureTier = store.paidSubscriptionTier
    }

    private func submit(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !store.isOfflineMode, !isSending else { return }
        if let failure = displayedFailure, failure.requiresExplicitRecovery,
           failure.recoveryAction(at: Date(), isOffline: false) != .retry { return }
        promptText = ""
        failure = nil
        failedPrompt = nil

        let submittedBlock = activeSelectedBlock
        lastSubmittedBlock = submittedBlock
        var priorHistory = store.folioMessages(for: item.id)
        if priorHistory.last?.isUser == true {
            priorHistory.removeLast()
        }
        var history = priorHistory
        history.append(
            FolioMessage(
                isUser: true,
                text: clean,
                selectedQuote: submittedBlock.map { String($0.plainText.prefix(120)) }
            )
        )
        store.setFolioMessages(history, for: item.id)
        activeSelectedBlock = nil
        sendToBackend(prompt: clean, priorHistory: priorHistory, selectedBlock: submittedBlock)
    }

    private func retryFailedPrompt() {
        guard let prompt = failedPrompt, !store.isOfflineMode, !isSending,
              displayedFailure?.recoveryAction(at: Date(), isOffline: false) == .retry else { return }
        failure = nil
        failedPrompt = nil
        let existing = store.folioMessages(for: item.id)
        let priorHistory = existing.last?.isUser == true ? Array(existing.dropLast()) : existing
        sendToBackend(prompt: prompt, priorHistory: priorHistory, selectedBlock: lastSubmittedBlock ?? activeSelectedBlock)
    }

    /// Quietly stops active generation without surfacing any orange error banner.
    /// Keeps any already-streamed partial text; removes an empty streaming bubble cleanly if 0 chars arrived.
    private func cancelActiveSend() {
        activeRequestID = nil
        activeSendTask?.cancel()
        activeSendTask = nil
        if let streamID = streamingMessageID {
            var updated = store.folioMessages(for: item.id)
            if let idx = updated.lastIndex(where: { $0.id == streamID }),
               updated[idx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated.remove(at: idx)
                store.setFolioMessages(updated, for: item.id)
            }
        }
        streamingMessageID = nil
        isSending = false
        failure = nil
        failedPrompt = nil
    }

    private func sendToBackend(
        prompt: String,
        priorHistory: [FolioMessage],
        selectedBlock: ContentBlock?
    ) {
        activeSendTask?.cancel()
        let requestID = UUID()
        activeRequestID = requestID
        streamingMessageID = nil
        isSending = true
        let targetItem = item
        let targetBlock = selectedBlock
        let responseLanguage = targetLanguage
        let existingThreadID = activeBackendThreadID
        let requestLease = LiveServicesManager.productReadLease
        let requestTier = store.paidSubscriptionTier

        activeSendTask = Task { @MainActor in
            let result = await FolioLiveClient.sendPrompt(
                prompt: prompt,
                item: targetItem,
                selectedBlock: targetBlock,
                allowExternalContext: true,
                responseLanguage: responseLanguage,
                existingThreadID: existingThreadID,
                history: priorHistory,
                onDelta: { partial in
                    guard activeRequestID == requestID, !Task.isCancelled else { return }
                    guard !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    var updated = store.folioMessages(for: targetItem.id)
                    if let streamID = streamingMessageID,
                       let idx = updated.lastIndex(where: { $0.id == streamID }) {
                        let existingCreatedAt = updated[idx].createdAt
                        updated[idx] = FolioMessage(
                            id: streamID,
                            isUser: false,
                            text: partial,
                            evidenceKind: .inArticle,
                            createdAt: existingCreatedAt
                        )
                    } else {
                        let newID = UUID().uuidString.lowercased()
                        streamingMessageID = newID
                        updated.append(
                            FolioMessage(
                                id: newID,
                                isUser: false,
                                text: partial,
                                evidenceKind: .inArticle
                            )
                        )
                    }
                    store.setFolioMessages(updated, for: targetItem.id)
                }
            )

            guard activeRequestID == requestID else { return }

            guard !Task.isCancelled else {
                activeRequestID = nil
                streamingMessageID = nil
                isSending = false
                activeSendTask = nil
                return
            }

            switch result {
            case .success(let liveResult):
                activeBackendThreadID = liveResult.threadID
                var updated = store.folioMessages(for: targetItem.id)
                if let streamID = streamingMessageID,
                   let idx = updated.lastIndex(where: { $0.id == streamID }) {
                    let existingCreatedAt = updated[idx].createdAt
                    updated[idx] = FolioMessage(
                        id: streamID,
                        isUser: false,
                        text: liveResult.message.text,
                        selectedQuote: liveResult.message.selectedQuote,
                        evidenceKind: liveResult.message.evidenceKind,
                        citations: liveResult.message.citations,
                        externalSources: liveResult.message.externalSources,
                        suggestedFollowUps: liveResult.message.suggestedFollowUps,
                        strippedCitationCount: liveResult.message.strippedCitationCount,
                        isOnDeviceFallback: liveResult.message.isOnDeviceFallback,
                        createdAt: existingCreatedAt
                    )
                } else {
                    updated.append(liveResult.message)
                }
                store.setFolioMessages(updated, for: targetItem.id)
            case .failure(let error):
                if let streamID = streamingMessageID {
                    var updated = store.folioMessages(for: targetItem.id)
                    if let idx = updated.lastIndex(where: { $0.id == streamID }),
                       updated[idx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        updated.remove(at: idx)
                        store.setFolioMessages(updated, for: targetItem.id)
                    }
                }
                if error != .cancelled, LiveServicesManager.productReadLease == requestLease,
                   store.paidSubscriptionTier == requestTier, targetLanguage == responseLanguage {
                    setFailure(error)
                    failedPrompt = prompt
                }
            }
            activeRequestID = nil
            streamingMessageID = nil
            isSending = false
            activeSendTask = nil
        }
    }
}

/// Uses the same action labels as the article translation notice. A deadline only
/// updates the local affordance; it never sends or schedules another network request.
struct ReaderAIRecoveryButton: View {
    let failure: FolioError
    let isOffline: Bool
    let color: Color
    let identifier: String
    let onAction: (ReaderTranslationFailureNotice.Action) -> Void

    var body: some View {
        let now = Date()
        let deadlines = [now] + [failure.retryAt].compactMap { $0 }.filter { $0 > now }
        TimelineView(.explicit(deadlines)) { context in
            if let action = failure.recoveryAction(at: max(context.date, Date()), isOffline: isOffline) {
                Button {
                    guard failure.recoveryAction(at: Date(), isOffline: isOffline) == action else { return }
                    onAction(action)
                } label: {
                    Text(action.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(color)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(identifier + "-" + suffix(action))
            }
        }
    }

    private func suffix(_ action: ReaderTranslationFailureNotice.Action) -> String {
        switch action {
        case .retry: "retry"
        case .viewPlans: "view-plans"
        case .signIn: "sign-in"
        }
    }
}

/// Subtle 3-dot pulsing indicator while waiting for a reply.
private struct FolioThinkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAnimating: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { idx in
                let pulseAnimation: Animation? = reduceMotion
                    ? nil
                    : .easeInOut(duration: 0.55).repeatForever(autoreverses: true).delay(Double(idx) * 0.16)
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 6.5, height: 6.5)
                    .scaleEffect(reduceMotion ? 1.0 : (isAnimating ? 1.0 : 0.65))
                    .opacity(reduceMotion ? 0.65 : (isAnimating ? 0.85 : 0.3))
                    .animation(pulseAnimation, value: isAnimating)
            }
        }
        .onAppear {
            if !reduceMotion {
                isAnimating = true
            }
        }
        .accessibilityLabel("Thinking")
    }
}
