import ReaderPodCore
import SwiftUI

/// Grounded AI Co-Reader sheet bound to the current article or selected `ContentBlock`.
/// Features suggested prompts, verifiable inline `[Citation]` pills bound to `locatorID`
/// (tapping jumps directly to the paragraph in Reader), explicit In-Article Evidence vs.
/// External Context distinction, and graceful offline degradation.
public struct CoReaderSheetView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore
    public let selectedBlock: ContentBlock?
    public let onJumpToLocator: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var promptText: String = ""
    @State private var allowExternalContext: Bool = true

    private let suggestedPrompts: [(title: String, prompt: String)] = [
        ("Explain Key Term", "Explain the key terminology in this passage."),
        ("Core Argument", "What is the author's main argument in this section?"),
        ("Background Context", "Provide brief background context for this topic."),
        ("Check Assumptions", "What assumptions does the author make here?")
    ]

    public init(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        selectedBlock: ContentBlock? = nil,
        onJumpToLocator: @escaping (String) -> Void
    ) {
        self.item = item
        self.store = store
        self.selectedBlock = selectedBlock
        self.onJumpToLocator = onJumpToLocator
    }

    private var messages: [CoReaderMessage] {
        store.coReaderMessages(for: item.id)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Offline Banner
                if store.isOfflineMode {
                    HStack(spacing: 10) {
                        Image(systemName: "wifi.slash")
                            .foregroundStyle(.orange)
                        Text("Co-Reader requires an internet connection for new questions. Previously cached messages remain readable.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.10))
                }

                // Selected Passage Context Banner
                if let selectedBlock {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Label("Selected Passage", systemImage: "text.quote")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                            Spacer()
                            Text(selectedBlock.locatorID)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Text(selectedBlock.plainText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground))
                }

                // Evidence Mode Bar
                HStack {
                    Toggle(isOn: $allowExternalContext) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Allow External Context")
                                .font(.caption.weight(.semibold))
                            Text(allowExternalContext ? "Separates In-Article Evidence from External Context" : "Article-Only Mode — declines outside claims")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color(.systemGroupedBackground))

                Divider()

                // Conversation Feed
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if messages.isEmpty {
                            emptyStateView
                        } else {
                            ForEach(messages) { message in
                                messageBubble(message)
                            }
                        }
                    }
                    .padding(16)
                }

                Divider()

                // Suggested Prompts Strip
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(suggestedPrompts, id: \.title) { suggestion in
                            Button {
                                submit(suggestion.prompt)
                            } label: {
                                Text(suggestion.title)
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color(.secondarySystemBackground), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(store.isOfflineMode)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }

                // Composer
                HStack(spacing: 10) {
                    TextField(
                        store.isOfflineMode ? "Offline — new questions disabled" : "Ask Co-Reader about this article…",
                        text: $promptText,
                        axis: .vertical
                    )
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .disabled(store.isOfflineMode)

                    Button {
                        submit(promptText)
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title2)
                    }
                    .disabled(store.isOfflineMode || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Send question")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(.systemBackground))
            }
            .navigationTitle("AI Co-Reader")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !messages.isEmpty {
                        Button("Clear") {
                            store.clearCoReaderThread(for: item.id)
                        }
                        .font(.subheadline)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Grounded in Canonical Locators", systemImage: "checkmark.shield")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            Text("Every in-article answer is verified against this article's canonical paragraphs (`locator_id`). Tap any citation pill to jump back to the exact source passage.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func messageBubble(_ message: CoReaderMessage) -> some View {
        VStack(alignment: message.isUser ? .trailing : .leading, spacing: 8) {
            if !message.isUser {
                // Explicit In-Article Evidence vs. External Context Badge
                HStack(spacing: 6) {
                    Label(message.evidenceKind.badgeLabel, systemImage: message.evidenceKind.iconName)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            message.evidenceKind == .inArticle
                                ? Color.green.opacity(0.14)
                                : Color.orange.opacity(0.16),
                            in: Capsule()
                        )
                        .foregroundStyle(message.evidenceKind == .inArticle ? .green : .orange)

                    if message.strippedCitationCount > 0 {
                        Text("\(message.strippedCitationCount) unverified citation stripped")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Text(message.text)
                .font(.subheadline)
                .foregroundStyle(message.isUser ? Color.white : .primary)
                .padding(12)
                .background(
                    message.isUser
                        ? Color.accentColor
                        : Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )

            // Verifiable Inline Citation Pills bound to locatorID
            if !message.citations.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Verified In-Article Citations")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ForEach(message.citations) { citation in
                        Button {
                            dismiss()
                            onJumpToLocator(citation.locatorID)
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Text("[\(citation.index)]")
                                    .font(.caption.monospaced().weight(.bold))
                                    .foregroundStyle(Color.accentColor)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("“\(citation.quotedSnippet)”")
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text(citation.locatorID)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Image(systemName: "arrow.turn.up.right")
                                    .font(.caption)
                                    .foregroundStyle(Color.accentColor)
                            }
                            .padding(10)
                            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Jump to citation \(citation.index) in article")
                    }
                }
            }

            // Clearly Separated External Context Cards
            if !message.externalSources.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("External Context (Outside Article)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)

                    ForEach(message.externalSources) { source in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(source.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(source.disclaimer)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: message.isUser ? .trailing : .leading)
    }

    private func submit(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !store.isOfflineMode else { return }
        store.sendCoReaderPrompt(
            clean,
            for: item,
            selectedBlock: selectedBlock,
            allowExternalContext: allowExternalContext
        )
        promptText = ""
    }
}
