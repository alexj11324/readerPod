import ReaderPodCore
import SwiftUI

/// Timestamped transcript reader for YouTube & Podcast items (`TranscriptSegment` + `trn_v1_*` locator progress),
/// showing speaker labels, track provenance badge, and explicit translated-track distinction.
public struct TranscriptReaderView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore

    @State private var activeLocatorID: String?
    @State private var safariSheetTarget: TranscriptSafariTarget? = nil

    private struct TranscriptSafariTarget: Identifiable {
        let id = UUID()
        let url: URL
    }

    private var liveItem: LibraryItemViewModel {
        store.items.first(where: { $0.id == item.id }) ?? item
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

                    if let metadata = liveItem.transcriptMetadata, metadata.isTranslatedTrack {
                        translatedTrackNotice(metadata: metadata)
                    }

                    if liveItem.transcriptSegments.isEmpty {
                        ContentUnavailableView {
                            Label("Transcript Unavailable", systemImage: "captions.bubble")
                        } description: {
                            Text("No lawful captions or transcript segments are cached yet for this media item.")
                        } actions: {
                            Button("Open Original in Safari") {
                                openOriginalInSafari()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 24)
                    } else {
                        ForEach(liveItem.transcriptSegments) { segment in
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
                if let savedLocator = liveItem.progressLocatorID {
                    activeLocatorID = savedLocator
                    proxy.scrollTo(savedLocator, anchor: .top)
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
    }

    private func openOriginalInSafari() {
        guard let url = URL(string: liveItem.canonicalURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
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

            if let metadata = liveItem.transcriptMetadata {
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

            Divider()
                .padding(.top, 4)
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
        if let index = liveItem.transcriptSegments.firstIndex(where: { $0.locatorID == segment.locatorID }) {
            let ratio = Double(index + 1) / Double(max(liveItem.transcriptSegments.count, 1))
            store.updateReadingProgress(itemID: liveItem.id, locatorID: segment.locatorID, ratio: ratio)
        }
    }

    private func recordScrollProgress(for segment: TranscriptSegment) {
        if let index = liveItem.transcriptSegments.firstIndex(where: { $0.locatorID == segment.locatorID }) {
            let ratio = Double(index + 1) / Double(max(liveItem.transcriptSegments.count, 1))
            if ratio > liveItem.progressRatio {
                activeLocatorID = segment.locatorID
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
        .accessibilityLabel("\(formatTimestamp(ms: segment.startMS)), \(segment.speaker ?? "Speaker"), \(segment.text)")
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
