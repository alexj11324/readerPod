import Foundation
import GRDB

// MARK: - Persisted Per-Article Reading State (GRDB `local_article_reading_state`)

/// Durable per-article reading session state stored in GRDB (`local_article_reading_state`),
/// keyed by canonical article identifier so BOTH saved library items and Discover/Feed/Author
/// preview articles retain:
/// - Explicit per-article translation layout (`"original"` | `"bilingual"` | `"full_translation"`,
///   or `nil` when untouched so global/per-language Auto-Translate applies),
/// - Target translation language active when that mode was chosen,
/// - Semantic reading position (`progressLocatorID` + `progressRatio`).
public struct ArticleReadingStateRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "local_article_reading_state"

    public var articleKey: String
    /// Raw value of the user's explicit per-article `ReaderLanguageMode` (`"original"`, `"bilingual"`,
    /// `"full_translation"`), or `nil` when the user has not explicitly set a mode on this article.
    public var languageMode: String?
    /// Raw value of `SupportedLanguage` when `languageMode` was explicitly selected (e.g. `"zh-Hans"`).
    public var targetLanguage: String?
    /// Canonical semantic block `locatorID` representing the top-visible paragraph when the user left.
    public var progressLocatorID: String?
    /// Clamped reading completion ratio (`0.0 ... 1.0`).
    public var progressRatio: Double
    public var updatedAt: Date

    public init(
        articleKey: String,
        languageMode: String? = nil,
        targetLanguage: String? = nil,
        progressLocatorID: String? = nil,
        progressRatio: Double = 0,
        updatedAt: Date = Date()
    ) {
        self.articleKey = articleKey
        self.languageMode = languageMode
        self.targetLanguage = targetLanguage
        self.progressLocatorID = progressLocatorID
        self.progressRatio = min(max(progressRatio, 0), 1)
        self.updatedAt = updatedAt
    }

    /// Canonical key resolver prioritizing stable `articleID`, then normalized `canonicalURL`,
    /// falling back to `itemID`. Guarantees preview items and saved Queue items share one key.
    public static func canonicalKey(
        articleID: String,
        canonicalURL: String,
        itemID: String
    ) -> String {
        let trimmedArticleID = articleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedArticleID.isEmpty,
           !trimmedArticleID.hasPrefix("preview-"),
           !trimmedArticleID.hasPrefix("discover-") {
            return "art:\(trimmedArticleID)"
        }
        let trimmedURL = canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedURL = normalizeCanonicalURL(trimmedURL), !normalizedURL.isEmpty {
            return "url:\(normalizedURL)"
        }
        if !trimmedArticleID.isEmpty {
            return "art:\(trimmedArticleID)"
        }
        let trimmedItemID = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedItemID.isEmpty ? "" : "item:\(trimmedItemID)"
    }

    private static func normalizeCanonicalURL(_ raw: String) -> String? {
        guard !raw.isEmpty, var components = URLComponents(string: raw) else { return nil }
        components.fragment = nil
        if let scheme = components.scheme?.lowercased() {
            components.scheme = scheme
        }
        if let host = components.host?.lowercased() {
            components.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        var path = components.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path
        if let items = components.queryItems {
            let filtered = items.filter { item in
                let lower = item.name.lowercased()
                return !lower.hasPrefix("utm_") && lower != "ref" && lower != "fbclid" && lower != "gclid"
            }
            components.queryItems = filtered.isEmpty ? nil : filtered.sorted { $0.name < $1.name }
        }
        return components.string
    }
}

// MARK: - Content-Relative Scroll Anchor Coordinator

/// Reason an anchor lock is active during layout reflows (equivalent to W3C CSS Scroll Anchoring
/// `overflow-anchor` adapted to SwiftUI `ScrollView` + `LazyVStack` + TextKit 2 dynamic sizing).
public enum ReaderAnchorLockReason: String, Sendable, Equatable {
    /// Restoring a persisted semantic `progressLocatorID` when opening or switching articles.
    case initialRestore
    /// Switching Original <-> Bilingual <-> Full Translation (heights double/halve across all blocks).
    case languageModeSwitch
    /// Typography / margin / font-size / target-language change reflowing paragraph heights.
    case appearanceChange
    /// Live streaming translation committed a block strictly ABOVE the user's visible top anchor.
    case streamingGrowth

