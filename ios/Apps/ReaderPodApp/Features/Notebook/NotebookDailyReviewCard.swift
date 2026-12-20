import ReaderPodCore
import SwiftUI

extension ReaderPodCore.HighlightColor {
    var swiftUITintColor: Color {
        switch self {
        case .yellow: return .yellow
        case .blue: return .blue
        case .green: return .green
        case .pink: return .pink
        case .purple: return .purple
        }
    }
}

/// Calm editorial entry card at the top of the library Notebook surface inviting the reader
/// to revisit today's curated highlights ("Daily Review").
struct NotebookDailyReviewCard: View {
    let deck: [HighlightReviewCandidate]
    let onStartReview: () -> Void

    private var leadCandidate: HighlightReviewCandidate? {
        deck.first
    }

    var body: some View {
        if let lead = leadCandidate {
            Button(action: onStartReview) {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    // Header Eyebrow + Count Pill
                    HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                        HStack(spacing: 6) {
                            Image(systemName: "book.closed")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.accent)
                                .accessibilityHidden(true)

                            Text("Daily Review")
                                .font(DesignTokens.Typography.captionSemibold)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                        }

                        Spacer(minLength: DesignTokens.Spacing.sm)

                        HStack(spacing: 4) {
                            Text("Revisit \(deck.count) Highlights")
                                .font(DesignTokens.Typography.captionSemibold)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .lineLimit(1)

                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            DesignTokens.Colors.elevatedSurface,
                            in: Capsule()
                        )
                    }

                    // Featured Highlight Preview
                    HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(lead.highlightColor.swiftUITintColor)
                            .frame(width: 3)

                        Text(lead.quote)
                            .font(DesignTokens.Typography.editorialBody(size: 16))
                            .lineSpacing(3)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .multilineTextAlignment(.leading)
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    // Source Attribution Footer
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        SourceFaviconView(
                            domain: lead.domain,
                            fallbackTitle: lead.articleTitle,
                            size: 18,
                            cornerRadius: 4
                        )

                        Text(lead.articleTitle.isEmpty ? String(localized: "Untitled Article") : lead.articleTitle)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if !lead.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            HStack(spacing: 3) {
                                Image(systemName: "note.text")
                                    .font(.caption2)
                                Text("Note")
                                    .font(.caption2.weight(.medium))
                            }
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                        }
                    }
                }
                .padding(DesignTokens.Spacing.lg)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .readerPodGroupedSurface(cornerRadius: DesignTokens.Radius.lg)
                .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("notebook.dailyReview.card")
            .accessibilityHint("Opens your daily highlight review deck")
        }
    }
}
