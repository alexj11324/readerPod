import Foundation
import ReaderPodCore
import SwiftUI

/// An optional feed preview, deliberately not a ContentBlock. Hold it only
/// while the same session still has that exact entry and edition in memory.
public struct FeedLinkPreview: Equatable, Sendable {
    let text: String
    let spans: [RichSpan]
    let canonicalURL: String
    let contentVersion: Int

    init?(entry: RSSFeedEntry) {
        guard entry.bodyCompleteness == .summaryOnly, !entry.summaryRichSpans.isEmpty else { return nil }
        text = entry.summary
        spans = entry.summaryRichSpans
        canonicalURL = entry.link
        contentVersion = entry.contentVersion
    }

    func matches(_ item: LibraryItemViewModel) -> Bool {
        canonicalURL == item.canonicalURL && contentVersion == item.contentVersion &&
            text.utf8.elementsEqual(item.summary.utf8) && item.accessState == .partialExtraction
    }
}

enum ReaderInlineAttributedText {
    static func make(_ text: String, source: String, spans: [RichSpan]?, translated: Bool) -> AttributedString {
        var result = AttributedString(text)
        let links = translated
            ? ReaderInlineLinks.translated(from: source, to: text, spans: spans)
            : ReaderInlineLinks.verified(in: text, spans: spans)
        for link in links {
            let ns = NSRange(location: link.start, length: link.end - link.start)
            guard let range = Range(ns, in: result), let url = ReaderInlineLinks.target(link.href) else { continue }
            result[range].link = url
            result[range].underlineStyle = .single
        }
        return result
    }
}

struct FeedLinkPreviewView: View {
    let preview: FeedLinkPreview
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Feed preview").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(ReaderInlineAttributedText.make(
                preview.text, source: preview.text, spans: preview.spans, translated: false
            ))
            .modifier(ReaderInlineDestination())
        }
    }
}

/// Following a link inside a paragraph is not permission to import the
/// destination into the user's library. Use one action for both renderers.
struct ReaderInlineDestination: ViewModifier {
    #if DEBUG && targetEnvironment(simulator)
    @State private var capturedURL: URL?
    #endif

    func body(content: Content) -> some View {
        #if DEBUG && targetEnvironment(simulator)
        if ReaderPodIsolatedAcceptance.requested {
            content
                .environment(\.openURL, OpenURLAction { url in
                    capturedURL = url
                    return .handled
                })
                .alert("Link destination", isPresented: Binding(
                    get: { capturedURL != nil }, set: { if !$0 { capturedURL = nil } }
                ), presenting: capturedURL) { _ in
                    Button("Close", role: .cancel) { capturedURL = nil }
                } message: { url in
                    Text(verbatim: url.absoluteString)
                }
        } else {
            external(content)
        }
        #else
        external(content)
        #endif
    }

    private func external(_ content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            guard ReaderInlineLinks.target(url.absoluteString) == url else { return .discarded }
            return .systemAction
        })
    }
}
