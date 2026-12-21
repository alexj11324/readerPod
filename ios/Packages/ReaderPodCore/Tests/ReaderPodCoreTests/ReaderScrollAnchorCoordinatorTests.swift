import Foundation
import GRDB
import ReaderPodCore
import Testing

// MARK: - Deterministic Seeded PRNG (Property-Based Testing)

private struct AnchorTestRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(nextUInt64() % span)
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }
}

// MARK: - ReaderScrollAnchorCoordinator & GRDB Reading Continuity Tests

@Suite("Reader scroll anchor & per-article continuity state")
struct ReaderScrollAnchorCoordinatorTests {
    @Test("Anchor lock suppresses transient reflow drift, yields immediately on user touch, and expires automatically")
    func anchorLockSuppressesDriftAndYieldsToTouch() {
        var coordinator = ReaderScrollAnchorCoordinator()
        let didLock = coordinator.beginLock(anchorLocatorID: "blk_14", reason: .languageModeSwitch, now: 100.0)
        #expect(didLock)
        #expect(coordinator.isLocked(now: 100.1))
        let ignoredWhileLocked = coordinator.shouldIgnoreVisibilityDrift(now: 100.2)
        #expect(ignoredWhileLocked)

        // User touches/scrolls screen -> lock cancels IMMEDIATELY; never fights the finger
        coordinator.handleUserInteractionStarted()
        #expect(!coordinator.isLocked(now: 100.25))
        let ignoredAfterTouch = coordinator.shouldIgnoreVisibilityDrift(now: 100.25)
        #expect(!ignoredAfterTouch)

        // Short bounded lock expires automatically without user touch
        let didRelock = coordinator.beginLock(anchorLocatorID: "blk_20", reason: .initialRestore, now: 200.0)
        #expect(didRelock)
        let expiredNow = 200.0 + ReaderAnchorLockReason.initialRestore.defaultDurationSeconds + 0.05
        let ignoredAfterExpiry = coordinator.shouldIgnoreVisibilityDrift(now: expiredNow)
        #expect(!ignoredAfterExpiry)
        #expect(coordinator.lockedAnchorLocatorID == nil)
    }

    @Test("resolveReadingAnchor prioritizes centeredLocatorID fixed point to prevent top-bar overlap crawl")
    func resolveReadingAnchorPrioritizesCenteredBlock() {
        let centered = ReaderScrollAnchorCoordinator.resolveReadingAnchor(
            centeredLocatorID: "blk_12",
            activeLocatorID: "blk_11",
            firstVisibleLocatorID: "blk_10",
            lockedAnchorLocatorID: nil,
            isLockActive: false
        )
        #expect(centered == "blk_12")

        // When locked during a mode toggle, locked anchor takes priority over any reflow drift
        let locked = ReaderScrollAnchorCoordinator.resolveReadingAnchor(
            centeredLocatorID: "blk_05",
            activeLocatorID: "blk_05",
            firstVisibleLocatorID: "blk_04",
            lockedAnchorLocatorID: "blk_12",
            isLockActive: true
        )
        #expect(locked == "blk_12")
    }

    @Test("Property test (300 trials): anchor lock invariants hold across random lock, expiry, and gesture sequences")
    func propertyTestAnchorCoordinatorInvariants() {
        var rng = AnchorTestRNG(seed: 0x2026_1220_0002)
        let blocks = (0..<40).map { "blk_\($0)" }

        for _ in 0..<300 {
            var coordinator = ReaderScrollAnchorCoordinator()
            var now = 100.0

            for _ in 0..<18 {
                now += Double(rng.nextInt(in: 1...30)) * 0.02
                let event = rng.nextInt(in: 0...3)
                switch event {
                case 0:
                    let idx = rng.nextInt(in: 0...(blocks.count - 1))
                    let reasons: [ReaderAnchorLockReason] = [.initialRestore, .languageModeSwitch, .appearanceChange]
                    let reason = reasons[rng.nextInt(in: 0...(reasons.count - 1))]
                    coordinator.beginLock(anchorLocatorID: blocks[idx], reason: reason, now: now)
                    #expect(coordinator.isLocked(now: now))
                    #expect(coordinator.lockedAnchorLocatorID == blocks[idx])
                case 1:
                    coordinator.handleUserInteractionStarted()
                    #expect(!coordinator.isLocked(now: now))
                    #expect(coordinator.lockedAnchorLocatorID == nil)
                default:
                    let ignored = coordinator.shouldIgnoreVisibilityDrift(now: now)
                    if !ignored {
                        #expect(!coordinator.isLocked(now: now))
                        #expect(coordinator.lockedAnchorLocatorID == nil)
                    } else {
                        #expect(coordinator.lockedAnchorLocatorID != nil)
                    }
                }
            }
        }
    }

