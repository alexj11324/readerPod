import Foundation
@testable import ReaderPod
import ReaderPodCore
import XCTest

@MainActor
final class CloudLibraryPaginationTests: XCTestCase {
    func testFollowsTheServerCursorBeyondTheFormerFiveHundredItemLimit() async throws {
        let saved = (1...501).map(makeItem)
        var offsets: [Int] = []
        let rows = try await ReaderPodAppStore.collectCloudLibraryItems { cursor in
            let offset = try XCTUnwrap(cursor.map(Int.init) ?? 0)
            offsets.append(offset)
            let end = min(offset + 20, saved.count)
            let duplicate = offset > 0 ? [saved[offset - 1]] : []
            return LibraryItemListResponseDTO(items: duplicate + saved[offset..<end],
                                              nextCursor: end < saved.count ? String(end) : nil)
        }
        XCTAssertEqual(offsets, Array(stride(from: 0, through: 500, by: 20)))
        XCTAssertEqual(rows.map(\.id), saved.map(\.id))
        XCTAssertEqual(rows.last?.article.title, "Saved article 501")
    }

    func testRepeatedCursorAndLaterNetworkErrorPreserveAlreadyReadRows() async throws {
        let first = makeItem(1)
        let next = makeItem(2)
        let repeated = try await ReaderPodAppStore.collectCloudLibraryItems { cursor in
            LibraryItemListResponseDTO(items: cursor == nil ? [first] : [first, next], nextCursor: "next")
        }
        XCTAssertEqual(repeated.map(\.id), [first.id, next.id])

        let partial = try await ReaderPodAppStore.collectCloudLibraryItems { cursor in
            if cursor != nil { throw URLError(.notConnectedToInternet) }
            return LibraryItemListResponseDTO(items: [first], nextCursor: "next")
        }
        XCTAssertEqual(partial.map(\.id), [first.id])
    }

    func testAccountChangeDoesNotReturnPartialRowsFromThePreviousAccount() async throws {
        let first = makeItem(1)
        do {
            _ = try await ReaderPodAppStore.collectCloudLibraryItems { cursor in
                if cursor != nil { throw CancellationError() }
                return LibraryItemListResponseDTO(items: [first], nextCursor: "next")
            }
            XCTFail("A cancelled account refresh must not hand any rows to the library merge.")
        } catch is CancellationError {
            // The signed owner lease reported that the request had become obsolete.
        }
    }

    private func makeItem(_ index: Int) -> LibraryItemDTO {
        let article = ArticleSummaryDTO(
            id: "article-\(index)", sourceType: .web, canonicalURL: "https://example.test/saved/\(index)",
            sourceDomain: "example.test", title: "Saved article \(index)"
        )
        return LibraryItemDTO(id: "item-\(index)", articleID: article.id, state: .queue, article: article)
    }
}
