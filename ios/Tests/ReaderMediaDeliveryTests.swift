#if DEBUG && targetEnvironment(simulator)
import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class ReaderMediaDeliveryTests: XCTestCase {
    private func image(_ path: String) throws -> URL {
        try XCTUnwrap(URL(string: "https://media.invalid/" + path))
    }

    private func settled(_ predicate: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !predicate() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate())
    }

    /// Model only the documented media_ref/canonical_url, never any publisher
    /// content. Feed the prepared request straight to URLProtocol: no dataTask,
    /// URLSession send, DNS, or attempted image download for public hosts.
    func testPreparedRequestKeepsRecordedPublicURLAndSyntheticQueryExactly() throws {
        let article = try XCTUnwrap(URL(string: "https://sspai.com/post/120727"))
        let known = "https://cdnfile.sspai.com/2026/12/07/b71c9baa03b45685106b71f148925bd0.png"
        let synthetic = "https://assets.example/image-rendition.png?t=resize,w_900&k=v%2F2+abc"
        let payload: [String: Any] = [
            "title": "Synthetic media fixture",
            "canonical_url": article.absoluteString, "access_state": "public_full",
            "content_version": 1,
            "blocks": [
                ["locator_id": "lead", "position": 0, "block_type": "paragraph",
                 "plain_text": String(repeating: "A local example of choosing image references from a typed document. ", count: 8)],
                ["locator_id": "first", "position": 1, "block_type": "image",
                 "plain_text": "Test image", "media_ref": known],
                ["locator_id": "second", "position": 2, "block_type": "image",
                 "plain_text": "Synthetic query", "media_ref": synthetic]
            ]
        ]
        let decoded = try XCTUnwrap(LiveWebArticleExtractor.decodeEdgeReading(
            data: JSONSerialization.data(withJSONObject: payload), url: article
        ))
        let urls = decoded.blocks.filter { $0.blockType == "image" }.compactMap(\.mediaRef)
        XCTAssertEqual(urls, [known, synthetic])
        ReaderImageFixtureProtocol.clear()
        let session = ReaderImageFixtureProtocol.session()
        defer { session.invalidateAndCancel() }
        let cache = RemoteImageCache(isolatedArtworkSession: session)
        let referrer = ImageRefererPolicy.originReferer(forArticleURL: article)
        for (url, expected) in zip(urls, [known, synthetic]) {
            let prepared = cache.makeImageRequest(
                fetchURL: try XCTUnwrap(URL(string: url)), refererURL: referrer, bypassCache: false
            )
            XCTAssertTrue(ReaderImageFixtureProtocol.canInit(with: prepared))
            let receiver = ReaderImageFixtureProtocol(request: prepared, cachedResponse: nil, client: nil)
            receiver.startLoading()
            XCTAssertEqual(receiver.request.url?.absoluteString, expected)
            XCTAssertEqual(receiver.request.value(forHTTPHeaderField: "Referer"), "https://sspai.com/")
            XCTAssertEqual(receiver.request.httpMethod, "GET")
            XCTAssertFalse(receiver.request.httpShouldHandleCookies)
            XCTAssertNil(receiver.request.value(forHTTPHeaderField: "Authorization"))
        }
        XCTAssertEqual(ReaderImageFixtureProtocol.stats.intercepted, 2)
    }

    func testDenialAndRetryStayScopedToOneTransfer() async throws {
        ReaderImageFixtureProtocol.clear()
        let session = ReaderImageFixtureProtocol.session()
        defer { session.invalidateAndCancel() }
        let cache = RemoteImageCache(isolatedArtworkSession: session)
        let origin = try XCTUnwrap(URL(string: "https://publisher.example/posts/original"))
        let blocked = try await cache.loadImageOutcome(for: image("denied"), refererURL: origin)
        XCTAssertEqual(blocked.httpStatus, 403)
        XCTAssertEqual(blocked.detailedErrorCategory, .http403)
        XCTAssertEqual(blocked.detailedErrorCategory?.canRetryImage, false)
        XCTAssertFalse(blocked.retriedWithReferer)
        let timeout = try await cache.loadImageOutcome(for: image("timeout"), refererURL: origin)
        XCTAssertEqual(timeout.detailedErrorCategory, .timeout)
        XCTAssertNil(timeout.image)
        let retry = try await cache.loadImageOutcome(for: image("timeout"), refererURL: origin, bypassCache: true)
        XCTAssertEqual(retry.httpStatus, 200)
        XCTAssertNotNil(retry.image)
        XCTAssertNil(retry.detailedErrorCategory)
        XCTAssertEqual(ReaderImageFixtureProtocol.stats.paths, ["denied", "timeout", "timeout"])
        let interruptions: [(String, FeedRefreshErrorCategory)] = [
            ("offline", .offline), ("interrupted", .connectionInterrupted), ("restricted", .dataRestricted)
        ]
        for (name, expected) in interruptions {
            let result = try await cache.loadImageOutcome(for: image(name))
            XCTAssertEqual(result.detailedErrorCategory, expected)
            XCTAssertEqual(result.errorCategory == .offline, expected == .offline)
            XCTAssertNil(result.image)
        }
        XCTAssertEqual(ReaderImageFixtureProtocol.stats.calls["denied"], 1)
    }

    func testThumbnailDoesNotCountAsAnInlineRetry() async throws {
        ReaderImageFixtureProtocol.clear()
        let session = ReaderImageFixtureProtocol.session()
        defer { session.invalidateAndCancel() }
        let cache = RemoteImageCache(isolatedArtworkSession: session)
        let origin = try XCTUnwrap(URL(string: "https://publisher.example/posts/original"))
        for (name, expected) in [("timeout", FeedRefreshErrorCategory.timeout), ("offline", .offline)] {
            let resource = try image(name)
            let thumbnail = await cache.loadImageOutcome(for: resource)
            XCTAssertNil(thumbnail.image)
            XCTAssertFalse(thumbnail.usedArticleReferer)
            let first = await cache.loadImageOutcome(for: resource, refererURL: origin)
            XCTAssertTrue(first.usedArticleReferer)
            XCTAssertEqual(first.detailedErrorCategory, expected)
            XCTAssertNil(first.image)
            XCTAssertEqual(ReaderImageFixtureProtocol.stats.inlineCalls[name], 1)
            XCTAssertNil(ReaderImageFixtureProtocol.stats.explicitRetries[name])
            let next = await cache.loadImageOutcome(for: resource, refererURL: origin, bypassCache: true)
            XCTAssertNotNil(next.image)
            XCTAssertEqual(ReaderImageFixtureProtocol.stats.calls[name], 3)
            XCTAssertEqual(ReaderImageFixtureProtocol.stats.inlineCalls[name], 2)
            XCTAssertEqual(ReaderImageFixtureProtocol.stats.explicitRetries[name], 1)
        }
    }

    func testLastObserverCancelsAndAnIndependentOpenMayLoad() async throws {
        ReaderImageFixtureProtocol.clear()
        let session = ReaderImageFixtureProtocol.session()
        defer { session.invalidateAndCancel() }
        let cache = RemoteImageCache(isolatedArtworkSession: session)
        let url = try image("suspended")
        let waiting = Task { await cache.loadImageOutcome(for: url) }
        try await settled { ReaderImageFixtureProtocol.stats.calls["suspended"] == 1 }
        waiting.cancel()
        let cancelled = await waiting.value
        try await settled { ReaderImageFixtureProtocol.stats.stops["suspended"] == 1 }
        XCTAssertNil(cancelled.image)
        XCTAssertEqual(cancelled.detailedErrorCategory, .cancelled)
        XCTAssertNil(cache.memoryImage(for: url))
        let independent = await cache.loadImageOutcome(for: url)
        XCTAssertNotNil(independent.image)
        XCTAssertEqual(ReaderImageFixtureProtocol.stats.paths, ["suspended", "suspended"])
    }

    func testAtomHTMLPreviewAndDirectArticleKeepOnlyVerifiedLinks() throws {
        let href = "https://destination.example/full?edition=2"
        let canonical = try XCTUnwrap(URL(string: "https://publisher.example/posts/original"))
        let html = "原文🙂：<a href=\"\(href)\"><em>资料🙂…</em></a>"
        let escaped = html.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom"><title>Fixture</title><id>urn:uuid:aa</id>
        <entry><title>Atom Preview Notebook</title><id>urn:uuid:ab</id><link href="\(canonical.absoluteString)"/>
        <summary type="html">\(escaped)</summary></entry></feed>
        """
        let head = try XCTUnwrap(RSSFeedFetcher().parse(data: Data(xml.utf8), baseURL: canonical).entries.first)
        XCTAssertEqual(head.bodyCompleteness, .summaryOnly)
        XCTAssertTrue(head.blocks.isEmpty)
        XCTAssertEqual(head.summaryRichSpans, [RichSpan(start: 5, end: 10, kind: "link", href: href)])
        let preview = try XCTUnwrap(FeedLinkPreview(entry: head))
        let rendered = ReaderInlineAttributedText.make(
            "偏移后的译文：资料🙂…", source: preview.text, spans: preview.spans, translated: true
        )
        let linked = rendered.runs.filter { $0.link != nil }
        XCTAssertEqual(linked.count, 1)
        let verified = try XCTUnwrap(linked.first)
        XCTAssertEqual(verified.link?.absoluteString, href)
        XCTAssertEqual(String(rendered[verified.range].characters), "资料🙂…")
        let omitted = ReaderInlineAttributedText.make(
            "另一段译文", source: preview.text, spans: preview.spans, translated: true
        )
        XCTAssertTrue(omitted.runs.allSatisfy { $0.link == nil })

        let context = String(repeating: "The rocks at low tide showed the geological boundaries near the waterline. ", count: 8)
        let captured = """
        <html><head><title>Boundary Notebook</title></head><body><article>
        <p>\(context)</p><blockquote>\(html)</blockquote><p>After the tide turned, the shore was dark. \(context)</p>
        </article></body></html>
        """
        let article = try XCTUnwrap(LiveWebArticleExtractor.extractFromCapturedHTML(html: captured, baseURL: canonical))
        let quote = try XCTUnwrap(article.blocks.first(where: { $0.plainText.contains("资料🙂…") }))
        XCTAssertEqual(quote.richSpans?.first?.href, href)
    }
}
#endif
