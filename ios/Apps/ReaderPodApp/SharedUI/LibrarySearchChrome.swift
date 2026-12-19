import ReaderPodCore
import SwiftUI

struct PadSearchShortcutCard: View {
    let title: LocalizedStringKey
    let systemImage: String
    let iconColor: Color
    let count: Int
    let cardBackground: Color
    let cardShadowColor: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(iconColor)
                Spacer(minLength: 4)
                Text(verbatim: "\(count)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground, in: shape)
        .shadow(color: cardShadowColor, radius: 5, y: 2)
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(Text(verbatim: "\(count)"))
    }
}

struct PadSearchPanel: ViewModifier {
    let background: Color
    let shadow: Color

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        content
            .background(background, in: shape)
            .shadow(color: shadow, radius: 5, y: 2)
    }
}

struct LibrarySearchLoadingResults<Row: View>: View {
    @ViewBuilder let row: (LibraryItemViewModel) -> Row

    var body: some View {
        ScrollView {
            LibraryLoadingRows(label: "Loading Search", row: row)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
        }
        .scrollDismissesKeyboard(.interactively)
    }
}

// MARK: - Search Result Row with Yellow-Highlighted Serif Excerpt (Figma 33:2929)

struct SearchResultRowView: View {
    let item: LibraryItemViewModel
    let query: String

    @Environment(\.colorScheme) private var colorScheme

    private var queryTokens: [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
    }

    private var excerptSource: String {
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
        let isCompleted = item.progressRatio >= 0.95
        let isInProgress = item.progressRatio > 0.05 && item.progressRatio < 0.95
        let readingTimeLabel = isInProgress
            ? String(localized: "\(max(1, Int(ceil(Double(safeMinutes) * (1.0 - item.progressRatio))))) min left")
            : String(localized: "\(safeMinutes) min")

        HStack(alignment: .top, spacing: 12) {
            EntityLeadingArtworkView(
                descriptor: ArticleEditorialMetadata.rowImageDescriptor(for: item),
                artworkRefererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL),
                size: 40,
                cornerRadius: 10
            )

            VStack(alignment: .leading, spacing: 5) {
                Text(highlightedText(item.title, matching: query))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                if !excerptSource.isEmpty {
                    Text(highlightedText(excerptSource, matching: query))
                        .font(.system(size: 14, design: .serif))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 5) {
                    if isCompleted {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.green)
                            .accessibilityLabel("Read")
                        Text(verbatim: "·").accessibilityHidden(true)
                    } else if isInProgress {
                        CompactReadingProgressRing(progress: item.progressRatio)
                        Text(verbatim: "·").accessibilityHidden(true)
                    }
                    if !sourceLabel.isEmpty {
                        Text(highlightedText(sourceLabel, matching: query))
                            .lineLimit(1)
                        Text(verbatim: "·").accessibilityHidden(true)
                    }
                    Text(EditorialDateFormatter.calendarDateLabel(for: item.savedAt))
                        .fixedSize()
                        .layoutPriority(1)
                    if item.shouldDisplayReadingTime {
                        Text(verbatim: "·").accessibilityHidden(true)
                        Text(readingTimeLabel)
                            .fixedSize()
                            .layoutPriority(1)
                    }
                    Text(verbatim: "·").accessibilityHidden(true)
                    Text(locationLabel(for: item.state))
                        .lineLimit(1)
                        .layoutPriority(1)
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

                if item.isFavorite || !item.tags.isEmpty {
                    HStack(spacing: 6) {
                        if item.isFavorite {
                            Image(systemName: "star.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(red: 0.78, green: 0.56, blue: 0.04))
                                .accessibilityLabel("Favorited")
                        }
                        ForEach(item.tags.prefix(3), id: \.self) { tag in
                            ColoredTagPill(tag: tag)
                        }
                        if item.tags.count > 3 {
                            TagOverflowBadge(count: item.tags.count - 3)
                                .lineLimit(1)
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
        let startIdx = text.index(range.lowerBound, offsetBy: -56, limitedBy: text.startIndex) ?? text.startIndex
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
        case .queue: return String(localized: "Queue")
        case .inbox: return String(localized: "Feeds")
        case .archive: return String(localized: "Archive")
        }
    }
}

// MARK: - Colored Tag Pill (Figma 33:2929 / 33:3074)

struct ColoredTagPill: View {
    let tag: String

    private static let tagPalette: [Color] = [
        Color(red: 0.62, green: 0.22, blue: 0.25), // muted rose ("design")
        Color(red: 0.16, green: 0.44, blue: 0.26), // forest sage ("mental")
        Color(red: 0.20, green: 0.35, blue: 0.60), // slate blue
        Color(red: 0.56, green: 0.34, blue: 0.10), // warm ochre
        Color(red: 0.38, green: 0.26, blue: 0.58)  // muted violet
    ]

    private var pillColor: Color {
        let lower = tag.lowercased()
        if lower == "design" { return Self.tagPalette[0] }
        if lower == "mental" { return Self.tagPalette[1] }
        let seed = lower.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return Self.tagPalette[abs(seed) % Self.tagPalette.count]
    }

    var body: some View {
        Text(tag)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(pillColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

struct CompactReadingProgressRing: View {
    let progress: Double

    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 1.8)
            Circle()
                .trim(from: 0, to: min(max(progress, 0.02), 1.0))
                .stroke(Color.blue, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 12, height: 12)
        .accessibilityLabel("\(Int(progress * 100))% read")
    }
}
