import Foundation

// MARK: - Shared Source Add IA State Machine (Issue #48)

public enum SourceAddEntryPoint: String, Codable, Hashable, Sendable {
    case inboxToolbar = "inbox_toolbar"
    case inboxEmptyState = "inbox_empty_state"
    case followingToolbar = "following_toolbar"
    case followingEmptyState = "following_empty_state"
    case inboxExpiredBanner = "inbox_expired_banner"
    case deepLink = "deep_link"
}

public enum SourceAddTab: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case feedsAndWriters = "feeds_and_writers"
    case newsletters = "newsletters"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .feedsAndWriters: return String(localized: "Feeds", bundle: .module)
        case .newsletters: return String(localized: "Newsletters", bundle: .module)
        }
    }
}

public enum SourceAddNewsletterSubmode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case gmail
    case forwarding

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .gmail: return "Gmail"
        case .forwarding: return String(localized: "Forwarding", bundle: .module)
        }
    }
}

public enum GmailConnectionStateKind: String, Codable, Hashable, Sendable {
    case disconnected
    case connected
    case sessionExpired
}

public enum SourceAddRoute: Identifiable, Equatable, Hashable, Sendable {
    case hub(
        initialTab: SourceAddTab,
        newsletterSubmode: SourceAddNewsletterSubmode = .gmail,
        openGmailManagement: Bool = false
    )

    public var id: String {
        // Stable singleton sheet identity ensures calling `present(...)` while already open
        // updates the active sheet in place instead of dismissing/restacking a second modal.
        "add-sources-hub"
    }

    public var initialTab: SourceAddTab {
        switch self {
        case .hub(let tab, _, _): return tab
        }
    }

    public var newsletterSubmode: SourceAddNewsletterSubmode {
        switch self {
        case .hub(_, let submode, _): return submode
        }
    }

    public var openGmailManagement: Bool {
        switch self {
        case .hub(_, _, let openGmail): return openGmail
        }
    }
}

/// Pure, deterministic state machine governing the unified Add Sources modal lifecycle.
/// Guarantees zero duplicate stacked sheets regardless of whether triggered from Inbox,
/// Following, empty states, or expired-session banners.
public struct SourceAddStateMachine: Equatable, Sendable {
    public private(set) var activeRoute: SourceAddRoute?
    public private(set) var activeEntryPoint: SourceAddEntryPoint?
    public private(set) var presentationRevision: Int = 0

    public init(activeRoute: SourceAddRoute? = nil, activeEntryPoint: SourceAddEntryPoint? = nil) {
        self.activeRoute = activeRoute
        self.activeEntryPoint = activeEntryPoint
    }

    public var isPresenting: Bool {
        activeRoute != nil
    }

    /// Always 0 or 1 — structural invariant proving duplicate Add Sources sheets cannot stack.
    public var activeSheetDepth: Int {
        activeRoute == nil ? 0 : 1
    }

    public mutating func presentAddSources(
        tab: SourceAddTab = .feedsAndWriters,
        newsletterSubmode: SourceAddNewsletterSubmode = .gmail,
        openGmailManagement: Bool = false,
        from entryPoint: SourceAddEntryPoint
    ) {
        activeEntryPoint = entryPoint
        activeRoute = .hub(
            initialTab: tab,
            newsletterSubmode: newsletterSubmode,
            openGmailManagement: openGmailManagement
        )
        presentationRevision &+= 1
    }

    public mutating func presentGmailManagement(
        health: GmailConnectionStateKind,
        from entryPoint: SourceAddEntryPoint
    ) {
        presentAddSources(
            tab: .newsletters,
            newsletterSubmode: .gmail,
            openGmailManagement: health != .disconnected,
            from: entryPoint
        )
    }

    public mutating func dismiss() {
        activeRoute = nil
        activeEntryPoint = nil
    }
}

// MARK: - Privacy Zone B/C Authorized Newsletter vs. Public Feed Deduplicator (Issue #48)

public struct InboxDedupCandidate: Sendable, Equatable {
    public let id: String
    public let title: String
    public let sourceDomain: String
    public let authors: [String]
    public let publishedAt: Date?
    public let isAuthorizedNewsletter: Bool
    public let isUnreadInboxOnly: Bool

    public init(
        id: String,
        title: String,
        sourceDomain: String,
        authors: [String],
        publishedAt: Date?,
        isAuthorizedNewsletter: Bool,
        isUnreadInboxOnly: Bool
    ) {
        self.id = id
        self.title = title
        self.sourceDomain = sourceDomain
        self.authors = authors
        self.publishedAt = publishedAt
        self.isAuthorizedNewsletter = isAuthorizedNewsletter
        self.isUnreadInboxOnly = isUnreadInboxOnly
    }
}

public enum NewsletterDedupDecision: Sendable, Equatable {
    case insertFresh
    case supersedePublicInboxItem(existingID: String)
    case skipAlreadyPresent(existingID: String)
}