    /// Maximum lock window (seconds) during which `LazyVStack` measurements may converge.
    public var defaultDurationSeconds: TimeInterval {
        switch self {
        case .initialRestore: return 1.15
        case .languageModeSwitch: return 0.90
        case .appearanceChange: return 0.75
        case .streamingGrowth: return 0.50
        }
    }

    /// Maximum bounded re-pin attempts per lock (prevents any feedback loop).
    public var maxRepinCount: Int {
        switch self {
        case .initialRestore: return 10
        case .languageModeSwitch: return 8
        case .appearanceChange: return 6
        case .streamingGrowth: return 4
        }
    }
}

/// Pure, deterministic state machine that keeps the reader's semantic paragraph anchor rock-steady
/// across reopen restore, Original <-> Bilingual <-> Full Translation switches, typography changes,
/// and streaming translations arriving above the viewport — while immediately yielding to user touch.
public struct ReaderScrollAnchorCoordinator: Sendable, Equatable {
    public private(set) var lockedAnchorLocatorID: String?
    public private(set) var lockReason: ReaderAnchorLockReason?
    public private(set) var lockExpiresAtUptime: TimeInterval = 0
    public private(set) var lastObservedContentHeight: Double = 0
    public private(set) var repinCount: Int = 0
    /// Minimum content-height delta (pt) required to trigger a convergence re-pin.
    public let minContentHeightDelta: Double

    public init(minContentHeightDelta: Double = 4.0) {
        self.minContentHeightDelta = max(1.0, minContentHeightDelta)
    }

    /// Engages an anchor lock on `anchorLocatorID` before a layout mutation or restore begins.
    @discardableResult
    public mutating func beginLock(
        anchorLocatorID: String?,
        reason: ReaderAnchorLockReason,
        currentContentHeight: Double = 0,
        now: TimeInterval
    ) -> Bool {
        guard let anchor = anchorLocatorID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !anchor.isEmpty else {
            return false
        }
        lockedAnchorLocatorID = anchor
        lockReason = reason
        lockExpiresAtUptime = now + reason.defaultDurationSeconds
        if currentContentHeight > 0 {
            lastObservedContentHeight = currentContentHeight
        }
        repinCount = 0
        return true
    }

    /// Immediately yields control the moment the user touches or drags the scroll view.
    /// User gesture ALWAYS wins over programmatic anchor locks.
    public mutating func handleUserInteractionStarted() {
        cancelLock()
    }

    public mutating func cancelLock() {
        lockedAnchorLocatorID = nil
        lockReason = nil
        lockExpiresAtUptime = 0
        repinCount = 0
    }

    public mutating func resetForNewArticle() {
        cancelLock()
        lastObservedContentHeight = 0
    }

    /// Returns whether an active anchor lock is still within its bounded time window.
    public func isLocked(now: TimeInterval) -> Bool {
        guard lockedAnchorLocatorID != nil, lockReason != nil else { return false }
        return now < lockExpiresAtUptime
    }

    /// Returns `true` when `onScrollTargetVisibilityChange` drift caused by layout reflow MUST NOT
    /// overwrite the user's current `firstVisibleLocatorID` / `activeLocatorID` / `pendingProgressBlock`.
    public mutating func shouldIgnoreVisibilityDrift(now: TimeInterval) -> Bool {
        guard lockedAnchorLocatorID != nil, lockReason != nil else { return false }
        if now >= lockExpiresAtUptime {
            cancelLock()
            return false
        }
        return true
    }

