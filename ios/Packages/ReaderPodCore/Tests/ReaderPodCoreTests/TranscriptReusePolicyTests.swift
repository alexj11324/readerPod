import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Transcript Read-Only Reuse & Write-Once Policy (Issue #7)")
struct TranscriptReusePolicyTests {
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
