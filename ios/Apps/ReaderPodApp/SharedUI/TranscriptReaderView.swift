import Foundation
import ReaderPodCore
import SwiftUI

/// Timestamped transcript reader for YouTube & Podcast items (`TranscriptSegment` + `trn_v1_*` locator progress),
/// showing speaker labels, track provenance badge, explicit translated-track distinction,
/// and live Cloud AI STT (`POST /v1/reader-audio/audio/transcribe` -> Fish Audio `transcribe-2-pro`).
public struct TranscriptReaderView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var depthLease = ReaderDepthLease()
    @State private var progressBuffer = TranscriptScrollProgressBuffer()
    @State private var isPlaybackFollowSuspended: Bool = false
    @State private var activeLocatorID: String?
    @State private var activeSheet: TranscriptActiveSheet? = nil
    @State private var activeAlert: TranscriptActiveAlert? = nil
    @State private var transcribedSegments: [TranscriptSegment] = []
    @State private var transcribedMetadata: TranscriptMetadata? = nil
    @State private var isTranscribing: Bool = false
    @State private var transcribingStatusMessage: String? = nil
    @State private var hasReceivedStreamedSegment: Bool = false
    @State private var isSourceUntranscribable: Bool = false
    @State private var untranscribableReason: String? = nil
    @State private var transcriptionTask: Task<Void, Never>? = nil
    @State private var isConfirmingDelete: Bool = false
    @State private var toastState: TranscriptToastState? = nil
    @State private var completedExtractionItemID: String? = nil

    private struct TranscriptToastState: Equatable {
        let id = UUID()
        let icon: String
        let message: String
        let undoTitle: String?
        let restoresState: Bool
    }

    private static var transcribeEndpointURL: URL {
        LiveServicesManager.apiBaseURL.appendingPathComponent("reader-audio/audio/transcribe")
    }

    private enum TranscriptActiveSheet: Identifiable {
        case safari(URL)
        case audioPlayer
        case folio
        case editTags

        var id: String {
            switch self {
            case .safari(let url): return "safari-\(url.absoluteString)"
            case .audioPlayer: return "audioPlayer"
            case .folio: return "folio"
            case .editTags: return "editTags"
            }
        }
    }

    private enum TranscriptActiveAlert: Identifiable {
        case authRequired(String)
        case sttFailed(String)
        case untranscribable(String)
        case unableToOpenPage(String)

        var id: String {
            switch self {
            case .authRequired(let message): return "auth-\(message)"
            case .sttFailed(let message): return "stt-\(message)"
            case .untranscribable(let message): return "untranscribable-\(message)"
            case .unableToOpenPage(let message): return "invalidURL-\(message)"
            }
        }

        var title: String {
            switch self {
            case .authRequired: return String(localized: "Sign In Required")
            case .sttFailed: return String(localized: "Transcription Failed")
            case .untranscribable: return String(localized: "Transcript Unavailable")
            case .unableToOpenPage: return String(localized: "Unable to Open Page")
            }
        }

        var message: String {
            switch self {
            case .authRequired(let message),
                 .sttFailed(let message),
                 .untranscribable(let message),
                 .unableToOpenPage(let message):
                return message
            }
        }
    }

    private var liveItem: LibraryItemViewModel {
        store.resolvedLibraryItem(for: item)
    }

    private var displayedSegments: [TranscriptSegment] {
        if !transcribedSegments.isEmpty {
            return transcribedSegments
        }
        return liveItem.transcriptSegments
    }

    private var displayedMetadata: TranscriptMetadata? {
        transcribedMetadata ?? liveItem.transcriptMetadata
    }

    private var hasDirectAudioStream: Bool {
        AudioPlayerController.directAudioStreamURL(for: liveItem) != nil
    }

    private var hasValidCanonicalURL: Bool {
        guard let url = URL(string: liveItem.canonicalURL),
              let scheme = url.scheme?.lowercased() else {
            return false
        }
        return scheme == "http" || scheme == "https"
    }

    private var isPlayingThisAudioItem: Bool {
        store.isSameReconciledItem(store.audioPlayer.activeItem?.id, liveItem.id) && store.audioPlayer.isPlaying
    }

    public init(item: LibraryItemViewModel, store: ReaderPodAppStore) {
        self.item = item
        self.store = store
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    transcriptHeader

                    if liveItem.accessState != .publicFull && liveItem.accessState != .authorizedFull {
                        AccessStateBannerView(
                            accessState: liveItem.accessState,
                            fallbackReason: liveItem.fallbackReason,
                            onOpenOriginal: { openOriginalInSafari() }
                        )
                    }

                    if let metadata = displayedMetadata, metadata.isTranslatedTrack {
                        translatedTrackNotice(metadata: metadata)
                    }

                    if displayedSegments.isEmpty {
                        let realNotes = liveItem.blocks.filter {
                            !$0.plainText.hasPrefix("Queued for extraction")
                                && !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        }
                        if !realNotes.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Episode Notes")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                ForEach(realNotes) { block in
                                    Text(block.plainText)
                                        .font(.body)
                                        .foregroundStyle(.secondary)
                                        .lineSpacing(4)
                                }
                            }
                            .padding(.vertical, 8)

                            Divider()
                        }

                        if isSourceUntranscribable {
                            untranscribableStatusCard
                        } else {
                            ContentUnavailableView {
                                Label("No Transcript Yet", systemImage: "captions.bubble")
                            } description: {
                                Text("Create a searchable transcript to read along or jump to any moment.")
                            } actions: {
                                VStack(spacing: 12) {
                                    transcribeButton(title: "Transcribe", prominent: true)

                                    Button("Open in Safari") {
                                        openOriginalInSafari()
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(.vertical, 16)
                        }
                    } else {
                        ForEach(displayedSegments) { segment in
                            TranscriptSegmentRow(
                                segment: segment,
                                isSelected: activeLocatorID == segment.locatorID,
                                onSelect: {
                                    selectSegment(segment)
                                }
                            )
                            .id(segment.locatorID)
                            .onAppear {
                                // Buffer only (no GRDB write); flushed on scroll idle / disappear / background.
                                progressBuffer.noteVisible(segment.locatorID)
                            }
                            .onDisappear {
                                progressBuffer.noteHidden(segment.locatorID)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                depthLease.acquire(store: store)
                depthLease.updateItem(liveItem, in: store)
                if let savedLocator = liveItem.progressLocatorID {
                    activeLocatorID = savedLocator
                    proxy.scrollTo(savedLocator, anchor: .top)
                }
            }
            .onDisappear {
                flushScrollProgress()
                depthLease.release(isShowingAuthorDetail: false, hasPushedSimilar: false)
                cancelTranscription()
            }
            .onScrollPhaseChange { _, newPhase in
                switch newPhase {
                case .interacting:
                    // The reader grabbed the list: stop playback-follow from fighting the finger.
                    if isPlayingThisAudioItem, !isPlaybackFollowSuspended {
                        isPlaybackFollowSuspended = true
                    }
                case .idle:
                    flushScrollProgress()
                default:
                    break
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { flushScrollProgress() }
            }
            .task(id: liveItem.id) {
                let currentID = liveItem.id
                if let completed = completedExtractionItemID, store.isSameReconciledItem(completed, currentID) {
                    depthLease.updateItem(liveItem, in: store)
                    return
                }
                isSourceUntranscribable = false
                untranscribableReason = nil
                await store.ensureExtractedIfPlaceholder(for: currentID)
                completedExtractionItemID = currentID
            }
            .onChange(of: store.audioPlayer.activeLocatorID) { _, newLocator in
                guard store.isSameReconciledItem(store.audioPlayer.activeItem?.id, liveItem.id), let newLocator else { return }
                activeLocatorID = newLocator
                // Resume follow automatically once the spoken segment is back on screen.
                if isPlaybackFollowSuspended, progressBuffer.isVisible(newLocator) {
                    isPlaybackFollowSuspended = false
                }
                if store.audioPlayer.isPlaying, !isPlaybackFollowSuspended {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(newLocator, anchor: .center)
                    }
                }
            }
            .onChange(of: isPlayingThisAudioItem) { _, isPlaying in
                if !isPlaying { isPlaybackFollowSuspended = false }
            }
            .overlay(alignment: .bottom) {
                if isPlaybackFollowSuspended, isPlayingThisAudioItem, let locator = store.audioPlayer.activeLocatorID {
                    Button {
                        isPlaybackFollowSuspended = false
                        withAnimation(.easeInOut(duration: 0.3)) {
                            proxy.scrollTo(locator, anchor: .center)
                        }
                    } label: {
                        contentCapsuleStyle(prominent: true) {
                            Label("Follow Audio", systemImage: "arrow.down.to.line")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 12)
                    .transition(.opacity)
                    .accessibilityIdentifier("transcript.followAudio")
                }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .safari(let url):
                    SafariFallbackView(url: url)
                        .ignoresSafeArea()
                case .audioPlayer:
                    FullAudioPlayerSheet(
                        controller: store.audioPlayer,
                        onSelectLocator: { locatorID in
                            activeLocatorID = locatorID
                            withAnimation(.easeInOut(duration: 0.3)) {
                                proxy.scrollTo(locatorID, anchor: .center)
                            }
                        }
                    )
                case .folio:
                    FolioSheetView(
                        item: liveItem,
                        store: store,
                        selectedBlock: nil,
                        initialPrompt: nil,
                        onJumpToLocator: { locatorID in
                            activeLocatorID = locatorID
                            withAnimation(.easeInOut(duration: 0.3)) {
                                proxy.scrollTo(locatorID, anchor: .center)
                            }
                        }
                    )
                case .editTags:
                    AddTagsSheetView(
                        itemTitle: liveItem.title,
                        existingTags: liveItem.tags,
                        suggestedTags: store.allTags,
                        onSave: { store.setTags($0, for: liveItem.id) }
                    )
                }
            }
        }
        .background(Color(.systemBackground))
        .navigationTitle(liveItem.sourceType == .podcast ? "Podcast Transcript" : "Video Transcript")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    let willFavorite = !liveItem.isFavorite
                    store.toggleFavorite(liveItem.id)
                    showToast(
                        icon: willFavorite ? "star.fill" : "star.slash",
                        message: willFavorite
                            ? String(localized: "Favorited")
                            : String(localized: "Removed from Favorites")
                    )
                } label: {
                    Label(
                        liveItem.isFavorite ? "Remove Favorite" : "Favorite",
                        systemImage: liveItem.isFavorite ? "star.fill" : "star"
                    )
                }

                Button {
                    archiveCurrentItem()
                } label: {
                    Label(
                        liveItem.state == .archive ? "Move to Queue" : "Archive",
                        systemImage: liveItem.state == .archive ? "bookmark" : "archivebox"
                    )
                }

                Menu {
                    Button {
                        activeSheet = .folio
                    } label: {
                        Label("Ask Folio", systemImage: "bubble.left")
                    }

                    Button {
                        openOriginalInSafari()
                    } label: {
                        Label("Open Original", systemImage: "safari")
                    }

                    if store.items.contains(where: { $0.id == liveItem.id }) {
                        Divider()

                        Button {
                            activeSheet = .editTags
                        } label: {
                            Label("Edit Tags", systemImage: "tag")
                        }

                        Button(role: .destructive) {
                            isConfirmingDelete = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.medium))
                }
                .accessibilityLabel("More transcript options")
            }
        }
        .overlay(alignment: .bottom) {
            ZStack(alignment: .bottom) {
                if let toast = toastState {
                    DiscoverDarkToastBar(
                        systemImage: toast.icon,
                        message: toast.message,
                        undoTitle: toast.undoTitle,
                        onUndo: toast.restoresState ? {
                            store.performUndo()
                            withAnimation(.snappy) {
                                toastState = nil
                            }
                        } : nil,
                        onDismiss: {
                            withAnimation(.snappy) {
                                toastState = nil
                            }
                        }
                    )
                    .padding(.horizontal, 16)
                    .padding(.bottom, store.audioPlayer.hasActiveSession ? 82 : 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: toastState)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if store.audioPlayer.hasActiveSession {
                AudioMiniPlayerView(controller: store.audioPlayer) {
                    activeSheet = .audioPlayer
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
        }
        .alert(
            activeAlert?.title ?? "",
            isPresented: Binding(
                get: { activeAlert != nil },
                set: { if !$0 { activeAlert = nil } }
            ),
            presenting: activeAlert
        ) { alert in
            switch alert {
            case .authRequired:
                Button("Sign In") {
                    activeAlert = nil
                    activeSheet = nil
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(350))
                        NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                    }
                }
                Button("Cancel", role: .cancel) {
                    activeAlert = nil
                }
            case .sttFailed:
                Button("Retry") {
                    activeAlert = nil
                    startTranscription()
                }
                if hasValidCanonicalURL {
                    Button("Open Original") {
                        activeAlert = nil
                        openOriginalInSafari()
                    }
                }
                Button("Cancel", role: .cancel) {
                    activeAlert = nil
                }
            case .untranscribable:
                if hasValidCanonicalURL {
                    Button("Open Original") {
                        activeAlert = nil
                        openOriginalInSafari()
                    }
                }
                Button("OK", role: .cancel) {
                    activeAlert = nil
                }
            case .unableToOpenPage:
                Button("OK", role: .cancel) {
                    activeAlert = nil
                }
            }
        } message: { alert in
            Text(alert.message)
        }
        .alert(
            "Delete item?",
            isPresented: $isConfirmingDelete
        ) {
            Button("Delete", role: .destructive) {
                store.deleteItem(liveItem.id)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes this item from your library.")
        }
    }

    private var untranscribableStatusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "captions.bubble")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Transcript unavailable for this source")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text(
                        untranscribableReason
                            ?? String(localized: "This source doesn't provide captions or a direct audio stream.")
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            if hasValidCanonicalURL {
                Button {
                    openOriginalInSafari()
                } label: {
                    Label("Open Original", systemImage: "safari")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.systemBackground)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(DesignTokens.Colors.textPrimary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.vertical, 8)
        .accessibilityIdentifier("transcript.untranscribableCard")
    }

    private func archiveCurrentItem() {
        let targetState: LibraryState = liveItem.state == .archive ? .queue : .archive
        store.moveItem(liveItem.id, to: targetState)
        showToast(
            icon: "archivebox.fill",
            message: targetState == .archive ? String(localized: "Archived") : String(localized: "Moved to Queue"),
            undoTitle: String(localized: "Undo"),
            restoresState: true
        )
    }

    private func showToast(
        icon: String,
        message: String,
        undoTitle: String? = nil,
        restoresState: Bool = false
    ) {
        let next = TranscriptToastState(
            icon: icon,
            message: message,
            undoTitle: undoTitle,
            restoresState: restoresState
        )
        withAnimation(.snappy) {
            toastState = next
        }
        let dwellSeconds: Double = undoTitle != nil ? 5.0 : 2.4
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(dwellSeconds))
            if toastState == next {
                withAnimation(.snappy) {
                    toastState = nil
                }
            }
        }
    }

    private func openOriginalInSafari() {
        guard let url = URL(string: liveItem.canonicalURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            activeAlert = .unableToOpenPage(String(localized: "Original link unavailable."))
            return
        }
        activeSheet = .safari(url)
    }

    private var transcriptHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(liveItem.title)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            let bylineMode = ReaderHeaderBylinePolicy.decide(
                rawAuthors: liveItem.authors,
                resolvedProfileDisplayName: nil,
                isPersonalSiteProfile: false,
                publisherDisplayName: liveItem.effectivePublisherDisplayName,
                publisherDomain: liveItem.effectivePublisherDomain,
                showsPublicationMasthead: false
            )
            HStack(spacing: DesignTokens.Spacing.sm) {
                if case .author(let displayName) = bylineMode {
                    Text(displayName)
                    if liveItem.shouldDisplayReadingTime {
                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                    }
                }
                if liveItem.shouldDisplayReadingTime {
                    Text("\(liveItem.estimatedMinutes) min")
                }
            }
            .font(DesignTokens.Typography.subheadline)
            .foregroundStyle(.secondary)

            if let metadata = displayedMetadata {
                let audioLangName = LanguagePreferences.displayName(for: metadata.audioLanguage)
                let transcriptLangName = LanguagePreferences.displayName(for: metadata.transcriptLanguage)
                let captionText = metadata.isTranslatedTrack
                    ? String(localized: "\(metadata.sourceKind.badgeLabel) · \(transcriptLangName) (from \(audioLangName))")
                    : "\(metadata.sourceKind.badgeLabel) · \(transcriptLangName)"
                Label(captionText, systemImage: "captions.bubble")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(captionText)
            }

            if hasDirectAudioStream {
                HStack(spacing: 10) {
                    Button {
                        toggleAudioPlayback()
                    } label: {
                        contentCapsuleStyle(prominent: isPlayingThisAudioItem) {
                            Label(
                                isPlayingThisAudioItem ? "Pause Audio" : "Play Audio",
                                systemImage: isPlayingThisAudioItem ? "pause.fill" : "play.fill"
                            )
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 4)
            }

            Divider()
                .padding(.top, 4)
        }
    }

    @ViewBuilder
    private func transcribeButton(title: LocalizedStringKey, prominent: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                startTranscription()
            } label: {
                contentCapsuleStyle(prominent: prominent) {
                    HStack(spacing: 8) {
                        if isTranscribing {
                            ProgressView()
                                .controlSize(.small)
                                .tint(prominent ? Color(uiColor: .systemBackground) : Color.primary)
                            Text(transcribingStatusMessage ?? String(localized: "Transcribing…"))
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } else {
                            Image(systemName: "waveform.and.magnifyingglass")
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isTranscribing)

            if isTranscribing {
                Button {
                    cancelTranscription()
                } label: {
                    Text("Cancel")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel transcription")
            }
        }
    }

    @ViewBuilder
    private func contentCapsuleStyle<Content: View>(
        prominent: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if prominent {
            content()
                .foregroundStyle(DesignTokens.Colors.systemBackground)
                .background(DesignTokens.Colors.textPrimary, in: Capsule())
        } else {
            content()
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .readerPodGroupedCapsule()
        }
    }

    private func startTranscription() {
        guard TranscriptReusePolicy.canStartTranscription(
            existingSegmentCount: displayedSegments.count,
            isTranscribing: isTranscribing
        ) else { return }
        transcriptionTask?.cancel()
        transcriptionTask = Task { @MainActor in
            await transcribeWithCloudSTT()
            transcriptionTask = nil
        }
    }

    private func cancelTranscription() {
        transcriptionTask?.cancel()
        transcriptionTask = nil
        isTranscribing = false
        transcribingStatusMessage = nil
        hasReceivedStreamedSegment = false
    }

    private func toggleAudioPlayback() {
        if store.audioPlayer.activeItem?.id == liveItem.id {
            store.audioPlayer.togglePlayPause()
        } else {
            store.audioPlayer.startListening(item: liveItem, startingAtLocatorID: activeLocatorID)
        }
    }

    static func isYouTubeURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return host == "youtube.com"
            || host.hasSuffix(".youtube.com")
            || host == "youtube-nocookie.com"
            || host.hasSuffix(".youtube-nocookie.com")
            || host == "youtu.be"
            || host.hasSuffix(".youtu.be")
    }

    static func parseCaptionBlocksToSegments(_ blocks: [ContentBlock]) -> [TranscriptSegment] {
        var entries: [(startMS: Int, text: String)] = []
        let timestampRegex = /^\[(?:(\d+):)?(\d{1,2}):(\d{2})\]\s*([\s\S]+)$/
        for block in blocks {
            let trimmed = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let match = trimmed.firstMatch(of: timestampRegex) else { continue }
            let hours = match.output.1.flatMap { Int($0) } ?? 0
            let minutes = Int(match.output.2) ?? 0
            let seconds = Int(match.output.3) ?? 0
            let text = String(match.output.4).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let startMS = max(0, (hours * 3600 + minutes * 60 + seconds) * 1000)
            entries.append((startMS: startMS, text: text))
        }
        return entries.enumerated().map { idx, entry in
            let nextStartMS = (idx + 1 < entries.count) ? entries[idx + 1].startMS : (entry.startMS + 15_000)
            let endMS = max(entry.startMS, nextStartMS)
            return TranscriptSegment(
                locatorID: "trn_v1_yt_\(idx + 1)",
                startMS: entry.startMS,
                endMS: endMS,
                speaker: nil,
                text: entry.text
            )
        }
    }

    @MainActor
    private func applyTranscribedSegments(_ segments: [TranscriptSegment], metadata: TranscriptMetadata) {
        if let idx = store.items.firstIndex(where: { $0.id == liveItem.id }),
           TranscriptReusePolicy.shouldPreserveExistingTranscript(
               existingSegmentCount: store.items[idx].transcriptSegments.count
           ) {
            return
        }
        isSourceUntranscribable = false
        untranscribableReason = nil
        transcribedSegments = segments
        transcribedMetadata = metadata
        if let idx = store.items.firstIndex(where: { $0.id == liveItem.id }) {
            store.items[idx].transcriptSegments = segments
            store.items[idx].transcriptMetadata = metadata
            let updated = store.items[idx]
            store.persist(updated, includeContent: true)
            if store.audioPlayer.activeItem?.id == liveItem.id {
                store.audioPlayer.activeItem = updated
            }
        }
    }

    @MainActor
    private func transcribeWithCloudSTT() async {
        guard TranscriptReusePolicy.canStartTranscription(
            existingSegmentCount: displayedSegments.count,
            isTranscribing: isTranscribing
        ) else { return }
        let rawURLString = liveItem.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedURL = URL(string: rawURLString),
              let scheme = parsedURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            isSourceUntranscribable = true
            untranscribableReason = String(localized: "This source doesn't have a playable audio URL.")
            activeAlert = .untranscribable(String(localized: "This source doesn't have a valid audio URL for transcription."))
            return
        }

        isTranscribing = true
        transcribingStatusMessage = String(localized: "Fetching episode audio…")
        hasReceivedStreamedSegment = false
        defer {
            isTranscribing = false
            transcribingStatusMessage = nil
            hasReceivedStreamedSegment = false
        }

        // Never send a YouTube HTML watch page to Fish Audio ASR; fetch captions instead.
        if Self.isYouTubeURL(parsedURL) || (liveItem.sourceType == .youtube && !LiveWebArticleExtractor.isDirectAudioURL(parsedURL)) {
            transcribingStatusMessage = String(localized: "Loading YouTube captions…")
            var captionSegments: [TranscriptSegment] = []
            if case .success(let extracted) = await LiveWebArticleExtractor.fetchAndExtractResult(url: parsedURL) {
                if Task.isCancelled { return }
                captionSegments = Self.parseCaptionBlocksToSegments(extracted.blocks)
            }
            if Task.isCancelled { return }
            if captionSegments.isEmpty {
                captionSegments = Self.parseCaptionBlocksToSegments(liveItem.blocks)
            }
            guard !captionSegments.isEmpty else {
                let reason = String(localized: "Captions aren't available for this YouTube video. Cloud audio transcription requires a direct audio stream (such as a podcast MP3 or M4A) rather than a YouTube webpage.")
                isSourceUntranscribable = true
                untranscribableReason = reason
                activeAlert = .untranscribable(reason)
                return
            }
            let detectedLang = LanguagePreferences.detectArticleLanguage(
                title: liveItem.title,
                blocks: captionSegments.prefix(5).enumerated().map { idx, seg in
                    ContentBlock(locatorID: seg.locatorID, position: idx, blockType: "paragraph", plainText: seg.text)
                }
            )
            let metadata = TranscriptMetadata(
                audioLanguage: detectedLang,
                transcriptLanguage: detectedLang,
                sourceKind: .manualCaption,
                isTranslatedTrack: false
            )
            applyTranscribedSegments(captionSegments, metadata: metadata)
            return
        }

        var resolvedAudioURL = AudioPlayerController.directAudioStreamURL(for: liveItem)
        if resolvedAudioURL == nil,
           let host = parsedURL.host?.lowercased(),
           host.contains("podcasts.apple.com"),
           case .success(let extracted) = await LiveWebArticleExtractor.fetchAndExtractResult(url: parsedURL) {
            if Task.isCancelled { return }
            resolvedAudioURL = extracted.audioStreamURL
        }
        guard let directAudioURL = resolvedAudioURL else {
            let reason = String(localized: "This link isn't a direct audio file. Cloud audio transcription requires a direct podcast or audio stream URL (such as MP3 or M4A).")
            isSourceUntranscribable = true
            untranscribableReason = reason
            activeAlert = .untranscribable(reason)
            return
        }

        let bearerToken: String
        do {
            guard let token = try await ClerkAuthTokenProvider().bearerToken(), !token.isEmpty else {
                activeAlert = .authRequired(String(localized: "Please sign in to transcribe audio."))
                return
            }
            bearerToken = token
        } catch {
            activeAlert = .authRequired(String(localized: "Please sign in to transcribe audio."))
            return
        }

        let previousSegments = transcribedSegments

        let sttResult = await CloudSTTClient.transcribeStream(
            endpointURL: Self.transcribeEndpointURL,
            audioURL: directAudioURL,
            language: displayedMetadata?.audioLanguage,
            verbatim: false,
            bearerToken: bearerToken,
            onStatus: { update in
                if let elapsed = update.elapsedSeconds, elapsed >= 5 {
                    transcribingStatusMessage = String(localized: "\(update.message) (\(Int(elapsed))s)")
                } else {
                    transcribingStatusMessage = update.message
                }
            },
            onSegment: { segment in
                let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                let nextIndex = hasReceivedStreamedSegment ? transcribedSegments.count + 1 : 1
                let converted = TranscriptSegment(
                    locatorID: "trn_v1_stt_\(nextIndex)",
                    startMS: segment.startMS,
                    endMS: segment.endMS,
                    speaker: segment.speaker,
                    text: trimmed
                )
                if !hasReceivedStreamedSegment {
                    hasReceivedStreamedSegment = true
                    transcribedSegments = [converted]
                } else {
                    transcribedSegments.append(converted)
                }
            }
        )

        if Task.isCancelled {
            transcribedSegments = previousSegments
            return
        }

        switch sttResult {
        case .failure(let error):
            transcribedSegments = previousSegments
            switch error {
            case .cancelled:
                return
            case .authRequired:
                activeAlert = .authRequired(String(localized: "Your session expired. Please sign in to transcribe audio."))
            case .audioTooLong:
                activeAlert = .untranscribable(
                    String(localized: "This recording exceeds the 60-minute single-file transcription limit.")
                )
            case .requestTooLarge:
                activeAlert = .untranscribable(
                    String(localized: "This audio file exceeds the 60 MB single-file transcription limit.")
                )
            case .invalidAudio:
                activeAlert = .sttFailed(
                    String(localized: "This audio stream couldn't be decoded for transcription. Please open the original source.")
                )
            case .emptyTranscript:
                activeAlert = .sttFailed(String(localized: "No speech was detected in this audio. Please try again."))
            case .networkFailed:
                activeAlert = .sttFailed(String(localized: "Couldn't transcribe this audio. Check your connection and try again."))
            case .serverError(_, let message):
                let detail = message?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedMessage = detail.flatMap { $0.isEmpty ? nil : $0 }
                    ?? String(localized: "Couldn't transcribe this audio. Please try again.")
                activeAlert = .sttFailed(resolvedMessage)
            }
            return

        case .success(let decoded):
            var parsedSegments: [TranscriptSegment] = []
            for (index, seg) in decoded.segments.enumerated() {
                let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                parsedSegments.append(
                    TranscriptSegment(
                        locatorID: "trn_v1_stt_\(index + 1)",
                        startMS: seg.startMS,
                        endMS: seg.endMS,
                        speaker: seg.speaker,
                        text: trimmed
                    )
                )
            }

            if parsedSegments.isEmpty {
                let fullText = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fullText.isEmpty {
                    let durationMS = max(0, Int((decoded.durationSeconds ?? 0) * 1000))
                    parsedSegments = [
                        TranscriptSegment(
                            locatorID: "trn_v1_stt_1",
                            startMS: 0,
                            endMS: durationMS,
                            speaker: nil,
                            text: fullText
                        )
                    ]
                }
            }

            guard !parsedSegments.isEmpty else {
                transcribedSegments = previousSegments
                activeAlert = .sttFailed(String(localized: "No speech was detected in this audio. Please try again."))
                return
            }

            let resolvedLang = decoded.language?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false
                ? (decoded.language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "en")
                : "en"
            let metadata = TranscriptMetadata(
                audioLanguage: resolvedLang,
                transcriptLanguage: resolvedLang,
                sourceKind: .stt,
                isTranslatedTrack: false
            )

            applyTranscribedSegments(parsedSegments, metadata: metadata)
        }
    }

    private func translatedTrackNotice(metadata: TranscriptMetadata) -> some View {
        let targetName = LanguagePreferences.displayName(for: metadata.transcriptLanguage)
        let sourceName = LanguagePreferences.displayName(for: metadata.audioLanguage)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "globe")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Translated into \(targetName) from \(sourceName) audio.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func selectSegment(_ segment: TranscriptSegment) {
        activeLocatorID = segment.locatorID
        if let index = displayedSegments.firstIndex(where: { $0.locatorID == segment.locatorID }) {
            let ratio = Double(index + 1) / Double(max(displayedSegments.count, 1))
            store.updateReadingProgress(itemID: liveItem.id, locatorID: segment.locatorID, ratio: ratio)
        }
        if hasDirectAudioStream {
            if store.audioPlayer.activeItem?.id == liveItem.id {
                store.audioPlayer.seek(to: Double(max(0, segment.startMS)) / 1000.0)
            } else {
                store.audioPlayer.startListening(item: liveItem, startingAtLocatorID: segment.locatorID)
            }
        }
    }

    /// Persists the furthest visible segment at most once per scroll-idle / disappear /
    /// background transition instead of writing GRDB from every row's `onAppear`.
    private func flushScrollProgress() {
        let visible = progressBuffer.drainVisible()
        guard !isPlayingThisAudioItem, !visible.isEmpty else { return }
        let segments = displayedSegments
        guard let index = segments.lastIndex(where: { visible.contains($0.locatorID) }) else { return }
        let ratio = Double(index + 1) / Double(max(segments.count, 1))
        if ratio > liveItem.progressRatio {
            store.updateReadingProgress(itemID: liveItem.id, locatorID: segments[index].locatorID, ratio: ratio)
        }
    }
}

