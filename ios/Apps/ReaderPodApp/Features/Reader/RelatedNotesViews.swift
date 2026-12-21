import ReaderPodCore
import SwiftUI

// MARK: - In-Reader Floating Related Notes Pill (Control Chrome)

/// Compact floating Liquid Glass control chrome pill surfaced only when `NotebookRecallEngine`
/// finds >= 1 high-confidence cross-article highlight connection from the user's Notebook.
///
/// Liquid Glass compliance:
/// - Strictly floating control chrome (never a scrolling content card).
/// - Uses non-interactive `.readerPodGlassCapsule(prominent: false, interactive: false)` (Rule 70)
///   so sibling tap & dismiss buttons never lose touches on iOS 26/27.
/// - Automatically honors `@Environment(\.accessibilityReduceTransparency)` & `colorSchemeContrast`.
struct RelatedNotesPillView: View {
    let matchCount: Int
    let onOpen: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var openHapticTrigger: Int = 0

    var body: some View {
        HStack(spacing: 0) {
            Button {
                openHapticTrigger += 1
                onOpen()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "text.quote")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .accessibilityHidden(true)

                    Text("\(matchCount) from Notebook")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .padding(.leading, 14)
                .padding(.trailing, 10)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(matchCount) from Notebook")
            .accessibilityHint("Shows related highlights from your past reading")
            .accessibilityIdentifier("reader.relatedNotes.pill")

            Rectangle()
                .fill(DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: contrast))
                .frame(width: DesignTokens.Border.hairline, height: 18)
                .accessibilityHidden(true)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss related notes")
            .accessibilityIdentifier("reader.relatedNotes.dismiss")
        }
        .readerPodGlassCapsule(prominent: false, interactive: false)
        .sensoryFeedback(.selection, trigger: openHapticTrigger)
    }
}

// MARK: - Related Notes Connections Sheet ("From Your Notebook")

/// Presents 1–3 high-confidence past highlights connected to the currently opened article,
/// with direct jump-to-highlight navigation and one-tap Folio comparison.
struct RelatedNotesSheetView: View {
    let currentArticleTitle: String
    let matches: [NotebookRecallMatch]
    let canJumpToMatch: (NotebookRecallMatch) -> Bool
    let onJumpToMatch: (NotebookRecallMatch) -> Void
    let onCompareInFolio: (NotebookRecallMatch) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                    Text("Connected highlights from your earlier reading.")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)

                    ForEach(matches) { match in
                        RelatedNoteMatchCard(
                            match: match,
                            canJump: canJumpToMatch(match),
                            onJump: { onJumpToMatch(match) },
                            onCompareInFolio: { onCompareInFolio(match) }
                        )
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.top, DesignTokens.Spacing.md)
                .padding(.bottom, DesignTokens.Spacing.xxl)
            }
            .background(DesignTokens.Colors.canvas(for: colorScheme).ignoresSafeArea())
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
                    VStack(spacing: 1) {
                        Text("From Your Notebook")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.textPrimary)

                        if !currentArticleTitle.isEmpty {
                            Text(currentArticleTitle)
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("reader.relatedNotes.sheet")
    }
}

private struct RelatedNoteMatchCard: View {
    let match: NotebookRecallMatch
    let canJump: Bool
    let onJump: () -> Void
    let onCompareInFolio: () -> Void

    private var trimmedNote: String {
        match.highlight.note.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            // Past Source Article Attribution
            HStack(spacing: DesignTokens.Spacing.sm) {
                SourceFaviconView(
                    domain: match.highlight.sourceDomain,
                    fallbackTitle: match.highlight.articleTitle,
                    size: 24,
                    cornerRadius: 6
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        match.highlight.articleTitle.isEmpty
                            ? String(localized: "Untitled Article")
                            : match.highlight.articleTitle
                    )
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .lineLimit(2)

                    if !match.highlight.sourceDomain.isEmpty {
                        Text(match.highlight.sourceDomain)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)
            }

            // Recalled Highlight Quote
            HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(match.highlight.highlightColor.swiftUITintColor)
                    .frame(width: 3)

                Text(match.highlight.quote)
                    .font(DesignTokens.Typography.editorialBody(size: 16))
                    .lineSpacing(3)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // User's Past Margin Note (When Present)
            if !trimmedNote.isEmpty {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: "note.text")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.top, 2)
                        .accessibilityHidden(true)

                    Text(trimmedNote)
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(DesignTokens.Spacing.md)
                .background(
                    DesignTokens.Colors.elevatedSurface,
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                )
            }

            // Deterministic Connection Reason Chip (AX3 Dynamic Type safe — wraps cleanly without clipping)
            if let primaryConnection = match.primaryConnection {
                RelatedNoteConnectionChipView(connection: primaryConnection)
                    .accessibilityIdentifier("reader.relatedNotes.connection.\(match.id)")
            }

            // Two Crisp Actions (Adaptive Stack at Accessibility Text Sizes)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    openHighlightButton
                    compareButton
                }
                VStack(spacing: DesignTokens.Spacing.sm) {
                    openHighlightButton
                    compareButton
                }
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .readerPodGroupedSurface(cornerRadius: DesignTokens.Radius.lg)
        .accessibilityElement(children: .contain)
    }

    private var openHighlightButton: some View {
        Button(action: onJump) {
            Label("Open Highlight", systemImage: "arrow.turn.up.right")
                .font(DesignTokens.Typography.captionSemibold)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(DesignTokens.Colors.elevatedSurface, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canJump)
        .opacity(canJump ? 1.0 : 0.45)
        .accessibilityIdentifier("reader.relatedNotes.open.\(match.id)")
    }

    private var compareButton: some View {
        Button(action: onCompareInFolio) {
            Label("Compare in Folio", systemImage: "bubble.left.and.text.bubble.right")
                .font(DesignTokens.Typography.captionSemibold)
                .foregroundStyle(DesignTokens.Colors.systemBackground)
                .lineLimit(1)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(DesignTokens.Colors.textPrimary, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("reader.relatedNotes.compare.\(match.id)")
    }
}

// MARK: - Editorial Connection Reason Presentation

extension NotebookRecallConnection {
    var systemImageName: String {
        switch self {
        case .sameAuthor:
            return "person"
        case .sharedConcept:
            return "link"
        case .sharedTag:
            return "tag"
        case .relatedPassage:
            return "text.quote"
        }
    }

    var localizedChipLabel: String {
        switch self {
        case .sameAuthor(let author):
            return String(localized: "Same author · \(author)")
        case .sharedConcept(let concept):
            return String(localized: "Shared concept · \(concept)")
        case .sharedTag(let tag):
            return String(localized: "Shared topic · \(tag)")
        case .relatedPassage(let terms):
            let clean = terms
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if clean.isEmpty {
                return String(localized: "Related passage")
            }
            return String(localized: "Related passage · \(clean.prefix(3).joined(separator: " · "))")
        }
    }
}

private struct RelatedNoteConnectionChipView: View {
    let connection: NotebookRecallConnection

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xs) {
            Image(systemName: connection.systemImageName)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .accessibilityHidden(true)

            Text(connection.localizedChipLabel)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, 6)
        .background(
            DesignTokens.Colors.elevatedSurface,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
        )
        .accessibilityElement(children: .combine)
    }
}
