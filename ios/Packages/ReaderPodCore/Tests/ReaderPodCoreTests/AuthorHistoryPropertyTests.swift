import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Author history and batch lookups (#12)")
struct AuthorHistoryPropertyTests {
    private let domain = "journal.example"
    private let writer = "Taylor Reed"

    @Test("Reconciliation removes stale works, preserves new ones on replay and resets the old cursor")
    func revisionAndReplay() throws {
        for previous in [nil, 0, 1, 97] as [Int?] {
            for oldCursor in ["2", "20", "1000"] {
                try checkRevision(previous: previous, oldCursor: oldCursor)
            }
        }
    }

    private func checkRevision(previous: Int?, oldCursor: String) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AuthorRegistryCacheStore(cacheDirectory: directory)
        let now = Date()
        let removed = AuthorResolvedArticle(title: "Guest column", url: "https://journal.example/guest")
        let retained = AuthorResolvedArticle(title: "Field notes", url: "https://journal.example/notes")
        let addition = AuthorResolvedArticle(title: "An update", url: "https://journal.example/update")
        let authorID = "writer-1"
        let profile = AuthorEntityProfile(
            authorID: authorID,
            domain: domain,
            displayName: writer,
            isPersonalSite: false,
            articles: [removed, retained],
            articleCount: 10,
            hasMore: true,
            nextCursor: oldCursor,
            worksReconcileRevision: previous
        )
        store.recordWriterProfile(
            domain: domain, authorName: writer, authorID: authorID, profile: profile, now: now
        )
        let revision = (previous ?? 0) + 1
        let replacement = AuthorArticlesPageResponseDTO(
            authorID: authorID, articles: [retained], articleCount: 1,
            nextCursor: nil, hasMore: false, worksReconcileRevision: revision
        )
        let updated = try #require(store.appendPaginatedArticles(
            authorID: authorID, domain: domain, authorName: writer, page: replacement, now: now
        ))
        #expect(updated.articles.map(\.url) == [retained.url])
        #expect(updated.articleCount == 1)
        #expect(updated.nextCursor == nil)
        #expect(updated.hasMore == false)
        let next = AuthorArticlesPageResponseDTO(
            authorID: authorID, articles: [addition, retained, addition], articleCount: 2,
            nextCursor: nil, hasMore: false, worksReconcileRevision: revision
        )
        for _ in 0..<3 {
            let merged = try #require(store.appendPaginatedArticles(
                authorID: authorID, domain: domain, authorName: writer, page: next, now: now
            ))
            #expect(merged.articles.count == 2)
            #expect(Set(merged.articles.map(\.url)) == Set([retained.url, addition.url]))
        }
        let reloaded = AuthorRegistryCacheStore(cacheDirectory: directory)
        let saved = try #require(reloaded.profile(forAuthorID: authorID, now: now))
        #expect(saved.worksReconcileRevision == revision)
        #expect(saved.articles.count == 2)
        #expect(!saved.articles.contains(where: { $0.url == removed.url }))
    }

    @Test("Duplicate lookups claim one slot per identity and release only the finished keys")
    func hydrationClaims() {
        let avatars = AuthorAvatarCacheStore(storageKey: nil, maxEntries: 100)
        let now = Date()
        for size in [1, 2, 25, 30, 45] {
            for count in [1, 2, 25, 31, 61] {
                let coordinator = AuthorBatchHydrationCoordinator(maxBatchSize: size)
                let writers = (0..<count).map { index in
                    AuthorBatchLookupItem(
                        authorID: "writer-\(index)", domain: domain, authorName: "Author \(index)"
                    )
                }
                let pending = writers + Array(writers.reversed())
                let claim = coordinator.claimBatches(for: pending, avatarStore: avatars, now: now)
                let limit = min(size, 30)
                #expect(claim.batches.count == (count + limit - 1) / limit)
                #expect(claim.batches.allSatisfy { !$0.isEmpty && $0.count <= limit })
                #expect(claim.batches.flatMap { $0 } == writers)
                #expect(coordinator.inFlightCount() == count)
                let duplicate = coordinator.claimBatches(for: writers, avatarStore: avatars, now: now)
                #expect(duplicate.batches.isEmpty)
                let released = Set(claim.claimedKeys.sorted().prefix((count + 1) / 2))
                coordinator.finish(keys: released)
                let replay = coordinator.claimBatches(for: pending, avatarStore: avatars, now: now)
                #expect(replay.claimedKeys == released)
                coordinator.finish(keys: claim.claimedKeys)
                #expect(coordinator.inFlightCount() == 0)
            }
        }
    }
}
