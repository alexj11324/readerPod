import Foundation
import Testing
@testable import ReaderPodCore

@Suite("SavedVia Backward-Compatible Wire Decoding")
struct SavedViaContractTests {
    @Test(
        "Decodes browser_extension, newsletter_forwarding, and all known SavedVia values inside LibraryItemDTO",
        arguments: [
            ("manual", SavedVia.manual),
            ("share_extension", SavedVia.shareExtension),
            ("authorized_web", SavedVia.authorizedWeb),
            ("rss", SavedVia.rss),
            ("file_import", SavedVia.fileImport),
            ("browser_extension", SavedVia.browserExtension),
            ("newsletter_forwarding", SavedVia.newsletterForwarding),
        ]
    )
    func decodesKnownSavedViaValues(wireValue: String, expected: SavedVia) throws {
        let payload = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "article_id": "22222222-2222-2222-2222-222222222222",
          "state": "queue",
          "queue_order": 1000.0,
          "is_pinned": false,
          "is_favorite": false,
          "tags": ["research"],
          "note": "",
          "progress_ratio": 0.0,
          "saved_via": "\(wireValue)",
          "import_status": "ready",
          "saved_at": 0,
          "article": {
            "id": "22222222-2222-2222-2222-222222222222",
            "source_type": "web",
            "canonical_url": "https://example.org/essay",
            "source_domain": "example.org",
            "title": "Sample Essay",
            "authors": ["Ada Lovelace"],
            "detected_language": "en",
            "access_state": "public_full",
            "word_count": 420,
            "content_version": 1
          }
        }
        """

        let decoded = try JSONDecoder().decode(LibraryItemDTO.self, from: Data(payload.utf8))
        #expect(decoded.savedVia == expected)
        #expect(decoded.savedVia.rawValue == wireValue)

        let roundTrip = try JSONDecoder().decode(
            LibraryItemDTO.self,
            from: JSONEncoder().encode(decoded)
        )
        #expect(roundTrip.savedVia == expected)
    }

    @Test("Falls back safely to .manual for unknown future saved_via values without crashing Codable")
    func decodesUnknownFutureSavedViaSafely() throws {
        let payload = """
        {
          "id": "11111111-1111-1111-1111-111111111112",
          "article_id": "22222222-2222-2222-2222-222222222223",
          "state": "queue",
          "queue_order": 2000.0,
          "is_pinned": false,
          "is_favorite": false,
          "tags": [],
          "note": "",
          "progress_ratio": 0.0,
          "saved_via": "future_client_v99",
          "import_status": "ready",
          "saved_at": 0,
          "article": {
            "id": "22222222-2222-2222-2222-222222222223",
            "source_type": "web",
            "canonical_url": "https://example.org/future",
            "source_domain": "example.org",
            "title": "Future Client Save",
            "authors": [],
            "detected_language": "en",
            "access_state": "public_full",
            "word_count": 120,
            "content_version": 1
          }
        }
        """

        let decoded = try JSONDecoder().decode(LibraryItemDTO.self, from: Data(payload.utf8))
        #expect(decoded.savedVia == .manual)

        let direct = try JSONDecoder().decode(SavedVia.self, from: Data("\"brand_new_source\"".utf8))
        #expect(direct == .manual)
    }
}
