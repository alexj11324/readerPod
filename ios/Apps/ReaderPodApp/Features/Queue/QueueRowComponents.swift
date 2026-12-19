import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Queue palette and overflow menu (Figma 30:2320, 30:864, 30:1200)

public enum ReaderPodPalette {
    /// Soft #F3F3F5 editorial canvas in Light Mode, native system grouped dark background in Dark Mode.
    public static func surfaceBackground(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(uiColor: .systemGroupedBackground)
            : Color(red: 243.0 / 255.0, green: 243.0 / 255.0, blue: 245.0 / 255.0)
    }
}

public struct QueueOverflowMenu: View {
    @Bindable var store: ReaderPodAppStore
    @Binding var filter: LibraryFilterCriteria
    @Binding var sort: LibrarySortOption
    public let showSortOptions: Bool
    public let showReadStatusFilters: Bool
    public let canSelectItems: Bool
    public let onOpenFromPhone: () -> Void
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
        self.onOpenTags = onOpenTags
        self.onOpenImport = onOpenImport
        self.onOpenArchive = onOpenArchive
        self.onOpenMoreFilters = onOpenMoreFilters
        self.onStartSelect = onStartSelect
    }

    public var body: some View {
        Menu {
            Section(LiveServicesManager.isFeatureEnabled(.externalAppImportEnabled) ? "Add & Import" : "Add") {
                Button {
                    store.isPresentingSaveLinkSheet = true
                } label: {
                    Label("Save Link", systemImage: "plus")
                }

                if LiveServicesManager.isFeatureEnabled(.externalAppImportEnabled) {
                    Button(action: onOpenImport) {
                        Label("Import", systemImage: "square.and.arrow.down")
                    }
                }
            }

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
                    Text("View As")
                    Text(store.previewStyle.label)
                } icon: {
                    Image(systemName: "list.bullet")
                }
            }

            Section("Ways to Save") {
                Button(action: onOpenFromPhone) {
                    Label("From Phone", systemImage: "iphone")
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
                            Label("Under 5 Min", systemImage: "checkmark")
                        } else {
                            Text("Under 5 Min")
                        }
                    }

                    Button {
                        filter.oldieOnly.toggle()
                    } label: {
                        if filter.oldieOnly {
                            Label("Older Saves", systemImage: "checkmark")
                        } else {
                            Text("Older Saves")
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
            }

            if let onOpenArchive {
                Section("Library") {
                    Button(action: onOpenArchive) {
                        Label("Archive", systemImage: "archivebox")
                    }
                }
            }

            Section("Bulk Actions") {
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

// MARK: - Publication monogram and article row (Figma 9:222, 30:1807, 30:1882)

public struct PublicationMonogramView: View {
    public let item: LibraryItemViewModel

    public var body: some View {
        EntityLeadingArtworkView(
            descriptor: ArticleEditorialMetadata.rowImageDescriptor(for: item),
            artworkRefererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL),
            size: 40,
            cornerRadius: 10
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

    private var showsReadingTime: Bool {
        item.shouldDisplayReadingTime
    }

    public var body: some View {
        let imageDescriptor = ArticleEditorialMetadata.rowImageDescriptor(for: item)
        let excerpt = ArticleEditorialMetadata.displayExcerpt(for: item)
        HStack(alignment: .top, spacing: 12) {
            EntityLeadingArtworkView(
                descriptor: imageDescriptor,
                artworkRefererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL),
                size: 40,
                cornerRadius: 10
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
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("Subscription article")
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

                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .accessibilityLabel("Pinned")
                    }

                    if !publisherDisplay.isEmpty {
                        Text(publisherDisplay)
                            .lineLimit(1)
                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                    }

                    Text(formattedDateLabel)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .fixedSize()

                    if showsReadingTime {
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
                                Text(verbatim: "\(highlightCount)")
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

                        ForEach(item.tags.prefix(3), id: \.self) { tag in
                            ColoredTagPill(tag: tag)
                        }

                        if item.tags.count > 3 {
                            TagOverflowBadge(count: item.tags.count - 3)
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
        if showsReadingTime {
            parts.append(String(localized: "\(max(1, item.estimatedMinutes)) minutes"))
        }
        if item.isPinned { parts.insert(String(localized: "Pinned"), at: 0) }
        if item.isFavorite { parts.append(String(localized: "Favorited")) }
        if item.progressRatio >= 0.95 {
            parts.append(String(localized: "Read"))
        } else if isInProgress {
            parts.append(String(localized: "\(Int(item.progressRatio * 100))% read"))
        }
        return parts.joined(separator: ", ")
    }
}



struct LibraryLoadingRows<Row: View>: View {
    let label: LocalizedStringKey
    @ViewBuilder let row: (LibraryItemViewModel) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(0..<5, id: \.self) { index in
                row(Self.placeholder(index))
            }
        }
        .redacted(reason: .placeholder)
        .disabled(true)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private static func placeholder(_ index: Int) -> LibraryItemViewModel {
        LibraryItemViewModel(
            id: "placeholder-\(index)", articleID: "", sourceType: .web,
            canonicalURL: "", sourceDomain: "", title: "Article title goes here",
            authors: ["Writer"], summary: "Article description will appear here.",
            state: .queue, queueOrder: 0, isPinned: false, isFavorite: false,
            tags: [], note: "", accessState: .publicFull, fallbackReason: nil,
            importStatus: "ready", estimatedMinutes: 0, publishedAt: nil, savedAt: .distantPast,
            progressLocatorID: nil, progressRatio: 0, blocks: [],
            transcriptMetadata: nil, transcriptSegments: []
        )
    }
}
