import ReaderPodCore
import SwiftUI

struct AuthorEssayRowView: View {
    let row: AuthorEssayRowModel
    let isSaved: Bool
    let onOpen: () -> Void
    let onToggleSaved: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text(row.metadataLine)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(row.essay.title)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !row.essay.summary.isEmpty {
                        Text(row.essay.summary)
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .lineSpacing(2)
                            .lineLimit(2)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onToggleSaved) {
                Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(isSaved ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                isSaved
                    ? String(localized: "Remove \(row.essay.title) from Queue")
                    : String(localized: "Save \(row.essay.title) to Queue")
            )
        }
        .padding(.vertical, DesignTokens.Spacing.md)
        .contextMenu {
            Button(action: onToggleSaved) {
                Label(isSaved ? "Remove from Queue" : "Save to Queue", systemImage: isSaved ? "bookmark.slash" : "bookmark")
            }
        }
    }
}
