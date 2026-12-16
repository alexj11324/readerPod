#if DEBUG
import Foundation
import ReaderPodCore
import Testing
@testable import ReaderPod

@Suite("Stable translation capability and wire receipts")
struct StableTranslationContractTests {
    private static let body = #"{"locator_contract":"stable_leaf_v1","revision_echo":true,"max_blocks":12,"transport":["json","sse"]}"#
    private actor OfferTransport: HTTPTransport {
        var requests: [URLRequest] = []
        let status: Int
        let cache: String
        let body: String
        let different: Bool

        init(status: Int = 200, cache: String = "private, no-store", body: String = StableTranslationContractTests.body, different: Bool = false) {
            self.status = status
            self.cache = cache
            self.body = body
            self.different = different
        }
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            let url = different ? URL(string: "https://example.invalid/elsewhere") : request.url
            guard let url, let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Type": "application/json", "Cache-Control": cache, "Vary": "Authorization"
                ]
            ) else { throw URLError(.badURL) }
            return (Data(body.utf8), response)
        }
    }

    @Test func negotiatedSupportDoesNotGrantSignedDispatch() {
        let signed = ReaderTextScope(articleID: "work", contentVersion: 1, ownerKey: "A")
        let guest = ReaderTextScope(articleID: "work", contentVersion: 1, ownerKey: nil)
        #expect(!StableTranslationContract.canDispatch(scope: guest, bearerToken: "synthetic"))
        #expect(!StableTranslationContract.canDispatch(scope: signed, bearerToken: nil))
        #expect(!StableTranslationContract.canDispatch(scope: signed, bearerToken: " "))
        #expect(StableTranslationContract.canDispatch(scope: signed, bearerToken: "synthetic"))
    }

    @Test func oneBodylessReadIsTheOnlyProbe() async throws {
        let base = try #require(URL(string: "https://fixture.invalid/v1"))
        let good = OfferTransport()
        let grant = await StableTranslationContract.negotiate(base: base, revision: "rev-fixture", bearerToken: nil, transport: good)
        #expect(grant?.stream.absoluteString == "https://fixture.invalid/v1/translations/blocks/stable/stream")
        #expect(grant?.json.absoluteString == "https://fixture.invalid/v1/translations/blocks/stable")
        let log = await good.requests
        #expect(log.count == 1)
        #expect(log[0].httpMethod == "GET")
        #expect(log[0].url?.absoluteString == "https://fixture.invalid/v1/translations/blocks/capabilities")
        #expect(log[0].httpBody == nil)
        #expect(log[0].value(forHTTPHeaderField: "Authorization") == nil)
        for offer in [
            OfferTransport(status: 404), OfferTransport(status: 401), OfferTransport(status: 503),
            OfferTransport(cache: "public, max-age=90"), OfferTransport(body: "{}"),
            OfferTransport(different: true), OfferTransport(body: Self.body.replacingOccurrences(of: "true", with: "false")),
            OfferTransport(body: Self.body.replacingOccurrences(of: "stable_leaf_v1", with: "legacy"))
        ] {
            let failed = await StableTranslationContract.negotiate(base: base, revision: "rev-fixture", bearerToken: nil, transport: offer)
            #expect(failed == nil)
            let attempts = await offer.requests
            #expect(attempts.count == 1 && attempts.first?.httpMethod == "GET")
        }
    }

    private func receipt() throws -> TranslationDelivery {
        try #require(TranslationDelivery(
            batch: [("unit1_a", "Reference"), ("unit1_b", "Reference")], language: "zh-Hans", revision: "rev-fixture"
        ))
    }

    @Test func noPreviewOrCommitUntilExactCurrentMembershipAndTerminal() throws {
        let first = Data(#"{"type":"block","locator_revision":"rev-fixture","locator_id":"unit1_a","translated_text":"安装指南","cached":false}"#.utf8)
        let last = Data(#"{"type":"block","locator_revision":"rev-fixture","locator_id":"unit1_b","translated_text":"标点与格式说明","cached":false}"#.utf8)
        let done = Data(#"{"type":"done","locator_revision":"rev-fixture","validated_count":2,"unresolved_locator_ids":[],"cache_hits":0,"cache_misses":2}"#.utf8)
        var current = try receipt()
        #expect(current.ingest(last, eventName: nil) == nil)
        #expect(current.ingest(first, eventName: nil) == nil)
        #expect(current.ingest(done, eventName: nil) == .commit(["unit1_a": "安装指南", "unit1_b": "标点与格式说明"]))
        #expect(current.isComplete)
        for bad in [
            #"{"type":"done","validated_count":2,"unresolved_locator_ids":[]}"#,
            #"{"type":"done","locator_revision":"unrelated","validated_count":2,"unresolved_locator_ids":[]}"#,
            #"{"type":"done","locator_revision":"rev-fixture","validated_count":2}"#,
            #"{"type":"done","locator_revision":"rev-fixture","validated_count":1,"unresolved_locator_ids":["unit1_b"]}"#,
            #"{"type":"error","locator_revision":"rev-fixture","message":"Translation could not finish"}"#
        ] {
            var invalid = try receipt()
            #expect(invalid.ingest(first, eventName: nil) == nil)
            #expect(invalid.ingest(last, eventName: nil) == nil)
            #expect(invalid.ingest(Data(bad.utf8), eventName: nil) == .failed)
            #expect(!invalid.isComplete)
        }
        var duplicate = try receipt()
        #expect(duplicate.ingest(last, eventName: nil) == nil)
        #expect(duplicate.ingest(last, eventName: nil) == .failed)
        var old = try receipt()
        let stale = Data(#"{"type":"block","locator_revision":"old","locator_id":"unit1_a","translated_text":"过期"}"#.utf8)
        #expect(old.ingest(stale, eventName: nil) == .failed)
    }

    @Test func cancellationOrFailureCannotRepostUnderAnotherViewport() {
        var pending = StableTranslationAttempts()
        let account = ReaderTextScope(articleID: "article", contentVersion: 3, ownerKey: "a")
        let other = ReaderTextScope(articleID: "article", contentVersion: 3, ownerKey: "b")
        let revised = ReaderTextScope(articleID: "article", contentVersion: 4, ownerKey: "a")
        let key = StableTranslationAttempts.key(scope: account, target: .zhHans)
        let one = pending.reserve(["first", "second"], for: key)
        #expect(one && pending.hasPending(for: key))
        let reserved103 = !pending.reserve(["first", "third"], for: key)
        #expect(reserved103)
        #expect(!pending.contains("third", for: key))
        let reserved105 = pending.reserve(["third"], for: key)
        #expect(reserved105)
        pending.verified(["third"], for: key)
        #expect(pending.hasPending(for: key))
        #expect(!pending.hasPending(for: StableTranslationAttempts.key(scope: other, target: .zhHans)))
        #expect(!pending.hasPending(for: StableTranslationAttempts.key(scope: revised, target: .zhHans)))
        pending.verified(["first", "second"], for: key)
        #expect(!pending.hasPending(for: key))
        let reserved112 = !pending.reserve(["1", "2", "3", "4", "5"], for: key)
        #expect(reserved112)
        let reserved113 = !pending.reserve(["1", "1"], for: key)
        #expect(reserved113)
    }
}
#endif
