import Foundation

/// Display mode for the byline/metadata block inside `ArticleReaderHeaderView`.
///
/// Prevents duplicating the publication brand (`[Logo] domain.com` or `[Logo] Publication`)
/// directly beneath `ArticlePublicationMastheadView` when an article has no distinct human author.
public enum ReaderHeaderBylineDisplayMode: Equatable, Sendable {
    /// Renders the tappable author row (portrait/monogram avatar + display name + date/reading time).
    case author(displayName: String)
    /// Suppresses the redundant author/publisher avatar row and renders only the restrained
    /// editorial metadata line (publish date · reading time).
    case compactMetadataOnly
}

/// Pure, signal-driven policy deciding whether a Reader header displays an author byline row
/// or compact editorial metadata only.
public enum ReaderHeaderBylinePolicy: Sendable {
    /// Aggregator wrapper labels that must never appear as an article author.
    private static let aggregatorBoilerplateLabels: Set<String> = [
        "apple news",
        "google news",
        "flipboard",
        "smartnews"
    ]

    /// Generic editorial/organizational lexical terms used strictly as secondary signals
    /// when a non-personal-site candidate matches the site's own domain (zero publication names, D9-compliant).
    private static let editorialOrganizationTokens: Set<String> = [
        "academy",
        "association",
        "beacon",
        "blog",
        "broadcast",
        "bulletin",
        "business",
        "center",
        "centre",
        "chronicle",
        "collective",
        "corp",
        "council",
        "courier",
        "culture",
        "daily",
        "desk",
        "digest",
        "digital",
        "dispatch",
        "editorial",
        "editors",
        "examiner",
        "express",
        "financial",
        "forum",
        "foundation",
        "gazette",
        "global",
        "group",
        "herald",
        "inc",
        "inquirer",
        "insider",
        "institute",
        "international",
        "journal",
        "lab",
        "labs",
        "ledger",
        "llc",
        "ltd",
        "mag",
        "magazine",
        "media",
        "monitor",
        "monthly",
        "national",
        "network",
        "news",
        "newsletter",
        "observer",
        "official",
        "online",
        "podcast",
        "policy",
        "politics",
        "post",
        "press",
        "project",
        "publications",
        "publishing",
        "quarterly",
        "radio",
        "record",
        "register",
        "report",
        "research",
        "review",
        "science",
        "sentinel",
        "society",
        "spectator",
        "staff",
        "standard",
        "studio",
        "team",
        "technology",
        "times",
        "today",
        "tribune",
        "tv",
        "university",
        "weekly",
        "wire",
        "world"
    ]

    /// Resolves whether the Reader header should render a distinct author row or compact metadata only.
    public static func decide(
        rawAuthors: [String],
        resolvedProfileDisplayName: String?,
        isPersonalSiteProfile: Bool,
        publisherDisplayName: String,
        publisherDomain: String,
        showsPublicationMasthead: Bool
    ) -> ReaderHeaderBylineDisplayMode {
        let cleanDomain = normalizedPublisherHost(publisherDomain)
        let cleanPublisherName = publisherDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1 & 2. Clean rawAuthors and drop domain/URL/wrapper noise and publication echoes.
        var distinctAuthors: [String] = []
        var seenNormalized: Set<String> = []
        for raw in rawAuthors {
            guard let cleaned = cleanCandidateAuthor(
                raw,
                cleanPublisherName: cleanPublisherName,
                cleanDomain: cleanDomain,
                isPersonalSiteProfile: isPersonalSiteProfile
            ) else {
                continue
            }
            let key = normalizedComparableLabel(cleaned)
            if seenNormalized.insert(key).inserted {
                distinctAuthors.append(cleaned)
            }
        }

        if !distinctAuthors.isEmpty {
            return .author(displayName: distinctAuthors.joined(separator: ", "))
        }

        // 3. Fall back to resolvedProfileDisplayName only when it is a clean distinct author name.
        if let profileName = resolvedProfileDisplayName,
           let cleanedProfile = cleanCandidateAuthor(
               profileName,
               cleanPublisherName: cleanPublisherName,
               cleanDomain: cleanDomain,
               isPersonalSiteProfile: isPersonalSiteProfile
           ) {
            return .author(displayName: cleanedProfile)
        }

        // 4. No distinct author exists.
        if showsPublicationMasthead {
            return .compactMetadataOnly
        }

        if let fallbackPublisher = cleanFallbackPublisherLabel(
            publisherDisplayName: cleanPublisherName,
            cleanDomain: cleanDomain
        ) {
            return .author(displayName: fallbackPublisher)
        }

        return .compactMetadataOnly
    }

