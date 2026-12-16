import CryptoKit
import Foundation

// MARK: - Privacy Settings & Performance Limits

/// Opt-in privacy configuration for on-device Apple Core Spotlight indexing (ADR-0051, Issue #51).
///
/// Both toggles default to `false` (fail-closed) so ReaderPod never indexes user content
/// into Spotlight without explicit opt-in, and never indexes Zone B/C private newsletters
/// or local imported documents unless separately enabled.
public struct SpotlightPrivacySettings: Codable, Equatable, Hashable, Sendable {
    /// Scalar UserDefaults key for opt-in Spotlight indexing (`Bool`, default `false`).
    public static let enabledDefaultsKey = "readerpod.privacy.spotlightIndexingEnabled"
    /// Scalar UserDefaults key for private newsletters & local docs opt-in (`Bool`, default `false`).
    public static let includePrivateContentDefaultsKey = "readerpod.privacy.spotlightIncludePrivateContent"
    /// Scalar UserDefaults key holding ONLY the opaque SHA-256 account domain hash
    /// (`app.readerpod.spotlight.<hex>`) — never raw email or Clerk user ID.
    public static let indexedAccountDomainDefaultsKey = "readerpod.privacy.spotlightIndexedDomainID"

    /// Explicit opt-in switch for Core Spotlight indexing. Defaults to `false`.
    public var isSpotlightIndexingEnabled: Bool

    /// Per-zone privacy switch for Zone B/C private newsletters (Gmail / forwarded mail)
    /// and local imported documents (PDF / EPUB / Markdown / HTML / TXT).
    /// Defaults to `false` even when `isSpotlightIndexingEnabled` is `true`.
    public var includePrivateNewslettersAndDocs: Bool

    public init(
        isSpotlightIndexingEnabled: Bool = false,
        includePrivateNewslettersAndDocs: Bool = false
    ) {
        self.isSpotlightIndexingEnabled = isSpotlightIndexingEnabled
        self.includePrivateNewslettersAndDocs = includePrivateNewslettersAndDocs
    }
}

/// Bounded batching & payload limits aligned with ReaderPod `#30` performance budgets.
/// Prevents large libraries from spiking memory, CPU, or disk I/O and prevents dumping
/// full private article or newsletter bodies into the Core Spotlight index.
public struct SpotlightIndexingLimits: Equatable, Hashable, Sendable {
    public static let `default` = SpotlightIndexingLimits()

    /// Maximum items written per `CSSearchableIndex.indexSearchableItems` batch.
    public let maxBatchSize: Int
    /// Maximum total eligible items indexed in a single full re-index pass.
    public let maxTotalIndexedItems: Int
    /// Maximum character count for indexed titles.
    public let maxTitleLength: Int
    /// Maximum character count for indexed snippets (`contentDescription`).
    /// Hard-capped so full private newsletter/document bodies are never written to Spotlight.
    public let maxSnippetLength: Int
    /// Maximum keyword entries per item.
    public let maxKeywordCount: Int
    /// Maximum character count per keyword entry.
    public let maxKeywordLength: Int
    /// Maximum author names per item.
    public let maxAuthorCount: Int
    /// Maximum character count per author name.
    public let maxAuthorLength: Int

    public init(
        maxBatchSize: Int = 50,
        maxTotalIndexedItems: Int = 2_000,
        maxTitleLength: Int = 200,
        maxSnippetLength: Int = 500,
        maxKeywordCount: Int = 12,
        maxKeywordLength: Int = 48,
        maxAuthorCount: Int = 5,
        maxAuthorLength: Int = 80
    ) {
        self.maxBatchSize = max(1, maxBatchSize)
        self.maxTotalIndexedItems = max(1, maxTotalIndexedItems)
        self.maxTitleLength = max(16, maxTitleLength)
        self.maxSnippetLength = max(32, maxSnippetLength)
        self.maxKeywordCount = max(1, maxKeywordCount)
        self.maxKeywordLength = max(8, maxKeywordLength)
        self.maxAuthorCount = max(1, maxAuthorCount)
        self.maxAuthorLength = max(8, maxAuthorLength)
    }
}

// MARK: - Content Classification & Input Candidate

/// Privacy zone classification for local library items evaluated for Core Spotlight.
public enum SpotlightContentZone: String, Codable, Equatable, Hashable, Sendable {
    /// Standard web, feed, X, WeChat, YouTube, or podcast library item (Zone B metadata + accessible article).
    case standardLibraryArticle = "standard_library_article"
    /// Private email newsletter ingested via Gmail OAuth or private forwarding (`readerpod-mail://`, Zone B/C).
    case privateNewsletter = "private_newsletter"
    /// Private locally imported file (PDF, EPUB, Markdown, HTML, TXT via `readerpod://local*`, Zone B/C).
    case privateLocalDocument = "private_local_document"

    public var requiresPrivateContentOptIn: Bool {
        switch self {
        case .standardLibraryArticle:
            return false
        case .privateNewsletter, .privateLocalDocument:
            return true
        }
    }
}

/// Content type hint mapped to Apple `UniformTypeIdentifiers.UTType` in the iOS service layer.
public enum SpotlightContentKind: String, Codable, Equatable, Hashable, Sendable {
    case article
    case podcast
    case video
    case newsletter
    case document
}

