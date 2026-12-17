import Foundation

// MARK: - Canonical Transcript Read-Only Reuse & Write-Once Policy (Issue #7)

/// Pure, single-source-of-truth policy governing completed transcript immutability and
/// read-only reuse across `BodyCompletenessPolicy`, `ReaderPodAppStore`, `AudioPlayerController`,
/// and `TranscriptReaderView`.
///
/// Big-tech defense-in-depth contract:
/// 1. Once a legitimate transcript (publisher-supplied or app-generated) has been persisted,
///    ordinary reader opens, preview hydrations, RSS/feed refreshes, and sync merges MUST reuse
///    the persisted segments, speaker labels, and timestamps read-only without refetching origin
///    or calling STT again.
/// 2. Completed transcripts never expose a destructive "Transcribe Again" affordance.
/// 3. Items with zero persisted segments (untranscribed or failed first attempt) keep the normal
///    initial transcription / first-attempt retry path.
public enum TranscriptReusePolicy: Sendable {
    /// True once at least one persisted transcript segment exists for the item.
    public static func hasCompletedTranscript(segmentCount: Int) -> Bool {
        segmentCount > 0
    }

    /// True ONLY when no persisted transcript exists and no transcription request is in flight.
    public static func canStartTranscription(
        existingSegmentCount: Int,
        isTranscribing: Bool
    ) -> Bool {
        !isTranscribing && !hasCompletedTranscript(segmentCount: existingSegmentCount)
    }

    /// Completed transcripts never offer a "Transcribe Again" button or replacement confirmation.
    public static func shouldShowRetranscribeControl(existingSegmentCount: Int) -> Bool {
        !hasCompletedTranscript(segmentCount: existingSegmentCount)
    }

    /// Write-once invariant: ordinary extraction, sync, or background refresh must NEVER overwrite
    /// an already persisted non-empty transcript or its speaker/timestamp alignment.
    public static func shouldPreserveExistingTranscript(existingSegmentCount: Int) -> Bool {
        hasCompletedTranscript(segmentCount: existingSegmentCount)
    }

    /// Returns whether an ordinary reader/preview open may fetch origin/RSS for a media/transcript item.
    /// A persisted transcript unconditionally suppresses origin refetch even when article prose is empty.
    public static func shouldRefetchOriginOnOpen(
        isMediaOrTranscript: Bool,
        existingSegmentCount: Int,
        openAction: ReaderOpenAction,
        hasSubstantialContent: Bool
    ) -> Bool {
        if isMediaOrTranscript && hasCompletedTranscript(segmentCount: existingSegmentCount) {
            return false
        }
        if openAction == .showSkeletonAndFetchFull {
            return true
        }
        return isMediaOrTranscript && existingSegmentCount == 0 && !hasSubstantialContent
    }
}
