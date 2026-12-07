import ReaderPodCore
import SwiftUI

/// Matter / Figma `07 · Asking Co-Reader` & `08 · Co-Reader Answer`:
/// - Clean entity chips at top
/// - Stacked suggested-question list (tapping asks immediately)
/// - Crisp Q&A bubbles with clean "Passage N" jump pills
/// - Glowing gradient-bordered bottom input pill with circular monochrome ↑ send button
public struct CoReaderSheetView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore
    public let selectedBlock: ContentBlock?
    public let onJumpToLocator: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var promptText: String = ""

    private let suggestedQuestions: [String] = [
        "What is the author's core argument in this piece?",
        "Explain the key concepts and terminology here.",
        "What background context helps understand this topic?",
        "What assumptions or counterpoints stand out?"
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
            // Compact Sheet Header
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.subheadline.weight(.semibold))
                    Text("Co-Reader")
                        .font(.headline.weight(.semibold))
                }

                Spacer()

                if !messages.isEmpty {
                    Button("Clear") {
                        store.clearCoReaderThread(for: item.id)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 8)
                }

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color(.secondarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Co-Reader")
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 12)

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

            // Selected Passage Preview (clean, zero locatorID)
            if let selectedBlock {
                HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.yellow)
                        .frame(width: 3)
                    Text("“\(selectedBlock.plainText)”")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Entity Chips Strip
            if !entityChips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(entityChips, id: \.self) { entity in
                            Button {
                                submit("Tell me more about \(entity) in the context of this article.")
                            } label: {
                                Text(entity)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Color(.secondarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(store.isOfflineMode)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 6)
                }
            }

            // Main Content: Suggested Questions (Empty) or Q&A Conversation Feed
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if messages.isEmpty {
                        suggestedQuestionsList
                    } else {
                        ForEach(messages) { message in
                            messageBubble(message)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }

            // Glowing Gradient-Bordered Bottom Input Pill
            composerPill
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 14)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Stacked Suggested Questions (Figma `07 · Asking Co-Reader`)

    private var suggestedQuestionsList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(suggestedQuestions, id: \.self) { question in
                Button {
                    submit(question)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        Text(question)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)

                        Spacer(minLength: 4)

                        Image(systemName: "arrow.up.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(store.isOfflineMode)
            }
        }
    }

    // MARK: - Q&A Bubbles (Figma `08 · Co-Reader Answer`)

    private func messageBubble(_ message: CoReaderMessage) -> some View {
        VStack(alignment: message.isUser ? .trailing : .leading, spacing: 10) {
            Text(message.text)
                .font(.subheadline)
                .lineSpacing(3)
                .foregroundStyle(message.isUser ? Color(.systemBackground) : Color.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(
                    message.isUser
                        ? Color.primary
                        : Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )

            // Clean "Passage N" Jump Pills (zero raw locator hash)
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
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Color(.secondarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Jump to Passage \(citation.index)")
                        }
                    }
                }
            }

            // Subtle External Context Cards (if present)
            if !message.externalSources.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(message.externalSources) { source in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(source.disclaimer)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: message.isUser ? .trailing : .leading)
    }

    // MARK: - Glowing Gradient-Bordered Input Pill

    private var composerPill: some View {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSend = !store.isOfflineMode && !trimmed.isEmpty

        return HStack(spacing: 10) {
            TextField(
                store.isOfflineMode ? "Offline" : "Ask anything about this article…",
                text: $promptText,
                axis: .vertical
            )
            .font(.subheadline)
            .lineLimit(1...4)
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
                        .frame(width: 30, height: 30)
                    Image(systemName: "arrow.up")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(canSend ? Color(.systemBackground) : Color.secondary)
                }
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityLabel("Send question")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color(red: 0.48, green: 0.44, blue: 0.98),
                            Color(red: 0.78, green: 0.42, blue: 0.92),
                            Color(red: 0.36, green: 0.72, blue: 0.98)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.5
                )
        )
        .shadow(color: Color(red: 0.56, green: 0.44, blue: 0.96).opacity(0.22), radius: 10, y: 2)
    }

    private func submit(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !store.isOfflineMode else { return }
        store.sendCoReaderPrompt(
            clean,
            for: item,
            selectedBlock: selectedBlock,
            allowExternalContext: true
        )
        promptText = ""
    }
}
