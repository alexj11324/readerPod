import Foundation
import GRDB
import Testing
@testable import ReaderPodCore

@Suite("Transcript Read-Only Reuse & Write-Once Policy (Issue #7)")
struct TranscriptReusePolicyTests {
    @Test("Reopening a saved transcript preserves every cue after an interrupted replacement", arguments: [1, 3, 17])
    func savedTranscriptSurvivesFailedWrite(count: Int) throws {
        let database = try ReaderPodDatabase.inMemory()
        let store = LibraryStore(database: database)
        let speakers: [String?] = ["Host", nil, "嘉宾"]
        let original = (0..<count).map { index in
            TranscriptSegment(
                locatorID: "cue-\(index)", startMS: index * 1301, endMS: index * 1301 + 950,
                speaker: speakers[index % speakers.count], text: "Chapter \(index) · 咖啡 cafe\u{301} 🎧"
            )
        }
        try store.saveTranscriptSegments(articleID: "episode", segments: original)
        let other = TranscriptSegment(locatorID: "cue-0", startMS: 900, endMS: 1800, text: "Different recording")
        try store.saveTranscriptSegments(articleID: "other", segments: [other])
        // A duplicate cue fails after insertion has started, exercising rollback of both deletion and insertion.
        #expect(throws: DatabaseError.self) {
            try store.saveTranscriptSegments(articleID: "episode", segments: [other, other])
        }

        let reopened = LibraryStore(database: database)
        let saved = try reopened.fetchTranscriptSegments(articleID: "episode")
        #expect(saved == original)
        #expect(try reopened.fetchTranscriptSegments(articleID: "other") == [other])
        for completeness in BodyCompleteness.allCases {
            for status in ["queued", "failed", "ready"] {
                let action = BodyCompletenessPolicy.decideReaderOpenAction(
                    accessState: .publicFull, bodyCompleteness: completeness, importStatus: status,
                    proseBlockCount: 0, isTranscriptOrMedia: true, transcriptSegmentCount: saved.count
                )
                #expect(action == .renderCachedFull, "\(completeness), \(status)")
            }
        }
    }

    @Test("Completed transcript with zero article prose renders cached full without refetch")
    func completedTranscriptWithZeroProseNeverRefetches() {
        let openAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: .publicFull,
            bodyCompleteness: .empty,
            importStatus: "ready",
            proseBlockCount: 0,
            isTranscriptOrMedia: true,
            transcriptSegmentCount: 42
        )
        #expect(openAction == .renderCachedFull)
        #expect(
            TranscriptReusePolicy.shouldRefetchOriginOnOpen(
                isMediaOrTranscript: true,
                existingSegmentCount: 42,
                openAction: openAction,
                hasSubstantialContent: false
            ) == false
        )
    }

    @Test("Untranscribed podcast with zero prose and zero segments still fetches / allows first-attempt retry")
    func emptyTranscriptAllowsInitialFetchAndFirstRetry() {
        let openAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: .publicFull,
            bodyCompleteness: .empty,
            importStatus: "ready",
            proseBlockCount: 0,
            isTranscriptOrMedia: true,
            transcriptSegmentCount: 0
        )
        #expect(openAction == .showSkeletonAndFetchFull)
        #expect(
            TranscriptReusePolicy.shouldRefetchOriginOnOpen(
                isMediaOrTranscript: true,
                existingSegmentCount: 0,
                openAction: openAction,
                hasSubstantialContent: false
            ) == true
        )
        #expect(
            TranscriptReusePolicy.canStartTranscription(
                existingSegmentCount: 0,
                isTranscribing: false
            ) == true
        )
        #expect(
            TranscriptReusePolicy.canStartTranscription(
                existingSegmentCount: 0,
                isTranscribing: true
            ) == false
        )
        #expect(TranscriptReusePolicy.shouldShowRetranscribeControl(existingSegmentCount: 0) == true)
        #expect(TranscriptReusePolicy.shouldPreserveExistingTranscript(existingSegmentCount: 0) == false)
    }

    @Test("Completed transcript blocks re-transcription, hides re-transcribe control, and stays write-once")
    func completedTranscriptIsImmutableAndReadOnly() {
        #expect(TranscriptReusePolicy.hasCompletedTranscript(segmentCount: 1) == true)
        #expect(
            TranscriptReusePolicy.canStartTranscription(
                existingSegmentCount: 1,
                isTranscribing: false
            ) == false
        )
        #expect(TranscriptReusePolicy.shouldShowRetranscribeControl(existingSegmentCount: 1) == false)
        #expect(TranscriptReusePolicy.shouldPreserveExistingTranscript(existingSegmentCount: 1) == true)
        #expect(
            TranscriptReusePolicy.shouldRefetchOriginOnOpen(
                isMediaOrTranscript: true,
                existingSegmentCount: 1,
                openAction: .showSkeletonAndFetchFull,
                hasSubstantialContent: false
            ) == false
        )
    }
}