    /// Evaluates whether a `ScrollView` `contentSize.height` change during an active lock requires
    /// re-pinning `lockedAnchorLocatorID` (because `LazyVStack` measured newly expanded/collapsed views).
    public mutating func repinTargetOnContentHeightChange(
        newContentHeight: Double,
        isDragging: Bool,
        now: TimeInterval
    ) -> String? {
        guard newContentHeight > 0 else { return nil }
        if isDragging {
            lastObservedContentHeight = newContentHeight
            cancelLock()
            return nil
        }
        guard let anchor = lockedAnchorLocatorID, let reason = lockReason else {
            lastObservedContentHeight = newContentHeight
            return nil
        }
        if now >= lockExpiresAtUptime {
            lastObservedContentHeight = newContentHeight
            cancelLock()
            return nil
        }
        let delta = abs(newContentHeight - lastObservedContentHeight)
        lastObservedContentHeight = newContentHeight
        guard delta >= minContentHeightDelta, repinCount < reason.maxRepinCount else {
            return nil
        }
        repinCount += 1
        return anchor
    }

    /// Determines whether newly committed/streamed translations affect blocks strictly ABOVE the user's
    /// current top-visible paragraph. Blocks at or below the top-visible paragraph NEVER shift the
    /// top anchor downward and therefore must NOT trigger a scroll jump.
    public mutating func streamingCompensationTarget(
        newlyTranslatedLocatorIDs: [String],
        orderedBlockLocatorIDs: [String],
        currentTopAnchorID: String?,
        isScrolledPastTop: Bool,
        isDragging: Bool,
        isScrolling: Bool,
        currentContentHeight: Double,
        now: TimeInterval
    ) -> String? {
        guard isScrolledPastTop, !isDragging, !isScrolling,
              let topAnchor = currentTopAnchorID,
              !newlyTranslatedLocatorIDs.isEmpty,
              let topIndex = orderedBlockLocatorIDs.firstIndex(of: topAnchor),
              topIndex > 0 else {
            return nil
        }
        let translatedSet = Set(newlyTranslatedLocatorIDs)
        let hasBlockStrictlyAbove = orderedBlockLocatorIDs[..<topIndex].contains { translatedSet.contains($0) }
        guard hasBlockStrictlyAbove else { return nil }

        // If already locked on a higher-priority lock (e.g. initialRestore or languageModeSwitch),
        // keep that locked anchor instead of downgrading it.
        if let existingAnchor = lockedAnchorLocatorID, isLocked(now: now) {
            return existingAnchor
        }
        beginLock(
            anchorLocatorID: topAnchor,
            reason: .streamingGrowth,
            currentContentHeight: currentContentHeight,
            now: now
        )
        return topAnchor
    }

    /// Decides whether a saved semantic `progressLocatorID` should restore scroll position on article open.
    /// Restores whenever the user scrolled meaningfully past the opening header (index >= 2, or
    /// index >= 1 on shorter articles with >= 8% progress) while keeping untouched top-of-article opens
    /// showing the editorial masthead/hero cleanly.
    public static func shouldRestoreProgressLocator(
        locatorIndex: Int,
        totalBlockCount: Int,
        progressRatio: Double
    ) -> Bool {
        guard locatorIndex >= 0, totalBlockCount > 0, locatorIndex < totalBlockCount else {
            return false
        }
        if locatorIndex >= 2 {
            return true
        }
        return locatorIndex >= 1 && progressRatio >= 0.08
    }

    /// Resolves the canonical reading anchor from live scroll tracking state, preferring the top-visible
    /// prose block (`firstVisibleLocatorID`) so Original <-> Bilingual height changes keep the exact
    /// sentence under the reader's eyes stationary.
    public static func resolveReadingAnchor(
        firstVisibleLocatorID: String?,
        centeredLocatorID: String?,
        activeLocatorID: String?,
        lockedAnchorLocatorID: String?,
        isLockActive: Bool
    ) -> String? {
        if isLockActive, let locked = lockedAnchorLocatorID, !locked.isEmpty {
            return locked
        }
        for candidate in [firstVisibleLocatorID, centeredLocatorID, activeLocatorID] {
            if let value = candidate, !value.isEmpty {
                return value
            }
        }
        return nil
    }
}
