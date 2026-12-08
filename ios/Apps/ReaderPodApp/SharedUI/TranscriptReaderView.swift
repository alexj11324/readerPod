import Foundation
import ReaderPodCore
import SwiftUI

/// Timestamped transcript reader for YouTube & Podcast items (`TranscriptSegment` + `trn_v1_*` locator progress),
/// showing speaker labels, track provenance badge, explicit translated-track distinction,
/// and live Cloud AI STT (`POST /v1/reader-audio/audio/transcribe` -> Fish Audio `transcribe-2-pro`).
public struct TranscriptReaderView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore

    @State private var activeLocatorID: String?
    @State private var safariSheetTarget: TranscriptSafariTarget? = nil
    @State private var transcribedSegments: [TranscriptSegment] = []
    @State private var transcribedMetadata: TranscriptMetadata? = nil
    @State private var isTranscribing: Bool = false
    @State private var transcriptionTask: Task<Void, Never>? = nil
    @State private var isConfirmingRetranscribe: Bool = false
    @State private var transcriptionErrorMessage: String? = nil
    @State private var invalidURLAlertMessage: String? = nil
    @State private var isPresentingAudioSheet: Bool = false

    private static var transcribeEndpointURL: URL {
        LiveServicesManager.apiBaseURL.appendingPathComponent("reader-audio/audio/transcribe")
    }

    private struct TranscriptSafariTarget: Identifiable {
        let id = UUID()
        let url: URL
    }

    private struct STTTranscribeRequestPayload: Encodable {
        let audio_url: String
        let language: String?
        let verbatim: Bool
    }

    private struct STTTranscribeSegmentDTO: Decodable {
        let start_ms: Int
        let end_ms: Int
        let text: String
        let speaker: String?
    }

    private struct STTTranscribeResponsePayload: Decodable {
        let provider: String?
        let model: String?
        let routed_via: String?
        let text: String?
        let language: String?
        let duration_seconds: Double?
        let segments: [STTTranscribeSegmentDTO]?
    }

    private struct STTErrorResponsePayload: Decodable {
        let code: String?
        let message: String?
        let detail: String?
    }

    private var liveItem: LibraryItemViewModel {
        store.items.first(where: { $0.id == item.id }) ?? item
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

    private var isPlayingThisAudioItem: Bool {
        store.audioPlayer.activeItem?.id == liveItem.id && store.audioPlayer.isPlaying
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

                        ContentUnavailableView {
                            Label("Transcript Not Generated Yet", systemImage: "captions.bubble")
                        } description: {
                            Text("Generate a timestamped transcript for this episode using Cloud AI Speech-to-Text.")
                        } actions: {
                            VStack(spacing: 12) {
                                transcribeButton(title: "Transcribe with AI", prominent: true)

                                Button("Open Original in Safari") {
                                    openOriginalInSafari()
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(.vertical, 16)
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
                                recordScrollProgress(for: segment)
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
                store.activeReaderDepth += 1
                if let savedLocator = liveItem.progressLocatorID {
                    activeLocatorID = savedLocator
                    proxy.scrollTo(savedLocator, anchor: .top)
                }
            }
            .onDisappear {
                store.activeReaderDepth = max(0, store.activeReaderDepth - 1)
                cancelTranscription()
            }
            .task(id: liveItem.id) {
                await store.ensureExtractedIfPlaceholder(for: liveItem.id)
            }
            .onChange(of: store.audioPlayer.activeLocatorID) { _, newLocator in
                guard store.audioPlayer.activeItem?.id == liveItem.id, let newLocator else { return }
                activeLocatorID = newLocator
                if store.audioPlayer.isPlaying {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(newLocator, anchor: .center)
                    }
                }
            }
        }
        .background(Color(.systemBackground))
        .navigationTitle(liveItem.sourceType == .podcast ? "Podcast Transcript" : "Video Transcript")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    store.toggleFavorite(liveItem.id)
                } label: {
                    Label(
                        liveItem.isFavorite ? "Remove Favorite" : "Favorite",
                        systemImage: liveItem.isFavorite ? "star.fill" : "star"
                    )
                }

                Button {
                    openOriginalInSafari()
                } label: {
                    Label("Open Original", systemImage: "safari")
                }

                Button {
                    store.moveItem(liveItem.id, to: liveItem.state == .archive ? .queue : .archive)
                } label: {
                    Label(
                        liveItem.state == .archive ? "Move to Queue" : "Archive",
                        systemImage: liveItem.state == .archive ? "books.vertical" : "archivebox"
                    )
                }
            }
        }
        .sheet(item: $safariSheetTarget) { target in
            SafariFallbackView(url: target.url)
                .ignoresSafeArea()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if store.audioPlayer.hasActiveSession {
                AudioMiniPlayerView(controller: store.audioPlayer) {
                    isPresentingAudioSheet = true
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
        }
        .sheet(isPresented: $isPresentingAudioSheet) {
            FullAudioPlayerSheet(
                controller: store.audioPlayer,
                onSelectLocator: { locatorID in
                    activeLocatorID = locatorID
                }
            )
        }
        .alert(
            "Transcription Unavailable",
            isPresented: Binding(
                get: { transcriptionErrorMessage != nil },
                set: { if !$0 { transcriptionErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                transcriptionErrorMessage = nil
            }
        } message: {
            Text(transcriptionErrorMessage ?? "Unable to transcribe this audio stream.")
        }
        .alert(
            "Unable to Open Page",
            isPresented: Binding(
                get: { invalidURLAlertMessage != nil },
                set: { if !$0 { invalidURLAlertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                invalidURLAlertMessage = nil
            }
        } message: {
            Text(invalidURLAlertMessage ?? "This item does not have a valid web URL.")
        }
        .confirmationDialog(
            "Re-transcribe with AI?",
            isPresented: $isConfirmingRetranscribe,
            titleVisibility: .visible
        ) {
            Button("Re-transcribe") {
                startTranscription()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces the current transcript segments with a new AI speech-to-text transcription.")
        }
    }

    private func openOriginalInSafari() {
        guard let url = URL(string: liveItem.canonicalURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            invalidURLAlertMessage = "This item does not have a valid HTTP(S) URL to open in Safari."
            return
        }
        safariSheetTarget = TranscriptSafariTarget(url: url)
    }

    private var transcriptHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(liveItem.title)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            HStack(spacing: 8) {
                Text(liveItem.authorsDisplay)
                Text("·")
                    .accessibilityHidden(true)
                Text("\(liveItem.estimatedMinutes) min")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            if let metadata = displayedMetadata {
                HStack(spacing: 8) {
                    Label(metadata.sourceKind.badgeLabel, systemImage: "captions.bubble")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color(.secondarySystemBackground), in: Capsule())

                    Text("Audio: \(metadata.audioLanguage.uppercased())")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)

                    Text("Track: \(metadata.transcriptLanguage.uppercased())")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Transcript source: \(metadata.sourceKind.badgeLabel), audio language \(metadata.audioLanguage), transcript language \(metadata.transcriptLanguage)")
            }

            if hasDirectAudioStream || !displayedSegments.isEmpty {
                HStack(spacing: 10) {
                    if hasDirectAudioStream {
                        Button {
                            toggleAudioPlayback()
                        } label: {
                            Label(
                                isPlayingThisAudioItem ? "Pause Audio" : "Play Audio",
                                systemImage: isPlayingThisAudioItem ? "pause.fill" : "play.fill"
                            )
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .readerPodGlassCapsule(prominent: isPlayingThisAudioItem)
                    }

                    if !displayedSegments.isEmpty {
                        transcribeButton(title: "Re-transcribe", prominent: false, requiresConfirmation: true)
                    }
                }
                .padding(.top, 4)
            }

            Divider()
                .padding(.top, 4)
        }
    }

    @ViewBuilder
    private func transcribeButton(title: String, prominent: Bool, requiresConfirmation: Bool = false) -> some View {
        HStack(spacing: 8) {
            Button {
                if requiresConfirmation {
                    isConfirmingRetranscribe = true
                } else {
                    startTranscription()
                }
            } label: {
                HStack(spacing: 8) {
                    if isTranscribing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "waveform.and.magnifyingglass")
                    }
                    Text(isTranscribing ? "Transcribing..." : title)
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(prominent ? Color(uiColor: .systemBackground) : Color.primary)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .readerPodGlassCapsule(prominent: prominent)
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

    private func startTranscription() {
        guard !isTranscribing else { return }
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
    }

    private func toggleAudioPlayback() {
        if store.audioPlayer.activeItem?.id == liveItem.id {
            store.audioPlayer.togglePlayPause()
        } else {
            store.audioPlayer.startListening(item: liveItem, startingAtLocatorID: activeLocatorID)
        }
    }

    @MainActor
    private func transcribeWithCloudSTT() async {
        guard !isTranscribing else { return }
        let audioURLString = liveItem.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedAudioURL = URL(string: audioURLString),
              let scheme = parsedAudioURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            transcriptionErrorMessage = "This media item does not have a valid HTTP(S) audio URL to transcribe."
            return
        }

        isTranscribing = true
        defer { isTranscribing = false }

        let bearerToken: String
        do {
            guard let token = try await ClerkAuthTokenProvider().bearerToken(), !token.isEmpty else {
                transcriptionErrorMessage = "Please sign in with your ReaderPod account before running AI transcription."
                return
            }
            bearerToken = token
        } catch {
            transcriptionErrorMessage = "Authentication failed: \(error.localizedDescription)"
            return
        }

        var request = URLRequest(url: Self.transcribeEndpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

        let payload = STTTranscribeRequestPayload(
            audio_url: audioURLString,
            language: displayedMetadata?.audioLanguage,
            verbatim: false
        )
        do {
            request.httpBody = try JSONEncoder().encode(payload)
        } catch {
            transcriptionErrorMessage = "Failed to encode transcription request: \(error.localizedDescription)"
            return
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                return
            }
            transcriptionErrorMessage = "Transcription request failed: \(error.localizedDescription)"
            return
        }
        if Task.isCancelled { return }

        guard let http = response as? HTTPURLResponse else {
            transcriptionErrorMessage = "Received an invalid response from the transcription service."
            return
        }

        guard (200...299).contains(http.statusCode) else {
            if let apiError = try? JSONDecoder().decode(STTErrorResponsePayload.self, from: data) {
                let serverMessage = apiError.message ?? apiError.detail
                if let serverMessage, !serverMessage.isEmpty {
                    transcriptionErrorMessage = serverMessage
                    return
                }
            }
            transcriptionErrorMessage = "Cloud AI STT failed with HTTP \(http.statusCode)."
            return
        }

        let decoded: STTTranscribeResponsePayload
        do {
            decoded = try JSONDecoder().decode(STTTranscribeResponsePayload.self, from: data)
        } catch {
            transcriptionErrorMessage = "Could not parse transcription response: \(error.localizedDescription)"
            return
        }

        var parsedSegments: [TranscriptSegment] = []
        if let rawSegments = decoded.segments {
            for (index, seg) in rawSegments.enumerated() {
                let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let safeStart = max(0, seg.start_ms)
                let safeEnd = max(safeStart, seg.end_ms)
                parsedSegments.append(
                    TranscriptSegment(
                        locatorID: "trn_v1_stt_\(index + 1)",
                        startMS: safeStart,
                        endMS: safeEnd,
                        speaker: seg.speaker,
                        text: trimmed
                    )
                )
            }
        }

        if parsedSegments.isEmpty,
           let fullText = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fullText.isEmpty {
            let durationMS = max(0, Int((decoded.duration_seconds ?? 0) * 1000))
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

        guard !parsedSegments.isEmpty else {
            transcriptionErrorMessage = "The transcription service returned no speech segments for this audio stream."
            return
        }

        let resolvedLang = (decoded.language?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "en"
        let metadata = TranscriptMetadata(
            audioLanguage: resolvedLang,
            transcriptLanguage: resolvedLang,
            sourceKind: .stt,
            isTranslatedTrack: false
        )

        transcribedSegments = parsedSegments
        transcribedMetadata = metadata
        if let idx = store.items.firstIndex(where: { $0.id == liveItem.id }) {
            store.items[idx].transcriptSegments = parsedSegments
            store.items[idx].transcriptMetadata = metadata
            if store.audioPlayer.activeItem?.id == liveItem.id {
                store.audioPlayer.activeItem = store.items[idx]
            }
        }
    }

    private func translatedTrackNotice(metadata: TranscriptMetadata) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "globe.badge.chevron.backward")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text("Translated caption track (\(metadata.transcriptLanguage.uppercased())) derived from \(metadata.audioLanguage.uppercased()) audio. Not an original-language transcript.")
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

    private func recordScrollProgress(for segment: TranscriptSegment) {
        guard !isPlayingThisAudioItem else { return }
        if let index = displayedSegments.firstIndex(where: { $0.locatorID == segment.locatorID }) {
            let ratio = Double(index + 1) / Double(max(displayedSegments.count, 1))
            if ratio > liveItem.progressRatio {
                store.updateReadingProgress(itemID: liveItem.id, locatorID: segment.locatorID, ratio: ratio)
            }
        }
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
