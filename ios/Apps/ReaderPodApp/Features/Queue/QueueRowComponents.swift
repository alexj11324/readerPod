import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Matter Surface Palette & Shared Overflow Menu (Figma 30:2320, 30:864, 30:1200)

public enum ReaderPodPalette {
    /// Soft #F3F3F5 editorial canvas in Light Mode, native system grouped dark background in Dark Mode.
    public static func surfaceBackground(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(uiColor: .systemGroupedBackground)
            : Color(red: 243.0 / 255.0, green: 243.0 / 255.0, blue: 245.0 / 255.0)
    }
}

public struct MatterOverflowMenu: View {
    @Bindable var store: ReaderPodAppStore
    @Binding var filter: LibraryFilterCriteria
    @Binding var sort: LibrarySortOption
    public let showSortOptions: Bool
    public let showReadStatusFilters: Bool
    public let canSelectItems: Bool
    public let onOpenFromPhone: () -> Void
    public let onOpenFromComputer: () -> Void
    public let onOpenTags: () -> Void
    public let onOpenImport: () -> Void
    public let onOpenArchive: (() -> Void)?
    public let onOpenMoreFilters: (() -> Void)?
    public let onStartSelect: () -> Void

    public init(
        store: ReaderPodAppStore,
        filter: Binding<LibraryFilterCriteria>,
        sort: Binding<LibrarySortOption>,
        showSortOptions: Bool,
        showReadStatusFilters: Bool = true,
        canSelectItems: Bool = true,
        onOpenFromPhone: @escaping () -> Void = {},
        onOpenFromComputer: @escaping () -> Void = {},
        onOpenTags: @escaping () -> Void = {},
        onOpenImport: @escaping () -> Void = {},
        onOpenArchive: (() -> Void)? = nil,
        onOpenMoreFilters: (() -> Void)? = nil,
        onStartSelect: @escaping () -> Void
    ) {
        self.store = store
        self._filter = filter
        self._sort = sort
        self.showSortOptions = showSortOptions
        self.showReadStatusFilters = showReadStatusFilters
        self.canSelectItems = canSelectItems
        self.onOpenFromPhone = onOpenFromPhone
        self.onOpenFromComputer = onOpenFromComputer
        self.onOpenTags = onOpenTags
        self.onOpenImport = onOpenImport
        self.onOpenArchive = onOpenArchive
        self.onOpenMoreFilters = onOpenMoreFilters
        self.onStartSelect = onStartSelect
    }