    @Test("shouldRestoreProgressLocator restores mid-article positions while keeping untouched opens at top")
    func restoreProgressLocatorPolicy() {
        #expect(!ReaderScrollAnchorCoordinator.shouldRestoreProgressLocator(locatorIndex: 0, totalBlockCount: 30, progressRatio: 0.03))
        #expect(!ReaderScrollAnchorCoordinator.shouldRestoreProgressLocator(locatorIndex: 1, totalBlockCount: 30, progressRatio: 0.05))
        #expect(ReaderScrollAnchorCoordinator.shouldRestoreProgressLocator(locatorIndex: 1, totalBlockCount: 8, progressRatio: 0.25))
        #expect(ReaderScrollAnchorCoordinator.shouldRestoreProgressLocator(locatorIndex: 2, totalBlockCount: 30, progressRatio: 0.07))
        #expect(ReaderScrollAnchorCoordinator.shouldRestoreProgressLocator(locatorIndex: 14, totalBlockCount: 40, progressRatio: 0.37))
    }

    @Test("GRDB v1 -> v9 forward migration creates local_article_reading_state, persists LRU, and wipes cleanly")
    func grdbMigrationAndReadingStateCRUD() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-v9-migration-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            let legacyQueue = try DatabaseQueue(path: tempURL.path)
            var v1Migrator = DatabaseMigrator()
            v1Migrator.registerMigration("v1_initial_library_and_fts5") { db in
                try db.create(table: "local_library_items") { t in
                    t.primaryKey("id", .text)
                    t.column("articleID", .text).notNull().indexed()
                    t.column("sourceType", .text).notNull()
                    t.column("canonicalURL", .text).notNull()
                    t.column("title", .text).notNull()
                    t.column("authorsText", .text).notNull().defaults(to: "")
                    t.column("state", .text).notNull().indexed()
                    t.column("queueOrder", .double).notNull().defaults(to: 0)
                    t.column("isPinned", .boolean).notNull().defaults(to: false)
                    t.column("isFavorite", .boolean).notNull().defaults(to: false)
                    t.column("tagsText", .text).notNull().defaults(to: "")
                    t.column("note", .text).notNull().defaults(to: "")
                    t.column("accessState", .text).notNull().defaults(to: "public_full")
                    t.column("progressLocatorID", .text)
                    t.column("progressRatio", .double).notNull().defaults(to: 0)
                }
                try db.create(table: "pending_import_queue") { t in
                    t.primaryKey("idempotencyKey", .text)
                    t.column("submittedURL", .text).notNull()
                    t.column("tagsJSON", .text).notNull().defaults(to: "[]")
                    t.column("note", .text).notNull().defaults(to: "")
                    t.column("xSaveMode", .text)
                    t.column("createdAt", .datetime).notNull()
                    t.column("retryCount", .integer).notNull().defaults(to: 0)
                }
                try db.create(virtualTable: "local_search_fts", using: FTS5()) { t in
                    t.synchronize(withTable: "local_library_items")
                    t.column("title")
                    t.column("authorsText")
                    t.column("tagsText")
                    t.column("note")
                }
            }
            try v1Migrator.migrate(legacyQueue)
        }

        let db = try ReaderPodDatabase(dbWriter: DatabaseQueue(path: tempURL.path))
        let key = ArticleReadingStateRecord.canonicalKey(
            articleID: "art-x-thread-123",
            canonicalURL: "https://x.com/founder/status/123?utm_source=share",
            itemID: "local-1"
        )
        #expect(key == "art:art-x-thread-123")

        let previewKey = ArticleReadingStateRecord.canonicalKey(
            articleID: "preview-abc",
            canonicalURL: "https://www.GuernicaMag.com/each-word/?utm_medium=rss#top",
            itemID: "preview-abc"
        )
        #expect(previewKey == "url:https://guernicamag.com/each-word")

        let record = ArticleReadingStateRecord(
            articleKey: key,
            languageMode: "bilingual",
            targetLanguage: "zh-Hans",
            progressLocatorID: "blk_14",
            progressRatio: 0.42
        )
        try db.saveArticleReadingState(record)

        let fetched = try db.fetchArticleReadingState(articleKey: key)
        #expect(fetched?.languageMode == "bilingual")
        #expect(fetched?.targetLanguage == "zh-Hans")
        #expect(fetched?.progressLocatorID == "blk_14")
        #expect(fetched?.progressRatio == 0.42)

        try db.wipeAllTables()
        #expect(try db.fetchArticleReadingState(articleKey: key) == nil)
    }
}
