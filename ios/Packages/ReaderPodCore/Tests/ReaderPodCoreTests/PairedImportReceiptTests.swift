import Foundation
import Testing
@testable import ReaderPodCore

// Mounted synthetic 302 → PostgreSQL 17, new manual, cached retry,
// and independent Share Extension account. No auth or user content.
private let pairedImports = #"""
[
  {
    "import_receipt": {
      "version": 1,
      "operation": "manual",
      "submitted_url_sha256": "5e825d45f7a98c5483a348493f05e1d2bf77836d490420057a49b86fcd9fbc32",
      "canonical_url_sha256": "6edc1fc9550ecb5f366acfee2dd163994390b5940a9e2b41341c1d5ff8dbebb6",
      "idempotency_key_sha256": "fec5cab9ad121e9c4784e743dbcf048b94180c16dfbd5610603a2bf1364d4847",
      "library_item_id": "d04bf06a-082a-40af-ad41-14c9d4ca7e90",
      "article_id": "35d55b11-090f-40fc-bba2-3fb6b89da014",
      "content_version": 1,
      "issued_at": "2026-12-15T14:05:17.197Z",
      "expires_at": "2026-12-15T14:15:14Z"
    },
    "deduplicated": false,
    "import_job_id": "c9a8fdf4-9e21-4689-8510-a9e98ea13387",
    "library_item": {
      "id": "d04bf06a-082a-40af-ad41-14c9d4ca7e90",
      "article_id": "35d55b11-090f-40fc-bba2-3fb6b89da014",
      "state": "queue",
      "queue_order": 1000.0,
      "is_pinned": false,
      "is_favorite": false,
      "tags": [],
      "note": "",
      "progress_locator_id": null,
      "progress_ratio": 0.0,
      "is_completed": false,
      "read_revision": 0,
      "saved_via": "manual",
      "import_status": "ready",
      "saved_at": "2026-12-15T14:05:17.179Z",
      "article": {
        "id": "35d55b11-090f-40fc-bba2-3fb6b89da014",
        "source_type": "web",
        "canonical_url": "https://example.org/verified?edition=2",
        "source_domain": "example.org",
        "title": "Field notes",
        "authors": [
          "example.org"
        ],
        "published_at": null,
        "detected_language": "en",
        "access_state": "public_full",
        "fallback_reason": null,
        "word_count": 144,
        "duration_seconds": null,
        "content_version": 1,
        "audio_enclosure_url": null
      }
    }
  },
  {
    "import_receipt": {
      "version": 1,
      "operation": "manual",
      "submitted_url_sha256": "5e825d45f7a98c5483a348493f05e1d2bf77836d490420057a49b86fcd9fbc32",
      "canonical_url_sha256": "6edc1fc9550ecb5f366acfee2dd163994390b5940a9e2b41341c1d5ff8dbebb6",
      "idempotency_key_sha256": "fec5cab9ad121e9c4784e743dbcf048b94180c16dfbd5610603a2bf1364d4847",
      "library_item_id": "d04bf06a-082a-40af-ad41-14c9d4ca7e90",
      "article_id": "35d55b11-090f-40fc-bba2-3fb6b89da014",
      "content_version": 1,
      "issued_at": "2026-12-15T14:05:17.223Z",
      "expires_at": "2026-12-15T14:15:14Z"
    },
    "deduplicated": true,
    "import_job_id": "c9a8fdf4-9e21-4689-8510-a9e98ea13387",
    "library_item": {
      "id": "d04bf06a-082a-40af-ad41-14c9d4ca7e90",
      "article_id": "35d55b11-090f-40fc-bba2-3fb6b89da014",
      "state": "queue",
      "queue_order": 1000.0,
      "is_pinned": false,
      "is_favorite": false,
      "tags": [],
      "note": "",
      "progress_locator_id": null,
      "progress_ratio": 0.0,
      "is_completed": false,
      "read_revision": 0,
      "saved_via": "manual",
      "import_status": "ready",
      "saved_at": "2026-12-15T14:05:17.179Z",
      "article": {
        "id": "35d55b11-090f-40fc-bba2-3fb6b89da014",
        "source_type": "web",
        "canonical_url": "https://example.org/verified?edition=2",
        "source_domain": "example.org",
        "title": "Field notes",
        "authors": [
          "example.org"
        ],
        "published_at": null,
        "detected_language": "en",
        "access_state": "public_full",
        "fallback_reason": null,
        "word_count": 144,
        "duration_seconds": null,
        "content_version": 1,
        "audio_enclosure_url": null
      }
    }
  },
  {
    "import_receipt": {
      "version": 1,
      "operation": "share_extension",
      "submitted_url_sha256": "5e825d45f7a98c5483a348493f05e1d2bf77836d490420057a49b86fcd9fbc32",
      "canonical_url_sha256": "6edc1fc9550ecb5f366acfee2dd163994390b5940a9e2b41341c1d5ff8dbebb6",
      "idempotency_key_sha256": "bc1f4cbbe44c9934ecbc2b419cefdbd437993ae796cca584f7d57aaed5f39db9",
      "library_item_id": "4cc36504-fbd5-4bed-a2ed-bdc860a44128",
      "article_id": "35d55b11-090f-40fc-bba2-3fb6b89da014",
      "content_version": 1,
      "issued_at": "2026-12-15T14:05:17.271Z",
      "expires_at": "2026-12-15T14:15:14Z"
    },
    "deduplicated": false,
    "import_job_id": "877f9c29-ad20-4d8d-bdfc-8453daa9a560",
    "library_item": {
      "id": "4cc36504-fbd5-4bed-a2ed-bdc860a44128",
      "article_id": "35d55b11-090f-40fc-bba2-3fb6b89da014",
      "state": "queue",
      "queue_order": 1000.0,
      "is_pinned": false,
      "is_favorite": false,
      "tags": [],
      "note": "",
      "progress_locator_id": null,
      "progress_ratio": 0.0,
      "is_completed": false,
      "read_revision": 0,
      "saved_via": "share_extension",
      "import_status": "ready",
      "saved_at": "2026-12-15T14:05:17.263Z",
      "article": {
        "id": "35d55b11-090f-40fc-bba2-3fb6b89da014",
        "source_type": "web",
        "canonical_url": "https://example.org/verified?edition=2",
        "source_domain": "example.org",
        "title": "Field notes",
        "authors": [
          "example.org"
        ],
        "published_at": null,
        "detected_language": "en",
        "access_state": "public_full",
        "fallback_reason": null,
        "word_count": 144,
        "duration_seconds": null,
        "content_version": 1,
        "audio_enclosure_url": null
      }
    }
  }
]
"""#

@Test("J9 actual import responses and replay have exact URL, action, key, owner-independent item and edition bindings")
func pairedManualAndSharedImportReceipts() throws {
    let decoded = try ReaderPodAPIClient.makeDecoder().decode(
        [ImportResponseDTO].self, from: Data(pairedImports.utf8)
    )
    try #require(decoded.count == 3)
    let now = try Date.ISO8601FormatStyle().parse("2026-12-15T14:05:19Z")
    let localID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa01"
    for (i, result) in decoded.enumerated() {
        let item = result.libraryItem
        let proof = try #require(result.importReceipt)
        let action: SavedVia = i == 2 ? .shareExtension : .manual
        let key = (action == .manual ? "ios-save-" : "ios-share-") + localID
        var pending = PendingImportRecord(
            idempotencyKey: key, submittedURL: "https://example.org/source?edition=2", savedVia: action.rawValue
        )
        pending.shareItemID = localID
        #expect(proof.matches(pending, item, now: now))
        #expect(!proof.matches(pending, item, now: proof.expiresAt))
        #expect(result.deduplicated == (i == 1))
        #expect(item.article.canonicalURL == "https://example.org/verified?edition=2")
        var different = pending
        different.idempotencyKey += "-other"
        #expect(!proof.matches(different, item, now: now))
        #expect(!proof.matches(pending, decoded[i == 2 ? 0 : 2].libraryItem, now: now))
    }
    #expect(decoded[0].libraryItem == decoded[1].libraryItem)
    #expect(decoded[0].libraryItem.id != decoded[2].libraryItem.id)
}
