import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Calm, Matter-style vertical reading queue aligned 1:1 with Figma 02A, 02B, and 02C:
/// Get Started checklist card, removable active sort/filter/tag chips, single-line rows with
/// publish date / read checkmark / tag pills / star & highlight badges, compact centered
/// Save Link modal, Tags half-sheet, Import a library sheet, Desktop/Phone save modals,
/// and Bulk Select mode with Send to Kindle setup.
public struct QueueListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var isBulkSelecting: Bool = false
    @State private var selectedIDs: Set<String> = []
    @State private var isShowingTagsSheet: Bool = false
    @State private var isShowingImportSheet: Bool = false
    @State private var isShowingPhoneSetupSheet: Bool = false
    @State private var isShowingDesktopSetupSheet: Bool = false
    @State private var isShowingKindleSetupSheet: Bool = false
    @State private var isShowingBulkTagPrompt: Bool = false
    @State private var bulkTagInput: String = ""
    @State private var statusToastMessage: String? = nil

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

    private var hasActiveChips: Bool {
        store.queueSort != .manual || store.queueFilter.isActive
    }

    private func highlightCount(for item: LibraryItemViewModel) -> Int {
        store.annotations.filter { $0.itemID == item.id || $0.articleID == item.articleID }.count
    }

    private var hasBottomInsetContent: Bool {
        store.isAddingArticleToastVisible
            || statusToastMessage != nil
            || store.undoSnapshot != nil
            || isBulkSelecting
            || (!store.isProEntitled && store.trialDaysRemaining > 0)
    }

    public var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            queueListContent
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if hasBottomInsetContent {
                VStack(spacing: 8) {
                    if store.isAddingArticleToastVisible {
                        DarkStatusToast(message: "Adding article to your queue...")
                    } else if let statusToastMessage {
                        DarkStatusToast(message: statusToastMessage)
                    }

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
                            onKindle: { handleBulkSendToKindle() },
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
                    } else if !store.isProEntitled && store.trialDaysRemaining > 0 {
                        proTrialPill
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 12)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if #available(iOS 26.0, *) {
                ToolbarItem(placement: .topBarLeading) {
                    Text(headerTitle)
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Text(headerTitle)
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
            }

            if isBulkSelecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if selectedIDs.count == visibleItems.count {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(visibleItems.map(\.id))
                        }
                    } label: {
                        Text("All")
                            .font(.subheadline.weight(.semibold))
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        exitBulkSelect()
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("Done selecting")
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    MatterOverflowMenu(
                        store: store,
                        filter: $store.queueFilter,
                        sort: $store.queueSort,
                        showSortOptions: true,
                        onOpenFromPhone: { isShowingPhoneSetupSheet = true },
                        onOpenFromComputer: { isShowingDesktopSetupSheet = true },
                        onOpenTags: { isShowingTagsSheet = true },
                        onOpenImport: { isShowingImportSheet = true },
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
                        Label("Profile", systemImage: "person.fill")
                    }
                    .accessibilityLabel("Profile and settings")
                }
            }
        }
        .sheet(isPresented: $isShowingTagsSheet) {
            QueueTagsSheet(
                availableTags: store.allTags,
                selectedTag: $store.queueFilter.tag,
                noTagsOnly: $store.queueFilter.noTagsOnly
            )
            .presentationDetents([.fraction(0.35), .medium])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isShowingImportSheet) {
            ImportLibrarySheet()
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isShowingPhoneSetupSheet) {
            SetUpLinkSavingSheet(
                onCompleted: {
                    store.hasEnabledSaveFromPhone = true
                    isShowingPhoneSetupSheet = false
                }
            )
            .presentationDetents([.large])
        }
        .sheet(isPresented: $isShowingDesktopSetupSheet) {
            SaveFromDesktopSheet(
                onCompleted: {
                    store.hasEnabledSaveFromComputer = true
                    isShowingDesktopSetupSheet = false
                }
            )
            .presentationDetents([.large])
        }
        .sheet(isPresented: $isShowingKindleSetupSheet) {
            KindleSetupSheet(
                approvedSender: store.kindleDeliveryEmail,
                kindleEmail: $store.userKindleEmail,
                onSaved: {
                    isShowingKindleSetupSheet = false
                    showTemporaryToast("Kindle email saved")
                }
            )
            .presentationDetents([.large])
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

    private var headerTitle: String {
        if isBulkSelecting {
            return selectedIDs.isEmpty ? "Select items" : "\(selectedIDs.count) selected"
        }
        return "Queue"
    }

    // MARK: - Queue List Content

    @ViewBuilder
    private var queueListContent: some View {
        let selectionBinding: Binding<Set<String>>? = isBulkSelecting ? $selectedIDs : nil
        List(selection: selectionBinding) {
            if hasActiveChips && !isBulkSelecting {
                activeFilterChipsRow
                    .listRowBackground(surfaceBackground)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 6, trailing: 16))
            }

            if !store.isGetStartedDismissed && !isBulkSelecting && !hasActiveChips {
                GetStartedChecklistCard(
                    phoneCompleted: store.hasEnabledSaveFromPhone,
                    computerCompleted: store.hasEnabledSaveFromComputer,
                    onEnablePhone: { isShowingPhoneSetupSheet = true },
                    onEnableComputer: { isShowingDesktopSetupSheet = true },
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.2)) {
                            store.isGetStartedDismissed = true
                        }
                    }
                )
                .listRowBackground(surfaceBackground)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 10, trailing: 16))
            }

            if visibleItems.isEmpty {
                VStack(spacing: 12) {
                    Text(store.queueFilter.isActive ? "No items match your filters" : "Your Queue is clear")
                        .font(.headline)
                        .foregroundStyle(.secondary)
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
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
                .listRowBackground(surfaceBackground)
                .listRowSeparator(.hidden)
            } else {
                ForEach(visibleItems) { item in
                    rowContainer(for: item)
                        .listRowBackground(surfaceBackground)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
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
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(surfaceBackground)
        .environment(\.editMode, Binding<EditMode>.constant(isBulkSelecting ? .active : .inactive))
    }

    // MARK: - Active Filter / Sort / Tag Chips (Figma 30:997, 30:1331, 30:1595)

    private var activeFilterChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let sortLabel = store.queueSort.activeChipLabel {
                    removableChip(sortLabel) {
                        store.queueSort = .manual
                    }
                }
                if store.queueFilter.readStatus != .all {
                    removableChip(store.queueFilter.readStatus == .read ? "Read" : store.queueFilter.readStatus.label) {
                        store.queueFilter.readStatus = .all
                    }
                }
                if let maxMin = store.queueFilter.maxMinutes {
                    removableChip(maxMin <= 5 ? "Quick read" : "Under \(maxMin) min") {
                        store.queueFilter.maxMinutes = nil
                    }
                }
                if store.queueFilter.oldieOnly {
                    removableChip("Oldie") {
                        store.queueFilter.oldieOnly = false
                    }
                }
                if store.queueFilter.noTagsOnly {
                    removableChip("No tags") {
                        store.queueFilter.noTagsOnly = false
                    }
                }
                if let tag = store.queueFilter.tag {
                    removableChip(tag) {
                        store.queueFilter.tag = nil
                    }
                }
                if let sourceType = store.queueFilter.sourceType {
                    removableChip(sourceType.rawValue.capitalized) {
                        store.queueFilter.sourceType = nil
                    }
                }
                if store.queueFilter.favoritesOnly {
                    removableChip("Favorites") {
                        store.queueFilter.favoritesOnly = false
                    }
                }
            }
        }
    }

    private func removableChip(_ title: String, onRemove: @escaping () -> Void) -> some View {
        Button(action: onRemove) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.08), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(title) filter")
    }

    private var proTrialPill: some View {
        Button {
            store.isPresentingProPaywall = true
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(Color(red: 0.62, green: 0.36, blue: 0.94))
                    .frame(width: 7, height: 7)
                Text("\(store.trialDaysRemaining) days left of Pro")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                colorScheme == .dark
                    ? Color(red: 0.16, green: 0.16, blue: 0.18)
                    : Color.white,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func rowContainer(for item: LibraryItemViewModel) -> some View {
        let count = highlightCount(for: item)
        if usesSplitDetailSelection {
            Button {
                store.selectedArticleID = item.id
            } label: {
                LibraryRowView(item: item, previewStyle: store.previewStyle, highlightCount: count)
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

                LibraryRowView(item: item, previewStyle: store.previewStyle, highlightCount: count)
            }
        }
    }

    private func handleMove(from source: IndexSet, to destination: Int) {
        let ids = visibleItems.map(\.id)
        store.reorderQueueItems(visibleIDs: ids, from: source, to: destination)
    }

    private func handleBulkSendToKindle() {
        if store.userKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            isShowingKindleSetupSheet = true
        } else {
            showTemporaryToast("Sent \(selectedIDs.count) item(s) to Kindle")
            exitBulkSelect()
        }
    }

    private func showTemporaryToast(_ message: String) {
        statusToastMessage = message
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if statusToastMessage == message {
                statusToastMessage = nil
            }
        }
    }

    private func exitBulkSelect() {
        selectedIDs.removeAll()
        isBulkSelecting = false
    }
}