/// Deduplicates newsletters within one user's private library (Zones B/C):
/// when a user receives BOTH an authorized email newsletter (Gmail / Forwarding) AND a public
/// RSS/writer post for the exact same issue, the authorized newsletter wins locally without
/// leaking Zone B/C data into Zone A or clobbering user-curated Queue/Archive items.
public enum InboxNewsletterDeduplicator {
    private static let minimumNormalizedTitleLength = 12
    private static let maxPublishWindowSeconds: TimeInterval = 7 * 24 * 60 * 60

    public static func normalizedTitle(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return "" }

        // Strip common email forwarding / reply / bracketed newsletter prefixes.
        let prefixPatterns = [
            #"^(?:re|fwd|fw)\s*:\s*"#,
            #"^\[[^\]]{1,40}\]\s*"#
        ]
        var didStrip = true
        while didStrip {
            didStrip = false
            for pattern in prefixPatterns {
                if let regex = try? Regex(pattern),
                   let match = cleaned.prefixMatch(of: regex) {
                    cleaned.removeSubrange(match.range)
                    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                    didStrip = true
                }
            }
        }

        var tokens: [String] = []
        var current = ""
        for scalar in cleaned.unicodeScalars {
            if CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens.joined(separator: " ")
    }

    private static func apexDomain(from raw: String) -> String {
        let norm = AuthorIdentityMatcher.normalizedDomain(from: raw)
        let parts = norm.split(separator: ".").map(String.init)
        guard parts.count >= 2 else { return norm }
        return parts.suffix(2).joined(separator: ".")
    }

    private static func sourcesMatch(_ lhs: InboxDedupCandidate, _ rhs: InboxDedupCandidate) -> Bool {
        let lhsDomain = AuthorIdentityMatcher.normalizedDomain(from: lhs.sourceDomain)
        let rhsDomain = AuthorIdentityMatcher.normalizedDomain(from: rhs.sourceDomain)
        if !lhsDomain.isEmpty && !rhsDomain.isEmpty {
            if lhsDomain == rhsDomain {
                return true
            }
            let lhsApex = apexDomain(from: lhsDomain)
            let rhsApex = apexDomain(from: rhsDomain)
            if !AuthorIdentityMatcher.isSharedHostingDomain(lhsApex)
                && !AuthorIdentityMatcher.isSharedHostingDomain(rhsApex)
                && lhsApex == rhsApex {
                return true
            }
        }

        let lhsAuthors = Set(lhs.authors.map(AuthorIdentityMatcher.normalizedAuthorName).filter { !$0.isEmpty })
        let rhsAuthors = Set(rhs.authors.map(AuthorIdentityMatcher.normalizedAuthorName).filter { !$0.isEmpty })
        if !lhsAuthors.isEmpty && !rhsAuthors.isEmpty && !lhsAuthors.isDisjoint(with: rhsAuthors) {
            return true
        }
        return false
    }

    private static func datesWithinWindow(_ lhs: Date?, _ rhs: Date?) -> Bool {
        guard let lhs, let rhs else { return true }
        return abs(lhs.timeIntervalSince(rhs)) <= maxPublishWindowSeconds
    }

    public static func isSameIssue(
        newsletter: InboxDedupCandidate,
        publicArticle: InboxDedupCandidate
    ) -> Bool {
        let normNewsletterTitle = normalizedTitle(newsletter.title)
        let normPublicTitle = normalizedTitle(publicArticle.title)
        guard normNewsletterTitle.count >= minimumNormalizedTitleLength,
              normNewsletterTitle == normPublicTitle else {
            return false
        }
        guard datesWithinWindow(newsletter.publishedAt, publicArticle.publishedAt) else {
            return false
        }
        return sourcesMatch(newsletter, publicArticle)
    }

    /// Evaluates an incoming authorized newsletter against the user's existing local library.
    public static func resolveIncomingNewsletter(
        _ incoming: InboxDedupCandidate,
        existingItems: [InboxDedupCandidate]
    ) -> NewsletterDedupDecision {
        for existing in existingItems {
            guard isSameIssue(newsletter: incoming, publicArticle: existing) else { continue }
            if existing.isAuthorizedNewsletter {
                return .skipAlreadyPresent(existingID: existing.id)
            }
            if existing.isUnreadInboxOnly {
                return .supersedePublicInboxItem(existingID: existing.id)
            }
            // Existing item was already read, annotated, queued, or archived by the user — preserve user state.
            return .skipAlreadyPresent(existingID: existing.id)
        }
        return .insertFresh
    }

    /// Returns `true` when an incoming public RSS entry duplicates an authorized newsletter already owned by the user.
    public static func shouldSkipPublicFeedEntry(
        _ incomingPublic: InboxDedupCandidate,
        existingItems: [InboxDedupCandidate]
    ) -> Bool {
        existingItems.contains { existing in
            existing.isAuthorizedNewsletter && isSameIssue(newsletter: existing, publicArticle: incomingPublic)
        }
    }
}
