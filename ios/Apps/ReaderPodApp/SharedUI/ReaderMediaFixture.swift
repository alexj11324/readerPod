#if DEBUG && targetEnvironment(simulator)
import Foundation
import ReaderPodCore
import os

/// A closed synthetic image service. This session handles *every* request
/// (including unknowns) here, without an actual publisher or DNS resolution.
// unchecked-sendable-justification: All mutable counters are held under one OSAllocatedUnfairLock.
final class ReaderImageFixtureProtocol: URLProtocol, @unchecked Sendable {
    struct Statistics: Sendable {
        var calls: [String: Int] = [:]
        var stops: [String: Int] = [:]
        var paths: [String] = []
        var inlineCalls: [String: Int] = [:]
        var explicitRetries: [String: Int] = [:]
        var intercepted = 0
    }

    private static let counters = OSAllocatedUnfairLock(initialState: Statistics())

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReaderImageFixtureProtocol.self]
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }

    static var stats: Statistics { counters.withLock { $0 } }
    static func clear() { counters.withLock { $0 = Statistics() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.host == "media.invalid", url.scheme == "https" else {
            Self.counters.withLock { $0.intercepted += 1 }
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let path = url.lastPathComponent
        let inline = request.value(forHTTPHeaderField: "Referer") == "https://publisher.example/"
        let retry = request.cachePolicy == .reloadIgnoringLocalCacheData
        let attempt = Self.counters.withLock { value in
            value.calls[path, default: 0] += 1
            value.paths.append(path)
            if inline {
                value.inlineCalls[path, default: 0] += 1
                if retry { value.explicitRetries[path, default: 0] += 1 }
                return value.inlineCalls[path, default: 0]
            }
            return value.calls[path, default: 0]
        }
        // Queue thumbnails and the reader can lawfully request this asset
        // separately. Only the reader's first explicit retry unlocks pixels.
        let controlled = path == "timeout" || path == "offline"
        if controlled ? !(inline && retry && attempt == 2) : attempt == 1 {
            let reason: URLError.Code?
            switch path {
            case "timeout": reason = .timedOut
            case "offline": reason = .notConnectedToInternet
            case "restricted": reason = .dataNotAllowed
            case "interrupted": reason = .networkConnectionLost
            case "suspended": return
            default: reason = nil
            }
            if let reason {
                client?.urlProtocol(self, didFailWithError: URLError(reason))
                return
            }
        }
        let denied = path == "denied"
        guard let response = HTTPURLResponse(
            url: url, statusCode: denied ? 403 : 200, httpVersion: "HTTP/1.1",
            headerFields: ["Cache-Control":"no-store", "Content-Type":denied ? "text/plain" : "image/png"]
        ) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !denied, let sample = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAAAkCAIAAAC2bqvFAAAAVUlEQVR4nO3PUQnAMBTAwGqpsmmpmCmowInYx/EgEAG5tc87usUPAuiDAPoggD4IoA8C6IMA+iCAPgigDwLog7+Ae57RBdAF0AXQBdAF0AXQBdCNB3zQk8q1eIaIHgAAAABJRU5ErkJggg==") {
            client?.urlProtocol(self, didLoad: sample)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        guard let path = request.url?.lastPathComponent else { return }
        Self.counters.withLock { $0.stops[path, default: 0] += 1 }
    }
}

extension ReaderPodIsolatedAcceptance {
    /// Use the ordinary renderer, cache and library. Only the data source
    /// is synthetic, on the uncredentialed in-memory app test harness.
    static func seedMedia(_ store: ReaderPodAppStore, arguments args: [String]) {
        let preview = args.contains("--reader-preview-qa")
        let images = args.contains("--reader-images-qa")
        let canonical = "https://publisher.example/posts/original"
        let link = "https://destination.example/full?edition=2"
        let text = "Original: 资料🙂…"
        let label = (text as NSString).range(of: "资料🙂…")
        let prose = ContentBlock(
            locatorID: "origin-quote", position: 0, blockType: "blockquote", plainText: text,
            richSpans: [RichSpan(start: label.location, end: NSMaxRange(label), kind: "link", href: link)]
        )
        var blocks: [ContentBlock] = []
        if !preview {
            if images {
                let path = args.contains("--transient-image-qa") ? "timeout"
                    : (args.contains("--offline-image-qa") ? "offline" : "denied")
                blocks.append(ContentBlock(
                    locatorID: "origin-image", position: 0, blockType: "image", plainText: "Field photograph",
                    mediaRef: "https://media.invalid/" + path
                ))
            } else {
                blocks.append(prose)
            }
            for index in 1...8 {
                blocks.append(ContentBlock(
                    locatorID: "origin-p\(index)", position: index, blockType: "paragraph",
                    plainText: "A field observation from the voyage. Survey point \(index) was recorded between the beach and the river mouth."
                ))
            }
        }
        let card = DiscoverCardItem(
            id: "isolated-coast", articleID: "isolated-coast-work", canonicalURL: canonical,
            sourceName: "Fixture", sourceDomain: "publisher.example", authors: [],
            title: preview ? "Atom Preview Notebook" : "Boundary Notebook", summary: "",
            detectedLanguage: "en", translatedTitle: nil, translatedSummary: nil, readingTimeMinutes: 3,
            coverImageURL: nil, editorialTone: .slate, topics: [], reasonKind: .editorialPick,
            reasonLabel: "Top Picks", publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            blocks: blocks, contentKind: "article", bodyCompleteness: preview ? .summaryOnly : .full
        )
        var item = store.saveDiscoverCard(card, recordSaveSignal: false, suppressBanner: true)
        guard let index = store.items.firstIndex(where: { $0.id == item.id }) else { return }
        if preview {
            let xml = """
            <feed xmlns="http://www.w3.org/2005/Atom"><title>Fixture</title><id>urn:uuid:aa</id>
            <entry><title>Atom Preview Notebook</title><id>urn:uuid:ab</id><link href="\(canonical)"/>
            <summary type="html">原文🙂：&lt;a href="\(link)"&gt;资料🙂…&lt;/a&gt;</summary></entry></feed>
            """
            guard let entry = try? RSSFeedFetcher().parse(
                data: Data(xml.utf8), baseURL: URL(string: canonical)
            ).entries.first else { return }
            item.savedVia = .rss
            item.summary = entry.summary
            item.contentVersion = entry.contentVersion
            item.bodyCompleteness = entry.bodyCompleteness
            item.accessState = .partialExtraction
            item.importStatus = "queued"
            item.feedPreview = FeedLinkPreview(entry: entry)
            guard store.persistImportedItem(item) else { return }
            store.items[index] = item
        } else if !images {
            store.languagePreferences.preferredReadLanguage = .zhHans
            store.languagePreferences.autoTranslateArticles = false
            let cache = LiveTranslationCache.shared
            let scope = item.textScope
            let title = cache.titleLocatorID(for: item.articleID, originalTitle: item.title)
            var entries = [scope.key(locatorID: title, source: item.title, targetLanguage: .zhHans): "边界笔记"]
            for block in blocks {
                entries[scope.key(block: block, targetLanguage: .zhHans)] = block.position == 0
                    ? "译文：资料🙂…" : "河口和沙滩之间的第\(block.position)处观察点。"
            }
            cache.installFixture(entries)
        }
    }
}
#endif
