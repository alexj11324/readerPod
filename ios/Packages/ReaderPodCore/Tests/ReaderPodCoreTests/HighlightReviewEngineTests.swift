import Foundation
import ReaderPodCore
import Testing

@Suite("Highlight Review Engine Tests")
struct HighlightReviewEngineTests {

    private func makeUTCDate(year: Int, month: Int, day: Int, hour: Int = 10) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let components = DateComponents(year: year, month: month, day: day, hour: hour)
        return calendar.date(from: components) ?? Date(timeIntervalSince1970: 0)
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }

    @Test("Daily deck is strictly deterministic on the same calendar day and rotates across days")
    func dailyDeckDeterminismAndDayRotation() {
        let calendar = utcCalendar()
        let day1Morning = makeUTCDate(year: 2026, month: 12, day: 19, hour: 8)
        let day1Evening = makeUTCDate(year: 2026, month: 12, day: 19, hour: 22)
        let day2 = makeUTCDate(year: 2026, month: 12, day: 20, hour: 9)

        let candidates: [HighlightReviewCandidate] = (1...20).map { idx in
            HighlightReviewCandidate(
                annotationID: "ann-\(idx)",
                itemID: "item-\(idx)",
                articleID: "art-\(idx)",
                quote: "Thoughtful long-form passage number \(idx) worth revisiting later.",
                note: "",
                articleTitle: "Essay \(idx)",
                domain: "example.com",
                locatorID: "blk_\(idx)",
                createdAt: day1Morning.addingTimeInterval(-Double(30 + idx) * 86_400)
            )
        }

        let deckA = HighlightReviewEngine.dailyDeck(from: candidates, date: day1Morning, calendar: calendar, limit: 7)
        let deckB = HighlightReviewEngine.dailyDeck(from: candidates.reversed(), date: day1Evening, calendar: calendar, limit: 7)
        let deckNextDay = HighlightReviewEngine.dailyDeck(from: candidates, date: day2, calendar: calendar, limit: 7)

        #expect(deckA.count == 7)
        #expect(deckA.map(\.annotationID) == deckB.map(\.annotationID))
        #expect(deckA.map(\.annotationID) != deckNextDay.map(\.annotationID))
    }

    @Test("Spacing deprioritizes recently reviewed highlights in favor of unreviewed and overdue ones")
    func spacingDeprioritizesRecentlyReviewed() {
        let now = makeUTCDate(year: 2026, month: 12, day: 19, hour: 12)
        let calendar = utcCalendar()

        let recentlyReviewed = HighlightReviewCandidate(
            annotationID: "recent-review",
            itemID: "item-1",
            quote: "A highlight I already reviewed just two hours ago in this morning's review.",
            note: "Even with a note, reviewed two hours ago should cool down.",
            articleTitle: "Article 1",
            domain: "example.com",
            locatorID: "blk_1",
            createdAt: now.addingTimeInterval(-40 * 86_400),
            lastReviewedAt: now.addingTimeInterval(-2 * 3_600),
            reviewCount: 2
        )

        let unreviewed = HighlightReviewCandidate(
            annotationID: "never-reviewed",
            itemID: "item-2",
            quote: "A fresh highlight I have never revisited yet.",
            note: "",
            articleTitle: "Article 2",
            domain: "example.com",
            locatorID: "blk_2",
            createdAt: now.addingTimeInterval(-40 * 86_400),
            lastReviewedAt: nil,
            reviewCount: 0
        )

        let overdueReviewed = HighlightReviewCandidate(
            annotationID: "overdue-review",
            itemID: "item-3",
            quote: "A classic highlight last reviewed forty-five days ago.",
            note: "",
            articleTitle: "Article 3",
            domain: "example.com",
            locatorID: "blk_3",
            createdAt: now.addingTimeInterval(-90 * 86_400),
            lastReviewedAt: now.addingTimeInterval(-45 * 86_400),
            reviewCount: 1
        )

        let deck = HighlightReviewEngine.dailyDeck(
            from: [recentlyReviewed, unreviewed, overdueReviewed],
            date: now,
            calendar: calendar,
            limit: 3
        )

        #expect(deck.count == 3)
        #expect(deck.last?.annotationID == "recent-review")
        #expect(Set(deck.prefix(2).map(\.annotationID)) == Set(["never-reviewed", "overdue-review"]))
    }

    @Test("Highlights with personal notes receive a richness boost over bare highlights")
    func richnessBoostsAnnotatedHighlights() {
        let now = makeUTCDate(year: 2026, month: 12, day: 19, hour: 12)
        let calendar = utcCalendar()

        let bareHighlights: [HighlightReviewCandidate] = (1...10).map { idx in
            HighlightReviewCandidate(
                annotationID: "bare-\(idx)",
                itemID: "item-\(idx)",
                quote: "Standard highlighted sentence number \(idx) from a technical essay.",
                note: "",
                articleTitle: "Essay \(idx)",
                domain: "example.com",
                locatorID: "blk_\(idx)",
                createdAt: now.addingTimeInterval(-25 * 86_400)
            )
        }

        let notedHighlight = HighlightReviewCandidate(
            annotationID: "noted-gem",
            itemID: "item-99",
            quote: "Standard highlighted sentence from a foundational design book.",
            note: "This explains why gradual revelation reduces interface cognitive load over time.",
            articleTitle: "Foundational Book",
            domain: "example.com",
            locatorID: "blk_99",
            createdAt: now.addingTimeInterval(-25 * 86_400)
        )

        let deck = HighlightReviewEngine.dailyDeck(
            from: bareHighlights + [notedHighlight],
            date: now,
            calendar: calendar,
            limit: 5
        )

        #expect(deck.first?.annotationID == "noted-gem")
    }

    @Test("Daily deck balances older forgotten highlights with recent ones and caps single-article dominance")
    func ageAndArticleDiversityBalance() {
        let now = makeUTCDate(year: 2026, month: 12, day: 19, hour: 12)
        let calendar = utcCalendar()

        let sameArticleForgotten: [HighlightReviewCandidate] = (1...6).map { idx in
            HighlightReviewCandidate(
                annotationID: "old-same-\(idx)",
                itemID: "item-same",
                articleID: "art-same",
                quote: "Older highlight \(idx) from a long essay captured months ago.",
                note: "Helpful reflection note \(idx) on this passage.",
                articleTitle: "Long Essay",
                domain: "aeon.co",
                locatorID: "blk_\(idx)",
                createdAt: now.addingTimeInterval(-90 * 86_400)
            )
        }

        let recentDistinct: [HighlightReviewCandidate] = (1...3).map { idx in
            HighlightReviewCandidate(
                annotationID: "recent-\(idx)",
                itemID: "item-recent-\(idx)",
                articleID: "art-recent-\(idx)",
                quote: "Recent highlight \(idx) captured yesterday during evening reading.",
                note: "",
                articleTitle: "Recent Post \(idx)",
                domain: "substack.com",
                locatorID: "blk_r\(idx)",
                createdAt: now.addingTimeInterval(-2 * 86_400)
            )
        }

        let deck = HighlightReviewEngine.dailyDeck(
            from: sameArticleForgotten + recentDistinct,
            date: now,
            calendar: calendar,
            limit: 5
        )

        #expect(deck.count == 5)
        let sameArticleCount = deck.filter { $0.articleID == "art-same" }.count
        let recentCount = deck.filter { $0.annotationID.hasPrefix("recent-") }.count
        #expect(sameArticleCount <= 2)
        #expect(recentCount >= 1)
    }

    @Test("nextShuffledDeck excludes prior IDs first and gracefully recycles when pool is exhausted")
    func nextShuffledDeckExclusionAndGracefulFallback() {
        let now = makeUTCDate(year: 2026, month: 12, day: 19, hour: 12)
        let candidates: [HighlightReviewCandidate] = (1...10).map { idx in
            HighlightReviewCandidate(
                annotationID: "ann-\(idx)",
                itemID: "item-\(idx)",
                quote: "Substantive highlight number \(idx) about reading systems.",
                note: "",
                articleTitle: "Essay \(idx)",
                domain: "example.com",
                locatorID: "blk_\(idx)",
                createdAt: now.addingTimeInterval(-Double(idx * 5) * 86_400)
            )
        }

        let firstFive = Set((1...5).map { "ann-\($0)" })
        let shuffled = HighlightReviewEngine.nextShuffledDeck(
            from: candidates,
            excluding: firstFive,
            seed: 42,
            date: now,
            limit: 5
        )

        #expect(shuffled.count == 5)
        #expect(Set(shuffled.map(\.annotationID)).isDisjoint(with: firstFive))

        let allIDs = Set(candidates.map(\.annotationID))
        let recycledA = HighlightReviewEngine.nextShuffledDeck(
            from: candidates,
            excluding: allIDs,
            seed: 101,
            date: now,
            limit: 5
        )
        let recycledB = HighlightReviewEngine.nextShuffledDeck(
            from: candidates,
            excluding: allIDs,
            seed: 202,
            date: now,
            limit: 5
        )
        #expect(recycledA.count == 5)
        #expect(recycledB.count == 5)
        #expect(recycledA.map(\.annotationID) != recycledB.map(\.annotationID))
    }

    @Test("Filters empty quotes and duplicate annotation IDs defensively")
    func filtersBlankQuotesAndDuplicates() {
        let now = makeUTCDate(year: 2026, month: 12, day: 19, hour: 12)
        let candidates = [
            HighlightReviewCandidate(
                annotationID: "blank",
                itemID: "item-1",
                quote: "   \n  ",
                articleTitle: "Title",
                domain: "example.com",
                locatorID: "blk_1",
                createdAt: now
            ),
            HighlightReviewCandidate(
                annotationID: "dup",
                itemID: "item-2",
                quote: "Real memorable quote worth keeping.",
                articleTitle: "Title 2",
                domain: "example.com",
                locatorID: "blk_2",
                createdAt: now
            ),
            HighlightReviewCandidate(
                annotationID: "dup",
                itemID: "item-2",
                quote: "Real memorable quote worth keeping.",
                articleTitle: "Title 2",
                domain: "example.com",
                locatorID: "blk_2",
                createdAt: now
            )
        ]

        let deck = HighlightReviewEngine.dailyDeck(from: candidates, date: now, calendar: utcCalendar())
        #expect(deck.count == 1)
        #expect(deck.first?.annotationID == "dup")
    }

    @Test("HighlightReviewStore persists review counts atomically, enforces cap, and prunes stale IDs")
    func reviewStorePersistenceCapAndPrune() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-review-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("review.json")

        let t0 = makeUTCDate(year: 2026, month: 12, day: 18, hour: 10)
        let t1 = makeUTCDate(year: 2026, month: 12, day: 19, hour: 10)

        let store = HighlightReviewStore(fileURL: fileURL, maxEntries: 16)
        let first = await store.markReviewed(annotationID: "ann-a", at: t0)
        #expect(first.reviewCount == 1)
        #expect(first.lastReviewedAt == t0)

        let second = await store.markReviewed(annotationID: "ann-a", at: t1)
        #expect(second.reviewCount == 2)
        #expect(second.lastReviewedAt == t1)

        let reloaded = HighlightReviewStore(fileURL: fileURL, maxEntries: 16)
        let fetched = await reloaded.record(for: "ann-a")
        #expect(fetched?.reviewCount == 2)
        #expect(fetched?.lastReviewedAt == t1)

        for idx in 1...20 {
            await reloaded.markReviewed(
                annotationID: "cap-\(idx)",
                at: t1.addingTimeInterval(Double(idx) * 60)
            )
        }
        let allAfterCap = await reloaded.allRecords()
        #expect(allAfterCap.count == 16)
        #expect(allAfterCap["cap-20"] != nil)
        #expect(allAfterCap["cap-1"] == nil)

        await reloaded.prune(keeping: ["cap-20", "cap-19"])
        let afterPrune = await reloaded.allRecords()
        #expect(Set(afterPrune.keys) == Set(["cap-20", "cap-19"]))
    }
}
