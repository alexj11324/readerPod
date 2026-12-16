import Testing
@testable import ReaderPodCore

@Test func longCreatorPlainTextPreservesLiteralArrowsAndFormatNames() {
    var lines = (0..<4_001).map { "Line \($0) is intact 嗨😀." }
    // Equal text in adjacent normalized groups must remain separate rows.
    for i in 30...35 { lines[i] = "Repeated refrain stays intact." }
    lines[700] = "Host: in the example queued --> running is the transition."
    lines[2_100] = "WEBVTT is the subtitle format discussed in this conversation."
    lines[3_500] = "00:01.000 --> 00:02.000"
    let source = "\u{FEFF}" + lines.joined(separator: "\r\n\r\n")

    let blocks = PodcastRSSTranscript.parse(
        .init(text: source, mediaType: "text/plain; charset=utf-8"), format: .plainText
    )
    #expect(!blocks.isEmpty)
    #expect(blocks.count <= 2_000)
    #expect(blocks.allSatisfy { $0.podcastCueTiming == nil })
    #expect(blocks.map(\.plainText).joined(separator: "\n") == lines.joined(separator: "\n"))
    #expect(Set(blocks.map(\.locatorID)).count == blocks.count)
}

@Test func creatorPlainFormatDoesNotTreatOpeningCaptionStructureAsText() {
    let mislabeled = [
        "WEBVTT\n\n00:00.000 --> 00:01.000\nReal timed words.",
        "WEBVTT\tMalformed caption\n\nThere are no usable cues in this file.",
        "1\n00:00:00,000 --> 00:00:01,000\nThese words belong to a timed format.",
        "1\n-00:00:00,000 --> 00:00:01,000\nInvalid clock, still a typed caption shape.",
        "00:02.000 --> 00:01.000\nReversed clock, still typed caption shape."
    ]
    for text in mislabeled {
        let result = PodcastRSSTranscript.parse(.init(text: text, mediaType: "text/plain"), format: .plainText)
        #expect(result.isEmpty)
    }

    let timed = PodcastRSSTranscript.parse(
        .init(text: mislabeled[0], mediaType: "text/vtt"), format: .webVTT
    )
    #expect(timed.count == 1)
    #expect(timed.first?.podcastCueTiming?.startMS == 0)
    #expect(timed.first?.podcastCueTiming?.endMS == 1_000)
    #expect(PodcastRSSTranscript.parse(.init(text: mislabeled[3]), format: .subRip).isEmpty)
}
