import Foundation
import ReaderPodCore
import SwiftUI

/// Episode reading and time-based playback are independent. Transcript availability is shared with the player.
public struct TranscriptReaderView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore

    @Environment(\.dismiss) private var dismiss

    @State private var savedPreview: LibraryItemViewModel?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var followsPlayhead = true
    @State private var activeLocatorID: String?
    @State private var activeSheet: TranscriptActiveSheet? = nil
    @State private var activeAlert: TranscriptActiveAlert? = nil
    @State private var isConfirmingDelete: Bool = false
    @State private var toastState: TranscriptToastState? = nil

    private struct TranscriptToastState: Equatable {
        let id = UUID()
        let icon: String
        let message: String
        let undoTitle: String?
        let restoresState: Bool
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
        case unableToOpenPage(String)
        var id: String { message }
        var title: String { "Unable to Open Page" }
        var message: String {
            switch self { case .unableToOpenPage(let reason): return reason }
        }
    }

    private var liveItem: LibraryItemViewModel {
        store.resolvedLibraryItem(for: savedPreview ?? item)
    }

    private var displayedSegments: [TranscriptSegment] {
        liveItem.hasUsableTranscript ? liveItem.transcriptSegments : []
    }

    private var displayedMetadata: TranscriptMetadata? {
        liveItem.hasUsableTranscript ? liveItem.transcriptMetadata : nil
    }

    private var isSaved: Bool { store.items.contains(where: { $0.id == liveItem.id }) }

    private func saveEpisode() {
        var candidate = liveItem
        if !displayedSegments.isEmpty {
            candidate.transcriptSegments = displayedSegments
            candidate.transcriptMetadata = displayedMetadata
        }
        let saved = store.savePreviewItemToQueue(candidate, suppressBanner: true)
        guard store.items.contains(where: { $0.id == saved.id }) else {
            showToast(icon: "exclamationmark.triangle", message: "Couldn’t save this episode.")
            return
        }
        if store.audioPlayer.canSeekRecording(liveItem), liveItem.sameEpisode(as: saved) {
            store.audioPlayer.activeItem = saved
        }
        savedPreview = saved
        showToast(icon: "bookmark.fill", message: saved.queueCaptureMessage)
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

    private var playingCue: String? {
        store.audioPlayer.canSeekRecording(liveItem) ? store.audioPlayer.activeLocatorID : nil
    }

    private var isPlayingThisAudioItem: Bool {
        store.audioPlayer.canSeekRecording(liveItem) && store.audioPlayer.isPlaying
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
                    SharedLinkDeliveryNotice(store: store, item: liveItem)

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
                        EpisodeTranscriptPanel(item: liveItem, store: store)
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

                    } else {
                        let shown = liveItem
                        let player = store.audioPlayer
                        let actionEpoch = store.relatedSession?.epoch
                        let generation = player.recordingGeneration
                        let current = playingCue
                        ForEach(displayedSegments) { segment in
                            let action = player.cueAction(segment, in: shown)
                            TranscriptSegmentRow(segment: segment, isSelected: current == segment.locatorID,
                                                 action: action) {
                                guard let action, let actionEpoch, actionEpoch == store.relatedSession?.epoch else { return }
                                followsPlayhead = true
                                player.activateCue(segment, displayed: shown, current: liveItem,
                                                   generation: generation, action: action)
                            }
                            .id(segment.locatorID)
                        }
                    }
                }
                .padding(.horizontal, typeSize.isAccessibilitySize ? 12 : 20)
                .padding(.vertical, 24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                store.activeReaderDepth += 1
                if let savedLocator = liveItem.progressLocatorID {
                    activeLocatorID = savedLocator
                    proxy.scrollTo(savedLocator, anchor: .top)
                }
            }
            .onDisappear {
                store.activeReaderDepth = max(0, store.activeReaderDepth - 1)
            }
            .task(id: liveItem.id) {
                let jump = store.pendingJumpLocatorID
                if jump != nil { store.pendingJumpLocatorID = nil }
                let loadingID = liveItem.id
                let resumeAfterLoad = displayedSegments.isEmpty
                if isSaved { await store.ensureExtractedIfPlaceholder(for: loadingID) }
                guard !Task.isCancelled, liveItem.id == loadingID, jump != nil || resumeAfterLoad,
                      let target = jump ?? liveItem.progressLocatorID,
                      displayedSegments.contains(where: { $0.locatorID == target }) else { return }
                activeLocatorID = target
                proxy.scrollTo(target, anchor: .top)
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { followsPlayhead = false }
            }
            .onChange(of: playingCue) { _, newLocator in
                activeLocatorID = newLocator
                guard let newLocator, followsPlayhead, !voiceOverEnabled else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                    proxy.scrollTo(newLocator, anchor: .center)
                }
            }
            .onChange(of: store.relatedSession?.epoch) { _, _ in activeLocatorID = nil }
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
        .navigationTitle(liveItem.sourceType == .podcast ? "Podcast" : "Video")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if isSaved {
                    Button {
                        let willFavorite = !liveItem.isFavorite
                        store.toggleFavorite(liveItem.id)
                        showToast(
                            icon: willFavorite ? "star.fill" : "star.slash",
                            message: willFavorite ? "Favorited" : "Removed from Favorites"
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
                            systemImage: liveItem.state == .archive ? "books.vertical" : "archivebox"
                        )
                    }

                } else if hasValidCanonicalURL {
                    Button(action: saveEpisode) {
                        Label("Save to Queue", systemImage: "bookmark")
                    }
                    .accessibilityIdentifier("episode.save")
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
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
                        } : nil
                    )
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if store.audioPlayer.hasActiveSession {
                    AudioMiniPlayerView(controller: store.audioPlayer) {
                        activeSheet = .audioPlayer
                    }
                    .padding(.horizontal, 14)
                }
            }
            .padding(.vertical, (toastState != nil || store.audioPlayer.hasActiveSession) ? 8 : 0)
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
            case .unableToOpenPage:
                Button("OK", role: .cancel) {
                    activeAlert = nil
                }
            }
        } message: { alert in
            Text(alert.message)
        }
        .confirmationDialog(
            "Delete item?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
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

    private func archiveCurrentItem() {
        let targetState: LibraryState = liveItem.state == .archive ? .queue : .archive
        store.moveItem(liveItem.id, to: targetState)
        showToast(
            icon: "archivebox.fill",
            message: targetState == .archive ? "Archived" : "Moved to Queue",
            undoTitle: "Undo",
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
            activeAlert = .unableToOpenPage("Original link unavailable.")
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

            Text(liveItem.authorsDisplay)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)


            if let metadata = displayedMetadata {
                let audioLangName = LanguagePreferences.displayName(for: metadata.audioLanguage)
                let transcriptLangName = LanguagePreferences.displayName(for: metadata.transcriptLanguage)
                let captionText = metadata.isTranslatedTrack
                    ? "\(metadata.sourceKind.badgeLabel) · \(transcriptLangName) (from \(audioLangName))"
                    : "\(metadata.sourceKind.badgeLabel) · \(transcriptLangName)"
                Label(captionText, systemImage: "captions.bubble")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(captionText)
            }

            if hasDirectAudioStream {
                Button { toggleAudioPlayback() } label: {
                    contentCapsuleStyle(prominent: isPlayingThisAudioItem) {
                        Label(isPlayingThisAudioItem ? "Pause Original Audio" : "Play Original Audio",
                              systemImage: isPlayingThisAudioItem ? "pause.fill" : "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("episode.originalAudio")
                .padding(.top, 4)
            } else if liveItem.sourceType == .podcast {
                Label("Original audio unavailable", systemImage: "speaker.slash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Divider()
                .padding(.top, 4)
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

    private func toggleAudioPlayback() {
        if store.audioPlayer.canSeekRecording(liveItem) {
            store.audioPlayer.togglePlayPause()
        } else {
            store.audioPlayer.startListening(item: liveItem, startingAtLocatorID: activeLocatorID)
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

}

/// The player and reader expose the same spoken metadata, action and selection.
/// A readable transcript is not by itself an audio file or a timecode.
struct TranscriptSegmentRow: View {
    let segment: TranscriptSegment
    let isSelected: Bool
    let action: AudioPlayerController.CueAction?
    var playerStyle = false
    let onSelect: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var ink: Color { playerStyle ? .white : .primary }
    private var secondaryInk: Color { playerStyle ? .white.opacity(0.76) : .secondary }

    @ViewBuilder var body: some View {
        if let action {
            Button(action: onSelect) { content }
                .buttonStyle(.plain)
                .accessibilityLabel(voiceOverLabel)
                .accessibilityValue(isSelected ? Text("Current passage") : Text(""))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityHint(action == .play ? Text("Play original audio from here") : Text("Jump to this passage"))
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(voiceOverLabel)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            let timing = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 8))
            timing {
                if segment.seekTime != nil {
                    Text(formatTimestamp(ms: segment.startMS))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(isSelected ? ink : secondaryInk)
                }
                if let speaker = segment.speaker, !speaker.isEmpty {
                    Text(speaker)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(secondaryInk.opacity(0.12), in: Capsule())
                }
            }
            Text(segment.text)
                .font(playerStyle ? .title3.weight(.semibold) : .body)
                .foregroundStyle(playerStyle && !isSelected ? secondaryInk : ink)
                .multilineTextAlignment(.leading)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(playerStyle ? 4 : 12)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .background(
            isSelected ? (playerStyle ? Color.white.opacity(0.12) : Color.accentColor.opacity(0.08)) : Color.clear,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    private var voiceOverLabel: String {
        var parts = [String]()
        if segment.seekTime != nil {
            let timestamp = Duration.milliseconds(segment.startMS)
                .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
            parts.append(timestamp)
        }
        if let speaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
            parts.append(speaker)
        }
        parts.append(segment.text)
        return parts.joined(separator: ", ")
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