/// Pure, platform-agnostic representation of a local library item evaluated for Spotlight eligibility.
public struct SpotlightArticleCandidate: Equatable, Hashable, Sendable {
    public let id: String
    public let articleID: String
    public let title: String
    public let authors: [String]
    public let sourceDomain: String
    public let canonicalURL: String
    public let sourceType: SourceType
    public let tags: [String]
    public let summary: String
    public let snippet: String
    public let accessState: AccessState
    public let importStatus: ImportStatus
    public let savedVia: SavedVia
    public let publishedAt: Date?
    public let savedAt: Date
    public let updatedAt: Date
    public let isDeleted: Bool
    public let isRevoked: Bool
    public let isPrivateNewsletter: Bool
    public let isPrivateLocalDocument: Bool

    public var canonicalItemID: String {
        let trimmedArticle = articleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedArticle.isEmpty {
            return trimmedArticle
        }
        return id.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(
        id: String,
        articleID: String,
        title: String,
        authors: [String] = [],
        sourceDomain: String = "",
        canonicalURL: String = "",
        sourceType: SourceType = .web,
        tags: [String] = [],
        summary: String = "",
        snippet: String = "",
        accessState: AccessState = .publicFull,
        importStatus: ImportStatus = .ready,
        savedVia: SavedVia = .manual,
        publishedAt: Date? = nil,
        savedAt: Date = Date(),
        updatedAt: Date? = nil,
        isDeleted: Bool = false,
        isRevoked: Bool = false,
        isPrivateNewsletter: Bool = false,
        isPrivateLocalDocument: Bool = false
    ) {
        self.id = id
        self.articleID = articleID
        self.title = title
        self.authors = authors
        self.sourceDomain = sourceDomain
        self.canonicalURL = canonicalURL
        self.sourceType = sourceType
        self.tags = tags
        self.summary = summary
        self.snippet = snippet
        self.accessState = accessState
        self.importStatus = importStatus
        self.savedVia = savedVia
        self.publishedAt = publishedAt
        self.savedAt = savedAt
        self.updatedAt = updatedAt ?? publishedAt ?? savedAt
        self.isDeleted = isDeleted
        self.isRevoked = isRevoked
        self.isPrivateNewsletter = isPrivateNewsletter
        self.isPrivateLocalDocument = isPrivateLocalDocument
    }

    /// Fail-closed adapter from a persisted `LocalLibraryRecord`.
    /// Unrecognized `accessState` / `importStatus` values default to `.fetchFailed` / `.failed`.
    public init(
        record: LocalLibraryRecord,
        summary: String = "",
        isDeleted: Bool = false,
        isRevoked: Bool = false,
        isPrivateNewsletter: Bool = false,
        isPrivateLocalDocument: Bool = false
    ) {
        let parsedAuthors = record.authorsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let resolvedSourceType = SourceType(rawValue: record.sourceType) ?? .web
        let resolvedAccessState = AccessState(rawValue: record.accessState) ?? .fetchFailed
        let resolvedImportStatus = ImportStatus(rawValue: record.importStatus) ?? .failed
        let resolvedSavedVia = SavedVia(rawValue: record.savedVia) ?? .manual
        let fallbackSnippet = summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (record.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? record.cachedContentText : record.note)
            : summary

        self.init(
            id: record.id,
            articleID: record.articleID,
            title: record.title,
            authors: parsedAuthors,
            sourceDomain: record.sourceDomain,
            canonicalURL: record.canonicalURL,
            sourceType: resolvedSourceType,
            tags: record.tags,
            summary: summary,
            snippet: fallbackSnippet,
            accessState: resolvedAccessState,
            importStatus: resolvedImportStatus,
            savedVia: resolvedSavedVia,
            publishedAt: record.publishedAt,
            savedAt: record.savedAt,
            updatedAt: record.savedAt,
            isDeleted: isDeleted,
            isRevoked: isRevoked,
            isPrivateNewsletter: isPrivateNewsletter,
            isPrivateLocalDocument: isPrivateLocalDocument
        )
    }

    /// Adapter from a synced `LibraryItemDTO`.
    public init(
        dto: LibraryItemDTO,
        summary: String = "",
        snippet: String = "",
        isDeleted: Bool = false,
        isRevoked: Bool = false,
        isPrivateNewsletter: Bool = false,
        isPrivateLocalDocument: Bool = false
    ) {
        self.init(
            id: dto.id,
            articleID: dto.articleID,
            title: dto.article.title,
            authors: dto.article.authors,
            sourceDomain: dto.article.sourceDomain,
            canonicalURL: dto.article.canonicalURL,
            sourceType: dto.article.sourceType,
            tags: dto.tags,
            summary: summary,
            snippet: snippet.isEmpty ? dto.note : snippet,
            accessState: dto.article.accessState,
            importStatus: dto.importStatus,
            savedVia: dto.savedVia,
            publishedAt: dto.article.publishedAt,
            savedAt: dto.savedAt,
            updatedAt: dto.savedAt,
            isDeleted: isDeleted,
            isRevoked: isRevoked,
            isPrivateNewsletter: isPrivateNewsletter,
            isPrivateLocalDocument: isPrivateLocalDocument
        )
    }
}

// MARK: - Indexed Document, Eligibility & Authorization Decisions

/// Privacy-minimized, bounded, `Sendable` document payload handed to `CoreSpotlightIndexService`.
/// Contains zero raw PII in identifiers and strictly bounded metadata/snippets.
public struct SpotlightIndexDocument: Equatable, Hashable, Sendable {
    public let uniqueIdentifier: String
    public let domainIdentifier: String
    public let articleID: String
    public let deepLinkURL: URL
    public let zone: SpotlightContentZone
    public let contentKind: SpotlightContentKind
    public let title: String
    public let authors: [String]
    public let sourceDomain: String
    public let keywords: [String]
    public let snippet: String
    public let contentDate: Date
    public let updatedAt: Date
    public let expirationDate: Date?

