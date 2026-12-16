import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class TranscriptDeliveryTests: XCTestCase {
    private let previous = TranscriptSegment(locatorID: "old", startMS: 0, endMS: 40, speaker: nil, text: "Old")

    func testAnyUsableTranscriptWinsEvenWhenStaleStatusClaimsItCanBeGenerated() {
        for kind in TranscriptSourceKind.allCases {
            let supplied = TranscriptPayload(audioLanguage: "en", transcriptLanguage: "en", sourceKind: kind,
                                             isTranslatedTrack: false, segments: [previous])
            XCTAssertEqual(EpisodeTranscriptStatus.verified(existing: false, hasMedia: true, status: "none",
                                                            allowed: true, supplied: supplied), .present)
        }
        XCTAssertEqual(EpisodeTranscriptStatus.verified(existing: true, hasMedia: true, status: "none",
                                                        allowed: true, supplied: nil), .present)
    }

    func testExactSpeechGrantCannotAuthorizeAnotherRoute() {
        let named = EpisodeGenerationScope(standard: false, named: ["original-en"])
        XCTAssertTrue(named.allows("original-en"))
        XCTAssertFalse(named.allows("another"))
        XCTAssertFalse(named.allows(nil))
        let standard = EpisodeGenerationScope(standard: true, named: nil)
        XCTAssertTrue(standard.allows(nil))
        XCTAssertFalse(standard.allows("original-en"))
        XCTAssertFalse(EpisodeGenerationScope(standard: nil, named: [""]).allows(nil))
    }

    func testOnlyAuthoritativeAbsenceAllowsFirstGeneration() {
        for status: String? in [nil, "none", "ready", "processing", "unavailable", "unexpected"] {
            for allowed: Bool? in [nil, true, false] {
                for hasMedia in [true, false] {
                    let state = EpisodeTranscriptStatus.verified(existing: false, hasMedia: hasMedia, status: status,
                                                                 allowed: allowed, supplied: nil)
                    XCTAssertEqual(state == .eligible, status == "none" && allowed == true && hasMedia)
                }
            }
        }
        let blank = TranscriptPayload(audioLanguage: "en", transcriptLanguage: "en", sourceKind: .rssTranscript,
                                      isTranslatedTrack: false, segments: [])
        XCTAssertEqual(EpisodeTranscriptStatus.verified(existing: false, hasMedia: true, status: "none",
                                                        allowed: true, supplied: blank), .failed)
    }

    func testAValidUnavailableResponseDoesNotAskForANetworkRetryOrOfferGeneration() {
        for allowed: Bool? in [nil, false, true] {
            XCTAssertEqual(EpisodeTranscriptStatus.verified(existing: false, hasMedia: true, status: "unavailable",
                                                            allowed: allowed, supplied: nil), .unavailable)
            XCTAssertEqual(EpisodeTranscriptStatus.verified(existing: false, hasMedia: false, status: "unavailable",
                                                            allowed: allowed, supplied: nil), .noSource)
        }
        XCTAssertEqual(EpisodeTranscriptStatus.verified(existing: false, hasMedia: true, status: "ready",
                                                        allowed: false, supplied: nil), .failed)
    }

    func testReadablePublisherTranscriptDoesNotRequirePlayableOriginalOrGeneration() {
        let supplied = TranscriptPayload(audioLanguage: "en", transcriptLanguage: "en", sourceKind: .rssTranscript,
                                         isTranslatedTrack: false, segments: [previous])
        XCTAssertEqual(EpisodeTranscriptStatus.verified(existing: false, hasMedia: false, status: "unavailable",
                                                        allowed: false, supplied: supplied), .present)
        XCTAssertEqual(EpisodeTranscriptStatus.verified(existing: true, hasMedia: false, status: "unavailable",
                                                        allowed: false, supplied: nil), .present)
    }

    func testInterruptedAndStaleDeliveryCannotReplaceConfirmedTranscript() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
                                      spotlightAccountIDProvider: { nil })
        let player = store.audioPlayer
        let row = LocalLibraryRecord(id: "qa-episode", articleID: "qa-audio",
                                     canonicalURL: "https://readerpod.invalid/episode.mp3", title: "Episode")
        var item = LibraryItemViewModel(from: row, blocks: [], transcriptSegments: [previous])
        item.accessState = .publicFull
        item.sourceType = .podcast
        item.readOwnerKey = "signed-owner"
        item.audioEnclosureURL = item.canonicalURL
        store.items = [item]
        player.activeItem = item
        XCTAssertEqual(store.episodeTranscripts.status(item, store), .present)
        var new = item
        let completed = CloudSTTResult(text: "Complete", language: "en", durationSeconds: 1.25,
                                      segments: [], provider: "local-fixture", model: "synthetic")
        let delivery = try XCTUnwrap(TranscriptDelivery(completed))
        new.transcriptSegments = delivery.segments
        new.transcriptMetadata = delivery.metadata
        player.acceptVerifiedTranscript(new)
        XCTAssertEqual(player.activeItem?.transcriptSegments, [previous])
        XCTAssertEqual(store.items.first?.transcriptSegments, [previous])
        var empty = item
        empty.transcriptSegments = []
        player.activeItem = empty
        for mode in 0..<5 {
            var stale = new
            switch mode {
            case 0: stale.contentVersion += 1
            case 1: stale.readOwnerKey = "signed-b"
            case 2: stale.audioEnclosureURL = nil
            case 3: stale.accessState = .metadataOnly
            default: stale.transcriptSegments = []
            }
            player.acceptVerifiedTranscript(stale)
            XCTAssertTrue(player.activeItem?.transcriptSegments.isEmpty == true)
        }
        player.acceptVerifiedTranscript(new)
        XCTAssertEqual(player.activeItem?.transcriptSegments.map(\.text), ["Complete"])
        XCTAssertEqual(player.activeItem?.transcriptSegments.first?.endMS, 1250)
    }
}
