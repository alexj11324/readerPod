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
    @Test("Anchor lock suppresses layout reflow drift and yields immediately on user touch")
    func anchorLockSuppressesDriftAndYieldsToTouch() {
        var coordinator = ReaderScrollAnchorCoordinator()
        let didLock = coordinator.beginLock(anchorLocatorID: "blk_14", reason: .languageModeSwitch, currentContentHeight: 3200, now: 100.0)
        #expect(didLock)
        #expect(coordinator.isLocked(now: 100.1))
        let ignoredWhileLocked = coordinator.shouldIgnoreVisibilityDrift(now: 100.2)
        #expect(ignoredWhileLocked)

        // LazyVStack doubling block heights from 3200 -> 5800 triggers a non-animated re-pin to blk_14
        let repin1 = coordinator.repinTargetOnContentHeightChange(newContentHeight: 5800, isDragging: false, now: 100.25)
        #expect(repin1 == "blk_14")
        #expect(coordinator.repinCount == 1)

        // Sub-threshold noise (< 4pt) does NOT trigger redundant re-pin
        let repinNoise = coordinator.repinTargetOnContentHeightChange(newContentHeight: 5802, isDragging: false, now: 100.30)
        #expect(repinNoise == nil)

        // User touches screen -> lock cancels IMMEDIATELY; never fights the finger
        coordinator.handleUserInteractionStarted()
        #expect(!coordinator.isLocked(now: 100.35))
        let ignoredAfterTouch = coordinator.shouldIgnoreVisibilityDrift(now: 100.35)
        #expect(!ignoredAfterTouch)
        let repinAfterTouch = coordinator.repinTargetOnContentHeightChange(newContentHeight: 6200, isDragging: false, now: 100.40)
        #expect(repinAfterTouch == nil)
    }

    @Test("Anchor lock expires automatically and enforces bounded maxRepinCount")
    func anchorLockBoundedByTimeAndCount() {
        var coordinator = ReaderScrollAnchorCoordinator()
        coordinator.beginLock(anchorLocatorID: "blk_20", reason: .languageModeSwitch, currentContentHeight: 1000, now: 10.0)

        var repins = 0
        for step in 1...20 {
            if coordinator.repinTargetOnContentHeightChange(
                newContentHeight: 1000 + Double(step * 100),
                isDragging: false,
                now: 10.0 + Double(step) * 0.02
            ) != nil {
                repins += 1
            }
        }
        #expect(repins == ReaderAnchorLockReason.languageModeSwitch.maxRepinCount)

        // After expiry window, drift suppression automatically releases
        let expiredNow = 10.0 + ReaderAnchorLockReason.languageModeSwitch.defaultDurationSeconds + 0.05
        let ignoredAfterExpiry = coordinator.shouldIgnoreVisibilityDrift(now: expiredNow)
        #expect(!ignoredAfterExpiry)
        #expect(coordinator.lockedAnchorLocatorID == nil)
    }

    @Test("Streaming translation compensates ONLY when newly translated blocks are strictly above top anchor")
    func streamingCompensationOnlyTriggersForBlocksAboveAnchor() {
        let blocks = (0..<20).map { "blk_\($0)" }
        var coordinator = ReaderScrollAnchorCoordinator()

        // Block AT or BELOW top anchor (blk_10) -> must NOT jump scroll position
        let belowResult = coordinator.streamingCompensationTarget(
            newlyTranslatedLocatorIDs: ["blk_10", "blk_11", "blk_15"],
            orderedBlockLocatorIDs: blocks,
            currentTopAnchorID: "blk_10",
            isScrolledPastTop: true,
            isDragging: false,
            isScrolling: false,
            currentContentHeight: 4000,
            now: 50.0
        )
        #expect(belowResult == nil)
        #expect(!coordinator.isLocked(now: 50.0))

        // Block strictly ABOVE top anchor (blk_3) while user is idle -> pins blk_10
        let aboveResult = coordinator.streamingCompensationTarget(
            newlyTranslatedLocatorIDs: ["blk_3", "blk_12"],
            orderedBlockLocatorIDs: blocks,
            currentTopAnchorID: "blk_10",
            isScrolledPastTop: true,
            isDragging: false,
            isScrolling: false,
            currentContentHeight: 4000,
            now: 50.5
        )
        #expect(aboveResult == "blk_10")
        #expect(coordinator.lockReason == .streamingGrowth)

        // While user is dragging -> NEVER compensates
        coordinator.handleUserInteractionStarted()
        let draggingResult = coordinator.streamingCompensationTarget(
            newlyTranslatedLocatorIDs: ["blk_1"],
            orderedBlockLocatorIDs: blocks,
            currentTopAnchorID: "blk_10",
            isScrolledPastTop: true,
            isDragging: true,
            isScrolling: true,
            currentContentHeight: 4200,
            now: 51.0
        )
        #expect(draggingResult == nil)
    }

    @Test("Property test (300 trials): anchor lock invariants hold across random reflow, streaming, and gesture sequences")
    func propertyTestAnchorCoordinatorInvariants() {
        var rng = AnchorTestRNG(seed: 0x2026_1220_0001)
        let blocks = (0..<40).map { "blk_\($0)" }

        for _ in 0..<300 {
            var coordinator = ReaderScrollAnchorCoordinator()
            var now = 100.0
            var height = 2000.0

            for _ in 0..<18 {
                now += Double(rng.nextInt(in: 1...35)) * 0.02
                let event = rng.nextInt(in: 0...4)
                switch event {
                case 0:
                    let idx = rng.nextInt(in: 0...(blocks.count - 1))
                    let reasons: [ReaderAnchorLockReason] = [.initialRestore, .languageModeSwitch, .appearanceChange]
                    let reason = reasons[rng.nextInt(in: 0...(reasons.count - 1))]
                    coordinator.beginLock(anchorLocatorID: blocks[idx], reason: reason, currentContentHeight: height, now: now)
                    #expect(coordinator.isLocked(now: now))
                    #expect(coordinator.repinCount == 0)
                case 1:
                    height += Double(rng.nextInt(in: -300...600))
                    height = max(400, height)
                    let isDragging = rng.nextBool()
                    let target = coordinator.repinTargetOnContentHeightChange(newContentHeight: height, isDragging: isDragging, now: now)
                    if isDragging {
                        #expect(target == nil)
                        #expect(!coordinator.isLocked(now: now))
                    }
                    if let reason = coordinator.lockReason {
                        #expect(coordinator.repinCount <= reason.maxRepinCount)
                    }
                case 2:
                    coordinator.handleUserInteractionStarted()
                    #expect(!coordinator.isLocked(now: now))
                    #expect(coordinator.lockedAnchorLocatorID == nil)
                case 3:
                    let topIdx = rng.nextInt(in: 0...(blocks.count - 1))
                    let translatedIdx = rng.nextInt(in: 0...(blocks.count - 1))
                    let wasLocked = coordinator.isLocked(now: now)
                    let isDragging = rng.nextBool()
                    let isScrolling = isDragging || rng.nextBool()
                    let isPastTop = rng.nextBool()
                    let result = coordinator.streamingCompensationTarget(
                        newlyTranslatedLocatorIDs: [blocks[translatedIdx]],
                        orderedBlockLocatorIDs: blocks,
                        currentTopAnchorID: blocks[topIdx],
                        isScrolledPastTop: isPastTop,
                        isDragging: isDragging,
                        isScrolling: isScrolling,
                        currentContentHeight: height,
                        now: now
                    )
                    if !isPastTop || isDragging || isScrolling || translatedIdx >= topIdx {
                        #expect(result == nil)
                    } else if !wasLocked {
                        #expect(result == blocks[topIdx])
                    }
                default:
                    _ = coordinator.shouldIgnoreVisibilityDrift(now: now)
                    if !coordinator.isLocked(now: now) {
                        #expect(coordinator.lockedAnchorLocatorID == nil)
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

        // Seed a realistic v1 database before opening via ReaderPodDatabase (exercises full v1 -> v9 migration)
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

        // Wipe clears local_article_reading_state alongside all other local tables
        try db.wipeAllTables()
        #expect(try db.fetchArticleReadingState(articleKey: key) == nil)
    }
}