    public init(
        uniqueIdentifier: String,
        domainIdentifier: String,
        articleID: String,
        deepLinkURL: URL,
        zone: SpotlightContentZone,
        contentKind: SpotlightContentKind,
        title: String,
        authors: [String],
        sourceDomain: String,
        keywords: [String],
        snippet: String,
        contentDate: Date,
        updatedAt: Date,
        expirationDate: Date? = nil
    ) {
        self.uniqueIdentifier = uniqueIdentifier
        self.domainIdentifier = domainIdentifier
        self.articleID = articleID
        self.deepLinkURL = deepLinkURL
        self.zone = zone
        self.contentKind = contentKind
        self.title = title
        self.authors = authors
        self.sourceDomain = sourceDomain
        self.keywords = keywords
        self.snippet = snippet
        self.contentDate = contentDate
        self.updatedAt = updatedAt
        self.expirationDate = expirationDate
    }
}

/// Deterministic reason why a candidate was excluded from Core Spotlight indexing.
public enum SpotlightExclusionReason: String, Codable, Equatable, Hashable, Sendable {
    case spotlightDisabled = "spotlight_disabled"
    case unauthenticated
    case missingAccountIdentity = "missing_account_identity"
    case emptyCanonicalID = "empty_canonical_id"
    case emptyTitle = "empty_title"
    case deletedItem = "deleted_item"
    case revokedAccess = "revoked_access"
    case unreadyImportStatus = "unready_import_status"
    case restrictedAccessState = "restricted_access_state"
    case poisonedLoginPlaceholder = "poisoned_login_placeholder"
    case privateNewsletterOptOut = "private_newsletter_opt_out"
    case privateLocalDocumentOptOut = "private_local_document_opt_out"
}

/// Output of evaluating a single `SpotlightArticleCandidate`.
public enum SpotlightEligibilityDecision: Equatable, Sendable {
    case eligible(SpotlightIndexDocument)
    case excluded(SpotlightExclusionReason)
}

/// Fail-closed reason why a Spotlight deep link or `NSUserActivity` was denied.
public enum SpotlightOpenDenialReason: String, Codable, Equatable, Hashable, Sendable {
    case invalidIdentifier = "invalid_identifier"
    case unauthenticated
    case missingAccountIdentity = "missing_account_identity"
    case accountMismatch = "account_mismatch"
    case articleNotAuthorizedOrMissing = "article_not_authorized_or_missing"
}

/// Output of validating an incoming Spotlight tap or `readerpod://article/<id>` deep link.
public enum SpotlightOpenDecision: Equatable, Sendable {
    case allow(articleID: String, deepLinkURL: URL)
    case deny(SpotlightOpenDenialReason)

    public var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }
}

// MARK: - Lifecycle Events & Revocation / Sync Plans

/// All privacy- and lifecycle-relevant events affecting the on-device Core Spotlight index.
public enum SpotlightLifecycleEvent: Equatable, Sendable {
    /// User turned off Core Spotlight indexing in Settings.
    case optOutToggled
    /// User turned off indexing for private newsletters & local imported documents while keeping Spotlight enabled.
    case privateContentOptOut(privateItemIDs: [String])
    /// User signed out of their ReaderPod account.
    case signOut(previousAccountID: String?)
    /// Permanent account erasure (Spec 006 FR-008 / `401 account_erased`).
    case accountDeletion(previousAccountID: String?)
    /// Active account changed from `previousAccountID` to `newAccountID`.
    case accountSwitch(
        previousAccountID: String?,
        newAccountID: String?,
        isAuthorized: Bool,
        newCandidates: [SpotlightArticleCandidate]
    )
    /// Single library item deleted.
    case articleDeleted(canonicalID: String)
    /// Bulk library items deleted.
    case articlesBulkDeleted(canonicalIDs: [String])
    /// Local caches cleared from Settings or maintenance flow.
    case cacheCleared(
        activeAccountID: String?,
        isAuthorized: Bool,
        rebuildCandidates: [SpotlightArticleCandidate] = []
    )
    /// Access or entitlement revoked for specific items or an entire account domain.
    case entitlementRevoked(
        affectedCanonicalIDs: [String],
        clearEntireAccountDomain: Bool = false,
        accountID: String? = nil
    )
    /// Single article saved or metadata/access updated.
    case articleUpdated(
        candidate: SpotlightArticleCandidate,
        accountID: String?,
        isAuthorized: Bool
    )
    /// Full bounded re-index of the current account's local library.
    case fullLibraryReindex(
        candidates: [SpotlightArticleCandidate],
        accountID: String?,
        isAuthorized: Bool
    )
}

/// Deterministic, side-effect-free execution plan produced by `CoreSpotlightIndexingPolicy`.
/// Deletion instructions ALWAYS execute before `upsertBatches`.
public struct SpotlightSyncPlan: Equatable, Sendable {
    public var shouldDeleteAll: Bool
    public var domainIdentifiersToDelete: [String]
    public var itemIdentifiersToDelete: [String]
    public var upsertBatches: [[SpotlightIndexDocument]]
    public var excludedCount: Int
    public var exclusionCounts: [SpotlightExclusionReason: Int]

    public var isNoOp: Bool {
        !shouldDeleteAll
            && domainIdentifiersToDelete.isEmpty
            && itemIdentifiersToDelete.isEmpty
            && upsertBatches.isEmpty
    }

    public var totalUpsertCount: Int {
        upsertBatches.reduce(0) { $0 + $1.count }
    }

