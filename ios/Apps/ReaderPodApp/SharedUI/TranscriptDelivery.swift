import Foundation
import ReaderPodCore

/// A segment event may update progress, but a transcript is published atomically
/// from a verified terminal response. Both the player and the reader use this path.
struct TranscriptDelivery {
    let segments: [TranscriptSegment]
    let metadata: TranscriptMetadata

    init?(_ terminal: CloudSTTResult) {
        var parsed = [TranscriptSegment]()
        for (i, raw) in terminal.segments.enumerated() {
            let text = raw.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let start = max(0, raw.startMS)
            parsed.append(TranscriptSegment(
                locatorID: "trn_v1_stt_\(i + 1)", startMS: start, endMS: max(start, raw.endMS),
                speaker: raw.speaker, text: text
            ))
        }
        if parsed.isEmpty {
            let text = terminal.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let milliseconds = (terminal.durationSeconds ?? 0) * 1000
            let duration = milliseconds.isFinite && milliseconds > 0
                ? Int(exactly: milliseconds.rounded(.towardZero)) ?? 0 : 0
            parsed.append(TranscriptSegment(
                locatorID: "trn_v1_stt_1", startMS: 0, endMS: duration, speaker: nil, text: text
            ))
        }
        segments = parsed
        let language = terminal.language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = language.flatMap { $0.isEmpty ? nil : $0 } ?? "en"
        metadata = TranscriptMetadata(
            audioLanguage: resolved, transcriptLanguage: resolved,
            sourceKind: .stt, isTranslatedTrack: false
        )
    }
}
