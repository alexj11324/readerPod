import Foundation
import ReaderPodCore
@testable import ReaderPod
import StoreKit
import Testing
import ZIPFoundation

// MARK: - Deterministic Seeded PRNG (SplitMix64, Zero Flakiness)

private struct AppSeededGenerator: RandomNumberGenerator, Sendable {
    static let defaultSeed: UInt64 = 0x2026_1219

    private var state: UInt64

    init(seed: UInt64 = AppSeededGenerator.defaultSeed) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextBool() -> Bool {
        (next() & 1) == 1
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &self)
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        Double.random(in: range, using: &self)
    }

    mutating func pick<T>(from array: [T]) -> T {
        precondition(!array.isEmpty)
        return array[nextInt(in: 0...(array.count - 1))]
    }

    mutating func pickSubset<T>(from array: [T], minCount: Int, maxCount: Int) -> [T] {
        guard !array.isEmpty else { return [] }
        let clampedMin = max(0, min(minCount, array.count))
        let clampedMax = max(clampedMin, min(maxCount, array.count))
        let target = nextInt(in: clampedMin...clampedMax)
        var copy = array
        for i in stride(from: copy.count - 1, through: 1, by: -1) {
            let j = nextInt(in: 0...i)
            copy.swapAt(i, j)
        }
        return Array(copy.prefix(target))
    }

    mutating func randomASCII(alphabet: [Character], lengthRange: ClosedRange<Int>) -> String {
        let len = nextInt(in: lengthRange)
        var out = ""
        out.reserveCapacity(len)
        for _ in 0..<len {
            out.append(pick(from: alphabet))
        }
        return out
    }
}

@Suite("iOS App Bugfix Invariants (Audio Seek/Voice, 16-Format Migration, Directory Isolation & Dev/Prod Guards)")
struct MigrationPropertyTests {
    private static let baseSeed: UInt64 = AppSeededGenerator.defaultSeed

    // MARK: - 1. Audio Seek Planner & Voice State Machine (#685)