    public init(
        shouldDeleteAll: Bool = false,
        domainIdentifiersToDelete: [String] = [],
        itemIdentifiersToDelete: [String] = [],
        upsertBatches: [[SpotlightIndexDocument]] = [],
        excludedCount: Int = 0,
        exclusionCounts: [SpotlightExclusionReason: Int] = [:]
    ) {
        self.shouldDeleteAll = shouldDeleteAll
        self.domainIdentifiersToDelete = domainIdentifiersToDelete
        self.itemIdentifiersToDelete = itemIdentifiersToDelete
        self.upsertBatches = upsertBatches
        self.excludedCount = excludedCount
        self.exclusionCounts = exclusionCounts
    }
}

// MARK: - Pure Policy Engine

/// Pure, `Sendable`, TSan-verified Core Spotlight indexing, privacy, batching,
/// deep-link authorization, and revocation policy engine (ADR-0051, Issue #51).
public struct CoreSpotlightIndexingPolicy: Equatable, Sendable {
    public static let domainPrefix = "app.readerpod.spotlight."
    public static let itemIdentifierPrefix = "article:"
    public static let deepLinkScheme = "readerpod"
    public static let deepLinkHost = "article"
    public static let accountHashHexLength = 16
    public static let maxCanonicalIDLength = 256

    public var settings: SpotlightPrivacySettings
    public let limits: SpotlightIndexingLimits

    public init(
        settings: SpotlightPrivacySettings = SpotlightPrivacySettings(),
        limits: SpotlightIndexingLimits = .default
    ) {
        self.settings = settings
        self.limits = limits
    }

    // MARK: - Identifiers & Deep-Link URLs

    /// Derives an account-scoped opaque domain identifier (`app.readerpod.spotlight.<sha256_prefix_16>`).
    /// Zero raw email address or Clerk user ID ever appears in Spotlight metadata.
    public static func domainIdentifier(forAccountID accountID: String?) -> String? {
        guard let normalized = accountID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else {
            return nil
        }
        let domainSeparated = "readerpod.spotlight.v1:\(normalized.lowercased())"
        let digest = SHA256.hash(data: Data(domainSeparated.utf8))
        let hexPrefix = digest
            .prefix(accountHashHexLength / 2)
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(domainPrefix)\(hexPrefix)"
    }

