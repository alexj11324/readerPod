import Foundation
import OSLog

// MARK: - Daily Highlight Review Domain Models

/// A candidate highlight eligible for the on-device Notebook Daily Review deck.
public struct HighlightReviewCandidate: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { annotationID }

    public let annotationID: String
    public let itemID: String
    public let articleID: String
    public let quote: String
    public let note: String
    public let articleTitle: String
    public let domain: String
    public let locatorID: String
    public let highlightColor: HighlightColor
    public let createdAt: Date
    public let lastReviewedAt: Date?
    public let reviewCount: Int

    public init(
        annotationID: String,
        itemID: String,
        articleID: String = "",
        quote: String,
        note: String = "",
        articleTitle: String,
        domain: String,
        locatorID: String,
        highlightColor: HighlightColor = .yellow,
        createdAt: Date,
        lastReviewedAt: Date? = nil,
        reviewCount: Int = 0
    ) {
        self.annotationID = annotationID
        self.itemID = itemID
        self.articleID = articleID
        self.quote = quote
        self.note = note
        self.articleTitle = articleTitle
        self.domain = domain
        self.locatorID = locatorID
        self.highlightColor = highlightColor
        self.createdAt = createdAt
        self.lastReviewedAt = lastReviewedAt
        self.reviewCount = max(0, reviewCount)
    }

    public func applyingReviewRecord(_ record: HighlightReviewRecord?) -> HighlightReviewCandidate {
        guard let record else { return self }
        return HighlightReviewCandidate(
            annotationID: annotationID,
            itemID: itemID,
            articleID: articleID,
            quote: quote,
            note: note,
            articleTitle: articleTitle,
            domain: domain,
            locatorID: locatorID,
            highlightColor: highlightColor,
            createdAt: createdAt,
            lastReviewedAt: record.lastReviewedAt,
            reviewCount: record.reviewCount
        )
    }
}

/// Lightweight local-only review metadata tracked per highlight (Zone C on-device).
public struct HighlightReviewRecord: Codable, Equatable, Hashable, Sendable {
    public var lastReviewedAt: Date
    public var reviewCount: Int

    public init(lastReviewedAt: Date, reviewCount: Int) {
        self.lastReviewedAt = lastReviewedAt
        self.reviewCount = max(0, reviewCount)
    }
}

// MARK: - Highlight Review Engine

/// Pure, deterministic, 100% on-device resurfacing engine that builds a calm daily review deck
/// balancing review spacing, note richness, age diversity, and article diversity.
public enum HighlightReviewEngine: Sendable {
    public static let defaultDeckLimit = 7
    private static let maxPerArticlePrimaryPass = 2

