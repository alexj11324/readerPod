import ReaderPodCore
import SwiftUI

// MARK: - Search Result Row with Yellow-Highlighted Serif Excerpt (Figma 33:2929)

struct SearchResultRowView: View {
    let player: AudioPlayerController
    let item: LibraryItemViewModel
    let query: String
    let verifiedSnippet: String?
    let confirmedLink: Bool

    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.colorScheme) private var colorScheme

    private var queryTokens: [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
    }

    private var excerptSource: String {
        if let verifiedSnippet, !verifiedSnippet.isEmpty {
            return snippetAroundMatch(in: verifiedSnippet, query: query)
        }
        if item.note.localizedCaseInsensitiveContains(query) {
            return snippetAroundMatch(in: item.note, query: query)
        }
        let nonBoilerplateBlocks = item.blocks.filter {
            !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        }
        if let block = nonBoilerplateBlocks.first(where: { $0.plainText.range(of: query, options: .caseInsensitive) != nil }) {
            return snippetAroundMatch(in: block.plainText, query: query)
        }
        if let segment = item.transcriptSegments.first(where: { $0.text.range(of: query, options: .caseInsensitive) != nil }) {
            return snippetAroundMatch(in: segment.text, query: query)
        }
        for token in queryTokens {
            if let block = nonBoilerplateBlocks.first(where: { $0.plainText.range(of: token, options: .caseInsensitive) != nil }) {
                return snippetAroundMatch(in: block.plainText, query: token)
            }
            if let segment = item.transcriptSegments.first(where: { $0.text.range(of: token, options: .caseInsensitive) != nil }) {
                return snippetAroundMatch(in: segment.text, query: token)
            }
        }
        return ArticleEditorialMetadata.displayExcerpt(for: item)
    }

    var body: some View {
        let sourceLabel = item.effectiveBylineDisplay
        let safeMinutes = max(1, item.estimatedMinutes)
        let isCompleted = item.isCompleted
        let isInProgress = item.readingStatus == .inProgress
        let readingTimeLabel = isInProgress
            ? "\(max(1, Int(ceil(Double(safeMinutes) * (1.0 - item.visibleReadingRatio))))) min left"
            : "\(safeMinutes) min"

        let accessibility = dynamicType.isAccessibilitySize
        let rowLayout = accessibility
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        let metadata = accessibility
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 5))
        let excerpt = excerptSource
        rowLayout {
            EntityLeadingArtworkView(
                descriptor: ArticleEditorialMetadata.rowImageDescriptor(for: item),
                size: 40,
                cornerRadius: 10
            )

            VStack(alignment: .leading, spacing: 5) {
                Text(highlightedText(item.title, matching: query))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(accessibility ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)

                if !excerpt.isEmpty {
                    Text(highlightedText(excerpt, matching: query))
                        .font(.system(.subheadline, design: .serif))
                        .foregroundStyle(.secondary)
                        .lineLimit(accessibility ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                metadata {
                    if accessibility {
                        Text(item.mediaStateLabel(player, confirmedLink: confirmedLink) ?? item.readingProgressLabel)
                    } else if isCompleted {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.green)
                            .accessibilityLabel("Read")
                        Text("·").accessibilityHidden(true)
                    } else if isInProgress {
                        CompactReadingProgressRing(progress: item.visibleReadingRatio)
                        Text("·").accessibilityHidden(true)
                    }
                    if !sourceLabel.isEmpty {
                        Text(highlightedText(sourceLabel, matching: query))
                            .lineLimit(accessibility ? nil : 1)
                            .fixedSize(horizontal: false, vertical: true)
                        if !accessibility { Text("·").accessibilityHidden(true) }
                    }
                    Text(EditorialDateFormatter.calendarDateLabel(for: item.savedAt))
                        .fixedSize(horizontal: !accessibility, vertical: true)
                        .layoutPriority(1)
                    if !accessibility, let media = item.mediaStateLabel(player, confirmedLink: confirmedLink) {
                        Text(media).fixedSize(horizontal: false, vertical: true)
                    }
                    if item.shouldDisplayReadingTime {
                        if !accessibility { Text("·").accessibilityHidden(true) }
                        Text(readingTimeLabel)
                            .fixedSize(horizontal: !accessibility, vertical: true)
                            .layoutPriority(1)
                    }
                    if !accessibility { Text("·").accessibilityHidden(true) }
                    Text(locationLabel(for: item.state))
                        .lineLimit(accessibility ? nil : 1)
                        .layoutPriority(1)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)

                if item.isFavorite || !item.tags.isEmpty {
                    metadata {
                        if item.isFavorite {
                            Image(systemName: "star.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color(red: 0.78, green: 0.56, blue: 0.04))
                                .accessibilityLabel("Favorited")
                        }
                        ForEach(item.tags.prefix(3), id: \.self) { tag in
                            if accessibility {
                                Text(tag).font(.footnote).fixedSize(horizontal: false, vertical: true)
                            } else {
                                ColoredTagPill(tag: tag)
                            }
                        }
                        if item.tags.count > 3 {
                            if accessibility {
                                Text("\(item.tags.count - 3) more tags").font(.footnote)
                            } else {
                                TagOverflowBadge(count: item.tags.count - 3)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    private func snippetAroundMatch(in text: String, query: String) -> String {
        guard let range = text.range(of: query, options: .caseInsensitive) else { return text }
        // A long CJK prefix can otherwise occupy all three visible lines.
        // Move by graphemes in the original text, not a folded search string.
        let startIdx = text.index(range.lowerBound, offsetBy: -10, limitedBy: text.startIndex) ?? text.startIndex
        let endIdx = text.index(range.upperBound, offsetBy: 110, limitedBy: text.endIndex) ?? text.endIndex
        let prefix = startIdx > text.startIndex ? "…" : ""
        let suffix = endIdx < text.endIndex ? "…" : ""
        return "\(prefix)\(text[startIdx..<endIdx])\(suffix)"
    }

    private func highlightedText(_ source: String, matching query: String) -> AttributedString {
        var attributed = AttributedString(source)
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return attributed }

        let highlightBackground: Color = colorScheme == .dark
            ? Color(red: 0.96, green: 0.82, blue: 0.30).opacity(0.32)
            : Color(red: 242.0 / 255.0, green: 230.0 / 255.0, blue: 158.0 / 255.0)
        let highlightForeground: Color = colorScheme == .dark ? .white : .black

        for token in tokens {
            var searchStart = attributed.startIndex
            while searchStart < attributed.endIndex,
                  let range = attributed[searchStart..<attributed.endIndex].range(of: token, options: .caseInsensitive) {
                attributed[range].backgroundColor = highlightBackground
                attributed[range].foregroundColor = highlightForeground
                searchStart = range.upperBound
            }
        }
        return attributed
    }

    private func locationLabel(for state: LibraryState) -> String {
        switch state {
        case .queue: return "Queue"
        case .inbox: return "Inbox"
        case .archive: return "Archive"
        }
    }
}