// MARK: - Get Started Checklist Card (Figma 30:1661, 30:1733, 30:435)

private struct GetStartedChecklistCard: View {
    let phoneCompleted: Bool
    let computerCompleted: Bool
    let onEnablePhone: () -> Void
    let onEnableComputer: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Get Started")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -14)
                .accessibilityLabel("Dismiss Get Started card")
            }

            checklistRow(
                icon: "iphone",
                iconBackground: Color(red: 0.24, green: 0.72, blue: 0.36),
                title: "Save from your phone",
                isCompleted: phoneCompleted,
                action: onEnablePhone
            )

            checklistRow(
                icon: "desktopcomputer",
                iconBackground: Color(red: 0.95, green: 0.56, blue: 0.18),
                title: "Save from your computer",
                isCompleted: computerCompleted,
                action: onEnableComputer
            )
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(colorScheme == .dark ? Color(red: 0.14, green: 0.14, blue: 0.16) : Color.white)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.04), radius: 8, y: 2)
    }

    private func checklistRow(
        icon: String,
        iconBackground: Color,
        title: String,
        isCompleted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(iconBackground)
                    .frame(width: 28, height: 28)
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.primary)

            Spacer()

            if isCompleted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.primary)
            } else {
                Button(action: action) {
                    Text("Enable")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 0.12, green: 0.45, blue: 0.92))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color(red: 0.12, green: 0.45, blue: 0.92).opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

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
    public let onOpenFromPhone: () -> Void
    public let onOpenFromComputer: () -> Void
    public let onOpenTags: () -> Void
    public let onOpenImport: () -> Void
    public let onOpenMoreFilters: (() -> Void)?
    public let onStartSelect: () -> Void

    public init(
        store: ReaderPodAppStore,
        filter: Binding<LibraryFilterCriteria>,
        sort: Binding<LibrarySortOption>,
        showSortOptions: Bool,
        onOpenFromPhone: @escaping () -> Void = {},
        onOpenFromComputer: @escaping () -> Void = {},
        onOpenTags: @escaping () -> Void = {},
        onOpenImport: @escaping () -> Void = {},
        onOpenMoreFilters: (() -> Void)? = nil,
        onStartSelect: @escaping () -> Void
    ) {
        self.store = store
        self._filter = filter
        self._sort = sort
        self.showSortOptions = showSortOptions
        self.onOpenFromPhone = onOpenFromPhone
        self.onOpenFromComputer = onOpenFromComputer
        self.onOpenTags = onOpenTags
        self.onOpenImport = onOpenImport
        self.onOpenMoreFilters = onOpenMoreFilters
        self.onStartSelect = onStartSelect
    }

    public var body: some View {
        Menu {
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
                } label: {
                    Label("More Filters", systemImage: "line.3.horizontal.decrease.circle")
                }

                Button(action: onOpenTags) {
                    Label("Tags", systemImage: "tag")
                }
            }

            Section("Bulk Actions") {
                Button(action: onOpenImport) {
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

// MARK: - Editorial Publication Monogram & Matter-Style Row (Figma 9:222, 30:1807, 30:1882)

public struct PublicationMonogramView: View {
    public let item: LibraryItemViewModel

    private struct EditorialStyle {
        let background: Color
        let foreground: Color
        let text: String?
        let systemImage: String?
        let fontDesign: Font.Design
        let isItalic: Bool
        let hasLightBorder: Bool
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
                isItalic: false,
                hasLightBorder: false
            )
        }
        if domain.contains("paulgraham.com") {
            return EditorialStyle(
                background: Color(red: 0.91, green: 0.37, blue: 0.09),
                foreground: .white,
                text: "PG",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: false,
                hasLightBorder: false
            )
        }
        if domain.contains("oliverburkeman.com") {
            return EditorialStyle(
                background: Color.white,
                foreground: Color(red: 0.12, green: 0.12, blue: 0.14),
                text: "OB",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: false,
                hasLightBorder: true
            )
        }
        if domain.contains("simonwillison.net") {
            return EditorialStyle(
                background: Color(red: 0.18, green: 0.42, blue: 0.72),
                foreground: .white,
                text: "SW",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: false,
                hasLightBorder: false
            )
        }
        if domain.contains("youtube.com") || domain.contains("youtu.be") || item.sourceType == .youtube {
            return EditorialStyle(
                background: Color(red: 0.96, green: 0.88, blue: 0.12),
                foreground: Color(red: 0.08, green: 0.08, blue: 0.09),
                text: "V",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: true,
                hasLightBorder: false
            )
        }
        if domain.contains("theatlantic.com") {
            return EditorialStyle(
                background: Color(red: 0.72, green: 0.11, blue: 0.14),
                foreground: .white,
                text: "A",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: true,
                hasLightBorder: false
            )
        }
        if domain.contains("stratechery.com") {
            return EditorialStyle(
                background: Color(red: 0.11, green: 0.27, blue: 0.20),
                foreground: .white,
                text: "S",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: false,
                hasLightBorder: false
            )
        }
        if domain.contains("mp.weixin.qq.com") || item.sourceType == .wechat {
            return EditorialStyle(
                background: Color(red: 0.03, green: 0.72, blue: 0.35),
                foreground: .white,
                text: "文",
                systemImage: nil,
                fontDesign: .serif,
                isItalic: false,
                hasLightBorder: false
            )
        }
        if domain.contains("x.com") || domain.contains("twitter.com") || item.sourceType == .xPost || item.sourceType == .xArticle {
            return EditorialStyle(
                background: Color(red: 0.09, green: 0.10, blue: 0.12),
                foreground: .white,
                text: "𝕏",
                systemImage: nil,
                fontDesign: .default,
                isItalic: false,
                hasLightBorder: false
            )
        }
        if item.sourceType == .podcast || domain.contains("podcasts.apple.com") || domain.contains("spotify.com") {
            return EditorialStyle(
                background: Color(red: 0.36, green: 0.24, blue: 0.84),
                foreground: .white,
                text: nil,
                systemImage: "headphones",
                fontDesign: .default,
                isItalic: false,
                hasLightBorder: false
            )
        }

        let cleaned = domain.replacingOccurrences(of: "www.", with: "")
        let primaryLabel = cleaned.split(separator: ".").first.map(String.init) ?? item.title
        let initials = String(primaryLabel.prefix(2)).uppercased()
        return EditorialStyle(
            background: Color.white,
            foreground: Color(red: 0.14, green: 0.14, blue: 0.16),
            text: initials.isEmpty ? "R" : initials,
            systemImage: nil,
            fontDesign: .serif,
            isItalic: false,
            hasLightBorder: true
        )
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(style.background)

            if let systemImage = style.systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(style.foreground)
            } else if let text = style.text {
                Text(text)
                    .font(.system(size: text.count > 1 ? 15 : 19, weight: .bold, design: style.fontDesign))
                    .italic(style.isItalic)
                    .foregroundStyle(style.foreground)
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            }
        }
        .frame(width: 40, height: 40)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(style.hasLightBorder ? 0.10 : 0.05), lineWidth: 0.5)
        )
        .accessibilityHidden(true)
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

    private var formattedDateLabel: String? {
        if let published = item.publishedAt {
            let now = Date()
            let interval = now.timeIntervalSince(published)
            if interval >= 0 && interval < 86_400 {
                let hours = max(1, Int(interval / 3_600))
                return "\(hours)h ago"
            }
            if interval >= 86_400 && interval < 86_400 * 7 {
                let days = Int(interval / 86_400)
                return "\(days)d ago"
            }
            let calendar = Calendar.current
            let pubYear = calendar.component(.year, from: published)
            let curYear = calendar.component(.year, from: now)
            if pubYear == curYear {
                return published.formatted(.dateTime.month(.abbreviated).day(.twoDigits))
            }
            return "\(pubYear)"
        }
        return nil
    }

    private func tagColor(for tag: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.67, green: 0.45, blue: 0.46),
            Color(red: 0.42, green: 0.64, blue: 0.48),
            Color(red: 0.42, green: 0.53, blue: 0.72),
            Color(red: 0.72, green: 0.56, blue: 0.36),
            Color(red: 0.56, green: 0.46, blue: 0.70)
        ]
        let hash = tag.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            PublicationMonogramView(item: item)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if item.accessState == .paywallPreview {
                        Spacer(minLength: 4)
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Preview only")
                    }
                }

                // Metadata line: optional read checkmark / YouTube icon / pin · author · date · reading time
                HStack(spacing: 4) {
                    if item.progressRatio >= 0.95 {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Color(red: 0.22, green: 0.66, blue: 0.36))
                        Text("·")
                            .accessibilityHidden(true)
                    }

                    if item.sourceType == .youtube {
                        Image(systemName: "play.rectangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(red: 0.88, green: 0.16, blue: 0.16))
                    }

                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .accessibilityLabel("Pinned")
                    }

                    Text(item.authorsDisplay)
                        .lineLimit(1)

                    if let dateLabel = formattedDateLabel {
                        Text("·")
                            .accessibilityHidden(true)
                        Text(dateLabel)
                            .lineLimit(1)
                    }

                    Text("·")
                        .accessibilityHidden(true)

                    Text("\(item.estimatedMinutes) min")
                        .lineLimit(1)
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

                // Tag pills + Star + Highlight count badges (Figma 30:1807 & 30:1882)
                if !item.tags.isEmpty || item.isFavorite || highlightCount > 0 {
                    HStack(spacing: 6) {
                        if item.isFavorite {
                            Image(systemName: "star.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Color(red: 0.94, green: 0.72, blue: 0.18))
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
                    }
                    .padding(.top, 2)
                }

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
        if item.isFavorite { parts.append("Favorited") }
        if item.progressRatio >= 0.95 { parts.append("Read") }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Save a Link to Your Queue Modal Alert (Figma 30:2441 & 30:2581)

public struct SaveLinkSheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var urlInput: String = ""
    @State private var xSaveMode: XSaveMode = .post
    @State private var validationError: String?
    @FocusState private var isURLFieldFocused: Bool

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    private var trimmedURL: String {
        urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isXURL: Bool {
        let lower = trimmedURL.lowercased()
        return lower.contains("x.com/") || lower.contains("twitter.com/")
    }

    public var body: some View {
        VStack(spacing: 16) {
            Text("Save a link to your Queue")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)

            // Pill URL Input with inline clear × button
            HStack(spacing: 8) {
                TextField("Enter or paste a URL", text: $urlInput)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isURLFieldFocused)
                    .submitLabel(.done)
                    .onSubmit {
                        attemptSave()
                    }
                    .accessibilityLabel("Article or media URL")

                if !urlInput.isEmpty {
                    Button {
                        urlInput = ""
                        validationError = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, -12)
                    .accessibilityLabel("Clear URL")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 46)
            .background(
                Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08),
                in: Capsule()
            )

            if isXURL {
                Picker("Save Mode", selection: $xSaveMode) {
                    ForEach(XSaveMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            if let validationError {
                Text(validationError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            // Side-by-side [Cancel] & [Save Link] capsule buttons
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    Text("Cancel")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)

                Button {
                    attemptSave()
                } label: {
                    Text("Save Link")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(
                            trimmedURL.isEmpty
                                ? Color.primary.opacity(0.55)
                                : (colorScheme == .dark ? Color.black : Color.white)
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(
                            trimmedURL.isEmpty
                                ? Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09)
                                : Color.primary,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(trimmedURL.isEmpty)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .presentationDetents([.height(260)])
        .presentationDragIndicator(.visible)
        .onAppear {
            isURLFieldFocused = true
        }
    }

    private func attemptSave() {
        var candidate = trimmedURL
        if !candidate.isEmpty && !candidate.contains("://") {
            candidate = "https://\(candidate)"
        }
        if store.saveURL(
            candidate,
            tags: [],
            note: "",
            xSaveMode: isXURL ? xSaveMode : nil
        ) != nil {
            dismiss()
        } else {
            validationError = "Please enter a valid web address."
        }
    }
}

// MARK: - Tags Bottom Sheet (Figma 30:1509 & 30:1595)

private struct QueueTagsSheet: View {
    let availableTags: [String]
    @Binding var selectedTag: String?
    @Binding var noTagsOnly: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Tags")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.primary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    tagChip(title: "No tags", isSelected: noTagsOnly) {
                        noTagsOnly.toggle()
                        if noTagsOnly {
                            selectedTag = nil
                        }
                    }

                    ForEach(availableTags, id: \.self) { tag in
                        tagChip(title: tag, isSelected: selectedTag == tag) {
                            if selectedTag == tag {
                                selectedTag = nil
                            } else {
                                selectedTag = tag
                                noTagsOnly = false
                            }
                        }
                    }
                }
            }

            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tagChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    isSelected ? Color.primary : Color.primary.opacity(0.08),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Import a Library Sheet (Figma 29:1030 & 29:1101)

private struct ImportLibrarySheet: View {
    @State private var hasSent: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Import a library")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.primary)

            Text("Import from Pocket, Instapaper, Readwise, or other services. We support any CSV format as long as one column contains URLs.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                stepRow(1, "We'll email you instructions")
                stepRow(2, "Reply to the email with your CSV")
                stepRow(3, "Your library will import in ~1 hour")
            }
            .padding(.top, 4)

            Spacer()

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    hasSent = true
                }
            } label: {
                Text(hasSent ? "✓ Sent!" : "Email Me Instructions")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Color.primary, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(24)
    }

    private func stepRow(_ number: Int, _ text: String) -> some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(0.08), in: Circle())
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
    }
}

// MARK: - Set Up Link Saving Modal (Figma 30:2044)

private struct SetUpLinkSavingSheet: View {
    let onCompleted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            ReaderPodPalette.surfaceBackground(for: colorScheme)
                .ignoresSafeArea()

            VStack(spacing: 20) {
                Spacer()

                VStack(alignment: .leading, spacing: 10) {
                    Text("Apps")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(["AirDrop", "Messages", "ReaderPod"], id: \.self) { app in
                        HStack(spacing: 10) {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(app == "ReaderPod" ? Color.primary : Color.blue.opacity(0.18))
                                .frame(width: 24, height: 24)
                                .overlay(
                                    Image(systemName: app == "ReaderPod" ? "square.3.layers.3d.top.filled" : "app.fill")
                                        .font(.caption2)
                                        .foregroundStyle(app == "ReaderPod" ? Color(uiColor: .systemBackground) : .blue)
                                )
                            Text(app)
                                .font(.subheadline.weight(app == "ReaderPod" ? .semibold : .regular))
                                .foregroundStyle(.primary)
                            Spacer()
                            if app == "ReaderPod" {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                }
                .padding(18)
                .frame(width: 220)
                .background(
                    colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 14, y: 6)

                Spacer()

                Text("Set up link saving")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.primary)

                VStack(alignment: .leading, spacing: 12) {
                    stepItem(1, "Open the share menu")
                    stepItem(2, "Scroll to the right and tap \"More\"")
                    stepItem(3, "Tap edit, find \"ReaderPod\", tap the + icon")
                }

                HStack(spacing: 12) {
                    ShareLink(item: URL(string: "https://paulgraham.com/read.html")!) {
                        Label("Open Share Menu", systemImage: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(Color.primary, in: Capsule())
                    }

                    Button("Done") {
                        onCompleted()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 92)
                    .frame(height: 52)
                    .background(Color.primary.opacity(0.10), in: Capsule())
                }
                .padding(.top, 10)
            }
            .padding(24)
        }
    }

    private func stepItem(_ number: Int, _ text: String) -> some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(0.08), in: Circle())
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
    }
}

