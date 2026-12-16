#if DEBUG
import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class EpisodeSourceTests: XCTestCase {
    func testLibraryFiltersAreMutuallyExclusiveAndEpisodeTypeDoesNotDependOnPlayback() throws {
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
            overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
        )
        var item = store.makePreviewItem(from: ReaderPodIsolatedAcceptance.episode(
            slug: "silent", title: "Offline episode", recording: false
        ))
        func formats() -> [ContentCategoryFilter] { ContentCategoryFilter.allCases.filter { $0.matches(item) } }
        XCTAssertEqual(formats(), [.podcasts])
        XCTAssertFalse(item.shouldDisplayReadingTime)
        XCTAssertEqual(ContentCategoryFilter.category(for: item).itemLabel, "Podcast")
        item.canonicalURL = "https://readerpod.invalid/song.pdf"
        XCTAssertEqual(formats(), [.podcasts])
        item.sourceType = .web
        XCTAssertEqual(formats(), [.pdfs])
        item.sourceType = .epub
        XCTAssertEqual(formats(), [.epub])
        item.sourceType = .newsletter
        XCTAssertEqual(formats(), [.newsletters])
        XCTAssertEqual(PrimaryDestination.search.title, "Library")
    }

    func testAcceptedUntimedPublisherTextSurvivesReopenWithoutGeneratingASeekTarget() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil }
        )
        let card = ReaderPodIsolatedAcceptance.episode(slug: "valley", title: "Valley Signals", recording: true)
        var item = store.savePreviewItemToQueue(store.makePreviewItem(from: card), suppressBanner: true)
        let original = item.audioEnclosureURL
        let originalBlocks = item.blocks
        let text = "[03:25] This is a chapter title.\nA second spoken sentence."
        let rows = PodcastRSSTranscript.parse(.init(text: text), format: .plainText)
        XCTAssertTrue(ReaderPodAppStore.installPublisherTranscript(rows, into: &item))
        XCTAssertTrue(store.persist(item, includeContent: true))
        store.reloadFromDatabase()
        let reopened = try XCTUnwrap(store.items.first(where: { $0.id == item.id }))
        XCTAssertTrue(reopened.hasUsableTranscript)
        XCTAssertEqual(reopened.transcriptMetadata?.sourceKind, .rssTranscript)
        XCTAssertEqual(reopened.transcriptSegments.map(\.text).joined(separator: "\n"), text)
        XCTAssertTrue(reopened.transcriptSegments.allSatisfy { $0.seekTime == nil })
        XCTAssertEqual(reopened.blocks.map(\.plainText), originalBlocks.map(\.plainText))
        XCTAssertEqual(reopened.audioEnclosureURL, original)
        let status = EpisodeTranscriptCoordinator().status(reopened, store)
        XCTAssertEqual(status, .present)
        var retained = reopened
        XCTAssertFalse(ReaderPodAppStore.installPublisherTranscript(Array(rows.prefix(1)), into: &retained))
        XCTAssertEqual(retained.transcriptSegments, reopened.transcriptSegments)
    }

    func testPublisherTextRequiresMatchingGrantAndNeverManufacturesTimedChapters() throws {
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
            overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
        )
        let card = ReaderPodIsolatedAcceptance.episode(slug: "ridge", title: "Valley Signals", recording: false)
        var item = store.makePreviewItem(from: card)
        let rows = PodcastRSSTranscript.parse(.init(text: "WEBVTT\n\n00:03.321 --> 00:04.912\nChapter one"), format: .webVTT)
        item.accessState = .metadataOnly
        XCTAssertFalse(ReaderPodAppStore.installPublisherTranscript(rows, into: &item))
        item.accessState = .publicFull
        item.readRevision = 0
        XCTAssertFalse(ReaderPodAppStore.installPublisherTranscript(rows, into: &item))
        item.readRevision = nil
        XCTAssertTrue(ReaderPodAppStore.installPublisherTranscript(rows, into: &item))
        XCTAssertEqual(item.transcriptSegments.first?.startMS, 3321)
        XCTAssertEqual(item.transcriptSegments.first?.endMS, 4912)
        XCTAssertEqual(item.transcriptMetadata?.sourceKind, .rssTranscript)
        XCTAssertTrue(item.hasUsableTranscript)
        XCTAssertNil(AudioPlayerController.directAudioStreamURL(for: item))
    }

    func testEpisodeRouteSeparatesCanonicalLinkFromOriginalRecordingAndTranscript() throws {
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
            overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
        )
        let card = ReaderPodIsolatedAcceptance.episode(slug: "field", title: "Valley Signals", recording: true)
        let preview = store.makePreviewItem(from: card)
        XCTAssertTrue(preview.isTranscriptItem)
        XCTAssertEqual(preview.canonicalURL, card.canonicalURL)
        XCTAssertEqual(AudioPlayerController.directAudioStreamURL(for: preview)?.absoluteString, card.audioURL)
        var queued = store.savePreviewItemToQueue(preview, suppressBanner: true)
        XCTAssertEqual(queued.sourceType, .podcast)
        XCTAssertEqual(queued.canonicalURL, card.canonicalURL)
        XCTAssertNil(queued.transcriptMetadata)
        XCTAssertTrue(queued.transcriptSegments.isEmpty)
        queued.transcriptMetadata = ReaderPodIsolatedAcceptance.publisher
        queued.transcriptSegments = ReaderPodIsolatedAcceptance.segments
        let restored = LibraryItemViewModel(from: queued.toLocalRecord, blocks: queued.blocks,
                                            transcriptSegments: queued.transcriptSegments)
        XCTAssertEqual(restored.canonicalURL, card.canonicalURL)
        XCTAssertEqual(AudioPlayerController.directAudioStreamURL(for: restored)?.absoluteString, card.audioURL)
        XCTAssertEqual(restored.transcriptMetadata?.sourceKind, .rssTranscript)
        XCTAssertTrue(AudioPlayerController.canContinue(queued, after: restored))
        XCTAssertFalse(AudioPlayerController.canContinue(queued, after: nil))
        var other = queued
        other.readOwnerKey = "another-owner"
        XCTAssertFalse(AudioPlayerController.canContinue(queued, after: other))
        other = queued
        other.contentVersion += 1
        XCTAssertFalse(AudioPlayerController.canContinue(queued, after: other))
        other = queued
        other.audioEnclosureURL = nil
        XCTAssertFalse(AudioPlayerController.canContinue(queued, after: other))
        var revoked = queued
        revoked.accessState = .metadataOnly
        XCTAssertFalse(AudioPlayerController.canContinue(queued, after: revoked))
        XCTAssertNil(AudioPlayerController.directAudioStreamURL(for: revoked))
        XCTAssertNil(revoked.toLocalRecord.audioEnclosureURL)
        let bad = ReaderPodIsolatedAcceptance.episode(slug: "index", title: "Polar Stations", recording: false)
        let unavailable = store.saveDiscoverCard(bad, recordSaveSignal: false, suppressBanner: true)
        XCTAssertTrue(unavailable.isTranscriptItem)
        XCTAssertNil(AudioPlayerController.directAudioStreamURL(for: unavailable))
        XCTAssertNotEqual(unavailable.id, queued.id)
    }
}
#endif