    /// Validates and normalizes a canonical article/library identifier.
    /// Rejects empty values, whitespace, control characters, path separators, and path traversal.
    public static func normalizedCanonicalID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= maxCanonicalIDLength,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains(".."),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            return nil
        }
        return trimmed
    }

    /// Builds the deterministic Core Spotlight item identifier (`article:<canonical_id>`).
    public static func itemIdentifier(for canonicalID: String) -> String? {
        guard let normalized = normalizedCanonicalID(canonicalID) else {
            return nil
        }
        return "\(itemIdentifierPrefix)\(normalized)"
    }

    /// Extracts the canonical article ID from a Spotlight item identifier (`article:<canonical_id>`).
    public static func canonicalArticleID(fromSpotlightIdentifier identifier: String) -> String? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(itemIdentifierPrefix) else {
            return nil
        }
        let rawID = String(trimmed.dropFirst(itemIdentifierPrefix.count))
        return normalizedCanonicalID(rawID)
    }

    /// Builds the canonical ReaderPod deep-link URL (`readerpod://article/<id>`),
    /// matching `CFBundleURLSchemes: [readerpod]` in `ios/project.yml`.
    public static func deepLinkURL(forArticleID articleID: String) -> URL? {
        guard let normalized = normalizedCanonicalID(articleID) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = deepLinkScheme
        components.host = deepLinkHost
        components.path = "/\(normalized)"
        return components.url
    }

    /// Parses and validates a `readerpod://article/<id>` URL.
    /// Rejects foreign schemes, non-article hosts, nested paths, and encoded traversal payloads.
    public static func articleID(fromDeepLinkURL url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == deepLinkScheme,
              components.host?.lowercased() == deepLinkHost else {
            return nil
        }
        let encodedPath = components.percentEncodedPath
        guard encodedPath.hasPrefix("/") else {
            return nil
        }
        let encodedSegment = String(encodedPath.dropFirst())
        let lowerEncoded = encodedSegment.lowercased()
        guard !encodedSegment.isEmpty,
              !encodedSegment.contains("/"),
              !encodedSegment.contains(".."),
              !lowerEncoded.contains("%2f"),
              !lowerEncoded.contains("%5c"),
              !lowerEncoded.contains("%2e"),
              let decoded = encodedSegment.removingPercentEncoding else {
            return nil
        }
        return normalizedCanonicalID(decoded)
    }

    // MARK: - Account Authorization Verification

    /// Fail-closed authorization verifier for incoming Spotlight selections (`article:<id>`).
    /// Returns `true` ONLY when:
    /// 1. `isAuthorized` is `true` and `currentAccountID` resolves to a valid opaque account domain.
    /// 2. `identifier` parses to a valid canonical article ID and deep-link URL.
    /// 3. If `indexedDomainIdentifier` is known, it matches `currentAccountID`'s opaque domain.
    /// 4. If `authorizedArticleIDs` is supplied, the target article exists in the active account's library.
    public func canOpenSpotlightItem(
        identifier: String,
        currentAccountID: String?,
        isAuthorized: Bool,
        indexedDomainIdentifier: String? = nil,
        authorizedArticleIDs: Set<String>? = nil
    ) -> Bool {
        evaluateOpenRequest(
            identifier: identifier,
            currentAccountID: currentAccountID,
            isAuthorized: isAuthorized,
            indexedDomainIdentifier: indexedDomainIdentifier,
            authorizedArticleIDs: authorizedArticleIDs
        ).isAllowed
    }

    /// Detailed authorization evaluation for a Spotlight `CSSearchableItemActivityIdentifier`.
    public func evaluateOpenRequest(
        identifier: String,
        currentAccountID: String?,
        isAuthorized: Bool,
        indexedDomainIdentifier: String? = nil,
        authorizedArticleIDs: Set<String>? = nil
    ) -> SpotlightOpenDecision {
        guard let articleID = Self.canonicalArticleID(fromSpotlightIdentifier: identifier),
              let deepLink = Self.deepLinkURL(forArticleID: articleID) else {
            return .deny(.invalidIdentifier)
        }
        return authorizeResolvedArticle(
            articleID: articleID,
            deepLinkURL: deepLink,
            currentAccountID: currentAccountID,
            isAuthorized: isAuthorized,
            indexedDomainIdentifier: indexedDomainIdentifier,
            authorizedArticleIDs: authorizedArticleIDs
        )
    }

    /// Detailed authorization evaluation for a `readerpod://article/<id>` URL deep link.
    public func evaluateDeepLinkURL(
        _ url: URL,
        currentAccountID: String?,
        isAuthorized: Bool,
        indexedDomainIdentifier: String? = nil,
        authorizedArticleIDs: Set<String>? = nil
    ) -> SpotlightOpenDecision {
        guard let articleID = Self.articleID(fromDeepLinkURL: url),
              let canonicalDeepLink = Self.deepLinkURL(forArticleID: articleID) else {
            return .deny(.invalidIdentifier)
        }
        return authorizeResolvedArticle(
            articleID: articleID,
            deepLinkURL: canonicalDeepLink,
            currentAccountID: currentAccountID,
            isAuthorized: isAuthorized,
            indexedDomainIdentifier: indexedDomainIdentifier,
            authorizedArticleIDs: authorizedArticleIDs
        )
    }

    private func authorizeResolvedArticle(
        articleID: String,
        deepLinkURL: URL,
        currentAccountID: String?,
        isAuthorized: Bool,
        indexedDomainIdentifier: String?,
        authorizedArticleIDs: Set<String>?
    ) -> SpotlightOpenDecision {
        guard isAuthorized else {
            return .deny(.unauthenticated)
        }
        guard let activeDomain = Self.domainIdentifier(forAccountID: currentAccountID) else {
            return .deny(.missingAccountIdentity)
        }
        if let indexedDomainIdentifier {
            let trimmedIndexed = indexedDomainIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedIndexed.isEmpty && trimmedIndexed != activeDomain {
                return .deny(.accountMismatch)
            }
        }
        if let authorizedArticleIDs, !authorizedArticleIDs.contains(articleID) {
            return .deny(.articleNotAuthorizedOrMissing)
        }
        return .allow(articleID: articleID, deepLinkURL: deepLinkURL)
    }

    // MARK: - Signal-Driven Zone Classification (AGENTS.md D9 Compliant)

    /// Classifies a library candidate into its privacy zone using structural & protocol signals
    /// (zero hardcoded publisher domain lists).
    public static func classifyZone(for candidate: SpotlightArticleCandidate) -> SpotlightContentZone {
        if isPrivateNewsletterCandidate(candidate) {
            return .privateNewsletter
        }
        if isPrivateLocalDocumentCandidate(candidate) {
            return .privateLocalDocument
        }
        return .standardLibraryArticle
    }

    public static func isPrivateNewsletterCandidate(_ candidate: SpotlightArticleCandidate) -> Bool {
        if candidate.isPrivateNewsletter || candidate.sourceType == .newsletter
            || candidate.savedVia == .gmailOAuth || candidate.savedVia == .newsletterForwarding {
            return true
        }
        let articleIDLower = candidate.articleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let itemIDLower = candidate.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let urlLower = candidate.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let domainLower = candidate.sourceDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if articleIDLower.hasPrefix("gmail-")
            || articleIDLower.hasPrefix("fwd-")
            || itemIDLower.hasPrefix("gmail-")
            || itemIDLower.hasPrefix("fwd-")
            || urlLower.hasPrefix("readerpod-mail://")
            || urlLower.contains("mail.google.com")
            || urlLower.contains("accounts.google.com")
            || domainLower.contains("mail.google.com")
            || domainLower.contains("accounts.google.com") {
            return true
        }
        return candidate.tags.contains { rawTag in
            let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return tag == "gmail" || tag == "forwarded-newsletter" || tag == "private-newsletter"
        }
    }

    public static func isPrivateLocalDocumentCandidate(_ candidate: SpotlightArticleCandidate) -> Bool {
        if candidate.isPrivateLocalDocument || candidate.sourceType == .pdf
            || candidate.sourceType == .epub || candidate.savedVia == .fileImport {
            return true
        }
        let urlLower = candidate.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let domainLower = candidate.sourceDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if urlLower.hasPrefix("readerpod://local-pdf/")
            || urlLower.hasPrefix("readerpod://local/")
            || urlLower.hasPrefix("https://local.getreaderpod.app/")
            || urlLower.hasPrefix("file://")
            || domainLower == "local"
            || domainLower == "local-pdf"
            || domainLower == "local-file"
            || domainLower == "local.getreaderpod.app"
            || domainLower.hasPrefix("local.")
            || domainLower.hasSuffix(".local") {
            return true
        }
        return candidate.tags.contains { rawTag in
            let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return tag == "p1-import" || tag == "local-import" || tag == "local-file"
        }
    }

    public static func isPoisonedLoginPlaceholder(_ candidate: SpotlightArticleCandidate) -> Bool {
        let domainLower = candidate.sourceDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if domainLower == "accounts.google.com" || domainLower.hasSuffix(".accounts.google.com") {
            return true
        }
        let titleTrimmed = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasGmailSignInPrompt = candidate.summary.localizedCaseInsensitiveContains("Sign in to continue to Gmail")
            || candidate.snippet.localizedCaseInsensitiveContains("Sign in to continue to Gmail")
        if titleTrimmed.caseInsensitiveCompare("Gmail") == .orderedSame && hasGmailSignInPrompt {
            return true
        }
        return isPrivateNewsletterCandidate(candidate) && hasGmailSignInPrompt
    }

    // MARK: - Candidate Eligibility Evaluation

    /// Evaluates whether a single library candidate may be indexed into Core Spotlight,
    /// returning either a privacy-minimized, bounded `SpotlightIndexDocument` or an explicit exclusion reason.
    public func evaluate(
        _ candidate: SpotlightArticleCandidate,
        accountID: String?,
        isAuthorized: Bool
    ) -> SpotlightEligibilityDecision {
        guard settings.isSpotlightIndexingEnabled else {
            return .excluded(.spotlightDisabled)
        }
        guard isAuthorized else {
            return .excluded(.unauthenticated)
        }
        guard let domainID = Self.domainIdentifier(forAccountID: accountID) else {
            return .excluded(.missingAccountIdentity)
        }
        guard let canonicalID = Self.normalizedCanonicalID(candidate.canonicalItemID),
              let uniqueID = Self.itemIdentifier(for: canonicalID),
              let deepLink = Self.deepLinkURL(forArticleID: canonicalID) else {
            return .excluded(.emptyCanonicalID)
        }
        guard !candidate.isDeleted else {
            return .excluded(.deletedItem)
        }
        guard !candidate.isRevoked else {
            return .excluded(.revokedAccess)
        }
        guard candidate.importStatus == .ready else {
            return .excluded(.unreadyImportStatus)
        }
        guard candidate.accessState == .publicFull || candidate.accessState == .authorizedFull else {
            return .excluded(.restrictedAccessState)
        }
        guard !Self.isPoisonedLoginPlaceholder(candidate) else {
            return .excluded(.poisonedLoginPlaceholder)
        }

        let zone = Self.classifyZone(for: candidate)
        if zone == .privateNewsletter && !settings.includePrivateNewslettersAndDocs {
            return .excluded(.privateNewsletterOptOut)
        }
        if zone == .privateLocalDocument && !settings.includePrivateNewslettersAndDocs {
            return .excluded(.privateLocalDocumentOptOut)
        }

        let sanitizedTitle = Self.sanitizeBoundedText(candidate.title, maxLength: limits.maxTitleLength)
        guard !sanitizedTitle.isEmpty else {
            return .excluded(.emptyTitle)
        }

        let sanitizedDomain = Self.sanitizeSourceDomain(candidate.sourceDomain)
        let sanitizedAuthors = Self.sanitizeAuthors(
            candidate.authors,
            maxCount: limits.maxAuthorCount,
            maxLength: limits.maxAuthorLength
        )
        let contentKind = Self.resolveContentKind(for: candidate, zone: zone)
        let keywords = Self.buildKeywords(
            tags: candidate.tags,
            sourceDomain: sanitizedDomain,
            contentKind: contentKind,
            maxCount: limits.maxKeywordCount,
            maxLength: limits.maxKeywordLength
        )

        let rawSnippetSource = candidate.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? candidate.snippet
            : candidate.summary
        let sanitizedSnippet = Self.sanitizeBoundedText(rawSnippetSource, maxLength: limits.maxSnippetLength)

        let document = SpotlightIndexDocument(
            uniqueIdentifier: uniqueID,
            domainIdentifier: domainID,
            articleID: canonicalID,
            deepLinkURL: deepLink,
            zone: zone,
            contentKind: contentKind,
            title: sanitizedTitle,
            authors: sanitizedAuthors,
            sourceDomain: sanitizedDomain,
            keywords: keywords,
            snippet: sanitizedSnippet,
            contentDate: candidate.publishedAt ?? candidate.savedAt,
            updatedAt: candidate.updatedAt,
            expirationDate: nil
        )
        return .eligible(document)
    }

    // MARK: - Bounded Batch Chunking

    /// Deduplicates documents by `uniqueIdentifier` (last write wins while keeping deterministic order)
    /// and splits them into bounded batches of at most `limits.maxBatchSize` (default `50`).
    public func chunkIntoBatches(
        _ documents: [SpotlightIndexDocument],
        batchSize: Int? = nil
    ) -> [[SpotlightIndexDocument]] {
        guard !documents.isEmpty else { return [] }
        let resolvedBatchSize = max(1, batchSize ?? limits.maxBatchSize)

        var lastIndexByID: [String: Int] = [:]
        lastIndexByID.reserveCapacity(documents.count)
        for (index, doc) in documents.enumerated() {
            lastIndexByID[doc.uniqueIdentifier] = index
        }

        var deduplicated: [SpotlightIndexDocument] = []
        deduplicated.reserveCapacity(lastIndexByID.count)
        for (index, doc) in documents.enumerated() where lastIndexByID[doc.uniqueIdentifier] == index {
            deduplicated.append(doc)
        }

        var batches: [[SpotlightIndexDocument]] = []
        batches.reserveCapacity((deduplicated.count + resolvedBatchSize - 1) / resolvedBatchSize)
        var start = 0
        while start < deduplicated.count {
            let end = min(start + resolvedBatchSize, deduplicated.count)
            batches.append(Array(deduplicated[start..<end]))
            start = end
        }
        return batches
    }

    /// Splits a list of item identifiers into bounded deletion chunks of at most `limits.maxBatchSize`.
    public func chunkIdentifiers(
        _ identifiers: [String],
        batchSize: Int? = nil
    ) -> [[String]] {
        let deduplicated = Self.deduplicateStringsPreservingOrder(identifiers)
        guard !deduplicated.isEmpty else { return [] }
        let resolvedBatchSize = max(1, batchSize ?? limits.maxBatchSize)
        var chunks: [[String]] = []
        chunks.reserveCapacity((deduplicated.count + resolvedBatchSize - 1) / resolvedBatchSize)
        var start = 0
        while start < deduplicated.count {
            let end = min(start + resolvedBatchSize, deduplicated.count)
            chunks.append(Array(deduplicated[start..<end]))
            start = end
        }
        return chunks
    }

    // MARK: - Explicit Revocation / Lifecycle Sync Planner

    /// Generates a deterministic, privacy-preserving sync/deletion plan for any lifecycle transition.
    public func plan(for event: SpotlightLifecycleEvent) -> SpotlightSyncPlan {
        switch event {
        case .optOutToggled:
            return SpotlightSyncPlan(shouldDeleteAll: true)

        case .privateContentOptOut(let privateItemIDs):
            let identifiers = Self.deduplicateStringsPreservingOrder(
                privateItemIDs.compactMap { Self.itemIdentifier(for: $0) }
            )
            return SpotlightSyncPlan(itemIdentifiersToDelete: identifiers)

        case .signOut(let previousAccountID), .accountDeletion(let previousAccountID):
            let domains = Self.domainIdentifier(forAccountID: previousAccountID).map { [$0] } ?? []
            return SpotlightSyncPlan(
                shouldDeleteAll: true,
                domainIdentifiersToDelete: domains
            )

        case .accountSwitch(let previousAccountID, let newAccountID, let isAuthorized, let newCandidates):
            let previousDomain = Self.domainIdentifier(forAccountID: previousAccountID)
            let newDomain = Self.domainIdentifier(forAccountID: newAccountID)
            let accountChanged = previousDomain != newDomain
            let domainsToDelete = (accountChanged ? previousDomain.map { [$0] } : nil) ?? []

            guard settings.isSpotlightIndexingEnabled,
                  isAuthorized,
                  newDomain != nil else {
                return SpotlightSyncPlan(
                    shouldDeleteAll: true,
                    domainIdentifiersToDelete: domainsToDelete
                )
            }

            let evaluated = evaluateBatch(newCandidates, accountID: newAccountID, isAuthorized: isAuthorized)
            return SpotlightSyncPlan(
                shouldDeleteAll: true,
                domainIdentifiersToDelete: domainsToDelete,
                upsertBatches: evaluated.batches,
                excludedCount: evaluated.excludedCount,
                exclusionCounts: evaluated.exclusionCounts
            )

        case .articleDeleted(let canonicalID):
            let identifiers = Self.itemIdentifier(for: canonicalID).map { [$0] } ?? []
            return SpotlightSyncPlan(itemIdentifiersToDelete: identifiers)

        case .articlesBulkDeleted(let canonicalIDs):
            let identifiers = Self.deduplicateStringsPreservingOrder(
                canonicalIDs.compactMap { Self.itemIdentifier(for: $0) }
            )
            return SpotlightSyncPlan(itemIdentifiersToDelete: identifiers)

        case .cacheCleared(let activeAccountID, let isAuthorized, let rebuildCandidates):
            guard settings.isSpotlightIndexingEnabled,
                  isAuthorized,
                  !rebuildCandidates.isEmpty,
                  Self.domainIdentifier(forAccountID: activeAccountID) != nil else {
                return SpotlightSyncPlan(shouldDeleteAll: true)
            }
            let evaluated = evaluateBatch(rebuildCandidates, accountID: activeAccountID, isAuthorized: isAuthorized)
            return SpotlightSyncPlan(
                shouldDeleteAll: true,
                upsertBatches: evaluated.batches,
                excludedCount: evaluated.excludedCount,
                exclusionCounts: evaluated.exclusionCounts
            )

        case .entitlementRevoked(let affectedCanonicalIDs, let clearEntireAccountDomain, let accountID):
            let identifiers = Self.deduplicateStringsPreservingOrder(
                affectedCanonicalIDs.compactMap { Self.itemIdentifier(for: $0) }
            )
            if clearEntireAccountDomain {
                if let domainID = Self.domainIdentifier(forAccountID: accountID) {
                    return SpotlightSyncPlan(
                        domainIdentifiersToDelete: [domainID],
                        itemIdentifiersToDelete: identifiers
                    )
                }
                return SpotlightSyncPlan(
                    shouldDeleteAll: true,
                    itemIdentifiersToDelete: identifiers
                )
            }
            return SpotlightSyncPlan(itemIdentifiersToDelete: identifiers)

        case .articleUpdated(let candidate, let accountID, let isAuthorized):
            switch evaluate(candidate, accountID: accountID, isAuthorized: isAuthorized) {
            case .eligible(let document):
                return SpotlightSyncPlan(upsertBatches: [[document]])
            case .excluded(let reason):
                let deleteIDs = Self.itemIdentifier(for: candidate.canonicalItemID).map { [$0] } ?? []
                return SpotlightSyncPlan(
                    itemIdentifiersToDelete: deleteIDs,
                    excludedCount: 1,
                    exclusionCounts: [reason: 1]
                )
            }

        case .fullLibraryReindex(let candidates, let accountID, let isAuthorized):
            guard settings.isSpotlightIndexingEnabled,
                  isAuthorized,
                  Self.domainIdentifier(forAccountID: accountID) != nil else {
                return SpotlightSyncPlan(shouldDeleteAll: true)
            }
            let evaluated = evaluateBatch(candidates, accountID: accountID, isAuthorized: isAuthorized)
            return SpotlightSyncPlan(
                shouldDeleteAll: true,
                upsertBatches: evaluated.batches,
                excludedCount: evaluated.excludedCount,
                exclusionCounts: evaluated.exclusionCounts
            )
        }
    }

    // MARK: - Internal Helpers

    private struct BatchEvaluationResult {
        let batches: [[SpotlightIndexDocument]]
        let excludedCount: Int
        let exclusionCounts: [SpotlightExclusionReason: Int]
    }

    private func evaluateBatch(
        _ candidates: [SpotlightArticleCandidate],
        accountID: String?,
        isAuthorized: Bool
    ) -> BatchEvaluationResult {
        var indexByUniqueID: [String: Int] = [:]
        var eligibleDocuments: [SpotlightIndexDocument] = []
        eligibleDocuments.reserveCapacity(min(candidates.count, limits.maxTotalIndexedItems))
        var excludedCount = 0
        var exclusionCounts: [SpotlightExclusionReason: Int] = [:]

        for candidate in candidates {
            switch evaluate(candidate, accountID: accountID, isAuthorized: isAuthorized) {
            case .eligible(let document):
                if let existingIndex = indexByUniqueID[document.uniqueIdentifier] {
                    eligibleDocuments[existingIndex] = document
                } else if eligibleDocuments.count < limits.maxTotalIndexedItems {
                    indexByUniqueID[document.uniqueIdentifier] = eligibleDocuments.count
                    eligibleDocuments.append(document)
                }
            case .excluded(let reason):
                excludedCount += 1
                exclusionCounts[reason, default: 0] += 1
            }
        }

        let batches = chunkIntoBatches(eligibleDocuments)
        return BatchEvaluationResult(
            batches: batches,
            excludedCount: excludedCount,
            exclusionCounts: exclusionCounts
        )
    }

    private static func resolveContentKind(
        for candidate: SpotlightArticleCandidate,
        zone: SpotlightContentZone
    ) -> SpotlightContentKind {
        switch zone {
        case .privateNewsletter:
            return .newsletter
        case .privateLocalDocument:
            return .document
        case .standardLibraryArticle:
            switch candidate.sourceType {
            case .podcast:
                return .podcast
            case .youtube:
                return .video
            case .newsletter:
                return .newsletter
            case .pdf, .epub:
                return .document
            case .web, .xPost, .xArticle, .wechat:
                return .article
            }
        }
    }

    /// Collapses whitespace/newlines, strips control characters, and caps length safely by Swift `Character`.
    public static func sanitizeBoundedText(_ raw: String, maxLength: Int) -> String {
        guard maxLength > 0 else { return "" }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) {
                scalars.append(" ")
            } else {
                scalars.append(scalar)
            }
        }
        let collapsed = String(scalars)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard collapsed.count > maxLength else {
            return collapsed
        }
        let keepCount = max(1, maxLength - 1)
        let prefix = String(collapsed.prefix(keepCount))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? String(collapsed.prefix(maxLength)) : "\(prefix)…"
    }

    /// Strips any raw email local-part (`user@domain` -> `domain`) or `mailto:` prefix so PII never leaks.
    public static func sanitizeSourceDomain(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("mailto:") {
            cleaned = String(cleaned.dropFirst("mailto:".count))
        }
        if let atIndex = cleaned.lastIndex(of: "@") {
            cleaned = String(cleaned[cleaned.index(after: atIndex)...])
        }
        if cleaned.hasPrefix("www.") {
            cleaned = String(cleaned.dropFirst(4))
        }
        return sanitizeBoundedText(cleaned, maxLength: 80)
    }

    private static func sanitizeAuthors(
        _ rawAuthors: [String],
        maxCount: Int,
        maxLength: Int
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(min(rawAuthors.count, maxCount))
        for raw in rawAuthors {
            let cleaned = sanitizeBoundedText(raw, maxLength: maxLength)
            guard !cleaned.isEmpty, !cleaned.contains("@") else { continue }
            let key = cleaned.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(cleaned)
            if result.count >= maxCount {
                break
            }
        }
        return result
    }

    private static func buildKeywords(
        tags: [String],
        sourceDomain: String,
        contentKind: SpotlightContentKind,
        maxCount: Int,
        maxLength: Int
    ) -> [String] {
        var candidates: [String] = []
        candidates.reserveCapacity(tags.count + 2)
        candidates.append(contentsOf: tags)
        let isSyntheticLocalDomain = sourceDomain.isEmpty
            || sourceDomain == "local"
            || sourceDomain == "local-pdf"
            || sourceDomain == "local-file"
            || sourceDomain == "local.getreaderpod.app"
            || sourceDomain.hasPrefix("local.")
            || sourceDomain.hasSuffix(".local")
        if !isSyntheticLocalDomain {
            candidates.append(sourceDomain)
        }
        candidates.append(contentKind.rawValue)

        var seen = Set<String>()
        var result: [String] = []
        for raw in candidates {
            let cleaned = sanitizeBoundedText(raw, maxLength: maxLength).lowercased()
            guard !cleaned.isEmpty, !cleaned.contains("@") else { continue }
            guard seen.insert(cleaned).inserted else { continue }
            result.append(cleaned)
            if result.count >= maxCount {
                break
            }
        }
        return result
    }

    private static func deduplicateStringsPreservingOrder(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(values.count)
        for value in values where seen.insert(value).inserted {
            result.append(value)
        }
        return result
    }
}
