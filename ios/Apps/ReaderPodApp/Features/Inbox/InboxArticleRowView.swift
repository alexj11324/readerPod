import ReaderPodCore
import SwiftUI

// MARK: - Inbox Row View (with relative age e.g. "18h ago", "3d ago")

struct InboxArticleRowView: View {
    let item: LibraryItemViewModel
    let previewStyle: ListPreviewStyle

    private var isInProgress: Bool {
        item.progressRatio > 0.05 && item.progressRatio < 0.95
    }

    private var publisherDisplay: String {
        item.effectiveBylineDisplay
    }

    private var readingTimeLabel: String {
        let minutes = max(1, item.estimatedMinutes)
        if isInProgress {
            let remaining = max(1, Int(ceil(Double(minutes) * (1.0 - item.progressRatio))))
            return String(localized: "\(remaining) min left")
        }
        return String(localized: "\(minutes) min")
    }

    var body: some View {
        let imageDescriptor = ArticleEditorialMetadata.rowImageDescriptor(for: item)
        let excerpt = ArticleEditorialMetadata.displayExcerpt(for: item)
        HStack(alignment: .top, spacing: 12) {
            EntityLeadingArtworkView(
                descriptor: imageDescriptor,
                artworkRefererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL),
                size: 40,
                cornerRadius: 8
            )
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    if item.accessState == .paywallPreview {
                        Spacer(minLength: 4)
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("Subscription article")
                    }
                }

                if previewStyle == .summary && !excerpt.isEmpty {
                    Text(excerpt)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                HStack(spacing: 5) {
                    if item.progressRatio >= 0.95 {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.green)
                            .accessibilityLabel("Read")
                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                    } else if isInProgress {
                        ZStack {
                            Circle()
                                .stroke(Color.secondary.opacity(0.28), lineWidth: 1.75)
                            Circle()
                                .trim(from: 0, to: item.progressRatio)
                                .stroke(Color.primary, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 12, height: 12)
                        .accessibilityLabel("\(Int(item.progressRatio * 100))% read")
                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                    }

                    if item.sourceType == .youtube {
                        Image("BrandYouTube")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 16, height: 16)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }

                    if !publisherDisplay.isEmpty {
                        Text(publisherDisplay)
                            .lineLimit(1)
                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                    }
                    Text(EditorialDateFormatter.inboxBucketLabel(for: item.publishedAt ?? item.savedAt))
                        .lineLimit(1)
                        .layoutPriority(1)
                        .fixedSize()
                    if item.shouldDisplayReadingTime {
                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                        Text(readingTimeLabel)
                            .lineLimit(1)
                            .layoutPriority(1)
                            .fixedSize()
                    }
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 1)

                if !item.tags.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(item.tags.prefix(3), id: \.self) { tag in
                            ColoredTagPill(tag: tag)
                        }

                        if item.tags.count > 3 {
                            TagOverflowBadge(count: item.tags.count - 3)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Tag Overflow Badge

struct TagOverflowBadge: View {
    let count: Int

    var body: some View {
        Text(verbatim: "+\(count)")
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityLabel("\(count) more tags")
    }
}
