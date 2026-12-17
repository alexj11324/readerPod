import Foundation
import Testing
@testable import ReaderPodCore

private func discoverSavedRow(status: String = "ready", access: String = "public_full") throws -> LibraryItemDTO {
    let fixture = """
        {"id":"3c84af11-2b4b-4d4c-b95c-76ac666ba584","article_id":"same-article","state":"queue",
         "queue_order":0,"is_pinned":false,"is_favorite":false,"tags":[],"saved_via":"manual",
         "saved_at":0,"import_status":"\(status)",
         "article":{"id":"same-article","source_type":"web","canonical_url":"https://fixture.invalid/story",
         "source_domain":"fixture.invalid","title":"Fixture","detected_language":"en",
         "access_state":"\(access)","content_version":1}}
        """
    return try JSONDecoder().decode(LibraryItemDTO.self, from: Data(fixture.utf8))
}

@Test func discoverQueueReceiptRejectsMetadataStaleEditionAndWrongArticle() throws {
    let row = try discoverSavedRow()
    let paragraph = ContentBlock(locatorID: "test", position: 0, blockType: "paragraph", plainText: "Owned synthetic readable body.")
    let placeholder = ContentBlock(locatorID: "pending", position: 0, blockType: "paragraph", plainText: "Queued for extraction")
    func payload(_ article: String, _ version: Int, _ blocks: [ContentBlock]) -> ArticleContentPayload {
        ArticleContentPayload(articleID: article, contentVersion: version, detectedLanguage: "en", blocks: blocks)
    }
    #expect(DiscoverQueueSaveReceipt.matchesArticle(row, canonicalMatches: true))
    #expect(!DiscoverQueueSaveReceipt.matchesArticle(row, canonicalMatches: false))
    #expect(DiscoverQueueSaveReceipt.matchesReadableBody(row, content: payload("same-article", 1, [paragraph])))
    #expect(!DiscoverQueueSaveReceipt.matchesReadableBody(row, content: payload("same-article", 1, [])))
    #expect(!DiscoverQueueSaveReceipt.matchesReadableBody(row, content: payload("same-article", 1, [placeholder])))
    #expect(!DiscoverQueueSaveReceipt.matchesReadableBody(row, content: payload("different", 1, [paragraph])))
    #expect(!DiscoverQueueSaveReceipt.matchesReadableBody(row, content: payload("same-article", 2, [paragraph])))
    let pending = try discoverSavedRow(status: "queued")
    let restricted = try discoverSavedRow(access: "paywall_preview")
    #expect(!DiscoverQueueSaveReceipt.matchesReadableBody(pending, content: payload("same-article", 1, [paragraph])))
    #expect(!DiscoverQueueSaveReceipt.matchesReadableBody(restricted, content: payload("same-article", 1, [paragraph])))
}

@Test func discoverQueueBearerDoesNotAuthorizeOtherWrites() throws {
    let authority = ReaderPodProductRequest(baseURL: try #require(URL(string: "https://api.fixture.invalid/v1")))
    let id = "3c84af11-2b4b-4d4c-b95c-76ac666ba584"
    for (host, path, method, allowed) in [
        ("api.fixture.invalid", "/library/imports", "POST", true),
        ("api.fixture.invalid", "/library/items/\(id)/content", "GET", true),
        ("api.fixture.invalid", "/library/items/\(id)", "PATCH", true),
        ("api.fixture.invalid", "/library/items/\(id)", "DELETE", false),
        ("api.fixture.invalid", "/library/imports/existing-readable", "POST", false),
        ("other.fixture.invalid", "/library/imports", "POST", false)
    ] {
        var request = URLRequest(url: try #require(URL(string: "https://\(host)/v1\(path)")))
        request.httpMethod = method
        #expect(authority.permits(request, purpose: .discoverQueue) == allowed)
    }
}