    public var body: some View {
        Menu {
            Menu {
                ForEach(ListPreviewStyle.allCases) { style in
                    Button {
                        store.previewStyle = style
                    } label: {
                        if store.previewStyle == style {
                            Label(style.label, systemImage: "checkmark")
                        } else {
                            Text(style.label)
                        }
                    }
                }
            } label: {
                Label {
                    Text("View as")
                    Text(store.previewStyle.label)
                } icon: {
                    Image(systemName: "list.bullet")
                }
            }

            Section("Ways to Save") {
                Button(action: onOpenFromPhone) {
                    Label("From Phone", systemImage: "iphone")
                }

                Button(action: onOpenFromComputer) {
                    Label("From Computer", systemImage: "desktopcomputer")
                }

                Button {
                    store.isPresentingSaveLinkSheet = true
                } label: {
                    Label("Save Via URL", systemImage: "link")
                }
            }

            Section("Sort & Filter") {
                if showSortOptions {
                    Menu {
                        ForEach(LibrarySortOption.allCases) { option in
                            Button {
                                if option == .shuffle {
                                    store.shuffleSeed &+= 1
                                }
                                sort = option
                            } label: {
                                if sort == option {
                                    Label(option.label, systemImage: "checkmark")
                                } else {
                                    Text(option.label)
                                }
                            }
                        }
                    } label: {
                        Label("Sort By", systemImage: "arrow.up.arrow.down")
                    }
                }

                Menu {
                    Picker("Content Type", selection: $filter.contentCategory) {
                        Text("All").tag(ContentCategoryFilter?.none)
                        ForEach(ContentCategoryFilter.allCases) { category in
                            Text(category.label).tag(ContentCategoryFilter?.some(category))
                        }
                    }
                } label: {
                    Label("Content Type", systemImage: "doc.plaintext")
                }

                Menu {
                    Button {
                        filter.maxMinutes = filter.maxMinutes == 5 ? nil : 5
                    } label: {
                        if filter.maxMinutes == 5 {
                            Label("Quick read", systemImage: "checkmark")
                        } else {
                            Text("Quick read")
                        }
                    }

                    Button {
                        filter.oldieOnly.toggle()
                    } label: {
                        if filter.oldieOnly {
                            Label("Oldie", systemImage: "checkmark")
                        } else {
                            Text("Oldie")
                        }
                    }

                    Button {
                        filter.favoritesOnly.toggle()
                    } label: {
                        if filter.favoritesOnly {
                            Label("Favorites", systemImage: "checkmark")
                        } else {
                            Text("Favorites")
                        }
                    }

                    if showReadStatusFilters {
                        Button {
                            filter.readStatus = filter.readStatus == .unread ? .all : .unread
                        } label: {
                            if filter.readStatus == .unread {
                                Label("Unread", systemImage: "checkmark")
                            } else {
                                Text("Unread")
                            }
                        }

                        Button {
                            filter.readStatus = filter.readStatus == .read ? .all : .read
                        } label: {
                            if filter.readStatus == .read {
                                Label("Read", systemImage: "checkmark")
                            } else {
                                Text("Read")
                            }
                        }
                    }
                } label: {
                    Label("More Filters", systemImage: "line.3.horizontal.decrease.circle")
                }

                Button(action: onOpenTags) {
                    Label("Tags", systemImage: "tag")
                }

                if let onOpenArchive {
                    Button(action: onOpenArchive) {
                        Label("Archive", systemImage: "archivebox")
                    }
                }
            }

            Section("Bulk Actions") {
                Button(action: onOpenImport) {
                    Label("Import", systemImage: "square.and.arrow.down")
                }

                Button(action: onStartSelect) {
                    Label("Select", systemImage: "checkmark.circle")
                }
                .disabled(!canSelectItems)
            }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .accessibilityLabel("More actions, sort, and filters")
    }
}

// MARK: - Editorial Publication Monogram & Matter-Style Row (Figma 9:222, 30:1807, 30:1882)

public struct PublicationMonogramView: View {
    public let item: LibraryItemViewModel

    public var body: some View {
        let artwork = ArticleEditorialMetadata.rowArtwork(for: item)
        SourceFaviconView(
            domain: item.sourceDomain,
            fallbackTitle: item.authorsDisplay.isEmpty ? item.title : item.authorsDisplay,
            artworkURL: artwork.url,
            size: 40,
            cornerRadius: 10,
            isCircular: artwork.isCircular
        )
    }
}

public struct LibraryRowView: View {
    public let item: LibraryItemViewModel
    public let previewStyle: ListPreviewStyle
    public let highlightCount: Int

    @Environment(\.colorScheme) private var colorScheme

    public init(
        item: LibraryItemViewModel,
        previewStyle: ListPreviewStyle,
        highlightCount: Int = 0
    ) {
        self.item = item
        self.previewStyle = previewStyle
        self.highlightCount = highlightCount
    }

    private var formattedDateLabel: String {
        EditorialDateFormatter.calendarDateLabel(for: item.savedAt)
    }

    private var isInProgress: Bool {
        item.progressRatio > 0.05 && item.progressRatio < 0.95
    }

    private var publisherDisplay: String {
        let trimmedAuthors = item.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAuthors.isEmpty {
            return trimmedAuthors
        }
        return item.sourceDomain
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "www.", with: "")
    }

    private var readingTimeLabel: String {
        let minutes = max(1, item.estimatedMinutes)
        if isInProgress {
            let remaining = max(1, Int(ceil(Double(minutes) * (1.0 - item.progressRatio))))
            return "\(remaining) min left"
        }
        return "\(minutes) min"
    }

