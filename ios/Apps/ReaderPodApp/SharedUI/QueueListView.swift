import ReaderPodCore
import SwiftUI

/// Calm, Matter-style vertical reading queue.
/// Strictly vertical 2-line rows (never horizontal carousels), with compact vs. summary preview,
/// drag-to-reorder, pin, sort/filter popover, bulk select bar with undo, swipe actions,
/// and "Save a link to your Queue" URL paste dialog.
public struct QueueListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var isBulkSelecting: Bool = false
    @State private var selectedIDs: Set<String> = []
    @State private var isShowingFilterPopover: Bool = false
    @State private var isShowingBulkTagPrompt: Bool = false
    @State private var bulkTagInput: String = ""

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var visibleItems: [LibraryItemViewModel] {
        store.filteredItems(for: .queue, filter: store.queueFilter, sort: store.queueSort)
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            Group {
                if visibleItems.isEmpty {
                    ContentUnavailableView {
                        Label("Your Queue is Clear", systemImage: "square.3.layers.3d")
                    } description: {
                        Text(store.queueFilter.isActive
                             ? "No items match your active filters."
                             : "Save an article, X thread, WeChat essay, YouTube lecture, or podcast link to start reading.")
                    } actions: {
                        if store.queueFilter.isActive {
                            Button("Clear Filters") {
                                store.queueFilter.reset()
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Button("Save a link to your Queue") {
                                store.isPresentingSaveLinkSheet = true
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    queueListContent
                }
            }

            VStack(spacing: 8) {
                if let undo = store.undoSnapshot {
                    UndoToastBar(
                        message: undo.actionLabel,
                        onUndo: { store.performUndo() },
                        onDismiss: { store.dismissUndo() }
                    )
                }

                if isBulkSelecting {
                    BulkActionToolbar(
                        selectedCount: selectedIDs.count,
                        showMoveToQueue: false,
                        onMoveToQueue: {},
                        onTag: { isShowingBulkTagPrompt = true },
                        onArchive: {
                            store.bulkArchive(selectedIDs)
                            exitBulkSelect()
                        },
                        onDelete: {
                            store.bulkDelete(selectedIDs)
                            exitBulkSelect()
                        },
                        onDone: exitBulkSelect
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if #available(iOS 26.0, *) {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Queue")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Queue")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
            }
            if isBulkSelecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        exitBulkSelect()
                    }
                    .fontWeight(.semibold)
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    MatterOverflowMenu(
                        store: store,
                        filter: $store.queueFilter,
                        sort: $store.queueSort,
                        showSortOptions: true,
                        onOpenMoreFilters: { isShowingFilterPopover = true },
                        onStartSelect: { isBulkSelecting = true }
                    )
                }

                if #available(iOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        store.isPresentingProfileSheet = true
                    } label: {
                        Label("Profile", systemImage: "person")
                    }
                    .accessibilityLabel("Profile and settings")
                }
            }
        }
        .sheet(isPresented: $isShowingFilterPopover) {
            LibraryFilterPopover(
                sort: $store.queueSort,
                previewStyle: $store.previewStyle,
                filter: $store.queueFilter,
                availableTags: store.allTags,
                showSortOptions: true
            )
            .presentationDetents([.medium, .large])
        }
        .alert("Add Tag to Selected", isPresented: $isShowingBulkTagPrompt) {
            TextField("Tag name", text: $bulkTagInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Apply") {
                store.bulkAddTag(bulkTagInput, to: selectedIDs)
                bulkTagInput = ""
                exitBulkSelect()
            }
            Button("Cancel", role: .cancel) {
                bulkTagInput = ""
            }
        }
    }

    @ViewBuilder
    private var queueListContent: some View {
        let selectionBinding: Binding<Set<String>>? = isBulkSelecting ? $selectedIDs : nil
        List(selection: selectionBinding) {
            ForEach(visibleItems) { item in
                rowContainer(for: item)
                    .listRowBackground(surfaceBackground)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        Button {
                            store.togglePin(item.id)
                        } label: {
                            Label(item.isPinned ? "Unpin" : "Pin", systemImage: item.isPinned ? "pin.slash" : "pin")
                        }
                        .tint(.orange)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button {
                            store.moveItem(item.id, to: .archive)
                        } label: {
                            Label("Archive", systemImage: "archivebox")
                        }
                        .tint(.indigo)

                        Button(role: .destructive) {
                            store.deleteItem(item.id)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
            }
            .onMove(perform: store.queueSort == .manual ? { handleMove(from: $0, to: $1) } : nil)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(surfaceBackground)
        .environment(\.editMode, Binding<EditMode>.constant(isBulkSelecting ? .active : .inactive))
    }

    @ViewBuilder
    private func rowContainer(for item: LibraryItemViewModel) -> some View {
        if usesSplitDetailSelection {
            Button {
                store.selectedArticleID = item.id
            } label: {
                LibraryRowView(item: item, previewStyle: store.previewStyle)
            }
            .buttonStyle(.plain)
        } else {
            ZStack(alignment: .leading) {
                NavigationLink {
                    if item.isTranscriptItem {
                        TranscriptReaderView(item: item, store: store)
                    } else {
                        ArticleReaderView(item: item, store: store)
                    }
                } label: {
                    EmptyView()
                }
                .opacity(0)

                LibraryRowView(item: item, previewStyle: store.previewStyle)
            }
        }
    }

    private func handleMove(from source: IndexSet, to destination: Int) {
        let ids = visibleItems.map(\.id)
        store.reorderQueueItems(visibleIDs: ids, from: source, to: destination)
    }

    private func exitBulkSelect() {
        selectedIDs.removeAll()
        isBulkSelecting = false
    }
}

// MARK: - Matter Surface Palette & Shared Overflow Menu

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
    public let onOpenMoreFilters: () -> Void
    public let onStartSelect: () -> Void

    public var body: some View {
        Menu {
            Section("Ways to Save") {
                Button {
                    store.isPresentingSaveLinkSheet = true
                } label: {
                    Label("Save Via URL", systemImage: "link")
                }
            }

            Section("Sort & Filter") {
                if showSortOptions {
                    Menu {
                        Picker("Sort By", selection: $sort) {
                            ForEach(LibrarySortOption.allCases) { option in
                                Text(option.label).tag(option)
                            }
                        }
                    } label: {
                        Label("Sort By", systemImage: "arrow.up.arrow.down")
                    }
                }

                Menu {
                    Picker("Content Type", selection: $filter.sourceType) {
                        Text("All Types").tag(SourceType?.none)
                        Text("Web Articles").tag(SourceType?.some(.web))
                        Text("X Posts").tag(SourceType?.some(.xPost))
                        Text("X Articles").tag(SourceType?.some(.xArticle))
                        Text("WeChat").tag(SourceType?.some(.wechat))
                        Text("YouTube").tag(SourceType?.some(.youtube))
                        Text("Podcasts").tag(SourceType?.some(.podcast))
                    }
                } label: {
                    Label("Content Type", systemImage: "square.grid.2x2")
                }

                Button(action: onOpenMoreFilters) {
                    Label("More Filters", systemImage: filter.isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                }

                Menu {
                    Picker("Preview Style", selection: $store.previewStyle) {
                        ForEach(ListPreviewStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                } label: {
                    Label("Preview Style", systemImage: "text.alignleft")
                }
            }

            Section("Bulk Actions") {
                Button {
                    store.isPresentingSubscriptions = true
                } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                }

                Button(action: onStartSelect) {
                    Label("Select", systemImage: "checkmark.circle")
                }
            }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .accessibilityLabel("More actions, sort, and filters")
    }
}

// MARK: - Canonical Matter-Style 2-Line Row with 48x48 Editorial Monogram

public struct PublicationMonogramView: View {
    public let item: LibraryItemViewModel

    private struct EditorialStyle {
        let background: Color
        let foreground: Color
        let text: String?
        let systemImage: String?
        let fontDesign: Font.Design
        let isItalic: Bool
    }

    private var style: EditorialStyle {
        let domain = item.sourceDomain.lowercased()
        if domain.contains("nytimes.com") {
            return EditorialStyle(
                background: Color(red: 0.08, green: 0.08, blue: 0.09),
                foreground: .white,
                text: "T",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: false
            )
        }
        if domain.contains("paulgraham.com") {
            return EditorialStyle(
                background: Color(red: 0.91, green: 0.37, blue: 0.09),
                foreground: .white,
                text: "PG",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: false
            )
        }
        if domain.contains("youtube.com") || domain.contains("youtu.be") || item.sourceType == .youtube {
            return EditorialStyle(
                background: Color(red: 0.85, green: 0.16, blue: 0.16),
                foreground: .white,
                text: nil,
                systemImage: "play.fill",
                fontDesign: .default,
                isItalic: false
            )
        }
        if domain.contains("theatlantic.com") {
            return EditorialStyle(
                background: Color(red: 0.72, green: 0.11, blue: 0.14),
                foreground: .white,
                text: "A",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: true
            )
        }
        if domain.contains("stratechery.com") {
            return EditorialStyle(
                background: Color(red: 0.11, green: 0.27, blue: 0.20),
                foreground: .white,
                text: "S",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: false
            )
        }
        if domain.contains("mp.weixin.qq.com") || item.sourceType == .wechat {
            return EditorialStyle(
                background: Color(red: 0.03, green: 0.72, blue: 0.35),
                foreground: .white,
                text: "文",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: false
            )
        }
        if domain.contains("x.com") || domain.contains("twitter.com") || item.sourceType == .xPost || item.sourceType == .xArticle {
            return EditorialStyle(
                background: Color(red: 0.09, green: 0.10, blue: 0.12),
                foreground: .white,
                text: "𝕏",
                systemImage: nil,
                fontDesign: .default,
                isItalic: false
            )
        }
        if item.sourceType == .podcast || domain.contains("podcasts.apple.com") || domain.contains("spotify.com") {
            return EditorialStyle(
                background: Color(red: 0.36, green: 0.24, blue: 0.84),
                foreground: .white,
                text: nil,
                systemImage: "headphones",
                fontDesign: .default,
                isItalic: false
            )
        }

        let cleaned = domain.replacingOccurrences(of: "www.", with: "")
        let primaryLabel = cleaned.split(separator: ".").first.map(String.init) ?? item.title
        let initials = String(primaryLabel.prefix(2)).uppercased()
        let palette: [Color] = [
            Color(red: 0.16, green: 0.25, blue: 0.39),
            Color(red: 0.31, green: 0.23, blue: 0.36),
            Color(red: 0.18, green: 0.35, blue: 0.34),
            Color(red: 0.44, green: 0.27, blue: 0.18),
            Color(red: 0.22, green: 0.24, blue: 0.28)
        ]
        let hashValue = cleaned.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        let bg = palette[abs(hashValue) % palette.count]
        return EditorialStyle(
            background: bg,
            foreground: .white,
            text: initials.isEmpty ? "R" : initials,
            systemImage: nil,
            fontDesign: .serif,
            isItalic: false
        )
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(style.background)

            if let systemImage = style.systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(style.foreground)
            } else if let text = style.text {
                Text(text)
                    .font(.system(size: text.count > 1 ? 18 : 22, weight: .bold, design: style.fontDesign))
                    .italic(style.isItalic)
                    .foregroundStyle(style.foreground)
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            }
        }
        .frame(width: 48, height: 48)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
        .accessibilityHidden(true)
    }
}

public struct LibraryRowView: View {
    public let item: LibraryItemViewModel
    public let previewStyle: ListPreviewStyle

    public init(item: LibraryItemViewModel, previewStyle: ListPreviewStyle) {
        self.item = item
        self.previewStyle = previewStyle
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            PublicationMonogramView(item: item)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    if item.accessState == .paywallPreview {
                        Spacer(minLength: 4)
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Paywall preview only")
                    }
                }

                HStack(spacing: 5) {
                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityLabel("Pinned")
                    }

                    Text(item.authorsDisplay)
                        .lineLimit(1)

                    Text("·")
                        .accessibilityHidden(true)

                    Text("\(item.estimatedMinutes) min")

                    if item.progressRatio > 0.05 && item.progressRatio < 0.95 {
                        Text("·")
                            .accessibilityHidden(true)
                        Text("\(Int(item.progressRatio * 100))%")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)

                if previewStyle == .summary && !item.summary.isEmpty {
                    Text(item.summary)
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
        var parts = [item.title, item.authorsDisplay, "\(item.estimatedMinutes) minutes"]
        if item.isPinned { parts.insert("Pinned", at: 0) }
        if item.accessState == .paywallPreview {
            parts.append("Paywall preview only")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Save a Link to Your Queue Sheet (URL Paste + Optional Tags/Note + X Outbound Choice)

public struct SaveLinkSheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var urlInput: String = ""
    @State private var tagsInput: String = ""
    @State private var noteInput: String = ""
    @State private var xSaveMode: XSaveMode = .post
    @State private var validationError: String?

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    private var isXURL: Bool {
        let lower = urlInput.lowercased()
        return lower.contains("x.com/") || lower.contains("twitter.com/")
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Save a link to your Queue") {
                    TextField("https://example.com/article", text: $urlInput)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Article or media URL")

                    if let validationError {
                        Text(validationError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if isXURL {
                    Section("X Post / Thread Save Mode") {
                        Picker("Import Target", selection: $xSaveMode) {
                            ForEach(XSaveMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.inline)
                    }
                }

                Section("Optional Organization") {
                    TextField("Tags (comma separated, e.g. essays, ai)", text: $tagsInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("Quick note", text: $noteInput, axis: .vertical)
                        .lineLimit(2...4)
                }
            }
            .navigationTitle("Save Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let parsedTags = tagsInput
                            .split(separator: ",")
                            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        if store.saveURL(
                            urlInput,
                            tags: parsedTags,
                            note: noteInput,
                            xSaveMode: isXURL ? xSaveMode : nil
                        ) != nil {
                            dismiss()
                        } else {
                            validationError = "Please enter a valid http:// or https:// URL."
                        }
                    }
                    .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - Sort & Filter Popover

public struct LibraryFilterPopover: View {
    @Binding var sort: LibrarySortOption
    @Binding var previewStyle: ListPreviewStyle
    @Binding var filter: LibraryFilterCriteria
    public let availableTags: [String]
    public let showSortOptions: Bool

    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        NavigationStack {
            Form {
                Section("Display") {
                    Picker("Preview Style", selection: $previewStyle) {
                        ForEach(ListPreviewStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)

                    if showSortOptions {
                        Picker("Sort By", selection: $sort) {
                            ForEach(LibrarySortOption.allCases) { option in
                                Text(option.label).tag(option)
                            }
                        }
                    }
                }

                Section("Filter") {
                    Picker("Reading Progress", selection: $filter.readStatus) {
                        ForEach(ReadStatusFilter.allCases) { status in
                            Text(status.label).tag(status)
                        }
                    }

                    Picker("Source", selection: $filter.sourceType) {
                        Text("All Sources").tag(SourceType?.none)
                        Text("Web Articles").tag(SourceType?.some(.web))
                        Text("X Posts").tag(SourceType?.some(.xPost))
                        Text("X Articles").tag(SourceType?.some(.xArticle))
                        Text("WeChat").tag(SourceType?.some(.wechat))
                        Text("YouTube").tag(SourceType?.some(.youtube))
                        Text("Podcasts").tag(SourceType?.some(.podcast))
                    }

                    Picker("Max Length", selection: $filter.maxMinutes) {
                        Text("Any Length").tag(Int?.none)
                        Text("Under 5 min").tag(Int?.some(5))
                        Text("Under 15 min").tag(Int?.some(15))
                        Text("Under 30 min").tag(Int?.some(30))
                    }

                    Toggle("Favorites Only", isOn: $filter.favoritesOnly)

                    if !availableTags.isEmpty {
                        Picker("Tag", selection: $filter.tag) {
                            Text("All Tags").tag(String?.none)
                            ForEach(availableTags, id: \.self) { tag in
                                Text("#\(tag)").tag(String?.some(tag))
                            }
                        }
                    }
                }

                if filter.isActive {
                    Section {
                        Button("Reset Filters", role: .destructive) {
                            filter.reset()
                        }
                    }
                }
            }
            .navigationTitle("View Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(minWidth: 300, minHeight: 420)
    }
}

// MARK: - Bulk Action Toolbar & Undo Bar

public struct BulkActionToolbar: View {
    public let selectedCount: Int
    public let showMoveToQueue: Bool
    public let onMoveToQueue: () -> Void
    public let onTag: () -> Void
    public let onArchive: () -> Void
    public let onDelete: () -> Void
    public let onDone: () -> Void

    public var body: some View {
        HStack(spacing: 14) {
            Text("\(selectedCount) selected")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)

            Spacer()

            if showMoveToQueue {
                Button("Queue", systemImage: "square.3.layers.3d.top.filled", action: onMoveToQueue)
                    .disabled(selectedCount == 0)
            }

            Button("Tag", systemImage: "tag", action: onTag)
                .disabled(selectedCount == 0)

            Button("Archive", systemImage: "archivebox", action: onArchive)
                .disabled(selectedCount == 0)

            Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
                .disabled(selectedCount == 0)
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.08), radius: 8, y: 4)
        .accessibilityElement(children: .contain)
    }
}

public struct UndoToastBar: View {
    public let message: String
    public let onUndo: () -> Void
    public let onDismiss: () -> Void

    public var body: some View {
        HStack(spacing: 12) {
            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer()

            Button("Undo", action: onUndo)
                .font(.footnote.weight(.bold))

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Dismiss undo banner")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 3)
    }
}

// MARK: - Archive List View (Used in iPad Sidebar & Library)

public struct ArchiveListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool
    @Environment(\.colorScheme) private var colorScheme

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var archivedItems: [LibraryItemViewModel] {
        store.filteredItems(for: .archive, filter: LibraryFilterCriteria(), sort: .dateAdded)
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    public var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if archivedItems.isEmpty {
                ContentUnavailableView(
                    "Archive is Empty",
                    systemImage: "archivebox",
                    description: Text("Finished or dismissed items from Inbox and Queue appear here.")
                )
            } else {
                List {
                    ForEach(archivedItems) { item in
                        Group {
                            if usesSplitDetailSelection {
                                Button {
                                    store.selectedArticleID = item.id
                                } label: {
                                    LibraryRowView(item: item, previewStyle: store.previewStyle)
                                }
                                .buttonStyle(.plain)
                            } else {
                                ZStack(alignment: .leading) {
                                    NavigationLink {
                                        if item.isTranscriptItem {
                                            TranscriptReaderView(item: item, store: store)
                                        } else {
                                            ArticleReaderView(item: item, store: store)
                                        }
                                    } label: {
                                        EmptyView()
                                    }
                                    .opacity(0)

                                    LibraryRowView(item: item, previewStyle: store.previewStyle)
                                }
                            }
                        }
                        .listRowBackground(surfaceBackground)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                store.moveItem(item.id, to: .queue)
                            } label: {
                                Label("Move to Queue", systemImage: "square.3.layers.3d.top.filled")
                            }
                            .tint(.blue)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(surfaceBackground)
            }
        }
        .navigationTitle("Archive")
    }
}

#Preview {
    NavigationStack {
        QueueListView(store: ReaderPodAppStore.previewStore())
    }
}
