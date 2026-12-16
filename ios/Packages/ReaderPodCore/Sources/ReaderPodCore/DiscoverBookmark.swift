import Foundation
import GRDB

/// A link offered for a particular denied request, not a second article
/// import. Only the Queue can turn this snapshot into one explicit action.
/// No token or body is stored in either the offer or the subsequent request.
public struct DiscoverLinkChoice: Equatable, Sendable, Identifiable {
    public let id: String
    let owner: String
    let offer: DiscoverLinkOffer
    public var isRetry: Bool { offer.approvedOperation != nil }
    public func belongs(to owner: String?) -> Bool { owner == self.owner }
}

struct DiscoverLinkOffer: Codable, Equatable, Sendable {
    let url: String
    let version: String
    var approvedOperation: String?
    var retired: Bool?

    init?(response: APIErrorResponse, intent: DiscoverSaveIntent) {
        guard intent.linkOffer == nil, response.code == "discover_link_only",
              response.saveMode == "link_only", let proof = intent.requestedVersion,
              Self.matches(proof, intent: intent),
              response.publicationVersion == proof,
              response.canonicalURL?.utf8.elementsEqual(intent.url.utf8) == true else { return nil }
        url = intent.url
        version = proof
    }

    static func matches(_ version: String, intent: DiscoverSaveIntent) -> Bool {
        guard (intent.publicationEdition == nil) != (intent.cardCondition == nil),
              intent.publicationEdition?.matches(intent.url) != false,
              intent.cardCondition?.matches(intent.url) != false,
              let expected = intent.requestedVersion,
              PublishedReadingEdition.isValid(expected) else { return false }
        return version == expected
    }

    func validates(_ intent: DiscoverSaveIntent) -> Bool {
        guard Self.matches(version, intent: intent), url.utf8.elementsEqual(intent.url.utf8),
              intent.delay?.unavailable == true, intent.delay?.withdrawn == true else { return false }
        guard let operation = approvedOperation else { return true }
        guard operation.hasPrefix("discover-link-"),
              let value = UUID(uuidString: String(operation.dropFirst("discover-link-".count))),
              value.uuid.6 >> 4 == 4, value.uuid.8 >> 6 == 2 else { return false }
        return operation == "discover-link-" + value.uuidString.lowercased()
    }
}

extension LibraryItemDTO {
    public var isDiscoverLink: Bool {
        saveMode == "link_only" && savedVia == .manual && importStatus == .fallback &&
        article.accessState == .metadataOnly && article.contentVersion > 0 &&
        [.web, .xPost, .xArticle, .wechat].contains(article.sourceType) &&
        article.audioEnclosureURL == nil && article.id == articleID && readRevision != nil
    }
}

extension DiscoverSaveIntent {
    var linkChoice: DiscoverLinkChoice? {
        guard let linkOffer, linkOffer.retired != true, linkOffer.validates(self) else { return nil }
        return DiscoverLinkChoice(id: provisionalID, owner: owner, offer: linkOffer)
    }

    /// Compare the rendered choice with the still-current durable request.
    /// The first tap allocates a different, namespaced operation. A manual
    /// retry of an unknown write reuses the exact persisted ID and payload.
    func approve(_ db: Database, choice: DiscoverLinkChoice) throws -> Self {
        guard linkChoice == choice,
              try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner,
              try Self.pending(db, owner: owner).contains(self),
              let row = try LocalLibraryRecord.fetchOne(db, key: provisionalID), identifies(row),
              row.accessState == AccessState.metadataOnly.rawValue,
              row.bodyCompleteness == BodyCompleteness.empty.rawValue, row.cachedContentText.isEmpty
        else { throw LibrarySyncError.staleCommit }
        if choice.isRetry { return self }
        var updated = self
        updated.linkOffer?.approvedOperation = "discover-link-" + UUID().uuidString.lowercased()
        guard updated.linkChoice?.isRetry == true else { throw LibrarySyncError.invalidReceipt }
        try db.execute(sql: """
            UPDATE library_delivery SET payload=? WHERE ownerKey=? AND operationID=? AND itemID=? AND plane='discoverSave'
            """, arguments: [try JSONEncoder().encode(updated), owner, provisionalID, provisionalID])
        guard db.changesCount == 1 else { throw LibrarySyncError.staleCommit }
        return updated
    }

    func acceptsBookmark(_ item: LibraryItemDTO) -> Bool {
        linkChoice?.isRetry == true && verifies(item) && item.isDiscoverLink &&
            item.article.canonicalURL.utf8.elementsEqual(url.utf8)
    }
}

extension ReaderPodAPIClient {
    /// This reserved discriminator is deliberately not a SavedVia case:
    /// it cannot appear in a general Share, bookmark or legacy request.
    func acceptDiscoverLink(_ intent: DiscoverSaveIntent) async throws -> LibraryItemDTO {
        guard !Task.isCancelled, let choice = intent.linkChoice,
              let key = choice.offer.approvedOperation else { throw LibrarySyncError.invalidReceipt }
        let result: ImportResponseDTO = try await sendJSON(
            method: "POST", path: "/library/imports",
            body: JSONSerialization.data(withJSONObject: [
                "url": choice.offer.url, "saved_via": "discover_link_v1",
                "from_discover": true, "publication_version": choice.offer.version
            ], options: .sortedKeys),
            extraHeaders: ["Idempotency-Key": key, "Cache-Control": "no-store"],
            expectedStatuses: [200, 201]
        )
        guard result.saveMode == "link_only", result.publicationVersion == choice.offer.version,
              let job = result.importJobID, UUID(uuidString: job) != nil,
              intent.acceptsBookmark(result.libraryItem)
        else { throw LibrarySyncError.invalidReceipt }
        return result.libraryItem
    }
}
