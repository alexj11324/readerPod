import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class LibraryRestorationPropertyTests: XCTestCase {
    private func article(_ index: Int) -> LibraryItemViewModel {
        let text = "第\(index)篇文章 · Café 📚"
        let paragraph = ContentBlock(
            locatorID: "paragraph-\(index)", position: 0, blockType: "paragraph", plainText: text
        )
        return LibraryItemViewModel(
            id: "restoration-item-\(index)", articleID: "restoration-article-\(index)", sourceType: .web,
            canonicalURL: "https://restoration.example/essays/\(index)", sourceDomain: "restoration.example",
            title: text, authors: ["Example Writer"], summary: text,
            state: .queue, queueOrder: Double(index), isPinned: false, isFavorite: index.isMultiple(of: 2),
            tags: ["reading list", "收藏\(index)"], note: "My note \(index)", accessState: .publicFull,
            fallbackReason: nil, importStatus: "ready", estimatedMinutes: 1, publishedAt: nil,
            savedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
            progressLocatorID: nil, progressRatio: 0, blocks: [paragraph],
            transcriptMetadata: nil, transcriptSegments: [], bodyCompleteness: .full
        )
    }

    func testFreshLibrariesHonorTheirOwnInitialItemsAndKeepSavedCopiesOnReopen() throws {
        // A previous store in this process can already have completed initialization.
        let key = "readerpod.seedVersion"
        let prior = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(prior, forKey: key) }
        _ = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), seedItems: [], apiBaseURL: nil)

        for count in [1, 2, 5] {
            let items = (0..<count).map { article($0) }
            for batch in [items, Array(items.reversed())] {
                let database = try ReaderPodDatabase.inMemory()
                let initial = ReaderPodAppStore(database: database, seedItems: batch, apiBaseURL: nil)
                XCTAssertEqual(initial.items.map(\.id).sorted(), batch.map(\.id).sorted())
                let alternatives: [[LibraryItemViewModel]] = [[], [article(99)], Array(batch.reversed())]
                for nextBatch in alternatives {
                    let reopened = ReaderPodAppStore(database: database, seedItems: nextBatch, apiBaseURL: nil)
                    XCTAssertEqual(reopened.items.map(\.id).sorted(), batch.map(\.id).sorted())
                    for expected in batch {
                        let saved = try XCTUnwrap(reopened.items.first { $0.id == expected.id })
                        XCTAssertEqual(saved.articleID, expected.articleID)
                        XCTAssertEqual(saved.blocks.map(\.plainText), expected.blocks.map(\.plainText))
                        XCTAssertEqual(saved.note, expected.note)
                        XCTAssertEqual(saved.isFavorite, expected.isFavorite)
                        XCTAssertEqual(Set(saved.tags), Set(expected.tags))
                    }
                }
            }
        }
    }

    func testEditingAQueryRemovesStaleResultsAndRestoresOnlyTheMatchingArticle() throws {
        let key = "readerpod.seedVersion"
        let prior = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(prior, forKey: key) }

        // Each phrase occurs on one article only. Appending 9 matches nothing in this library.
        let items = (10...13).map { index in
            var item = article(index)
            item.title = "River atlas \(index)"
            return item
        }
        for batch in [items, Array(items.reversed())] {
            let database = try ReaderPodDatabase.inMemory()
            for seed in [batch, []] {
                let store = ReaderPodAppStore(database: database, seedItems: seed, apiBaseURL: nil)
                for item in items {
                    let tag = try XCTUnwrap(item.tags.last)
                    for query in [item.title.uppercased(), item.note, tag] {
                        let context = "\(query), reopened=\(seed.isEmpty), first=\(batch.first?.id ?? "")"
                        XCTAssertEqual(store.searchResults(for: query).map(\.id), [item.id], context)
                        XCTAssertTrue(store.searchResults(for: query + "9").isEmpty, context)
                        XCTAssertEqual(store.searchResults(for: query).map(\.id), [item.id], context)
                    }
                }
            }
        }
    }

    func testLibraryArtworkUsesOnlyAvailableArticleImagesAcrossSourceCombinations() throws {
        let cover = try XCTUnwrap(URL(string: "https://restoration.example/cover.jpg"))
        let inline = try XCTUnwrap(URL(string: "https://restoration.example/figure.jpg"))
        let discovery = try XCTUnwrap(URL(string: "https://restoration.example/discovery.jpg"))
        for mask in 0..<16 {
            var item = article(100 + mask)
            var supplied = Set<URL>()
            if mask & 1 != 0 {
                supplied.insert(inline)
                item.blocks.append(ContentBlock(
                    locatorID: "picture", position: item.blocks.count, blockType: "image",
                    plainText: "", mediaRef: inline.absoluteString
                ))
            }
            if mask & 2 != 0 {
                supplied.insert(cover)
                item.blocks.append(ContentBlock(
                    locatorID: "artwork", position: item.blocks.count, blockType: "cover",
                    plainText: "", mediaRef: cover.absoluteString
                ))
            }
            if mask & 4 != 0 {
                item.discoveryCoverURL = discovery
                supplied.insert(discovery)
            }
            if mask & 8 != 0 { item.authorAvatarURL = "https://restoration.example/portrait.jpg" }

            let image = ArticleEditorialMetadata.heroImageURL(for: item)
            if supplied.isEmpty {
                XCTAssertNil(image, "A text-only article should never acquire a stock image or portrait.")
            } else {
                let actual = try XCTUnwrap(image, "An available picture was lost in combination \(mask)")
                XCTAssertTrue(supplied.contains(actual), "Unexpected artwork in combination \(mask)")
            }
            if !supplied.contains(cover) {
                XCTAssertNil(ArticleEditorialMetadata.heroBannerURL(for: item))
            }
        }
    }
}