// MARK: - Save From Desktop Copy-Link Modal (Figma 30:364 & 30:400)

private struct SaveFromDesktopSheet: View {
    let onCompleted: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var copied: Bool = false

    private let desktopURL = "web.readerpod.app/o/7JFR53HQ"

    var body: some View {
        ZStack {
            ReaderPodPalette.surfaceBackground(for: colorScheme)
                .ignoresSafeArea()

            VStack(spacing: 18) {
                Spacer()

                // Desktop preview graphic
                VStack(alignment: .leading, spacing: 8) {
                    Text("How to Do Great Work")
                        .font(.system(size: 18, weight: .bold, design: .serif))
                        .foregroundStyle(.primary)
                    Text("Paul Graham · 2023")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Four steps: choose a field, learn enough to get to the frontier, notice gaps, explore promising ones.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )

                Spacer()

                Text("Save from desktop")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.primary)

                Text("Install the browser extension on\nChrome, Safari, or Firefox")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = "https://\(desktopURL)"
                    #endif
                    withAnimation(.easeInOut(duration: 0.2)) {
                        copied = true
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Open this link on your computer:")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(copied ? "Copied!" : desktopURL)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                        }
                        Spacer()
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .background(
                        colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                HStack(spacing: 12) {
                    ShareLink(item: URL(string: "https://\(desktopURL)")!) {
                        Text("Share Link")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(Color.primary, in: Capsule())
                    }

                    Button("Done") {
                        onCompleted()
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 96)
                    .frame(height: 52)
                    .background(Color.primary.opacity(0.10), in: Capsule())
                }
            }
            .padding(24)
        }
    }
}

// MARK: - Send to Kindle Setup Sheet (Figma 29:1422–29:1581)

private struct KindleSetupSheet: View {
    let approvedSender: String
    @Binding var kindleEmail: String
    let onSaved: () -> Void