    private func tagColor(for tag: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.62, green: 0.22, blue: 0.25),
            Color(red: 0.16, green: 0.44, blue: 0.26),
            Color(red: 0.20, green: 0.35, blue: 0.60),
            Color(red: 0.56, green: 0.34, blue: 0.10),
            Color(red: 0.38, green: 0.26, blue: 0.58)
        ]
        let hash = tag.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }

    public var body: some View {
        let artwork = ArticleEditorialMetadata.rowArtwork(for: item)
        let excerpt = ArticleEditorialMetadata.displayExcerpt(for: item)
        HStack(alignment: .top, spacing: 12) {
            SourceFaviconView(
                domain: item.sourceDomain,
                fallbackTitle: item.authorsDisplay.isEmpty ? item.title : item.authorsDisplay,
                artworkURL: artwork.url,
                size: 40,
                cornerRadius: 10,
                isCircular: artwork.isCircular
            )
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.tail)

                    if item.accessState == .paywallPreview {
                        Spacer(minLength: 4)
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Preview only")
                    }
                }

                // Metadata line: optional read checkmark / progress ring / YouTube icon / pin · author · date · reading time
                HStack(spacing: 4) {
                    if item.progressRatio >= 0.95 {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(
                                colorScheme == .dark
                                    ? Color(red: 0.22, green: 0.66, blue: 0.36)
                                    : Color(red: 0.14, green: 0.54, blue: 0.27)
                            )
                        Text("·")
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
                        Text("·")
                            .accessibilityHidden(true)
                    }

                    if item.sourceType == .youtube {
                        Image("BrandYouTube")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 16, height: 16)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }

                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .accessibilityLabel("Pinned")
                    }

                    if !publisherDisplay.isEmpty {
                        Text(publisherDisplay)
                            .lineLimit(1)
                        Text("·")
                            .accessibilityHidden(true)
                    }

                    Text(formattedDateLabel)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .fixedSize()

                    Text("·")
                        .accessibilityHidden(true)

                    Text(readingTimeLabel)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .fixedSize()

                    if item.accessState == .paywallPreview {
                        Text("Safari ↗")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07),
                                in: Capsule()
                            )
                            .layoutPriority(1)
                            .fixedSize()
                            .accessibilityLabel("Opens in Safari")
                    }
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

                // Tag pills + Star + Highlight count badges (Figma 30:1807 & 30:1882)
                if !item.tags.isEmpty || item.isFavorite || highlightCount > 0 {
                    HStack(spacing: 6) {
                        if item.isFavorite {
                            Image(systemName: "star.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(
                                    colorScheme == .dark
                                        ? Color(red: 0.94, green: 0.72, blue: 0.18)
                                        : Color(red: 0.78, green: 0.56, blue: 0.04)
                                )
                                .accessibilityLabel("Favorite")
                        }

                        if highlightCount > 0 {
                            HStack(spacing: 3) {
                                Image(systemName: "highlighter")
                                    .font(.system(size: 9, weight: .semibold))
                                Text("\(highlightCount)")
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            }
                            .foregroundStyle(
                                colorScheme == .dark
                                    ? Color(red: 0.98, green: 0.86, blue: 0.45)
                                    : Color(red: 0.62, green: 0.46, blue: 0.06)
                            )
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                colorScheme == .dark
                                    ? Color(red: 0.98, green: 0.86, blue: 0.45).opacity(0.22)
                                    : Color(red: 0.98, green: 0.88, blue: 0.46).opacity(0.45),
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                        }

                        ForEach(item.tags.prefix(2), id: \.self) { tag in
                            Text(tag)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(tagColor(for: tag), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }

                        if item.tags.count > 2 {
                            Text("+\(item.tags.count - 2)")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .accessibilityLabel("\(item.tags.count - 2) more tags")
                        }
                    }
                    .padding(.top, 2)
                }

                if previewStyle == .summary && !excerpt.isEmpty {
                    Text(excerpt)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rowAccessibilityLabel)
    }

    private var rowAccessibilityLabel: String {
        var parts = [item.title]
        if !publisherDisplay.isEmpty {
            parts.append(publisherDisplay)
        }
        parts.append(formattedDateLabel)
        parts.append("\(max(1, item.estimatedMinutes)) minutes")
        if item.isPinned { parts.insert("Pinned", at: 0) }
        if item.isFavorite { parts.append("Favorited") }
        if item.progressRatio >= 0.95 {
            parts.append("Read")
        } else if isInProgress {
            parts.append("\(Int(item.progressRatio * 100))% read")
        }
        return parts.joined(separator: ", ")
    }
}

