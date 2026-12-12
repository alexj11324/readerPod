import ReaderPodCore
import SwiftUI

struct AuthorEssayRowView: View {
    @Environment(\.colorScheme) private var colorScheme

    let row: AuthorEssayRowModel
    let isSaved: Bool
    let onOpen: () -> Void
    let onToggleSaved: () -> Void

    private var hairlineCapsuleOverlay: some View {
        Capsule().strokeBorder(
            DesignTokens.Colors.hairlineBorder(for: colorScheme),
            lineWidth: DesignTokens.Border.hairline
        )
    }

    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Button(action: onOpen) {
                HStack(alignment: .top, spacing: 14) {
                    SourceFaviconView(
                        domain: row.rowDomain,
                        fallbackTitle: row.rowSource,
                        artworkURL: row.artworkURL,
                        size: 44,
                        cornerRadius: 10,
                        preferSiteIconOnly: true
                    )

                    VStack(alignment: .leading, spacing: 5) {
                        Text(row.essay.title)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if !row.essay.summary.isEmpty {
                            Text(row.essay.summary)
                                .font(.system(.subheadline, design: .serif))
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }

                        HStack(spacing: DesignTokens.Spacing.xs) {
                            if !row.rowDomain.isEmpty {
                                SourceFaviconView(
                                    domain: row.rowDomain,
                                    fallbackTitle: row.rowSource,
                                    artworkURL: nil,
                                    size: 14,
                                    cornerRadius: 3,
                                    preferSiteIconOnly: true
                                )
                            }

                            if row.essay.isPodcast {
                                HStack(spacing: 3) {
                                    Image(systemName: "headphones").font(.caption2.weight(.semibold))
                                    Text("Podcast").font(DesignTokens.Typography.captionSemibold)
                                }
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(DesignTokens.Colors.groupedSurface, in: Capsule())
                                .overlay(hairlineCapsuleOverlay)
                                .fixedSize()
                            }

                            Text(row.metadataLine)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(1)
                        }
                        .padding(.top, 2)
                    }

                    Spacer(minLength: 0)
                }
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
            .accessibilityLabel(isSaved ? "Remove \(row.essay.title) from Queue" : "Save \(row.essay.title) to Queue")
        }
        .contextMenu {
            Button(action: onToggleSaved) {
                Label(isSaved ? "Remove from Queue" : "Save to Queue", systemImage: isSaved ? "bookmark.slash" : "bookmark")
            }
        }
    }
}