    /// Returns `true` when `candidate` is a raw URL, email, or bare domain/hostname
    /// (e.g. `"eurozine.com"`, `"www.eurozine.com"`, `"https://eurozine.com/about"`),
    /// while returning `false` for human names containing initials (e.g. `"J. K. Rowling"`, `"E.B. White"`).
    public static func isRawDomainOrURL(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()

        if lower.contains("://") || lower.hasPrefix("mailto:") || lower.hasPrefix("www.") {
            return true
        }

        // Raw domains and bare URLs never contain whitespace.
        guard !lower.contains(where: \.isWhitespace) else {
            return false
        }

        guard lower.contains(".") else {
            return false
        }

        if lower.contains("@") {
            let parts = lower.split(separator: "@", maxSplits: 1)
            if parts.count == 2, isHostLike(String(parts[1])) {
                return true
            }
            return false
        }

        var hostPart = lower
        if let cutIdx = hostPart.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            hostPart = String(hostPart[..<cutIdx])
        }
        if let portIdx = hostPart.firstIndex(of: ":") {
            let portText = hostPart[hostPart.index(after: portIdx)...]
            if !portText.isEmpty && portText.allSatisfy(\.isNumber) {
                hostPart = String(hostPart[..<portIdx])
            }
        }
        return isHostLike(hostPart)
    }

    // MARK: - Private Normalization & Classification Helpers

    private static func cleanCandidateAuthor(
        _ raw: String,
        cleanPublisherName: String,
        cleanDomain: String,
        isPersonalSiteProfile: Bool
    ) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !isRawDomainOrURL(trimmed) else { return nil }
        guard !isAggregatorOrInterstitialBoilerplate(trimmed) else { return nil }

        // Personal-site human authors (e.g. "Andy Matuschak" on andymatuschak.org,
        // "Paul Graham" on paulgraham.com) must NEVER be hidden as publication echoes.
        if isPersonalSiteProfile {
            return trimmed
        }

        if isPublicationEcho(
            candidate: trimmed,
            cleanPublisherName: cleanPublisherName,
            cleanDomain: cleanDomain
        ) {
            return nil
        }

        return trimmed
    }

    private static func cleanFallbackPublisherLabel(
        publisherDisplayName: String,
        cleanDomain: String
    ) -> String? {
        if !publisherDisplayName.isEmpty
            && !isAggregatorOrInterstitialBoilerplate(publisherDisplayName)
            && !isAggregatorWrapperDomain(publisherDisplayName) {
            return publisherDisplayName
        }
        if !cleanDomain.isEmpty && !isAggregatorWrapperDomain(cleanDomain) {
            return cleanDomain
        }
        return nil
    }

    private static func isPublicationEcho(
        candidate: String,
        cleanPublisherName: String,
        cleanDomain: String
    ) -> Bool {
        let comparableCandidate = stripLeadingByPrefix(normalizedComparableLabel(candidate))
        guard !comparableCandidate.isEmpty else { return true }

        if !cleanDomain.isEmpty {
            if comparableCandidate == cleanDomain
                || normalizedPublisherHost(comparableCandidate) == cleanDomain {
                return true
            }
        }

        if !cleanPublisherName.isEmpty {
            let comparablePublisher = normalizedComparableLabel(cleanPublisherName)
            if comparableCandidate == comparablePublisher {
                return true
            }
            let strippedCandidate = stripLeadingArticle(comparableCandidate)
            let strippedPublisher = stripLeadingArticle(comparablePublisher)
            if !strippedCandidate.isEmpty && strippedCandidate == strippedPublisher {
                return true
            }
        }

        guard !cleanDomain.isEmpty else { return false }

        let domainCore = primaryDomainLabelCore(cleanDomain)
        let matchesDomain = AuthorIdentityMatcher.authorMatchesSiteDomain(
            authorName: comparableCandidate,
            domain: cleanDomain
        ) || (!domainCore.isEmpty && compactAlphanumerics(comparableCandidate) == domainCore)

        guard matchesDomain else { return false }

        return looksLikePublicationName(
            originalCandidate: candidate,
            comparableCandidate: comparableCandidate,
            domainCore: domainCore
        )
    }

    private static func looksLikePublicationName(
        originalCandidate: String,
        comparableCandidate: String,
        domainCore: String
    ) -> Bool {
        if isRawDomainOrURL(originalCandidate) {
            return true
        }

        let lowerWords = comparableCandidate
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !lowerWords.isEmpty else { return true }

        // "The Guardian", "The New York Times", "The Atlantic", etc.
        if lowerWords.first == "the" {
            return true
        }

        let domainCoreWithoutThe: String = {
            if domainCore.hasPrefix("the") && domainCore.count >= 6 {
                return String(domainCore.dropFirst(3))
            }
            return domainCore
        }()

        // Single-word brand matching the site domain (e.g. "Eurozine", "Wired", "Aeon", "WSJ", "NYT", "FT", "X").
        if lowerWords.count == 1 {
            let word = lowerWords[0]
            if word == domainCore || word == domainCoreWithoutThe {
                return true
            }
            if editorialOrganizationTokens.contains(word) {
                return true
            }
            let rawTrimmed = originalCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if rawTrimmed.count >= 2
                && rawTrimmed == rawTrimmed.uppercased()
                && rawTrimmed.contains(where: \.isLetter) {
                return true
            }
            return false
        }

        // Multi-word publication signals (acronym match, generic editorial/org noun, or brand digits/symbols).
        if lowerWords.count >= 3 && !domainCore.isEmpty {
            let acronym = lowerWords.compactMap(\.first).map(String.init).joined()
            if acronym == domainCore {
                return true
            }
            if let lastWord = lowerWords.last {
                let prefixInitials = lowerWords.dropLast().compactMap(\.first).map(String.init).joined()
                if "\(prefixInitials)\(lastWord)" == domainCore {
                    return true
                }
            }
        }

        if lowerWords.contains(where: { editorialOrganizationTokens.contains($0) }) {
            return true
        }

        if originalCandidate.contains(where: { $0.isNumber || $0 == "+" }) {
            return true
        }

        // Two-word human-looking names (e.g. "Andy Matuschak" on andymatuschak.org,
        // "Paul Graham" on paulgraham.com) are preserved when no publication signals exist.
        return false
    }

    private static func isAggregatorOrInterstitialBoilerplate(_ candidate: String) -> Bool {
        let normalized = normalizedComparableLabel(candidate)
        if aggregatorBoilerplateLabels.contains(normalized) {
            return true
        }
        if isAggregatorWrapperDomain(normalized) {
            return true
        }
        if normalized.hasPrefix("opening story")
            || normalized.hasPrefix("subscriber-only article on ")
            || normalized.hasPrefix("queued for extraction from ")
            || normalized.hasPrefix("unable to resolve the original publisher article")
            || normalized.contains("formerly twitter") {
            return true
        }
        return false
    }

    private static func isAggregatorWrapperDomain(_ raw: String) -> Bool {
        let host = normalizedPublisherHost(raw)
        return host == "apple.news"
            || host.hasSuffix(".apple.news")
            || host == "news.google.com"
    }

    private static func normalizedPublisherHost(_ raw: String) -> String {
        var host = AuthorIdentityMatcher.normalizedDomain(from: raw)
        if host.hasPrefix("m.") {
            let stripped = String(host.dropFirst(2))
            if stripped.contains(".") {
                host = stripped
            }
        }
        return host
    }

    private static func primaryDomainLabelCore(_ cleanDomain: String) -> String {
        let firstLabel = cleanDomain.split(separator: ".").first.map(String.init) ?? ""
        return compactAlphanumerics(firstLabel)
    }

    private static func compactAlphanumerics(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func normalizedComparableLabel(_ text: String) -> String {
        text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func stripLeadingArticle(_ normalized: String) -> String {
        normalized.hasPrefix("the ") ? String(normalized.dropFirst(4)) : normalized
    }

    private static func stripLeadingByPrefix(_ normalized: String) -> String {
        normalized.hasPrefix("by ") ? String(normalized.dropFirst(3)).trimmingCharacters(in: .whitespaces) : normalized
    }

    private static func isHostLike(_ raw: String) -> Bool {
        var host = raw
        if host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty, host.contains(".") else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty,
                  !label.hasPrefix("-"),
                  !label.hasSuffix("-"),
                  label.unicodeScalars.allSatisfy({
                      ($0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-"))
                          || (!$0.isASCII && CharacterSet.letters.contains($0))
                  }) else {
                return false
            }
        }
        guard let tld = labels.last else { return false }
        let tldString = String(tld)
        if tldString.hasPrefix("xn--") && tldString.count >= 6 {
            return true
        }
        return tldString.count >= 2 && tldString.unicodeScalars.allSatisfy {
            CharacterSet.letters.contains($0)
        }
    }
}
