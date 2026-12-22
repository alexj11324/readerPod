import Foundation

// MARK: - Canonical Subscription & Feed Article Matcher

/// Target subscription or feed descriptor used by `FeedSubscriptionArticleMatcher`.
public struct FeedSubscriptionMatchTarget: Equatable, Hashable, Sendable {
    public let sourceKind: FollowedSourceKind
    public let feedURL: String
    public let siteDomain: String
    public let title: String
    public let authorID: String?

    public init(
        sourceKind: FollowedSourceKind,
        feedURL: String,
        siteDomain: String,
        title: String,
        authorID: String? = nil
    ) {
        self.sourceKind = sourceKind
        self.feedURL = feedURL
        self.siteDomain = siteDomain
        self.title = title
        let cleanAuthorID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorID = (cleanAuthorID?.isEmpty == false) ? cleanAuthorID : nil
    }
}

/// Minimal live feed entry projection used to construct `LiveFeedMembershipIndex`.
public struct LiveFeedEntryDescriptor: Equatable, Hashable, Sendable {
    public let link: String
    public let title: String
    public let publishedAt: Date?

    public init(
        link: String,
        title: String,
        publishedAt: Date? = nil
    ) {
        self.link = link
        self.title = title
        self.publishedAt = publishedAt
    }
}

/// Precomputed membership index built from loaded live feed entries (`previewEntries`).
/// Enables exact URL and 7-day-window title matching even on shared-hosting platforms
/// (`github.com`, `substack.com`, `x.com`, `youtube.com`) and `rsshub://` routes.
public struct LiveFeedMembershipIndex: Equatable, Hashable, Sendable {
    public let canonicalURLKeys: Set<String>
    public let titleDatesByKey: [String: [Date]]

    public static let empty = LiveFeedMembershipIndex(canonicalURLKeys: [], titleDatesByKey: [:])

    public var isEmpty: Bool {
        canonicalURLKeys.isEmpty && titleDatesByKey.isEmpty
    }

    public init(
        canonicalURLKeys: Set<String>,
        titleDatesByKey: [String: [Date]] = [:]
    ) {
        self.canonicalURLKeys = canonicalURLKeys
        self.titleDatesByKey = titleDatesByKey
    }

    public init(
        entries: [LiveFeedEntryDescriptor],
        fallbackDomain: String,
        sourceType: SourceType = .web
    ) {
        let cleanFallbackDomain = AuthorIdentityMatcher.normalizedDomain(from: fallbackDomain)
        var urlKeys: Set<String> = []
        urlKeys.reserveCapacity(entries.count)
        var titleDates: [String: [Date]] = [:]

        for entry in entries {
            let urlKey = CanonicalURLNormalizer.normalizedKey(entry.link)
            if !urlKey.isEmpty {
                urlKeys.insert(urlKey)
            }
            if let publishedAt = entry.publishedAt {
                let entryHostDomain = AuthorIdentityMatcher.normalizedDomain(from: entry.link)
                let resolvedDomain = entryHostDomain.isEmpty ? cleanFallbackDomain : entryHostDomain
                if let titleKey = FeedSubscriptionArticleMatcher.normalizedTitleKey(
                    title: entry.title,
                    domain: resolvedDomain,
                    sourceType: sourceType
                ) {
                    titleDates[titleKey, default: []].append(publishedAt)
                }
            }
        }

        self.canonicalURLKeys = urlKeys
        self.titleDatesByKey = titleDates
    }
}

/// Value-type library article projection evaluated by `FeedSubscriptionArticleMatcher`.
public struct FeedMatchArticleCandidate: Equatable, Hashable, Sendable {
    public let canonicalURL: String
    public let sourceDomain: String
    public let title: String
    public let authors: [String]
    public let authorsDisplay: String
    public let authorID: String?
    public let sourceType: SourceType
    public let publishedAt: Date?
    public let savedAt: Date
    public let isEmailNewsletter: Bool
    public let isLocalFileImport: Bool

    public init(
        canonicalURL: String,
        sourceDomain: String,
        title: String,
        authors: [String],
        authorsDisplay: String = "",
        authorID: String? = nil,
        sourceType: SourceType = .web,
        publishedAt: Date? = nil,
        savedAt: Date = .distantPast,
        isEmailNewsletter: Bool = false,
        isLocalFileImport: Bool = false
    ) {
        self.canonicalURL = canonicalURL
        self.sourceDomain = sourceDomain
        self.title = title
        self.authors = authors
        self.authorsDisplay = authorsDisplay.isEmpty ? authors.joined(separator: ", ") : authorsDisplay
        let cleanAuthorID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorID = (cleanAuthorID?.isEmpty == false) ? cleanAuthorID : nil
        self.sourceType = sourceType
        self.publishedAt = publishedAt
        self.savedAt = savedAt
        self.isEmailNewsletter = isEmailNewsletter
        self.isLocalFileImport = isLocalFileImport
    }
}

