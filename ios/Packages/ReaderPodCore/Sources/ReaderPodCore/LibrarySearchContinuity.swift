import Foundation

/// A cursor belongs to one live search only. It is neither persisted nor
/// sufficient authority to query another account or open article content.
public struct LibrarySearchContinuation: Sendable {
    fileprivate let owner: String
    fileprivate let epoch: UUID
    fileprivate let query: String
    fileprivate let state: LibraryState?
    fileprivate let token: String
    fileprivate let consumed: Int
    fileprivate let total: Int
    fileprivate let previous: Set<String>
}

public struct LibrarySearchSlice: Sendable {
    public let page: LibrarySearchPage
    public let next: LibrarySearchContinuation?
}

public struct LibrarySearchChanged: Error, Sendable {}

private struct SearchEnvelope: Decodable {
    enum Keys: String, CodingKey {
        case version = "search_continuity"
        case next = "next_page_token"
    }

    let page: LibrarySearchPage
    let token: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        page = try LibrarySearchPage(from: decoder)
        guard try container.decode(String.self, forKey: .version) == "v1",
              container.contains(.next) else { throw LibrarySyncError.invalidPage }
        token = try container.decodeIfPresent(String.self, forKey: .next)
        if let token {
            guard (1...256).contains(token.utf8.count),
                  token.utf8.allSatisfy({ (33...126).contains($0) })
            else { throw LibrarySyncError.invalidPage }
        }
    }
}

extension ReaderPodAPIClient {
    // The words and signed continuation are private. Do not put either in
    // URL query strings, including on retry against an unsupported server.
    private struct PrivateLibrarySearch: Encodable {
        let q: String
        let state: String?
        let page_token: String?
        let scope = "all"
        let limit = 50
        let continuity = "v1"
    }

    /// Call on an authorizedSnapshot. The app checks the session before
    /// dispatch and after each suspension, including a possible first-page reload.
    public func searchLibraryWindow(
        query: String, state: LibraryState?, owner: String, epoch: UUID,
        after cursor: LibrarySearchContinuation? = nil
    ) async throws -> LibrarySearchSlice {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { throw LibrarySyncError.invalidPage }
        if let cursor {
            guard cursor.owner == owner, cursor.epoch == epoch,
                  cursor.query.utf8.elementsEqual(text.utf8), cursor.state == state
            else { throw LibrarySyncError.invalidPage }
        }
        let offset = cursor?.consumed ?? 0
        let wire: SearchEnvelope
        do {
            wire = try await fetchSearch(query: text, state: state, offset: offset, token: cursor?.token)
        } catch ReaderPodAPIError.unexpectedStatusCode(let status, let body) where status == 409 && cursor != nil {
            guard body.utf8.count <= 512,
                  let reason = try? JSONDecoder().decode([String: String].self, from: Data(body.utf8)),
                  reason == ["detail": "refresh_library_search"] else {
                throw ReaderPodAPIError.unexpectedStatusCode(statusCode: status, body: body)
            }
            throw LibrarySearchChanged()
        }
        let page = wire.page
        let consumed = offset + page.hits.count   // validated against page.total before adding
        guard page.hits.count == min(50, page.total - offset),
              (cursor?.total ?? page.total) == page.total,
              (wire.token != nil) == (consumed < page.total)
        else { throw LibrarySyncError.invalidPage }

        var next: LibrarySearchContinuation?
        if let token = wire.token {
            var seen = cursor?.previous ?? []
            guard seen.insert(token).inserted else { throw LibrarySyncError.invalidPage }
            next = LibrarySearchContinuation(owner: owner, epoch: epoch, query: text, state: state,
                                             token: token, consumed: consumed, total: page.total, previous: seen)
        }
        return LibrarySearchSlice(page: page, next: next)
    }

    private func fetchSearch(
        query: String, state: LibraryState?, offset: Int, token: String?
    ) async throws -> SearchEnvelope {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...256).contains(text.unicodeScalars.count), offset >= 0 else { throw LibrarySyncError.invalidPage }
        let operation = PrivateLibrarySearch(q: text, state: state?.rawValue, page_token: token)
        try Task.checkCancellation()
        let envelope: SearchEnvelope = try await sendJSON(
            method: "POST", path: "/search", body: JSONEncoder().encode(operation),
            extraHeaders: ["Cache-Control": "no-store"], expectedStatuses: [200]
        )
        let page = envelope.page
        guard page.query == text, page.total >= offset, page.hits.count <= 50,
              page.hits.count <= page.total - offset, !page.hits.isEmpty || page.total == offset,
              page.hits.allSatisfy({
                  UUID(uuidString: $0.library_item_id) != nil && UUID(uuidString: $0.article_id) != nil
                      && (state == nil || $0.state == state) && $0.score.isFinite
                      && ["article", "highlight", "note", "transcript"].contains($0.hit_type)
              }) else { throw LibrarySyncError.invalidPage }
        return envelope
    }
}