    @Test("AudioSeekPlanner NEVER jumps backward to 0 on forward seek and ALWAYS returns finite clamped positions")
    func audioSeekPlannerPropertyInvariants() {
        let seed = Self.baseSeed ^ 0x1001
        var rng = AppSeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let deltas: [Double] = [-30, -15, 15, 30, -999, 999, .nan, .infinity, -.infinity]

        for trial in 0..<250 {
            let blockCount = rng.nextInt(in: 1...8)
            var blockDurations: [Double] = []
            blockDurations.reserveCapacity(blockCount)
            for _ in 0..<blockCount {
                blockDurations.append(rng.nextDouble(in: 2.0...90.0))
            }
            let sumBlocks = blockDurations.reduce(0, +)

            // Mix normal durations, slightly mismatched durations, tiny durations, and non-finite edge durations
            let duration: Double
            switch trial % 10 {
            case 0: duration = .nan
            case 1: duration = .infinity
            case 2: duration = rng.pick(from: [-10.0, 0.0, 0.5, 1.0])
            case 3: duration = max(1.5, sumBlocks * rng.nextDouble(in: 0.4...1.6))
            default: duration = sumBlocks
            }

            let currentElapsed: Double
            switch trial % 9 {
            case 0: currentElapsed = .nan
            case 1: currentElapsed = rng.pick(from: [-5.0, 0.0, .infinity, -.infinity])
            case 2: currentElapsed = duration.isFinite ? max(0, duration - rng.nextDouble(in: 0.01...0.45)) : 10.0
            default:
                let hi = duration.isFinite && duration > 0 ? duration : 60.0
                currentElapsed = rng.nextDouble(in: 0.01...hi)
            }

            let delta = rng.pick(from: deltas)
            let currentBlockIndex = rng.nextInt(in: 0...(blockCount - 1))
            let isBuffered = rng.nextBool()
            let decodedDuration: Double = {
                switch rng.nextInt(in: 0...4) {
                case 0: return 0.0
                case 1: return .nan
                case 2: return rng.nextDouble(in: 0.1...4.0) // partially decoded!
                default: return blockDurations[currentBlockIndex]
                }
            }()
            let playbackTime = rng.nextBool() ? rng.nextDouble(in: 0.0...blockDurations[currentBlockIndex]) : .nan

            let plan = AudioSeekPlanner.planSkip(
                delta: delta,
                currentElapsed: currentElapsed,
                totalSeconds: duration,
                blockDurations: blockDurations,
                currentBlockIndex: currentBlockIndex,
                isCurrentBlockBufferedSeekable: isBuffered,
                currentBlockDecodedDuration: decodedDuration,
                currentBlockPlaybackTime: playbackTime
            )

            // Non-finite or invalid timeline inputs MUST return nil cleanly
            if !duration.isFinite || duration <= 1 || !currentElapsed.isFinite || delta.isNaN {
                #expect(
                    plan == nil,
                    "seed=0x\(hexSeed) trial=\(trial) invalid input (current=\(currentElapsed), dur=\(duration), delta=\(delta)) must return nil, got \(String(describing: plan))"
                )
                continue
            }

            guard let plan else {
                Issue.record("seed=0x\(hexSeed) trial=\(trial) expected non-nil plan for valid input (current=\(currentElapsed), dur=\(duration), delta=\(delta))")
                continue
            }

            #expect(
                plan.targetElapsedSeconds.isFinite,
                "seed=0x\(hexSeed) trial=\(trial) non-finite targetElapsedSeconds: \(plan.targetElapsedSeconds)"
            )
            #expect(
                plan.targetElapsedSeconds >= 0 && plan.targetElapsedSeconds <= duration + 0.0001,
                "seed=0x\(hexSeed) trial=\(trial) targetElapsedSeconds=\(plan.targetElapsedSeconds) outside [0, \(duration)]"
            )
            #expect(
                plan.offsetWithinTargetBlock.isFinite && plan.offsetWithinTargetBlock >= 0,
                "seed=0x\(hexSeed) trial=\(trial) invalid offsetWithinTargetBlock=\(plan.offsetWithinTargetBlock)"
            )
            #expect(
                blockDurations.indices.contains(plan.targetBlockIndex),
                "seed=0x\(hexSeed) trial=\(trial) targetBlockIndex=\(plan.targetBlockIndex) out of bounds"
            )

            let safeCurrent = min(max(currentElapsed, 0), duration)
            if delta > 0 && safeCurrent > 0 && duration > safeCurrent {
                #expect(
                    plan.targetElapsedSeconds > 0,
                    "seed=0x\(hexSeed) trial=\(trial) forward seek (delta=\(delta)) from current=\(safeCurrent) jumped to 0!"
                )
                #expect(
                    plan.targetElapsedSeconds >= safeCurrent - 0.0001,
                    "seed=0x\(hexSeed) trial=\(trial) forward seek (delta=\(delta), buffered=\(isBuffered), decoded=\(decodedDuration)) moved backward from \(safeCurrent) to \(plan.targetElapsedSeconds)"
                )
            }
            if delta < 0 {
                #expect(
                    plan.targetElapsedSeconds <= safeCurrent + 0.0001,
                    "seed=0x\(hexSeed) trial=\(trial) backward seek (delta=\(delta)) moved forward from \(safeCurrent) to \(plan.targetElapsedSeconds)"
                )
            }

            // Also test direct planSeek with NaN / .infinity / negative / valid targetSeconds
            for directTarget in [-50.0, 0.0, currentElapsed, duration * 0.5, duration + 99.0, .nan, .infinity, -.infinity] {
                let seekPlan = AudioSeekPlanner.planSeek(
                    targetSeconds: directTarget,
                    totalSeconds: duration,
                    blockDurations: blockDurations,
                    currentBlockIndex: currentBlockIndex,
                    isCurrentBlockBufferedSeekable: isBuffered,
                    currentBlockDecodedDuration: decodedDuration
                )
                if directTarget.isNaN {
                    #expect(seekPlan == nil, "seed=0x\(hexSeed) trial=\(trial) planSeek(NaN) must return nil")
                } else if let seekPlan {
                    #expect(
                        seekPlan.targetElapsedSeconds.isFinite
                            && seekPlan.targetElapsedSeconds >= 0
                            && seekPlan.targetElapsedSeconds <= duration + 0.0001,
                        "seed=0x\(hexSeed) trial=\(trial) planSeek(\(directTarget)) out of [0, \(duration)]: \(seekPlan.targetElapsedSeconds)"
                    )
                    #expect(seekPlan.offsetWithinTargetBlock.isFinite && seekPlan.offsetWithinTargetBlock >= 0)
                }
            }
        }
    }

    @Test("TTSVoiceCatalog playbackVoice NEVER silently substitutes an unrequested voice ID")
    @MainActor
    func voiceStateMachineNeverSilentlySubstitutesUnrequestedVoice() throws {
        let seed = Self.baseSeed ^ 0x1002
        var rng = AppSeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let languages = ["en", "zh-Hans", "ja", "ko", "fr", "es"]
        let alpha = Array("abcdefghijklmnopqrstuvwxyz0123456789_")

        let suiteName = "prop-voice-\(hexSeed)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        for trial in 0..<150 {
            let lang = rng.pick(from: languages)
            let catalog = RemoteVoiceCatalog()
            let stdCount = rng.nextInt(in: 1...3)
            let proCount = rng.nextInt(in: 1...3)
            var voiceRows: [[String: Any]] = []
            var stdIDs: [String] = []
            var proIDs: [String] = []

            for i in 0..<stdCount {
                let id = "std_\(lang)_\(trial)_\(i)"
                stdIDs.append(id)
                voiceRows.append([
                    "id": id,
                    "display_name": "Std \(i)",
                    "provider": "edge_tts",
                    "provider_voice_id": "prov_\(id)",
                    "language_codes": [lang],
                    "language_tag": "Standard",
                    "subtitle": "Standard voice",
                    "primary_rgb": [0.2, 0.3, 0.6],
                    "secondary_rgb": [0.3, 0.5, 0.8],
                    "accent_rgb": [0.7, 0.8, 0.9]
                ])
            }
            for i in 0..<proCount {
                let id = "pro_\(lang)_\(trial)_\(i)"
                proIDs.append(id)
                voiceRows.append([
                    "id": id,
                    "display_name": "Pro \(i)",
                    "provider": "fish_audio",
                    "provider_voice_id": "prov_\(id)",
                    "language_codes": [lang],
                    "language_tag": "Pro",
                    "subtitle": "Pro voice",
                    "primary_rgb": [0.6, 0.2, 0.3],
                    "secondary_rgb": [0.8, 0.4, 0.3],
                    "accent_rgb": [0.9, 0.8, 0.7]
                ])
            }

            let payload: [String: Any] = [
                "language": lang,
                "edge_catalog": "complete",
                "default_voice_id": stdIDs[0],
                "voices": voiceRows
            ]
            try catalog.acceptCatalog(JSONSerialization.data(withJSONObject: payload), forLanguageCode: lang)

            // 1. Requesting an explicit unavailable / missing / retired voice MUST fail honestly — NEVER substitute!
            let missingVoiceID = "missing_\(rng.randomASCII(alphabet: alpha, lengthRange: 4...12))"
            let missingPrefs = try JSONEncoder().encode(["acct-\(trial)": [lang: missingVoiceID]])
            let missingResult = TTSVoiceCatalog.playbackVoice(
                forLanguageCode: lang,
                accountID: "acct-\(trial)",
                frontierAllowed: rng.nextBool(),
                prefersFrontierByDefault: rng.nextBool(),
                explicitPreferences: missingPrefs,
                defaults: defaults,
                catalog: catalog
            )
            if case .success(let substituted) = missingResult {
                Issue.record(
                    "seed=0x\(hexSeed) trial=\(trial) silently substituted voice \(substituted.id) for unavailable explicit request \(missingVoiceID)"
                )
            }

            // 2. Requesting an explicit available Standard voice ALWAYS returns that exact voice ID
            let chosenStd = rng.pick(from: stdIDs)
            let stdPrefs = try JSONEncoder().encode(["acct-\(trial)": [lang: chosenStd]])
            let stdResult = TTSVoiceCatalog.playbackVoice(
                forLanguageCode: lang,
                accountID: "acct-\(trial)",
                frontierAllowed: rng.nextBool(),
                prefersFrontierByDefault: rng.nextBool(),
                explicitPreferences: stdPrefs,
                defaults: defaults,
                catalog: catalog
            )
            #expect(
                (try? stdResult.get().id) == chosenStd,
                "seed=0x\(hexSeed) trial=\(trial) expected exact standard voice \(chosenStd), got \(stdResult)"
            )

            // 3. Requesting an explicit available Pro voice with frontierAllowed == true ALWAYS returns that exact Pro voice ID
            let chosenPro = rng.pick(from: proIDs)
            let proPrefs = try JSONEncoder().encode(["acct-\(trial)": [lang: chosenPro]])
            let proResult = TTSVoiceCatalog.playbackVoice(
                forLanguageCode: lang,
                accountID: "acct-\(trial)",
                frontierAllowed: true,
                prefersFrontierByDefault: rng.nextBool(),
                explicitPreferences: proPrefs,
                defaults: defaults,
                catalog: catalog
            )
            #expect(
                (try? proResult.get().id) == chosenPro,
                "seed=0x\(hexSeed) trial=\(trial) expected exact pro voice \(chosenPro), got \(proResult)"
            )

            // 4. Partial/unavailable edge_catalog response MUST preserve previously accepted Standard voices
            let partialPayload: [String: Any] = [
                "language": lang,
                "edge_catalog": "unavailable",
                "voices": [voiceRows[stdCount]] // Pro voice only
            ]
            try catalog.acceptCatalog(JSONSerialization.data(withJSONObject: partialPayload), forLanguageCode: lang)
            let preservedStandardIDs = Set(catalog.voices(forLanguageCode: lang, provider: .edgeTTS).map(\.id))
            #expect(
                preservedStandardIDs == Set(stdIDs),
                "seed=0x\(hexSeed) trial=\(trial) partial catalog dropped Standard voices"
            )
        }
    }

    // MARK: - 2. 16-Format Library Migration, Canonical Deduplication, Archive Preservation & ZIP Safety (#689)

    @Test("16-Format Library Migration parsers NEVER crash across randomized EN/ZH CSV, HTML, OPML, JSON, and Kindle inputs")
    func libraryMigrationParsersNeverCrashOnRandomizedInputs() {
        let seed = Self.baseSeed ^ 0x1003
        var rng = AppSeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let alpha = Array("abcdefghijklmnopqrstuvwxyz0123456789-_")

        for trial in 0..<180 {
            let slug = rng.randomASCII(alphabet: alpha, lengthRange: 3...10)
            let domain = "\(rng.randomASCII(alphabet: Array("abcdefghij"), lengthRange: 3...7)).example.com"
            let url = "https://\(domain)/posts/\(slug)"
            let payload: String
            let filename: String

            switch trial % 8 {
            case 0:
                // Readwise Reader / Pocket / Instapaper / Cubox CSV (EN & ZH)
                let isZH = rng.nextBool()
                filename = "export-\(trial).csv"
                if isZH {
                    payload = "标题,链接,描述,标签,收藏夹,创建时间\n\"中文测试 \(trial)\",\(url),\"备注内容\",\"swift,架构\",\"\(rng.nextBool() ? "归档" : "深度阅读")\",2025-02-14T08:00:00Z\n"
                } else {
                    let loc = rng.pick(from: ["later", "archive", "new", "feed"])
                    payload = "URL,Title,Author,Category,Location,Tags,Saved Date,Notes\n\(url),\"Essay \(trial)\",\"Author \(trial)\",article,\(loc),\"['swift','ios']\",2025-03-10 14:22:10+00:00,\"Note \(trial)\"\n"
                }
            case 1:
                // Pocket / Instapaper / Cubox HTML
                filename = "bookmarks-\(trial).html"
                let section = rng.pick(from: ["Unread", "Read Archive", "Archive", "Starred"])
                payload = """
                <!DOCTYPE html><html><head><title>Pocket Export</title></head><body>
                <h1>\(section)</h1>
                <ul><li><a href="\(url)?utm_source=pocket" time_added="1700000000" tags="swift,reading">Article \(trial)</a></li></ul>
                </body></html>
                """
            case 2:
                // OPML 1.0 / 2.0 with HTTP & rsshub://
                filename = "subs-\(trial).opml"
                let feedURL = rng.nextBool() ? "rsshub://github/trending/daily/\(slug)" : "https://\(domain)/feed.xml"
                payload = """
                <?xml version="1.0" encoding="UTF-8"?>
                <opml version="2.0"><head><title>Feeds</title></head><body>
                  <outline text="Tech" title="Tech">
                    <outline type="rss" text="Feed \(trial) &amp; Notes" title="Feed \(trial)" xmlUrl="\(feedURL)" htmlUrl="https://\(domain)"/>
                  </outline>
                </body></opml>
                """
            case 3:
                // Omnivore / Wallabag / GoodLinks / Pinboard JSON
                filename = "export-\(trial).json"
                let state = rng.pick(from: ["ACTIVE", "ARCHIVED", "DELETED"])
                payload = """
                [{"id":"\(slug)","slug":"\(slug)","title":"JSON Item \(trial)","url":"\(url)","state":"\(state)","labels":["swift","\(slug)"],"highlights":[{"quote":"Key quote \(trial)","annotation":"Note \(trial)"}]}]
                """
            case 4:
                // Kindle Clippings EN
                filename = "My Clippings.txt"
                payload = """
                Book Title \(trial) (Author Name)
                - Your Highlight on Location \(rng.nextInt(in: 10...999))-\(rng.nextInt(in: 1000...1500)) | Added on Monday, January 15, 2025 9:30:00 AM

                Meaningful English highlight quote \(trial) for testing.
                ==========
                Book Title \(trial) (Author Name)
                - Your Note on Location 120 | Added on Monday, January 15, 2025 9:31:00 AM

                Margin note \(trial)
                ==========
                """
            case 5:
                // Kindle Clippings ZH-Hans
                filename = "My Clippings.txt"
                payload = """
                深入理解系统设计\(trial) (作者甲)
                - 您在位置 #\(rng.nextInt(in: 10...500))-\(rng.nextInt(in: 501...900))的标注 | 添加于 2025年2月1日星期六 下午3:15:00

                高质量系统应当在边界输入下保持确定性与可恢复性。
                ==========
                """
            case 6:
                // Markdown with YAML frontmatter
                filename = "note-\(trial).md"
                payload = "---\ntitle: \"Markdown Essay \(trial)\"\nurl: \(url)\ntags: [swift, testing]\n---\n\n# Heading\n\nBody paragraph \(trial).\n"
            default:
                // Adversarial / truncated / malformed / empty strings (must never crash; may throw typed FileImportError)
                filename = rng.pick(from: ["bad.csv", "bad.json", "bad.html", "bad.opml", "bad.txt"])
                let junk = ["", "   \n", "{unterminated", "[[[", "<opml><outline xmlUrl=\"not a url\"/>", "\"unclosed quote,a,b\n", "=========="]
                payload = rng.pick(from: junk)
            }

            let data = Data(payload.utf8)
            do {
                let inspected = try FileImportService.inspectData(data, filename: filename)
                #expect(inspected.articlesCount >= 0 && inspected.feedsCount >= 0 && inspected.highlightsCount >= 0, "seed=0x\(hexSeed) trial=\(trial)")
                // Verify parser output never contains duplicate canonical keys
                let keys = inspected.entries.map { ($0.isFeedSubscription ? "f:" : "i:") + LibraryMigrationCanonicalizer.dedupKey(for: $0.sourceURL) }
                #expect(Set(keys).count == keys.count, "seed=0x\(hexSeed) trial=\(trial) parser emitted duplicate canonical URLs for \(filename)")
            } catch is FileImportError {
                // Typed FileImportError is expected on empty/malformed inputs
            } catch {
                Issue.record("seed=0x\(hexSeed) trial=\(trial) unexpected non-FileImportError on \(filename): \(error)")
            }
        }
    }

    @Test("LibraryMigrationCanonicalizer deduplicates mixed-case, trailing-slash, and tracking-param URLs and preserves archive state monotonically")
    func canonicalDeduplicationAndArchiveMonotonicity() {
        let seed = Self.baseSeed ^ 0x1004
        var rng = AppSeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let trackingKeys = ["utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "ref", "fbclid", "gclid"]

        for trial in 0..<200 {
            let uniqueCount = rng.nextInt(in: 1...8)
            var entries: [ImportedLibraryEntry] = []
            var expectedArchivedByKey: [String: Bool] = [:]
            var expectedTagsByKey: [String: Set<String>] = [:]

            for baseIdx in 0..<uniqueCount {
                let basePath = "/articles/topic-\(trial)-\(baseIdx)"
                let baseHost = "blog\(baseIdx).example.org"
                let canonicalExpected = LibraryMigrationCanonicalizer.dedupKey(for: "https://\(baseHost)\(basePath)?page=2")
                #expect(
                    LibraryMigrationCanonicalizer.dedupKey(for: canonicalExpected) == canonicalExpected,
                    "seed=0x\(hexSeed) trial=\(trial) dedupKey not idempotent"
                )

                let dupCount = rng.nextInt(in: 1...4)
                for dupIdx in 0..<dupCount {
                    let scheme = rng.nextBool() ? "HTTPS" : "https"
                    let host = rng.nextBool() ? baseHost.uppercased() : baseHost
                    let slashes = String(repeating: "/", count: rng.nextInt(in: 0...3))
                    let trackKey = rng.pick(from: trackingKeys)
                    let trackParam = "\(trackKey)=v\(dupIdx)"
                    let fragment = rng.nextBool() ? "#sec-\(dupIdx)" : ""
                    let variantURL = "\(scheme)://\(host)\(basePath)\(slashes)?page=2&\(trackParam)\(fragment)"

                    #expect(
                        LibraryMigrationCanonicalizer.dedupKey(for: variantURL) == canonicalExpected,
                        "seed=0x\(hexSeed) trial=\(trial) variant URL failed to match canonical key: \(variantURL)"
                    )

                    let isArchived = rng.nextBool()
                    let tag = "tag\(baseIdx)_\(dupIdx)"
                    expectedArchivedByKey[canonicalExpected] = (expectedArchivedByKey[canonicalExpected] ?? false) || isArchived
                    expectedTagsByKey[canonicalExpected, default: []].insert(tag)

                    entries.append(
                        ImportedLibraryEntry(
                            title: "Title \(baseIdx) v\(dupIdx)",
                            domain: baseHost,
                            sourceURL: variantURL,
                            tags: [tag],
                            highlights: [ImportedHighlight(quotedText: "Quote \(baseIdx)_\(dupIdx)")],
                            isArchived: isArchived,
                            isStarred: rng.nextBool()
                        )
                    )
                }
            }

            let merged = LibraryMigrationCanonicalizer.deduplicateAndMergeEntries(entries)
            #expect(merged.count == uniqueCount, "seed=0x\(hexSeed) trial=\(trial) deduplication leaked duplicates: \(merged.count) != \(uniqueCount)")

            let keys = merged.map { LibraryMigrationCanonicalizer.dedupKey(for: $0.sourceURL) }
            #expect(Set(keys).count == keys.count, "seed=0x\(hexSeed) trial=\(trial) duplicate keys after merge")

            for entry in merged {
                let key = LibraryMigrationCanonicalizer.dedupKey(for: entry.sourceURL)
                #expect(
                    entry.isArchived == expectedArchivedByKey[key],
                    "seed=0x\(hexSeed) trial=\(trial) archive monotonicity broken for \(key)"
                )
                #expect(
                    Set(entry.tags) == expectedTagsByKey[key],
                    "seed=0x\(hexSeed) trial=\(trial) tags lost during merge for \(key)"
                )
            }
        }
    }

    @Test("ReaderPodAppStore commitImportPreview NEVER un-archives existing archived items and NEVER duplicates canonical URLs")
    @MainActor
    func storeReimportPreservesArchivedStateAndNeverDuplicatesURLs() async throws {
        let seed = Self.baseSeed ^ 0x1005
        var rng = AppSeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let trackingKeys = ["utm_source", "utm_medium", "utm_campaign", "ref", "fbclid", "gclid"]

        for trial in 0..<40 {
            let store = ReaderPodAppStore(
                database: try ReaderPodDatabase.inMemory(),
                seedItems: [],
                subscriptions: [],
                apiBaseURL: nil
            )

            let existingCount = rng.nextInt(in: 2...6)
            var archivedIDs: Set<String> = []
            var existingURLs: [String] = []

            for i in 0..<existingCount {
                let url = "https://site\(i).example.org/essay-\(trial)-\(i)"
                existingURLs.append(url)
                let isArchived = (i % 2 == 0) || rng.nextBool()
                let id = "existing-\(trial)-\(i)"
                if isArchived { archivedIDs.insert(id) }
                let vm = LibraryItemViewModel(
                    id: id,
                    articleID: "art-\(trial)-\(i)",
                    sourceType: .web,
                    canonicalURL: url,
                    sourceDomain: "site\(i).example.org",
                    title: "Existing \(i)",
                    authors: [],
                    summary: "",
                    state: isArchived ? .archive : .queue,
                    queueOrder: Double(i),
                    isPinned: false,
                    isFavorite: false,
                    tags: ["seed"],
                    note: "",
                    accessState: .publicFull,
                    fallbackReason: nil,
                    importStatus: "ready",
                    estimatedMinutes: 3,
                    publishedAt: Date(),
                    savedAt: Date(),
                    progressLocatorID: nil,
                    progressRatio: isArchived ? 1.0 : 0.0,
                    blocks: [],
                    transcriptMetadata: nil,
                    transcriptSegments: []
                )
                store.items.append(vm)
            }

            // Build re-import batch with URL variants of existing items (forcing isArchived = false!) + brand-new items
            var incoming: [ImportedLibraryEntry] = []
            for (idx, baseURL) in existingURLs.enumerated() {
                let param = "\(rng.pick(from: trackingKeys))=reimport"
                let slashes = rng.nextBool() ? "//" : "/"
                let variant = baseURL.replacingOccurrences(of: "https://", with: rng.nextBool() ? "HTTPS://" : "https://")
                    + "\(slashes)?\(param)#top"
                incoming.append(
                    ImportedLibraryEntry(
                        title: "Reimported \(idx)",
                        domain: "site\(idx).example.org",
                        sourceURL: variant,
                        tags: ["reimported-\(idx)"],
                        highlights: [ImportedHighlight(quotedText: "Highlight \(trial)-\(idx)")],
                        isArchived: false, // MUST NEVER un-archive an existing .archive item!
                        isStarred: rng.nextBool()
                    )
                )
            }
            let newCount = rng.nextInt(in: 1...3)
            for j in 0..<newCount {
                incoming.append(
                    ImportedLibraryEntry(
                        title: "Brand New \(j)",
                        domain: "fresh\(j).example.org",
                        sourceURL: "https://fresh\(j).example.org/new-\(trial)-\(j)",
                        tags: ["fresh"],
                        isArchived: rng.nextBool(),
                        isStarred: false
                    )
                )
            }

            let detected = DetectedImportSource.make(format: .pocketCSV, fileName: "reimport.csv", entries: incoming)
            let inspection = FileImportInspectionResult(detectedSource: detected, entries: incoming)
            let preview = store.buildFileImportPreview(from: inspection, sourceURL: URL(fileURLWithPath: "/tmp/reimport.csv"))
            let summary = try await store.commitImportPreview(preview)

            #expect(summary.itemsAdded == newCount, "seed=0x\(hexSeed) trial=\(trial) expected \(newCount) new items, got \(summary.itemsAdded)")
            #expect(summary.duplicatesSkipped == existingCount, "seed=0x\(hexSeed) trial=\(trial) expected \(existingCount) duplicates")

            // Invariant 1: ZERO duplicate canonical URLs in store
            let storeKeys = store.items.map { LibraryMigrationCanonicalizer.dedupKey(for: $0.canonicalURL) }
            #expect(Set(storeKeys).count == storeKeys.count, "seed=0x\(hexSeed) trial=\(trial) store contains duplicate canonical URLs!")

            // Invariant 2: Existing archived items NEVER un-archive on re-import
            for archivedID in archivedIDs {
                let item = try #require(store.items.first { $0.id == archivedID })
                #expect(
                    item.state == .archive,
                    "seed=0x\(hexSeed) trial=\(trial) existing archived item \(archivedID) was un-archived to \(item.state)!"
                )
            }

            // Invariant 3: Re-previewing immediately reports zero new content
            let secondPreview = store.buildFileImportPreview(from: inspection, sourceURL: URL(fileURLWithPath: "/tmp/reimport.csv"))
            #expect(secondPreview.newArticlesCount == 0 && secondPreview.newHighlightsCount == 0 && !secondPreview.hasNewContent, "seed=0x\(hexSeed) trial=\(trial)")
        }
    }

    @Test("FileImportService.inspectData ALWAYS rejects randomized malicious ZIP archives (zip-slip, symlinks, encryption, ratio bombs)")
    func zipImportServiceRejectsMaliciousArchives() throws {
        let seed = Self.baseSeed ^ 0x1006
        var rng = AppSeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let alpha = Array("abcdefghijklmnopqrstuvwxyz0123456789")

        func makeZIP(path: String, data: Data, type: Entry.EntryType = .file, method: CompressionMethod = .deflate) throws -> Data {
            let archive = try Archive(accessMode: .create)
            try archive.addEntry(with: path, type: type, uncompressedSize: Int64(data.count), compressionMethod: method) { pos, size in
                let start = Int(pos)
                let end = min(data.count, start + size)
                guard start < end else { return Data() }
                return data.subdata(in: start..<end)
            }
            return try #require(archive.data)
        }

        let tightLimits = EPUBSecurityLimits(
            maxArchiveBytes: 4 * 1024 * 1024,
            maxEntryCount: 50,
            maxSingleEntryUncompressedBytes: 1024 * 1024,
            maxTextEntryUncompressedBytes: 512 * 1024,
            maxTotalUncompressedBytes: 2 * 1024 * 1024,
            maxCompressionRatio: 40.0,
            compressionRatioThresholdBytes: 64 * 1024
        )

        for trial in 0..<80 {
            let token = rng.randomASCII(alphabet: alpha, lengthRange: 3...8)
            let csvBytes = Data("title,url\nItem,https://example.com/\(token)\n".utf8)
            let zipData: Data
            let expectEncrypted: Bool

            switch trial % 5 {
            case 0:
                zipData = try makeZIP(path: "../\(token).csv", data: csvBytes)
                expectEncrypted = false
            case 1:
                let encoded = rng.nextBool() ? "dir/%2e%2e/\(token).csv" : "dir/%252e%252e/\(token).csv"
                zipData = try makeZIP(path: encoded, data: csvBytes)
                expectEncrypted = false
            case 2:
                let absPath = rng.nextBool() ? "/etc/\(token)" : "C:\\Windows\\\(token).csv"
                zipData = try makeZIP(path: absPath, data: csvBytes)
                expectEncrypted = false
            case 3:
                if rng.nextBool() {
                    zipData = try makeZIP(path: "export/\(token).csv", data: Data("/etc/passwd".utf8), type: .symlink, method: .none)
                } else {
                    let bombPayload = Data(repeating: 0x41, count: 256 * 1024)
                    zipData = try makeZIP(path: "export/bomb_\(token).csv", data: bombPayload, method: .deflate)
                }
                expectEncrypted = false
            default:
                var raw = try makeZIP(path: "export/\(token).csv", data: csvBytes)
                var scan = 0
                while scan + 46 <= raw.count {
                    if raw[scan] == 0x50 && raw[scan + 1] == 0x4B && raw[scan + 2] == 0x01 && raw[scan + 3] == 0x02 {
                        raw[scan + 8] |= 0x01 // GPBF bit 0 encrypted flag
                        break
                    }
                    scan += 1
                }
                zipData = raw
                expectEncrypted = true
            }

            var threwExpected = false
            do {
                _ = try FileImportService.inspectData(zipData, filename: "evil-\(trial).zip", archiveLimits: tightLimits)
            } catch let importErr as FileImportError {
                if expectEncrypted {
                    if case .encryptedArchive = importErr { threwExpected = true }
                } else {
                    if case .unsafeArchive = importErr { threwExpected = true }
                }
            } catch {
                threwExpected = false
            }
            #expect(threwExpected, "seed=0x\(hexSeed) trial=\(trial) failed to reject malicious ZIP (expectEncrypted=\(expectEncrypted))")
        }
    }

    // MARK: - 3. FeedDirectoryService Strict Language Isolation & StarterPackBatchCoordinator (#691, #696)

    @Test("FeedDirectoryService strictly isolates selectedLanguages across items, writers, popular, and starter packs; StarterPackBatchCoordinator bounds alreadyFollowed")
    @MainActor
    func feedDirectoryServiceLanguageIsolationAndStarterPackCoordinator() async throws {
        let seed = Self.baseSeed ^ 0x1007
        var rng = AppSeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let rawLangs = ["en", "en-US", "zh-Hans", "zh-CN", "zh-Hant", "zh-TW", "ja", "ko", "fr", "es"]
        let canonicalLangs = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "fr", "es"]
        let categories = ["popular", "ai-tech", "engineering", "podcasts", "writers"]

        for trial in 0..<60 {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("rp-prop-dir-\(hexSeed)-\(trial)-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let cacheURL = tempDir.appendingPathComponent(FeedDirectoryService.cacheFileName)

            let itemCount = rng.nextInt(in: 6...24)
            var items: [FeedDirectoryItemDTO] = []
            var writers: [FeedDirectoryItemDTO] = []

            for i in 0..<itemCount {
                let lang = rng.pick(from: rawLangs)
                let isRssHub = rng.nextBool()
                let item = FeedDirectoryItemDTO(
                    id: "item-\(trial)-\(i)",
                    title: "Feed \(i) \(lang)",
                    subtitle: "Sub \(i)",
                    feedURL: isRssHub ? "rsshub://github/trending/daily/\(i)" : "https://f\(i).example.org/rss.xml",
                    fallbackFeedURL: isRssHub && rng.nextBool() ? "https://fb\(i).example.org/rss.xml" : nil,
                    siteURL: "https://f\(i).example.org",
                    siteDomain: "f\(i).example.org",
                    language: lang,
                    categories: ["popular", rng.pick(from: categories)],
                    sourceKind: rng.pick(from: ["feed", "podcast"]),
                    transport: isRssHub ? "rsshub" : "direct_rss",
                    rank: i + 1,
                    authorityScore: rng.nextDouble(in: 10...99)
                )
                items.append(item)
            }
            for w in 0..<rng.nextInt(in: 2...8) {
                let lang = rng.pick(from: rawLangs)
                writers.append(
                    FeedDirectoryItemDTO(
                        id: "writer-\(trial)-\(w)",
                        title: "Writer \(w) \(lang)",
                        subtitle: "Essays",
                        feedURL: "https://w\(w).example.org/feed.xml",
                        siteURL: "https://w\(w).example.org",
                        siteDomain: "w\(w).example.org",
                        language: lang,
                        categories: ["writers", "engineering"],
                        sourceKind: "writer",
                        transport: "direct_rss",
                        authorID: "author-\(trial)-\(w)"
                    )
                )
            }

            // Starter pack with valid IDs + dangling IDs
            var packItemIDs = rng.pickSubset(from: items.map(\.id), minCount: 0, maxCount: min(10, items.count))
            packItemIDs.append("dangling-id-\(trial)-a")
            packItemIDs.append("dangling-id-\(trial)-b")
            let pack = FeedStarterPackDTO(
                id: "pack-\(trial)",
                slug: "pack-\(trial)",
                title: ["en": "Pack \(trial)"],
                subtitle: ["en": "Sub"],
                icon: "cpu",
                accentToken: "indigo",
                languages: canonicalLangs,
                itemIDs: packItemIDs,
                items: []
            )

            let rsshubEnabled = rng.nextBool()
            let response = FeedDirectoryResponseDTO(
                contractVersion: 1,
                capabilities: FeedDirectoryCapabilitiesDTO(rsshubEnabled: rsshubEnabled),
                availableLanguages: [],
                availableCategories: categories,
                items: items,
                writers: writers,
                routeBuilders: [],
                starterPacks: [pack],
                generatedAt: "2026-12-20T00:00:00Z"
            )
            let payloadData = try JSONEncoder().encode(response)
            let service = FeedDirectoryService(
                cacheFileURL: cacheURL,
                configLoader: { nil },
                customDataLoader: { req in
                    let url = req.url ?? URL(string: "https://getreaderpod.app/v1/feeds/directory")!
                    let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return (payloadData, http)
                }
            )

            await service.loadDirectoryIfNeeded(languages: nil)

            let selected = rng.pickSubset(from: canonicalLangs, minCount: 1, maxCount: 3)
            let allowedSet = Set(selected.map(LanguagePreferences.normalizeLanguageCode))

            let filtered = service.filteredItems(languages: selected, category: .popular)
            for item in filtered {
                let norm = LanguagePreferences.normalizeLanguageCode(item.language)
                #expect(allowedSet.contains(norm), "seed=0x\(hexSeed) trial=\(trial) filteredItems leaked lang=\(item.language)")
            }

            let filteredWriters = service.filteredWriters(languages: selected)
            for writer in filteredWriters {
                let norm = LanguagePreferences.normalizeLanguageCode(writer.language)
                #expect(allowedSet.contains(norm), "seed=0x\(hexSeed) trial=\(trial) filteredWriters leaked lang=\(writer.language)")
            }

            let popular = service.popularResult(languages: selected, limit: 12)
            #expect(!popular.isGlobalFallback, "seed=0x\(hexSeed) trial=\(trial) popularResult must NEVER fall back globally")
            for item in popular.items {
                let norm = LanguagePreferences.normalizeLanguageCode(item.language)
                #expect(allowedSet.contains(norm), "seed=0x\(hexSeed) trial=\(trial) popularResult leaked lang=\(item.language)")
            }

            let visiblePacks = service.visibleStarterPacks(languages: selected)
            let followedSet = Set(rng.pickSubset(from: items.map(\.id), minCount: 0, maxCount: items.count))
            for visiblePack in visiblePacks {
                for item in visiblePack.items {
                    let norm = LanguagePreferences.normalizeLanguageCode(item.language)
                    #expect(allowedSet.contains(norm), "seed=0x\(hexSeed) trial=\(trial) visibleStarterPacks leaked lang=\(item.language)")
                }
                let coordinator = StarterPackBatchCoordinator(
                    pack: visiblePack,
                    rsshubEnabled: rsshubEnabled,
                    isAlreadyFollowed: { followedSet.contains($0.id) }
                )
                #expect(
                    coordinator.followedCount >= 0 && coordinator.followedCount <= coordinator.totalCount,
                    "seed=0x\(hexSeed) trial=\(trial) followedCount out of [0, \(coordinator.totalCount)]"
                )
                #expect(
                    coordinator.followedCount + coordinator.unfollowedItems.count == coordinator.totalCount,
                    "seed=0x\(hexSeed) trial=\(trial)"
                )
                #expect(
                    coordinator.selectedItemsToFollow.count <= coordinator.unfollowedItems.count,
                    "seed=0x\(hexSeed) trial=\(trial)"
                )
            }
        }
    }

    // MARK: - 4. Dev/Prod Endpoint & Store Environment Isolation (#685, #686)

    @Test("LiveServicesManager enforces strict Dev/Prod endpoint and StoreKit environment isolation")
    @MainActor
    func devProdEndpointAndStoreEnvironmentIsolation() {
        let seed = Self.baseSeed ^ 0x1008
        var rng = AppSeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let forbiddenDebugEndpoints = [
            "https://getreaderpod.app/v1",
            "https://GETREADERPOD.APP/v1",
            "https://getreaderpod.app./v1",
            "http://staging.example.org/v1",
            "https://user:pass@staging.example.org/v1",
            "$(API_BASE_URL)",
            "",
            "/v1"
        ]

        for trial in 0..<100 {
            let raw = rng.pick(from: forbiddenDebugEndpoints)
            let resolved = LiveServicesManager.productAPIEndpoint(raw, isDebug: true)
            #expect(
                resolved.scheme == "readerpod-unconfigured",
                "seed=0x\(hexSeed) trial=\(trial) Debug endpoint must fail closed for \(raw.debugDescription), got \(resolved)"
            )
        }

        // StoreKit environment can NEVER cross sandbox <-> production boundary
        #expect(!LiveServicesManager.matchesStoreEnvironment(.sandbox, isSandbox: false))
        #expect(!LiveServicesManager.matchesStoreEnvironment(.xcode, isSandbox: false))
        #expect(!LiveServicesManager.matchesStoreEnvironment(.production, isSandbox: true))
        #expect(LiveServicesManager.matchesStoreEnvironment(.production, isSandbox: false))
        #expect(LiveServicesManager.matchesStoreEnvironment(.sandbox, isSandbox: true))
        #expect(LiveServicesManager.matchesStoreEnvironment(.xcode, isSandbox: true))
    }

    // MARK: - 5. Spec 011 GRDB Feed Subscription Forward Migration (D3)

    @Test("Upgrading pre-v11 GRDB database into ReaderPodAppStore preserves existing subscriptions and persists Spec 011 server columns")
    @MainActor
    func spec011FeedSubscriptionGRDBForwardMigrationPreservesAllSubscriptions() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-spec011-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("readerpod.sqlite")

        // 1. Seed a real on-disk SQLite database at v10_feed_subscriptions (pre-Spec 011 columns).
        try ReaderPodDatabase.createPreV11FeedSubscriptionsFixture(
            atPath: dbURL.path,
            rows: [
                FeedSubscriptionRecord(
                    id: "11111111-1111-1111-1111-111111111111",
                    feedURL: "rsshub://sspai/index",
                    title: "少数派",
                    siteDomain: "sspai.com",
                    status: "active",
                    lastErrorCode: nil,
                    consecutiveFailures: 0,
                    unreadInboxCount: 7,
                    sourceKind: "feed",
                    authorID: nil,
                    feedID: "feed:sspai",
                    authorAvatarURL: nil
                )
            ]
        )

        // 2. Open with latest ReaderPodDatabase (runs v11_feed_subscription_cloud_sync_metadata) & hydrate store.
        let upgradedDB = try ReaderPodDatabase.atPath(dbURL.path)
        let store = ReaderPodAppStore(database: upgradedDB, apiBaseURL: nil)
        #expect(store.subscriptions.count == 1)
        let migrated = try #require(store.subscriptions.first)
        #expect(migrated.id == "11111111-1111-1111-1111-111111111111")
        #expect(migrated.title == "少数派")
        #expect(migrated.unreadInboxCount == 7)
        #expect(migrated.feedSourceID == nil)

        // 3. Merge authoritative Spec 011 cloud DTO and verify persistence survives reopen.
        let polledAt = Date(timeIntervalSince1970: 1_766_200_000)
        let nextPollAt = Date(timeIntervalSince1970: 1_766_207_200)
        store.mergeCloudFeedSubscriptions([
            FeedSubscriptionDTO(
                id: "11111111-1111-1111-1111-111111111111",
                feedURL: "rsshub://sspai/index",
                title: "少数派",
                status: .active,
                lastErrorCode: nil,
                feedSourceID: "22222222-2222-2222-2222-222222222222",
                siteURL: "https://sspai.com",
                routeKind: .rsshub,
                pollCadenceTier: .pro,
                pollIntervalMinutes: 120,
                lastPolledAt: polledAt,
                nextPollAt: nextPollAt,
                consecutiveFailures: 0
            )
        ])

        let reopenedDB = try ReaderPodDatabase.atPath(dbURL.path)
        let reopenedStore = ReaderPodAppStore(database: reopenedDB, apiBaseURL: nil)
        let reloaded = try #require(reopenedStore.subscriptions.first)
        #expect(reloaded.feedSourceID == "22222222-2222-2222-2222-222222222222")
        #expect(reloaded.routeKind == .rsshub)
        #expect(reloaded.pollCadenceTier == .pro)
        #expect(reloaded.pollIntervalMinutes == 120)
        #expect(abs((reloaded.lastPolledAt?.timeIntervalSince1970 ?? 0) - polledAt.timeIntervalSince1970) < 1)
        #expect(abs((reloaded.nextPollAt?.timeIntervalSince1970 ?? 0) - nextPollAt.timeIntervalSince1970) < 1)
    }

    @Test("Migrating legacy UserDefaults subscriptions into GRDB clears UserDefaults so unfollowing the last feed NEVER resurrects on relaunch (D3)")
    @MainActor
    func legacyUserDefaultsMigrationPreventsZombieResurrectionOnRelaunch() throws {
        let key = "readerpod.persisted.subscriptions.v1"
        let defaults = UserDefaults.standard
        let priorValue = defaults.object(forKey: key)
        defer {
            if let priorValue {
                defaults.set(priorValue, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-zombie-sub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("readerpod.sqlite")

        // 1. Seed legacy UserDefaults payload (pre-GRDB upgrade) and an empty GRDB database.
        let legacyJSON = """
        [
          {
            "id": "sub-legacy-zombie-1",
            "feedURL": "https://sspai.com/feed",
            "title": "少数派",
            "siteDomain": "sspai.com",
            "statusRaw": "active",
            "lastErrorCode": null,
            "consecutiveFailures": 0,
            "unreadInboxCount": 3,
            "sourceKindRaw": "feed",
            "authorID": null,
            "feedID": "feed:sspai",
            "authorAvatarURL": null
          }
        ]
        """
        defaults.set(Data(legacyJSON.utf8), forKey: key)

        // 2. First launch migrates the legacy subscription into GRDB and clears UserDefaults.
        let db1 = try ReaderPodDatabase.atPath(dbURL.path)
        let store1 = ReaderPodAppStore(database: db1, apiBaseURL: nil)
        #expect(store1.subscriptions.count == 1)
        #expect(store1.subscriptions.first?.id == "sub-legacy-zombie-1")
        #expect(defaults.data(forKey: key) == nil, "Legacy UserDefaults key must be removed immediately after GRDB migration")

        // 3. User unfollows their last remaining subscription.
        store1.unsubscribeFeed("sub-legacy-zombie-1")
        #expect(store1.subscriptions.isEmpty)
        #expect(try db1.fetchFeedSubscriptions().isEmpty)

        // 4. Relaunch against the same on-disk GRDB database: deleted subscription MUST NOT resurrect.
        let db2 = try ReaderPodDatabase.atPath(dbURL.path)
        let store2 = ReaderPodAppStore(database: db2, apiBaseURL: nil)
        #expect(store2.subscriptions.isEmpty, "Unfollowed last subscription must stay empty across relaunch")
    }
}