/// Single source of truth for matching library articles to a followed subscription or feed target.
///
/// Cleanly separates:
/// 1. Individual writer / author-scoped feeds (`.writer` or `AuthorIdentityMatcher.isAuthorScopedFeedURL`)
///    -> delegates strictly to `AuthorIdentityMatcher.matchesArticle(...)` so different contributors on the
///    same publication never bleed into each other.
/// 2. Email-protocol newsletter subscriptions (`readerpod-mail://`, `mailto:`, `gmail://`)
///    -> matches private email newsletters strictly by sender/newsletter identity (Zone C isolation).
/// 3. Public publication / RSS / RSSHub feeds (`.feed`, web `.newsletter`, or non-author `.customURL`)
///    -> matches via (a) direct live-entry URL / 7-day-window title membership (works on shared hosts &
///    `rsshub://` routes) OR (b) non-shared publication domain match regardless of individual contributor
///    author bylines, while NEVER leaking private email newsletters into public RSS feeds.
public enum FeedSubscriptionArticleMatcher: Sendable {
    /// Maximum publication-date separation allowed for `(domain, title)` matching when canonical URLs differ.
    public static let titleMatchMaxWindowSeconds: TimeInterval = 7 * 24 * 60 * 60

    /// Returns `true` when `feedURL` uses an email-newsletter protocol scheme rather than HTTP(S) or RSSHub.
    public static func isEmailProtocolFeedURL(_ feedURL: String) -> Bool {
        let lower = feedURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("readerpod-mail://")
            || lower.hasPrefix("mailto:")
            || lower.hasPrefix("gmail://")
    }

    /// Returns `true` when an article originates from a private Gmail / forwarded email newsletter.
    public static func isEmailNewsletterItem(
        itemID: String = "",
        articleID: String = "",
        sourceDomain: String,
        canonicalURL: String
    ) -> Bool {
        let articleIDLower = articleID.lowercased()
        let itemIDLower = itemID.lowercased()
        let domainLower = sourceDomain.lowercased()
        let urlLower = canonicalURL.lowercased()
        return articleIDLower.hasPrefix("gmail-")
            || articleIDLower.hasPrefix("fwd-")
            || itemIDLower.hasPrefix("gmail-")
            || itemIDLower.hasPrefix("fwd-")
            || domainLower.contains("mail.google.com")
            || domainLower.contains("accounts.google.com")
            || urlLower.contains("mail.google.com")
            || urlLower.contains("accounts.google.com")
            || urlLower.hasPrefix("readerpod-mail://")
            || urlLower.hasPrefix("gmail://")
            || urlLower.hasPrefix("mailto:")
    }

    /// Shared normalized `(domain, title)` key used for 7-day-window live-entry matching and dedup.
    public static func normalizedTitleKey(
        title raw: String,
        domain: String,
        sourceType: SourceType = .web
    ) -> String? {
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let containsCJK = collapsed.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
        let minLength = containsCJK ? 6 : 10
        guard collapsed.count >= minLength else { return nil }
        if collapsed.hasPrefix("id"), collapsed.dropFirst(2).allSatisfy(\.isNumber) {
            return nil
        }
        if sourceType == .podcast {
            return "podcast::\(collapsed)"
        }
        let normDomain = AuthorIdentityMatcher.normalizedDomain(from: domain)
        guard !normDomain.isEmpty else { return nil }
        return "\(normDomain)::\(collapsed)"
    }

    public static func areDatesWithinTitleWindow(
        lhsPublishedAt: Date?,
        lhsFallbackDate: Date? = nil,
        rhsPublishedAt: Date?,
        rhsFallbackDate: Date? = nil
    ) -> Bool {
        guard let lhs = lhsPublishedAt ?? lhsFallbackDate,
              let rhs = rhsPublishedAt ?? rhsFallbackDate else {
            return false
        }
        return abs(lhs.timeIntervalSince(rhs)) <= titleMatchMaxWindowSeconds
    }

    /// Resolves the canonical normalized site domain for a feed target, falling back to `feedURL`
    /// (including `rsshub://<namespace>/<path>` upstream mapping).
    public static func resolvedTargetDomain(for target: FeedSubscriptionMatchTarget) -> String {
        let cleanSite = AuthorIdentityMatcher.normalizedDomain(from: target.siteDomain)
        if !cleanSite.isEmpty {
            return cleanSite
        }
        return AuthorIdentityMatcher.normalizedDomain(from: target.feedURL)
    }

