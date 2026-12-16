import Testing
@testable import ReaderPodCore

@Suite("Independent reading and listening")
struct ReadingAndListeningProjectionTests {
    @Test("A historic cue never becomes a completion even when the final cue was visible")
    func cueProgress() {
        for type in [SourceType.podcast, .youtube] {
            for ratio in [0.0, 0.01, 0.5, 0.9999, 1.0] {
                for fact: Bool? in [nil, false, true] {
                    let state = ReadingProjection.status(completed: fact, ratio: ratio, sourceType: type)
                    #expect(state == (fact == true ? .read : .unread))
                    var row = LocalLibraryRecord(id: "unique", articleID: "episode", sourceType: type.rawValue,
                                                 canonicalURL: "https://readerpod.invalid/first",
                                                 title: "First")
                    row.progressRatio = ratio
                    row.readCompleted = fact
                    #expect(row.isCompleted == (fact == true))
                }
            }
        }
        #expect(ReadingProjection.status(completed: nil, ratio: 1, sourceType: .web) == .read)
        #expect(ReadingProjection.status(completed: false, ratio: 1, sourceType: .web) == .inProgress)
    }
}
