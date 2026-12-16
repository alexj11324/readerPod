import Foundation
import Testing
@testable import ReaderPodCore

private let label = "destination.example/2002/11/11/the-law-of-…"
private let destination = "https://destination.example/2002/11/11/the-law-of-abstractions/?ref=atom"
private let original = "🙂 Read " + label + " for context."
private let expectedLink = RichSpan(start: 8, end: 51, kind: "link", href: destination)

private func spans(_ input: String, text: String) -> [RichSpan] {
    ReaderInlineLinks.inHTML(
        input, baseURL: URL(string: "https://publisher.example/posts/original"), plainText: text,
        decode: { $0.replacingOccurrences(of: "&amp;", with: "&") },
        render: { $0.replacing(/<[^>]+>/, with: "").replacing(/\s+/, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines) }
    ) ?? []
}

@Test("Publisher href survives a shortened label, rich markup and UTF-16 offset remapping")
func originalAndBilingualLinkEvidence() {
    let html = "🙂 Read <a title='Review' href=\"\(destination)\"><em>\(label)</em></a> for context."
    let links = spans(html, text: original)
    #expect(links == [expectedLink])
    let translated = "相关内容：\(label) 见原文。"
    let result = ReaderInlineLinks.translated(from: original, to: translated, spans: links)
    #expect(result == [RichSpan(start: 5, end: 48, kind: "link", href: destination)])
    #expect(ReaderInlineLinks.translated(from: original, to: original, spans: links) == links)
    #expect(ReaderInlineLinks.translated(from: original, to: "A different label.", spans: links).isEmpty)
    #expect(ReaderInlineLinks.translated(from: original, to: "\(label) \(label)", spans: links).isEmpty)
}

@Test("Matching labels keep different targets on the original only, preserving text in the translation")
func repeatedPublisherLinksAndResolvedRelativeDestinations() {
    let html = "<a href='../one?x=1&amp;y=2'>Source</a> and <a href='/two'>Source</a>."
    let source = "Source and Source."
    let links = spans(html, text: source)
    #expect(links == [
        RichSpan(start: 0, end: 6, kind: "link", href: "https://publisher.example/one?x=1&y=2"),
        RichSpan(start: 11, end: 17, kind: "link", href: "https://publisher.example/two"),
    ])
    #expect(ReaderInlineLinks.translated(from: source, to: "说明：Source", spans: links).isEmpty)
}

@Test("Only a complete publisher href may attach to an exact visible label")
func inlineLinkEvidenceNeverGuessesOrClipsCoordinates() {
    for html in [
        "<a data-href='https://example.org/'>Read</a>",
        "<a title=\" href='https://example.org/'\">Read</a>",
        "<a href='javascript:void(0)'>Read</a>", "<a href='data:text/plain,test'>Read</a>",
        "<a href='https://person@example.org'>Read</a>", "<a>Read</a>",
        "<a href='/one' href='/two'>Read</a>", "<a href='/lost'>Read",
        "<a href='/one'><a href='/two'>Read</a></a>", "Read"
    ] {
        #expect(spans(html, text: "Read").isEmpty)
    }
    #expect(spans("<a href='/one'>Read</a>", text: "Different").isEmpty)
    let bad = [(-1, 8), (0, 1), (1, 2), (8, 8), (8, 90), (8, Int.max)]
    for (start, end) in bad {
        let suspect = RichSpan(start: start, end: end, kind: "link", href: destination)
        #expect(ReaderInlineLinks.verified(in: original, spans: [suspect]).isEmpty)
    }
}

@Test
func responsiveImageCandidatesKeepPublisherQueryAndPath() {
    let endpoint = "https://assets.example/photos/field-note.png?transform=resize,w_1600&amp;format=png"
    let sourceSet = "/small.png 200w, \(endpoint) 1600w, /medium.png 1024w"
    #expect(ReaderImageSourceSet.preferred(in: sourceSet) == endpoint)
    #expect(ReaderImageSourceSet.preferred(in: "/1.png, \(endpoint)") == endpoint)
    #expect(ReaderImageSourceSet.preferred(in: "\(endpoint) 2x, /low.png 1x") == endpoint)
    #expect(ReaderImageSourceSet.preferred(in: "//assets.example/a/b,c.png 2x") == "//assets.example/a/b,c.png")
    #expect(ReaderImageSourceSet.preferred(in: "data:image/png;base64,AA== 4x, /low.png 1x") == "/low.png")
    #expect(ReaderImageSourceSet.preferred(in: "/ok.png 1x, /wrong.png infx") == "/ok.png")
    #expect(ReaderImageSourceSet.preferred(in: "/ok.png 1x, /wrong.png 2x 3x") == "/ok.png")
    #expect(ReaderImageSourceSet.preferred(in: "javascript:noop 10w") == nil)
    #expect(ReaderImageSourceSet.preferred(in: "data:image/svg+xml,unused") == nil)
    #expect(ReaderImageSourceSet.preferred(in: " \t  ,,,") == nil)
}