    /// Returns `true` if `article` belongs to `target` given optional loaded `liveEntries`.
    public static func matches(
        article: FeedMatchArticleCandidate,
        target: FeedSubscriptionMatchTarget,
        liveEntries: LiveFeedMembershipIndex = .empty
    ) -> Bool {
        let isEmailArticle = article.isEmailNewsletter || isEmailNewsletterItem(
            sourceDomain: article.sourceDomain,
            canonicalURL: article.canonicalURL
        )
        let targetDomain = resolvedTargetDomain(for: target)

        // 1. Private email-protocol newsletter subscriptions (`readerpod-mail://`, `mailto:`, `gmail://`):
        //    Enforce strict Zone C isolation unconditionally regardless of `sourceKind`.
        //    Public web articles MUST NEVER match an email-protocol target (even if present in liveEntries).
        if isEmailProtocolFeedURL(target.feedURL) {
            guard isEmailArticle else { return false }
            if matchesLiveEntries(article: article, liveEntries: liveEntries) {
                return true
            }
            return matchesEmailNewsletterSender(article: article, target: target)
        }

        // 2. Individual writer / author-scoped feeds: delegate strictly to AuthorIdentityMatcher.
        if target.sourceKind == .writer || AuthorIdentityMatcher.isAuthorScopedFeedURL(target.feedURL) {
            guard !isEmailArticle else { return false }
            let targetTitle = target.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let isMultiAuthorHost = AuthorIdentityMatcher.isAuthorScopedFeedURL(target.feedURL)
                || AuthorIdentityMatcher.isSharedHostingDomain(targetDomain)
                || !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: targetTitle, domain: targetDomain)
            let targetNames: Set<String> = targetTitle.isEmpty ? [] : [targetTitle]
            let knownDomains: Set<String> = targetDomain.isEmpty ? [] : [targetDomain]
            return AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: targetNames,
                targetDomain: targetDomain,
                isMultiAuthorHost: isMultiAuthorHost,
                itemAuthors: article.authors,
                itemAuthorsDisplay: article.authorsDisplay,
                itemDomain: article.sourceDomain,
                itemCanonicalURL: article.canonicalURL,
                targetAuthorID: target.authorID,
                itemAuthorID: article.authorID,
                knownTargetDomains: knownDomains,
                requireDomainScopeWhenIDMissing: !knownDomains.isEmpty
            )
        }

        // 3. Public publication / RSS / RSSHub / web-newsletter feeds:
        //    c) Strict Zone C isolation: private email newsletters NEVER leak into public RSS feeds.
        guard !isEmailArticle else { return false }

        //    a) Direct live-entry membership (URL key or 7-day-window title key), including shared hosts & rsshub://.
        if matchesLiveEntries(article: article, liveEntries: liveEntries) {
            return true
        }

        // Imported local files (PDF/EPUB via fileImport) do not belong to web feeds by domain fallback.
        guard !article.isLocalFileImport else { return false }

        let cleanItemDomain = AuthorIdentityMatcher.normalizedDomain(from: article.sourceDomain)
        let urlHostDomain = AuthorIdentityMatcher.normalizedDomain(from: article.canonicalURL)
        let effectiveItemDomain = cleanItemDomain.isEmpty ? urlHostDomain : cleanItemDomain

        //    b) Publication domain match for non-shared domains, REGARDLESS of individual contributor author bylines.
        if !targetDomain.isEmpty,
           !AuthorIdentityMatcher.isSharedHostingDomain(targetDomain),
           !AuthorIdentityMatcher.isSharedHostingDomain(effectiveItemDomain),
           effectiveItemDomain == targetDomain {
            return true
        }

        // Shared-hosting web newsletters (e.g. apex substack.com without dedicated subdomain):
        // match strictly by newsletter/sender identity on the same domain, never across all newsletters on the host.
        if target.sourceKind == .newsletter,
           !targetDomain.isEmpty,
           effectiveItemDomain == targetDomain {
            return matchesNewsletterTitleIdentity(article: article, target: target)
        }

        return false
    }

    /// Returns `true` if `article` directly matches a loaded live feed entry by canonical URL key
    /// or `(domain, normalizedTitle)` within the 7-day publication window.
    public static func matchesLiveEntries(
        article: FeedMatchArticleCandidate,
        liveEntries: LiveFeedMembershipIndex
    ) -> Bool {
        guard !liveEntries.isEmpty else { return false }

        let urlKey = CanonicalURLNormalizer.normalizedKey(article.canonicalURL)
        if !urlKey.isEmpty && liveEntries.canonicalURLKeys.contains(urlKey) {
            return true
        }

        guard !article.isLocalFileImport, !liveEntries.titleDatesByKey.isEmpty else {
            return false
        }

        let cleanItemDomain = AuthorIdentityMatcher.normalizedDomain(from: article.sourceDomain)
        let urlHostDomain = AuthorIdentityMatcher.normalizedDomain(from: article.canonicalURL)
        let effectiveItemDomain = cleanItemDomain.isEmpty ? urlHostDomain : cleanItemDomain

        if let titleKey = normalizedTitleKey(
            title: article.title,
            domain: effectiveItemDomain,
            sourceType: article.sourceType
        ),
           let liveDates = liveEntries.titleDatesByKey[titleKey],
           liveDates.contains(where: {
               areDatesWithinTitleWindow(
                   lhsPublishedAt: article.publishedAt,
                   lhsFallbackDate: article.savedAt,
                   rhsPublishedAt: $0
               )
           }) {
            return true
        }

        return false
    }

    // MARK: - Private Newsletter Identity Helpers

    private static func matchesEmailNewsletterSender(
        article: FeedMatchArticleCandidate,
        target: FeedSubscriptionMatchTarget
    ) -> Bool {
        if let targetEmail = extractSenderEmail(from: target.feedURL) {
            // 1. Exact sender email extracted from article canonicalURL (fail closed on explicit mismatch).
            if let articleURLEmail = extractSenderEmail(from: article.canonicalURL) {
                return articleURLEmail == targetEmail
            }
            // 2. Exact boundary-delimited email tokens extracted from author/sender strings
            //    (prevents substring collisions like `news@example.com` vs `technews@example.com`
            //    and fails closed when explicit sender emails differ even if display titles match).
            var explicitCandidateEmails: Set<String> = []
            for candidate in articleCandidateAuthorStrings(article) {
                explicitCandidateEmails.formUnion(extractEmailAddresses(from: candidate))
            }
            if !explicitCandidateEmails.isEmpty {
                return explicitCandidateEmails.contains(targetEmail)
            }
        }

        let cleanTargetID = target.authorID?.lowercased() ?? ""
        let cleanItemID = article.authorID?.lowercased() ?? ""
        if !cleanTargetID.isEmpty && !cleanItemID.isEmpty {
            return cleanTargetID == cleanItemID
        }

        return matchesNewsletterTitleIdentity(article: article, target: target)
    }

    /// Extracts exact lowercase email addresses bounded by non-email delimiters (whitespace, `<`, `>`, `,`, `;`, quotes, parens)
    /// so `news@example.com` never falsely matches `technews@example.com`.
    private static func extractEmailAddresses(from raw: String) -> Set<String> {
        guard raw.contains("@") else { return [] }
        var emails: Set<String> = []
        var token = ""

        func flushToken() {
            defer { token.removeAll(keepingCapacity: true) }
            let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard trimmed.contains("@") else { return }
            let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  !parts[0].isEmpty,
                  parts[1].contains("."),
                  parts[1].count >= 3 else {
                return
            }
            emails.insert(trimmed.lowercased())
        }

        for scalar in raw.unicodeScalars {
            let isEmailChar = CharacterSet.alphanumerics.contains(scalar)
                || scalar == "."
                || scalar == "_"
                || scalar == "%"
                || scalar == "+"
                || scalar == "-"
                || scalar == "@"
            if isEmailChar {
                token.unicodeScalars.append(scalar)
            } else if !token.isEmpty {
                flushToken()
            }
        }
        if !token.isEmpty {
            flushToken()
        }
        return emails
    }

    private static func matchesNewsletterTitleIdentity(
        article: FeedMatchArticleCandidate,
        target: FeedSubscriptionMatchTarget
    ) -> Bool {
        let normTargetTitle = AuthorIdentityMatcher.normalizedAuthorName(target.title)
        guard !normTargetTitle.isEmpty else { return false }
        for candidate in articleCandidateAuthorStrings(article) {
            let normCandidate = AuthorIdentityMatcher.normalizedAuthorName(candidate)
            if !normCandidate.isEmpty && normCandidate == normTargetTitle {
                return true
            }
        }
        return false
    }

    private static func articleCandidateAuthorStrings(_ article: FeedMatchArticleCandidate) -> [String] {
        var candidates = article.authors
        let trimmedDisplay = article.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDisplay.isEmpty {
            candidates.append(trimmedDisplay)
        }
        return candidates
    }

    private static func extractSenderEmail(from feedURL: String) -> String? {
        let trimmed = feedURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let remainder: String
        if trimmed.hasPrefix("mailto:") {
            remainder = String(trimmed.dropFirst("mailto:".count))
        } else if trimmed.hasPrefix("readerpod-mail://") {
            remainder = String(trimmed.dropFirst("readerpod-mail://".count))
        } else if trimmed.hasPrefix("gmail://") {
            remainder = String(trimmed.dropFirst("gmail://".count))
        } else {
            return nil
        }
        let addressPart = remainder
            .split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" })
            .first
            .map(String.init) ?? ""
        guard addressPart.contains("@"), addressPart.count >= 5 else { return nil }
        return addressPart
    }
}
