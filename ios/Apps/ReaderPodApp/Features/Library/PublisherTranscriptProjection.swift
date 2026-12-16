import Foundation
import ReaderPodCore

extension ReaderPodAppStore {
    /// Only call with blocks accepted by the publisher track loader. A plain
    /// text file remains readable even if it contains chapter-like strings.
    /// startMS == endMS is the existing display-only, non-seekable shape.
    @discardableResult
    static func installPublisherTranscript(
        _ blocks: [ContentBlock], into item: inout LibraryItemViewModel
    ) -> Bool {
        guard item.sourceType == .podcast, item.accessState == .publicFull,
              item.readRevision == nil, !item.hasUsableTranscript, !blocks.isEmpty
        else { return false }

        let segments: [TranscriptSegment]
        if blocks.contains(where: { $0.podcastCueTiming != nil }) {
            guard blocks.allSatisfy({ $0.podcastCueTiming != nil }) else { return false }
            segments = parseTranscriptSegments(from: blocks)
            guard segments.count == blocks.count else { return false }
        } else {
            segments = blocks.sorted { $0.position < $1.position }.compactMap { block in
                let text = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard block.blockType == "paragraph", !text.isEmpty else { return nil }
                return TranscriptSegment(
                    locatorID: LocatorBuilder.transcriptLocator(position: block.position, startMS: 0, text: text),
                    startMS: 0, endMS: 0, speaker: nil, text: text
                )
            }
        }
        guard !segments.isEmpty else { return false }
        let language = LanguagePreferences.detectArticleLanguage(title: item.title, blocks: blocks)
        item.transcriptSegments = segments
        item.transcriptMetadata = TranscriptMetadata(
            audioLanguage: language, transcriptLanguage: language,
            sourceKind: .rssTranscript, isTranslatedTrack: false
        )
        return true
    }
}
