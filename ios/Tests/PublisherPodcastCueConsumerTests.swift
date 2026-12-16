import Testing
import ReaderPodCore
@testable import ReaderPod

@Suite("Publisher podcast timing consumer")
struct PublisherPodcastCueConsumerTests {
    @Test func preservesExactIntervalsIncludingGapsAndOverlap() {
        let a = ContentBlock(locatorID: "cue-a", position: 0, blockType: "paragraph", plainText: "First words",
                             podcastCueTiming: PodcastCueTiming(startMS: 251, endMS: 900))
        let b = ContentBlock(locatorID: "cue-b", position: 1, blockType: "paragraph", plainText: "Overlap",
                             podcastCueTiming: PodcastCueTiming(startMS: 751, endMS: 1001))
        let c = ContentBlock(locatorID: "cue-c", position: 2, blockType: "paragraph", plainText: "After a gap",
                             podcastCueTiming: PodcastCueTiming(startMS: 4001, endMS: 9876))
        let actual = ReaderPodAppStore.parseTranscriptSegments(from: [a, b, c])
        #expect(actual.map(\.startMS) == [251, 751, 4001])
        #expect(actual.map(\.endMS) == [900, 1001, 9876])
        #expect(actual.map(\.text) == ["First words", "Overlap", "After a gap"])
    }
}