    /// Produces a deterministic daily calendar key (`YYYY-MM-DD`) in the supplied calendar/timezone.
    public static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        let monthPadded = month < 10 ? "0\(month)" : "\(month)"
        let dayPadded = day < 10 ? "0\(day)" : "\(day)"
        return "\(year)-\(monthPadded)-\(dayPadded)"
    }

    /// Merges persisted review metadata into a list of raw highlight candidates.
    public static func applyReviewRecords(
        _ records: [String: HighlightReviewRecord],
        to candidates: [HighlightReviewCandidate]
    ) -> [HighlightReviewCandidate] {
        guard !records.isEmpty else { return candidates }
        return candidates.map { candidate in
            candidate.applyingReviewRecord(records[candidate.annotationID])
        }
    }

    /// Builds today's deterministic Daily Review deck (up to `limit` highlights, default 7).
    ///
    /// Guarantees:
    /// - Deterministic ordering for the same `(candidates, dayKey, limit)` across process launches and all hours of the day.
    /// - Prioritizes never-reviewed and long-since-reviewed highlights over recently reviewed ones.
    /// - Boosts highlights enriched with personal margin notes and substantive quotes.
    /// - Balances older forgotten highlights with recent highlights and limits single-article clustering.
    public static func dailyDeck(
        from candidates: [HighlightReviewCandidate],
        date: Date = Date(),
        calendar: Calendar = .current,
        limit: Int = defaultDeckLimit
    ) -> [HighlightReviewCandidate] {
        guard limit > 0 else { return [] }
        let eligible = sanitizedEligible(from: candidates)
        guard !eligible.isEmpty else { return [] }

        let key = dayKey(for: date, calendar: calendar)
        let dayAnchor = calendar.startOfDay(for: date)
        let scored = eligible.map { candidate -> ScoredCandidate in
            let tieHash = stableHash64("\(key)|\(candidate.annotationID)")
            let dailyJitter = Double(tieHash % 10_000) / 10_000.0 * 11.0
            let score = baseScore(for: candidate, now: dayAnchor, calendar: calendar) + dailyJitter
            return ScoredCandidate(
                candidate: candidate,
                score: score,
                ageBucket: ageBucket(for: candidate.createdAt, now: dayAnchor),
                isInCooldown: isRecentlyReviewedCooldown(candidate.lastReviewedAt, now: date, calendar: calendar),
                tieHash: tieHash
            )
        }

        return selectBalancedDeck(from: scored, limit: limit)
    }

    /// Produces a fresh shuffled review deck excluding previously surfaced IDs when alternatives exist.
    ///
    /// Uses a deterministic `SplitMix64` PRNG seeded by `seed` so tests remain 100% reproducible.
    public static func nextShuffledDeck(
        from candidates: [HighlightReviewCandidate],
        excluding excludedIDs: Set<String>,
        seed: UInt64,
        date: Date = Date(),
        calendar: Calendar = .current,
        limit: Int = defaultDeckLimit
    ) -> [HighlightReviewCandidate] {
        guard limit > 0 else { return [] }
        let eligible = sanitizedEligible(from: candidates)
        guard !eligible.isEmpty else { return [] }

        let unexcluded = eligible.filter { !excludedIDs.contains($0.annotationID) }
        let pool = unexcluded.isEmpty ? eligible : unexcluded
        let dayAnchor = calendar.startOfDay(for: date)

        let scored = pool.map { candidate -> ScoredCandidate in
            let candidateSeed = seed ^ stableHash64(candidate.annotationID)
            let mixed = splitMix64(candidateSeed)
            let shuffleJitter = Double(mixed % 10_000) / 10_000.0 * 24.0
            let score = baseScore(for: candidate, now: dayAnchor, calendar: calendar) * 0.65 + shuffleJitter
            return ScoredCandidate(
                candidate: candidate,
                score: score,
                ageBucket: ageBucket(for: candidate.createdAt, now: dayAnchor),
                isInCooldown: isRecentlyReviewedCooldown(candidate.lastReviewedAt, now: date, calendar: calendar),
                tieHash: mixed
            )
        }

        return selectBalancedDeck(from: scored, limit: limit)
    }

    /// Convenience overload using a cryptographically fair Swift random seed for interactive "Review More".
    public static func nextShuffledDeck(
        from candidates: [HighlightReviewCandidate],
        excluding excludedIDs: Set<String>,
        date: Date = Date(),
        calendar: Calendar = .current,
        limit: Int = defaultDeckLimit
    ) -> [HighlightReviewCandidate] {
        var rng = SystemRandomNumberGenerator()
        let seed = rng.next()
        return nextShuffledDeck(
            from: candidates,
            excluding: excludedIDs,
            seed: seed,
            date: date,
            calendar: calendar,
            limit: limit
        )
    }

    // MARK: - Scoring & Selection Internals

    private enum AgeBucket: Equatable {
        case recent      // <= 14 days
        case medium      // 15...45 days
        case forgotten   // > 45 days
    }

    private struct ScoredCandidate {
        let candidate: HighlightReviewCandidate
        let score: Double
        let ageBucket: AgeBucket
        let isInCooldown: Bool
        let tieHash: UInt64
    }

    private static func sanitizedEligible(from candidates: [HighlightReviewCandidate]) -> [HighlightReviewCandidate] {
        var seen: Set<String> = []
        seen.reserveCapacity(candidates.count)
        var result: [HighlightReviewCandidate] = []
        result.reserveCapacity(candidates.count)

        for candidate in candidates {
            guard !candidate.annotationID.isEmpty,
                  seen.insert(candidate.annotationID).inserted else {
                continue
            }
            let trimmedQuote = candidate.quote.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedQuote.isEmpty else { continue }
            result.append(candidate)
        }
        return result
    }

    private static func ageBucket(for createdAt: Date, now: Date) -> AgeBucket {
        let ageDays = max(0, now.timeIntervalSince(createdAt) / 86_400.0)
        if ageDays > 45 {
            return .forgotten
        } else if ageDays > 14 {
            return .medium
        } else {
            return .recent
        }
    }

    private static func isRecentlyReviewedCooldown(
        _ lastReviewedAt: Date?,
        now: Date,
        calendar: Calendar
    ) -> Bool {
        guard let lastReviewedAt else { return false }
        if calendar.isDate(lastReviewedAt, inSameDayAs: now) {
            return true
        }
        let elapsedHours = now.timeIntervalSince(lastReviewedAt) / 3_600.0
        return elapsedHours < 24.0
    }

    private static func baseScore(
        for candidate: HighlightReviewCandidate,
        now dayAnchor: Date,
        calendar: Calendar
    ) -> Double {
        var score: Double = 0

        // 1. Spacing component: strongly avoid same-day/recent repeats and reward unreviewed or overdue highlights.
        if let lastReviewedAt = candidate.lastReviewedAt {
            let reviewedAnchor = calendar.startOfDay(for: lastReviewedAt)
            let elapsedDays = max(0, dayAnchor.timeIntervalSince(reviewedAnchor) / 86_400.0)
            if elapsedDays < 1.0 {
                score -= 62.0
            } else if elapsedDays < 3.0 {
                score -= 26.0
            } else if elapsedDays < 7.0 {
                score -= 6.0
            } else if elapsedDays < 30.0 {
                let normalized = (elapsedDays - 7.0) / 23.0
                score += 10.0 + (normalized * 18.0)
            } else {
                score += 32.0
            }
        } else {
            score += 36.0
        }

        // Gradually deprioritize highlights reviewed many times so fresh gems rise.
        score -= min(18.0, Double(candidate.reviewCount) * 2.5)

        // 2. Richness component: reward personal margin notes & substantive passages.
        let trimmedNote = candidate.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNote.isEmpty {
            score += 18.0
            if trimmedNote.count >= 40 {
                score += 5.0
            }
        }

        let quoteCount = candidate.quote.trimmingCharacters(in: .whitespacesAndNewlines).count
        if (32...420).contains(quoteCount) {
            score += 4.5
        } else if quoteCount < 14 {
            score -= 4.0
        }

        // 3. Age curve: gentle lift for forgotten highlights while keeping recent items viable.
        let createdAnchor = calendar.startOfDay(for: candidate.createdAt)
        let ageDays = max(0, dayAnchor.timeIntervalSince(createdAnchor) / 86_400.0)
        if ageDays > 45.0 {
            score += 13.0
        } else if ageDays > 14.0 {
            score += 8.0
        } else {
            score += 4.0
        }

        return score
    }

    private static func selectBalancedDeck(from scored: [ScoredCandidate], limit: Int) -> [HighlightReviewCandidate] {
        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.000_001 {
                return lhs.score > rhs.score
            }
            if lhs.tieHash != rhs.tieHash {
                return lhs.tieHash < rhs.tieHash
            }
            return lhs.candidate.annotationID < rhs.candidate.annotationID
        }

        var selected: [ScoredCandidate] = []
        selected.reserveCapacity(min(limit, sorted.count))
        var selectedIDs: Set<String> = []
        var countByArticle: [String: Int] = [:]

        func articleKey(_ candidate: HighlightReviewCandidate) -> String {
            if !candidate.articleID.isEmpty { return candidate.articleID }
            if !candidate.itemID.isEmpty { return candidate.itemID }
            return candidate.articleTitle
        }

        func appendIfEligible(_ entry: ScoredCandidate, enforceArticleCap: Bool) -> Bool {
            guard selected.count < limit else { return false }
            guard !selectedIDs.contains(entry.candidate.annotationID) else { return false }
            let key = articleKey(entry.candidate)
            if enforceArticleCap, countByArticle[key, default: 0] >= maxPerArticlePrimaryPass {
                return false
            }
            selected.append(entry)
            selectedIDs.insert(entry.candidate.annotationID)
            countByArticle[key, default: 0] += 1
            return true
        }

        // Reserve balanced age diversity when the library has both older (> 14d) and recent (<= 14d)
        // non-cooldown highlights and deck limit >= 3.
        if limit >= 3 {
            let hasNonCooldownOlder = sorted.contains { !$0.isInCooldown && $0.ageBucket != .recent }
            let hasNonCooldownRecent = sorted.contains { !$0.isInCooldown && $0.ageBucket == .recent }

            if hasNonCooldownOlder && hasNonCooldownRecent {
                for entry in sorted {
                    if selected.count >= limit - 1 { break }
                    _ = appendIfEligible(entry, enforceArticleCap: true)
                }

                let selectedHasRecent = selected.contains { $0.ageBucket == .recent }
                let selectedHasOlder = selected.contains { $0.ageBucket != .recent }

                if !selectedHasRecent,
                   let topRecent = sorted.first(where: {
                       !$0.isInCooldown && $0.ageBucket == .recent && !selectedIDs.contains($0.candidate.annotationID)
                   }) {
                    _ = appendIfEligible(topRecent, enforceArticleCap: false)
                } else if !selectedHasOlder,
                          let topOlder = sorted.first(where: {
                              !$0.isInCooldown && $0.ageBucket != .recent && !selectedIDs.contains($0.candidate.annotationID)
                          }) {
                    _ = appendIfEligible(topOlder, enforceArticleCap: false)
                }
            }
        }

        // Pass 1: fill remaining slots honoring soft per-article diversity cap.
        for entry in sorted where selected.count < limit {
            _ = appendIfEligible(entry, enforceArticleCap: true)
        }

        // Pass 2: if still under limit (e.g., all highlights belong to 1 article), relax article cap.
        for entry in sorted where selected.count < limit {
            _ = appendIfEligible(entry, enforceArticleCap: false)
        }

        // Re-order final deck by score descending so the highest-value highlight always leads.
        selected.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.000_001 {
                return lhs.score > rhs.score
            }
            if lhs.tieHash != rhs.tieHash {
                return lhs.tieHash < rhs.tieHash
            }
            return lhs.candidate.annotationID < rhs.candidate.annotationID
        }

        return selected.map(\.candidate)
    }

    /// Pure deterministic FNV-1a 64-bit hash (invariant across launches, unlike Swift `Hasher`).
    static func stableHash64(_ string: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }

    private static func splitMix64(_ x: UInt64) -> UInt64 {
        var z = x &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Lightweight On-Device Review Persistence (Capped Application Support JSON)

/// Bounded, atomic, actor-isolated persistence for highlight review timestamps and counts.
/// Stored as a tiny capped JSON file in Application Support (never bloats `UserDefaults` and never blocks `@MainActor`).
public actor HighlightReviewStore {
    public static let shared: HighlightReviewStore = {
        let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = baseURL.appendingPathComponent("ReaderPod", isDirectory: true)
        return HighlightReviewStore(
            fileURL: directory.appendingPathComponent("highlight_review_v1.json")
        )
    }()

    private struct StoragePayload: Codable, Sendable {
        var version: Int
        var records: [String: HighlightReviewRecord]
    }

    private static let logger = Logger(subsystem: "app.readerpod.core", category: "HighlightReviewStore")

    private let fileURL: URL
    private let maxEntries: Int
    private var records: [String: HighlightReviewRecord] = [:]
    private var isLoaded: Bool = false

    public init(fileURL: URL, maxEntries: Int = 500) {
        self.fileURL = fileURL
        self.maxEntries = max(16, maxEntries)
    }

    public func allRecords() -> [String: HighlightReviewRecord] {
        loadIfNeeded()
        return records
    }

    public func record(for annotationID: String) -> HighlightReviewRecord? {
        loadIfNeeded()
        return records[annotationID]
    }

    @discardableResult
    public func markReviewed(annotationID: String, at date: Date = Date()) -> HighlightReviewRecord {
        loadIfNeeded()
        let trimmedID = annotationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            return HighlightReviewRecord(lastReviewedAt: date, reviewCount: 0)
        }
        let nextCount = (records[trimmedID]?.reviewCount ?? 0) + 1
        let updated = HighlightReviewRecord(lastReviewedAt: date, reviewCount: nextCount)
        records[trimmedID] = updated
        enforceCapacityCap()
        saveToDisk()
        return updated
    }

    public func prune(keeping activeAnnotationIDs: Set<String>) {
        loadIfNeeded()
        let before = records.count
        records = records.filter { activeAnnotationIDs.contains($0.key) }
        if records.count != before {
            saveToDisk()
        }
    }

    public func reset() {
        isLoaded = true
        records = [:]
        do {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
        } catch {
            Self.logger.error("Failed to remove review store file: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            records = [:]
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode(StoragePayload.self, from: data)
            records = decoded.records
            enforceCapacityCap()
        } catch {
            Self.logger.error("Failed to load highlight review records: \(error.localizedDescription, privacy: .public)")
            records = [:]
        }
    }

    private func enforceCapacityCap() {
        guard records.count > maxEntries else { return }
        let sortedKeys = records.sorted { lhs, rhs in
            if lhs.value.lastReviewedAt != rhs.value.lastReviewedAt {
                return lhs.value.lastReviewedAt > rhs.value.lastReviewedAt
            }
            return lhs.key < rhs.key
        }
        records = Dictionary(uniqueKeysWithValues: sortedKeys.prefix(maxEntries).map { ($0.key, $0.value) })
    }

    private func saveToDisk() {
        do {
            let parent = fileURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: parent.path) {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let payload = StoragePayload(version: 1, records: records)
            let data = try encoder.encode(payload)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            Self.logger.error("Failed to persist highlight review records: \(error.localizedDescription, privacy: .public)")
        }
    }
}
