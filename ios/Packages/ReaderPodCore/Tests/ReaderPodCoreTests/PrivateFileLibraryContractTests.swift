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

@Test func privateFileIdentityRequiresProvenanceAndExactCanonicalRoute() throws {
    let id = "3c84af11-2b4b-4d4c-b95c-76ac666ba584"
    #expect(LibraryFileDocument(canonicalURL: "document://epub/\(id)", sourceType: .epub, savedVia: .fileImport, access: .authorizedFull)?.id.uuidString.lowercased() == id)
    for invalid in ["https://epub/\(id)", "document://pdf/\(id)", "document://epub/\(id)/extra", "document://epub/\(id)?x=y"] {
        #expect(LibraryFileDocument(canonicalURL: invalid, sourceType: .epub, savedVia: .fileImport, access: .authorizedFull) == nil)
    }
    #expect(LibraryFileDocument(canonicalURL: "document://epub/\(id)", sourceType: .epub, savedVia: .manual, access: .authorizedFull) == nil)
}

@Test func privateFileBearerIsOnlyForExactFirstPartyPaths() throws {
    let id = "3c84af11-2b4b-4d4c-b95c-76ac666ba584"
    let authority = ReaderPodProductRequest(baseURL: try #require(URL(string: "https://api.fixture.invalid/v1")))
    for (host, route, allowed) in [
        ("api.fixture.invalid", "/extended/documents/\(id)/download", true),
        ("cdn.fixture.invalid", "/extended/documents/\(id)/download", false),
        ("api.fixture.invalid", "/extended/documents/\(id)/anything", false)
    ] {
        let request = URLRequest(url: try #require(URL(string: "https://\(host)/v1\(route)")))
        #expect(authority.permits(request, purpose: .document) == allowed)
    }
}

@Test func documentUploadNeverAcceptsTheFinalObject() throws {
    let id = try #require(UUID(uuidString: "3c84af11-2b4b-4d4c-b95c-76ac666ba584"))
    let object = id.uuidString.lowercased()
    let base = "https://fixture.r2.cloudflarestorage.com/bucket/private/owner"
    for (path, allowed) in [
        ("document-uploads/\(object).pdf?X-Amz-Signature=fixture", true),
        ("pdfs/\(object).pdf?X-Amz-Signature=fixture", false),
        ("document-uploads/\(object).epub?X-Amz-Signature=fixture", false),
        ("document-uploads/\(object).pdf", false)
    ] {
        let target = try #require(URL(string: "\(base)/\(path)"))
        #expect(LibraryFileDocument.permitsUpload(to: target, id: id, format: .pdf) == allowed)
    }
}
