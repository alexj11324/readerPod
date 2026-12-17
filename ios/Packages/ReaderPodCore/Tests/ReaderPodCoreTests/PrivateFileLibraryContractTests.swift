import Foundation
import Testing
@testable import ReaderPodCore

@Test(arguments: [("pdf", "file_import"), ("epub", "file_import"), ("web", "manual")])
func signedLibraryFileRowsPreserveServerTypeAndProvenance(type: String, provenance: String) throws {
    let access = type == "web" ? "public_full" : "authorized_full"
    let row = """
        {"id":"row","article_id":"article","state":"queue","queue_order":1,
         "is_pinned":false,"is_favorite":false,"tags":[],"saved_via":"\(provenance)",
         "saved_at":0,"import_status":"ready",
         "article":{"id":"article","source_type":"\(type)","canonical_url":"https://fixture.invalid",
         "source_domain":"fixture.invalid","title":"Synthetic","detected_language":"en",
         "access_state":"\(access)","content_version":1}}
        """
    let decoder = JSONDecoder()
    let item = try decoder.decode(LibraryItemDTO.self, from: Data(row.utf8))
    let roundTrip = try decoder.decode(LibraryItemDTO.self, from: JSONEncoder().encode(item))
    #expect(roundTrip.article.sourceType.rawValue == type)
    #expect(roundTrip.savedVia.rawValue == provenance)
    #expect(roundTrip.article.accessState.rawValue == access)
}
