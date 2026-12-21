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
    /// Canonical semantic block `locatorID` representing the reader's centered paragraph when leaving.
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

// MARK: - Bounded Drift-Suppression Anchor Coordinator (Fixed-Point Centered Anchor)

/// Reason a brief read-only drift-suppression lock is active while an explicit programmatic scroll
/// settles. Never triggers reactive `scrollTo` loops on `contentSize` or streaming translations.
public enum ReaderAnchorLockReason: String, Sendable, Equatable {
    /// Restoring a persisted semantic `progressLocatorID` once when opening or switching articles.
    case initialRestore
    /// Switching Original <-> Bilingual <-> Full Translation (heights double/halve across all blocks).
    case languageModeSwitch
    /// Typography / margin / font-size / target-language change reflowing paragraph heights.
    case appearanceChange

    /// Short bounded window during which transient reflow visibility callbacks are ignored.
    public var defaultDurationSeconds: TimeInterval {
        switch self {
        case .initialRestore: return 0.45
        case .languageModeSwitch: return 0.40
        case .appearanceChange: return 0.35
        }
    }
}

/// Pure, deterministic state machine that suppresses transient `onScrollTargetVisibilityChange`
/// drift during explicit reopen restore or language-mode switches, while ALWAYS yielding the
/// millisecond the user touches or scrolls the screen.
///
/// Architectural invariant (anti-feedback-loop):
/// - Anchors on the **centered** prose block (`centeredLocatorID`) pinned to `.center` — a fixed
///   point immune to top navigation bar overlap creep.
/// - Never triggers programmatic `scrollTo` from `contentSize.height` changes or streaming chunks.
public struct ReaderScrollAnchorCoordinator: Sendable, Equatable {
    public private(set) var lockedAnchorLocatorID: String?
    public private(set) var lockReason: ReaderAnchorLockReason?
    public private(set) var lockExpiresAtUptime: TimeInterval = 0

    public init() {}

    /// Engages a short drift-suppression lock on `anchorLocatorID` right before an explicit
    /// restore or mode toggle.
    @discardableResult
    public mutating func beginLock(
        anchorLocatorID: String?,
        reason: ReaderAnchorLockReason,
        now: TimeInterval
    ) -> Bool {
        guard let anchor = anchorLocatorID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !anchor.isEmpty else {
            return false
        }
        lockedAnchorLocatorID = anchor
        lockReason = reason
        lockExpiresAtUptime = now + reason.defaultDurationSeconds
        return true
    }

    /// Immediately yields control the moment the user touches, drags, or flicks the scroll view.
    /// User gesture ALWAYS wins over programmatic anchor locks.
    public mutating func handleUserInteractionStarted() {
        cancelLock()
    }

    public mutating func cancelLock() {
        lockedAnchorLocatorID = nil
        lockReason = nil
        lockExpiresAtUptime = 0
    }

    public mutating func resetForNewArticle() {
        cancelLock()
    }

    /// Returns whether an active anchor lock is still within its bounded time window.
    public func isLocked(now: TimeInterval) -> Bool {
        guard lockedAnchorLocatorID != nil, lockReason != nil else { return false }
        return now < lockExpiresAtUptime
    }

    /// Returns `true` when `onScrollTargetVisibilityChange` drift caused by layout reflow MUST NOT
    /// overwrite the user's current `centeredLocatorID` / `activeLocatorID` / `pendingProgressBlock`.
    public mutating func shouldIgnoreVisibilityDrift(now: TimeInterval) -> Bool {
        guard lockedAnchorLocatorID != nil, lockReason != nil else { return false }
        if now >= lockExpiresAtUptime {
            cancelLock()
            return false
        }
        return true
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

    /// Resolves the fixed-point reading anchor, prioritizing the **centered** viewport paragraph
    /// (`centeredLocatorID`) so `.center` pinning is idempotent and immune to top-bar edge creep.
    public static func resolveReadingAnchor(
        centeredLocatorID: String?,
        activeLocatorID: String?,
        firstVisibleLocatorID: String?,
        lockedAnchorLocatorID: String?,
        isLockActive: Bool
    ) -> String? {
        if isLockActive, let locked = lockedAnchorLocatorID, !locked.isEmpty {
            return locked
        }
        for candidate in [centeredLocatorID, activeLocatorID, firstVisibleLocatorID] {
            if let value = candidate, !value.isEmpty {
                return value
            }
        }
        return nil
    }
}
