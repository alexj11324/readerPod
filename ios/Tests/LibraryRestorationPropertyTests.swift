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

    func testResavingFromShareOrPasteRestoresOnlyMissingQueueEntriesAndKeepsProgress() throws {
        let defaults = UserDefaults.standard
        let orderKey = "readerpod.queue.hasManualOrder"
        let prior = [orderKey, "readerpod.seedVersion"].map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in prior { defaults.set(value, forKey: key) } }
        defaults.set(true, forKey: orderKey)

        let earlier = article(1)
        let later = article(3)
        for state in LibraryState.allCases {
            var original = article(2)
            original.state = state
            original.blocks.append(ContentBlock(
                locatorID: "second", position: 1, blockType: "paragraph", plainText: "Resume reading here."
            ))
            original.progressLocatorID = "second"
            original.progressRatio = 0.625
            let manualOrder = state == .queue ? [earlier.id, original.id, later.id] : [original.id, earlier.id, later.id]
            let dateOrder = state == .queue ? [later.id, original.id, earlier.id] : [original.id, later.id, earlier.id]
            for shared in [false, true] {
                original.isFavorite = !shared
                for (addTags, replaceNote) in [(false, false), (true, false), (false, true), (true, true)] {
                    let context = "\(state), share=\(shared), tags=\(addTags), note=\(replaceNote)"
                    let database = try ReaderPodDatabase.inMemory()
                    let store = ReaderPodAppStore(
                        database: database, seedItems: [later, original, earlier], apiBaseURL: nil
                    )
                    let tags = addTags ? [" Reading LIST ", " Café\n", "CAFÉ", " "] : []
                    let note = replaceNote ? "\n New note 📚  " : " \n"
                    let expectedTags = original.tags + (addTags ? ["café"] : [])
                    var firstSave: LibraryItemViewModel? = state == .queue ? original : nil
                    for url in [original.canonicalURL + "/?utm_source=share#start", original.canonicalURL] {
                        if shared {
                            try database.enqueuePendingImport(PendingImportRecord(
                                idempotencyKey: "reshare", submittedURL: url, tags: tags, note: note, isFavorite: true
                            ))
                            XCTAssertEqual(store.ingestSharedPendingImports(), 1, context)
                            XCTAssertTrue(try database.fetchPendingImports().isEmpty, context)
                            XCTAssertEqual(store.ingestSharedPendingImports(), 0, context)
                        } else {
                            let result = try XCTUnwrap(store.saveURL(url, tags: tags, note: note), context)
                            XCTAssertTrue(result.deduplicated, context)
                            XCTAssertEqual(result.item.id, original.id, context)
                            XCTAssertEqual(result.item.state, .queue, context)
                        }
                        let current = try XCTUnwrap(store.item(for: original.id), context)
                        if let firstSave {
                            XCTAssertEqual(current.savedAt, firstSave.savedAt, context)
                            XCTAssertEqual(current.queueOrder, firstSave.queueOrder, context)
                        }
                        firstSave = current
                        let reopened = ReaderPodAppStore(database: database, apiBaseURL: nil)
                        for library in [store, reopened] {
                            let queue = library.filteredItems(for: .queue, filter: .init())
                            let newest = library.filteredItems(for: .queue, filter: .init(), sort: .dateAdded)
                            XCTAssertEqual(queue.map(\.id), manualOrder, context)
                            XCTAssertEqual(newest.map(\.id), dateOrder, context)
                            XCTAssertEqual(library.items.count, 3, context)
                            XCTAssertEqual(library.item(for: earlier.id), earlier, context)
                            XCTAssertEqual(library.item(for: later.id), later, context)
                            let saved = try XCTUnwrap(library.item(for: original.id), context)
                            XCTAssertEqual(saved.articleID, original.articleID, context)
                            XCTAssertEqual(saved.canonicalURL, original.canonicalURL, context)
                            XCTAssertEqual(saved.blocks, original.blocks, context)
                            XCTAssertEqual(saved.progressLocatorID, original.progressLocatorID, context)
                            XCTAssertEqual(saved.progressRatio, original.progressRatio, context)
                            XCTAssertTrue(saved.isFavorite, context)
                            XCTAssertEqual(saved.tags.sorted(), expectedTags.sorted(), context)
                            XCTAssertEqual(saved.note, replaceNote ? "New note 📚" : original.note, context)
                        }
                        let allTags = Set(earlier.tags + later.tags + expectedTags)
                        XCTAssertEqual(try database.fetchAllDistinctTags(), allTags.sorted(), context)
                    }
                }
            }
        }
    }

    func testNewsletterAndRSSDeliveryOrderPreservesCuratedCopiesAcrossReopen() throws {
        let defaults = UserDefaults.standard
        let keys = [
            "readerpod.seedVersion", "readerpod.persisted.subscriptions.v1",
            "readerpod.readingActivity.lastReadAt.v1", "readerpod.growth.reviewSnapshot.v1"
        ]
        let prior = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in prior { defaults.set(value, forKey: key) } }
        let subscription = FeedSubscriptionItem(
            feedURL: "https://restoration.example/feed", title: "Field notes", siteDomain: "restoration.example"
        )
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        let issues = [1, 2].map { number in
            RSSFeedEntry(
                title: "A journey along the coast \(number)", link: "https://restoration.example/\(number)",
                summary: "Public issue \(number)", paragraphs: ["Public issue \(number)", "Public ending"],
                author: "Example Writer", publishedAt: published, bodyCompleteness: .full
            )
        }
        let feed = ParsedRSSFeed(feedTitle: subscription.title, siteURL: nil, entries: issues)
        // A nil state delivers the email before either feed entry.
        let cases: [(state: LibraryState?, progress: Double, note: String, mailWins: Bool)] = [
            (nil, 0, "", true), (.inbox, 0, "", true), (.inbox, 0.375, "", false),
            (.inbox, 1, "", false), (.inbox, 0, "Remember this", false),
            (.queue, 0, "", false), (.archive, 0, "", false)
        ]
        for source in ["gmail", "forwarding"] {
            let mail = GmailNewsletterDTO(
                id: "issue-1", title: "Fwd: [Field notes] \(issues[0].title)", senderName: "Example Writer",
                senderEmail: "letters@restoration.example", receivedAt: published.ISO8601Format(),
                plainText: "Private issue 1\n\nPrivate ending", source: source
            )
            for scenario in cases {
                let context = "\(source), \(scenario)"
                let database = try ReaderPodDatabase.inMemory()
                let store = ReaderPodAppStore(database: database, subscriptions: [subscription], apiBaseURL: nil)
                var original: LibraryItemViewModel?
                if let state = scenario.state {
                    XCTAssertEqual(store.ingestAlreadyParsedFeed(feed, subscriptionID: subscription.id), 2, context)
                    let item = try XCTUnwrap(store.items.first { $0.canonicalURL == issues[0].link }, context)
                    store.setTags(["Newsletter", "WEEKLY", "沿海"], for: item.id)
                    if source == "gmail" { store.toggleFavorite(item.id) }
                    if state != .inbox { store.moveItem(item.id, to: state) }
                    if !scenario.note.isEmpty { store.updateNote(scenario.note, for: item.id) }
                    if scenario.progress > 0 {
                        let locator = try XCTUnwrap(item.blocks.last?.locatorID, context)
                        store.updateReadingProgress(itemID: item.id, locatorID: locator, ratio: scenario.progress)
                    }
                    original = try XCTUnwrap(store.item(for: item.id), context)
                }

                XCTAssertEqual(store.ingestGmailNewsletters([mail, mail]), scenario.mailWins ? 1 : 0, context)
                XCTAssertEqual(store.ingestGmailNewsletters([mail]), 0, context)
                if let original {
                    XCTAssertEqual(try database.fetchItem(id: original.id) == nil, scenario.mailWins, context)
                }
                let added = store.ingestAlreadyParsedFeed(feed, subscriptionID: subscription.id)
                XCTAssertEqual(added, original == nil ? 1 : 0, context)
                let reopened = ReaderPodAppStore(database: database, subscriptions: [subscription], apiBaseURL: nil)
                let expectedTags = original == nil ? ["newsletter"] : ["newsletter", "weekly", "沿海"]
                XCTAssertEqual(try database.fetchAllDistinctTags(), expectedTags, context)
                for library in [store, reopened] {
                    XCTAssertEqual(library.items.count, 2, context)
                    let other = try XCTUnwrap(library.items.first { $0.canonicalURL == issues[1].link }, context)
                    XCTAssertEqual(other.blocks.map(\.plainText), issues[1].paragraphs, context)
                    XCTAssertFalse(other.isFavorite, context)
                    XCTAssertTrue(other.tags.isEmpty, context)
                    let saved = try XCTUnwrap(library.items.first { $0.id != other.id }, context)
                    if scenario.mailWins {
                        XCTAssertEqual(saved.canonicalURL, "readerpod-mail://\(source)/issue-1", context)
                        XCTAssertEqual(saved.state, .inbox, context)
                        XCTAssertEqual(saved.blocks.map(\.plainText), ["Private issue 1", "Private ending"], context)
                    } else {
                        let retained = try XCTUnwrap(original, context)
                        XCTAssertEqual(saved.id, retained.id, context)
                        XCTAssertEqual(saved.articleID, retained.articleID, context)
                        XCTAssertEqual(saved.canonicalURL, issues[0].link, context)
                        XCTAssertEqual(saved.blocks, retained.blocks, context)
                        XCTAssertEqual(saved.state, scenario.state, context)
                        XCTAssertEqual(saved.note, scenario.note, context)
                        XCTAssertEqual(saved.progressRatio, scenario.progress, context)
                        let expectedLocator = scenario.progress > 0 ? retained.blocks.last?.locatorID : nil
                        XCTAssertEqual(saved.progressLocatorID, expectedLocator, context)
                    }
                    XCTAssertEqual(saved.isFavorite, source == "gmail" && original != nil, context)
                    XCTAssertEqual(saved.tags.map { $0.lowercased() }.sorted(), expectedTags, context)
                }
                XCTAssertEqual(reopened.ingestGmailNewsletters([mail]), 0, context)
                XCTAssertEqual(reopened.ingestAlreadyParsedFeed(feed, subscriptionID: subscription.id), 0, context)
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