/// Non-observable visible-row ledger so row `onAppear` never invalidates the view or touches GRDB.
@MainActor
final class TranscriptScrollProgressBuffer {
    private var visibleLocatorIDs: Set<String> = []
    private var hasPendingChange = false

    func noteVisible(_ locatorID: String) {
        if visibleLocatorIDs.insert(locatorID).inserted { hasPendingChange = true }
    }

    func noteHidden(_ locatorID: String) {
        visibleLocatorIDs.remove(locatorID)
    }

    func isVisible(_ locatorID: String) -> Bool {
        visibleLocatorIDs.contains(locatorID)
    }

    /// Returns the currently visible locators when new rows appeared since the last flush.
    func drainVisible() -> Set<String> {
        guard hasPendingChange else { return [] }
        hasPendingChange = false
        return visibleLocatorIDs
    }
}

private struct TranscriptSegmentRow: View {
    let segment: TranscriptSegment
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(formatTimestamp(ms: segment.startMS))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

                    if let speaker = segment.speaker, !speaker.isEmpty {
                        Text(speaker)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                    }
                }

                Text(segment.text)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.08) : Color.clear,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(voiceOverLabel)
    }

    private var voiceOverLabel: String {
        let timestamp = formatTimestamp(ms: segment.startMS)
        if let speaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
            return "\(timestamp), \(speaker), \(segment.text)"
        }
        return "\(timestamp), \(segment.text)"
    }

    private func formatTimestamp(ms: Int) -> String {
        let totalSeconds = max(ms / 1000, 0)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

#Preview {
    NavigationStack {
        TranscriptReaderView(
            item: ReaderPodAppStore.sampleItems[1],
            store: ReaderPodAppStore()
        )
    }
}