    @Environment(\.openURL) private var openURL
    @State private var draftEmail: String = ""
    @State private var isSaving: Bool = false
    @State private var showCopiedToast: Bool = false

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(spacing: 26) {
                    // Step 1
                    VStack(spacing: 10) {
                        Text("1. Open Amazon settings")
                            .font(.system(size: 17, weight: .bold))
                        Text("Go to your Amazon \"Manage Your Content and Devices Preferences\" page. Expand \"Personal Documents Settings\" section.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        Button {
                            if let url = URL(string: "https://www.amazon.com/hz/mycd/preferences/myx") {
                                openURL(url)
                            }
                        } label: {
                            Text("Open Amazon Settings")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .background(Color.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                    }

                    // Step 2
                    VStack(spacing: 10) {
                        Text("2. Add approved email sender")
                            .font(.system(size: 17, weight: .bold))
                        Text("This allows us to deliver articles to Kindle on your behalf.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        Button {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = approvedSender
                            #endif
                            showCopiedToast = true
                            Task {
                                try? await Task.sleep(for: .seconds(2))
                                showCopiedToast = false
                            }
                        } label: {
                            Text(approvedSender)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Color(red: 0.12, green: 0.45, blue: 0.92))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity)
                                .background(Color(red: 0.12, green: 0.45, blue: 0.92).opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    // Step 3
                    VStack(spacing: 10) {
                        Text("3. Enter your Kindle email")
                            .font(.system(size: 17, weight: .bold))
                        Text("Find your personal Kindle email address and paste it here.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        TextField("Kindle email", text: $draftEmail)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(.horizontal, 14)
                            .frame(height: 46)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                            )

                        Button {
                            let clean = draftEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard clean.contains("@") else { return }
                            isSaving = true
                            Task {
                                try? await Task.sleep(for: .milliseconds(400))
                                kindleEmail = clean
                                isSaving = false
                                onSaved()
                            }
                        } label: {
                            Group {
                                if isSaving {
                                    ProgressView()
                                        .tint(Color(uiColor: .systemBackground))
                                } else {
                                    Text("Save")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(Color(uiColor: .systemBackground))
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(
                                draftEmail.contains("@") ? Color.primary : Color.primary.opacity(0.35),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isSaving || !draftEmail.contains("@"))
                    }

                    Text("Need help? Visit ReaderPod Help Center for step-by-step Kindle instructions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }
                .padding(24)
            }

            if showCopiedToast {
                DarkStatusToast(message: "Email address copied!")
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear {
            draftEmail = kindleEmail
        }
    }
}

private struct DarkStatusToast: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .background(Color(red: 0.14, green: 0.14, blue: 0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }
}

// MARK: - Sort & Filter Popover (Preserved for InboxListView compatibility)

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

// MARK: - Bulk Action Toolbar & Undo Bar (Figma 29:1350)

public struct BulkActionToolbar: View {
    public let selectedCount: Int
    public let showMoveToQueue: Bool
    public let onMoveToQueue: () -> Void
    public let onTag: () -> Void
    public let onKindle: (() -> Void)?
    public let onArchive: () -> Void
    public let onDelete: () -> Void
    public let onDone: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    public init(
        selectedCount: Int,
        showMoveToQueue: Bool,
        onMoveToQueue: @escaping () -> Void,
        onTag: @escaping () -> Void,
        onKindle: (() -> Void)? = nil,
        onArchive: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onDone: @escaping () -> Void
    ) {
        self.selectedCount = selectedCount
        self.showMoveToQueue = showMoveToQueue
        self.onMoveToQueue = onMoveToQueue
        self.onTag = onTag
        self.onKindle = onKindle
        self.onArchive = onArchive
        self.onDelete = onDelete
        self.onDone = onDone
    }

    public var body: some View {
        HStack(spacing: 18) {
            if showMoveToQueue {
                circularActionButton(
                    systemImage: "square.3.layers.3d.top.filled",
                    label: "Move to Queue",
                    tint: .primary,
                    action: onMoveToQueue
                )
            }

            circularActionButton(
                systemImage: "tag",
                label: "Tag",
                tint: .primary,
                action: onTag
            )

            if let onKindle {
                circularActionButton(
                    systemImage: "book.closed",
                    label: "Send to Kindle",
                    tint: .primary,
                    action: onKindle
                )
            }

            circularActionButton(
                systemImage: "archivebox",
                label: "Archive",
                tint: .primary,
                action: onArchive
            )

            circularActionButton(
                systemImage: "trash",
                label: "Delete",
                tint: .red,
                action: onDelete
            )
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }

    private func circularActionButton(
        systemImage: String,
        label: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(selectedCount == 0 ? tint.opacity(0.35) : tint)
                .frame(width: 48, height: 48)
                .background(
                    colorScheme == .dark
                        ? Color(red: 0.16, green: 0.16, blue: 0.18)
                        : Color.white,
                    in: Circle()
                )
                .overlay(
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .disabled(selectedCount == 0)
        .accessibilityLabel(label)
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
                    .frame(width: 44, height: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -10)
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
