import Foundation
import os
import ReaderPodCore
import SwiftUI

private enum HackerNewsHTTP {
    static let logger = Logger(subsystem: "app.readerpod.ios", category: "HackerNews")

    static let client: ResilientHTTPClient = ResilientHTTPClient(
        configuration: ResilientHTTPClientConfiguration(
            defaultTimeout: 30,
            maxRetries: 1,
            baseBackoffSeconds: 0.4,
            maxBackoffSeconds: 3.0
        ),
        transport: ReaderPodURLSessions.api,
        streamingSession: ReaderPodURLSessions.api
    )

    static func versionedAPIBaseURL() -> URL {
        let base = LiveServicesManager.apiBaseURL
        let trimmedPath = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmedPath == "v1" || trimmedPath.hasSuffix("/v1") {
            return base
        }
        return base.appendingPathComponent("v1")
    }

    static func makeDefaultAPIClient() -> ReaderPodAPIClient {
        ReaderPodAPIClient(
            baseURL: versionedAPIBaseURL(),
            tokenProvider: ClerkAuthTokenProvider(),
            transport: client,
            requireAuthToken: true
        )
    }
}

/// Bounded in-memory cache across reader pushes so revisiting an article does not re-query HN.
@MainActor
private final class HackerNewsMemoryCache {
    static let shared = HackerNewsMemoryCache()

    private struct LookupEntry {
        let fetchedAt: Date
        let response: HNDiscussionLookupResponse
    }

    private var lookupsByURLKey: [String: LookupEntry] = [:]
    private var digestsByKey: [String: HNDiscussionDigestDTO] = [:]
    private var translationsByKey: [String: [Int: String]] = [:]

    private let maxEntries = 60
    private let lookupTTLSeconds: TimeInterval = 1_800

    func cachedLookup(for urlKey: String) -> HNDiscussionLookupResponse? {
        guard let entry = lookupsByURLKey[urlKey] else { return nil }
        if Date().timeIntervalSince(entry.fetchedAt) > lookupTTLSeconds {
            lookupsByURLKey.removeValue(forKey: urlKey)
            return nil
        }
        return entry.response
    }

    func storeLookup(_ response: HNDiscussionLookupResponse, for urlKey: String) {
        if lookupsByURLKey.count >= maxEntries, let oldestKey = lookupsByURLKey.keys.first {
            lookupsByURLKey.removeValue(forKey: oldestKey)
        }
        lookupsByURLKey[urlKey] = LookupEntry(fetchedAt: Date(), response: response)
    }

    func cachedDigest(hnID: Int, targetLang: String) -> HNDiscussionDigestDTO? {
        digestsByKey["\(hnID)|\(targetLang)"]
    }

    func storeDigest(_ digest: HNDiscussionDigestDTO) {
        let key = "\(digest.hnID)|\(digest.targetLang)"
        if digestsByKey.count >= maxEntries, let oldestKey = digestsByKey.keys.first {
            digestsByKey.removeValue(forKey: oldestKey)
        }
        digestsByKey[key] = digest
    }

    func cachedTranslations(hnID: Int, targetLang: String) -> [Int: String] {
        translationsByKey["\(hnID)|\(targetLang)"] ?? [:]
    }

    func mergeTranslations(_ newEntries: [Int: String], hnID: Int, targetLang: String) {
        let key = "\(hnID)|\(targetLang)"
        var current = translationsByKey[key] ?? [:]
        for (commentID, text) in newEntries {
            current[commentID] = text
        }
        translationsByKey[key] = current
    }

    func clearAll() {
        lookupsByURLKey.removeAll()
        digestsByKey.removeAll()
        translationsByKey.removeAll()
    }
}

/// Manages dual-core Article / Hacker News discussion state for a single `ArticleReaderView`.
///
/// Zero-background-AI discipline:
/// - Opening an article ONLY calls `GET /v1/hn/lookup` (pure Algolia/R2 read, zero LLM calls).
/// - Digest generation (`POST /v1/hn/digest`) runs strictly when the user switches into HN Digest.
/// - Comment translation (`POST /v1/hn/translate-comments`) runs strictly when the user taps Bilingual.
@MainActor
@Observable
public final class HackerNewsDiscussionStore {
    public enum ReaderCoreMode: String, Hashable, Sendable {
        case article
        case hn
    }

    public enum DiscussionTab: String, Hashable, Sendable {
        case digest
        case comments
    }

    public enum CommentLanguageMode: String, Hashable, Sendable {
        case original
        case bilingual
    }

    public var readerMode: ReaderCoreMode = .article
    public var activeTab: DiscussionTab = .digest
    public var commentLanguageMode: CommentLanguageMode = .original

    public var story: HNStoryDTO? = nil
    public var comments: [HNCommentDTO] = []
    public var isLookingUp: Bool = false

    public var digest: HNDiscussionDigestDTO? = nil
    public var isLoadingDigest: Bool = false
    public var digestErrorMessage: String? = nil
    public var digestErrorCategory: AppNetworkErrorCategory? = nil

    public var translationsByCommentID: [Int: String] = [:]
    public var activeTranslationTargetLang: String? = nil
    public var isTranslatingComments: Bool = false
    public var translationErrorMessage: String? = nil
    public var translationErrorCategory: AppNetworkErrorCategory? = nil

    public var collapsedCommentIDs: Set<Int> = []
    public var highlightedCommentID: Int? = nil
    public var pendingScrollCommentID: Int? = nil

    private var lastLookedUpURLKey: String? = nil
    private var highlightClearTask: Task<Void, Never>? = nil
    private let apiClientFactory: @Sendable () -> ReaderPodAPIClient

    public init(apiClientFactory: (@Sendable () -> ReaderPodAPIClient)? = nil) {
        self.apiClientFactory = apiClientFactory ?? { HackerNewsHTTP.makeDefaultAPIClient() }
    }

    /// Synchronously hydrates `story`, `comments`, and `hasDiscussion` from `HackerNewsMemoryCache`
    /// on Frame 0 so revisiting or switching to an already-looked-up article never flashes the HN badge.
    public convenience init(
        canonicalURL: String,
        apiClientFactory: (@Sendable () -> ReaderPodAPIClient)? = nil
    ) {
        self.init(apiClientFactory: apiClientFactory)
        hydrateFromMemoryCache(url: canonicalURL)
    }

    /// Synchronously populates `story` and `comments` from `HackerNewsMemoryCache` if a fresh
    /// lookup entry exists for `url`. Returns `true` when a non-expired cache entry was applied.
    @discardableResult
    public func hydrateFromMemoryCache(url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HackerNewsURLDetector.isLookupEligibleURL(trimmed) else { return false }
        let cacheKey = trimmed.lowercased()
        guard let cached = HackerNewsMemoryCache.shared.cachedLookup(for: cacheKey) else {
            return false
        }
        lastLookedUpURLKey = cacheKey
        applyLookupResponse(cached)
        return true
    }

    static func clearMemoryCacheForTesting() {
        HackerNewsMemoryCache.shared.clearAll()
    }

    public var hasDiscussion: Bool {
        story != nil
    }

    public var displayedCommentCount: Int {
        guard let story else { return comments.count }
        return max(story.numComments, comments.count)
    }

    public func resetForNewArticle() {
        highlightClearTask?.cancel()
        highlightClearTask = nil
        readerMode = .article
        activeTab = .digest
        commentLanguageMode = .original
        story = nil
        comments = []
        isLookingUp = false
        digest = nil
        isLoadingDigest = false
        digestErrorMessage = nil
        digestErrorCategory = nil
        translationsByCommentID = [:]
        activeTranslationTargetLang = nil
        isTranslatingComments = false
        translationErrorMessage = nil
        translationErrorCategory = nil
        collapsedCommentIDs = []
        highlightedCommentID = nil
        pendingScrollCommentID = nil
        lastLookedUpURLKey = nil
    }

    /// Background non-blocking lookup on article open. Silent no-op when offline, private, or not on HN.
    public func lookupIfEligible(
        url: String,
        isOffline: Bool,
        isPrivateLocalDocument: Bool
    ) async {
        guard !isOffline, !isPrivateLocalDocument else { return }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HackerNewsURLDetector.isLookupEligibleURL(trimmed) else { return }
        let cacheKey = trimmed.lowercased()
        guard lastLookedUpURLKey != cacheKey else { return }
        lastLookedUpURLKey = cacheKey

        if let cached = HackerNewsMemoryCache.shared.cachedLookup(for: cacheKey) {
            applyLookupResponse(cached)
            return
        }

        isLookingUp = true
        defer { isLookingUp = false }

        let directID = HackerNewsURLDetector.extractItemID(from: trimmed)
        let client = apiClientFactory()

        do {
            let response = try await client.lookupHNDiscussion(
                url: directID == nil ? trimmed : nil,
                hnID: directID
            )
            guard !Task.isCancelled else { return }
            HackerNewsMemoryCache.shared.storeLookup(response, for: cacheKey)
            applyLookupResponse(response)
        } catch {
            if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled {
                lastLookedUpURLKey = nil
                return
            }
            // Silent no-op on lookup failure so non-HN articles never show noise.
            HackerNewsHTTP.logger.debug("HN lookup skipped/unavailable: \(String(describing: error), privacy: .public)")
        }
    }

    private func applyLookupResponse(_ response: HNDiscussionLookupResponse) {
        guard response.found, let foundStory = response.story else {
            story = nil
            comments = []
            return
        }
        story = foundStory
        comments = response.comments
    }

    /// Generates or loads the AI debate digest when the user opens the HN Digest tab.
    public func loadDigestIfNeeded(
        targetLang: String,
        force: Bool = false,
        isOffline: Bool
    ) async {
        guard let story else { return }
        if !force,
           let current = digest,
           current.hnID == story.id,
           current.targetLang == targetLang {
            return
        }
        if !force,
           let cached = HackerNewsMemoryCache.shared.cachedDigest(hnID: story.id, targetLang: targetLang) {
            digest = cached
            digestErrorMessage = nil
            digestErrorCategory = nil
            return
        }
        guard !isOffline else {
            digestErrorCategory = .offline
            digestErrorMessage = String(localized: "Connect to the internet to load the Hacker News digest.")
            return
        }
        guard !isLoadingDigest else { return }

        isLoadingDigest = true
        digestErrorMessage = nil
        digestErrorCategory = nil
        defer { isLoadingDigest = false }

        let client = apiClientFactory()
        do {
            let fetched = try await client.fetchHNDiscussionDigest(
                hnID: story.id,
                targetLang: targetLang,
                forceRefresh: force
            )
            guard !Task.isCancelled else { return }
            digest = fetched
            HackerNewsMemoryCache.shared.storeDigest(fetched)
        } catch {
            if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled {
                return
            }
            let category = AppNetworkErrorCategory.classify(error, isDeviceOffline: isOffline)
            guard category.shouldPresentToUser else { return }
            HackerNewsHTTP.logger.warning("HN digest failed: \(String(describing: error), privacy: .public)")
            digestErrorCategory = category
            digestErrorMessage = userFacingErrorMessage(
                for: error,
                category: category,
                fallback: String(localized: "Could not generate discussion digest right now.")
            )
        }
    }

    /// Toggles between Original and Bilingual comment display, batch-translating missing comments (<= 25 per call).
    public func setCommentLanguageMode(
        _ mode: CommentLanguageMode,
        targetLang: String,
        isOffline: Bool
    ) async {
        commentLanguageMode = mode
        translationErrorMessage = nil
        guard mode == .bilingual else { return }
        await translateLoadedCommentsIfNeeded(targetLang: targetLang, isOffline: isOffline)
    }

    public func translateLoadedCommentsIfNeeded(
        targetLang: String,
        isOffline: Bool
    ) async {
        guard let story, !comments.isEmpty else { return }

        if activeTranslationTargetLang != targetLang {
            activeTranslationTargetLang = targetLang
            translationsByCommentID = HackerNewsMemoryCache.shared.cachedTranslations(
                hnID: story.id,
                targetLang: targetLang
            )
        }

        let missingIDs = comments
            .map(\.id)
            .filter { translationsByCommentID[$0] == nil }

        guard !missingIDs.isEmpty else {
            translationErrorMessage = nil
            translationErrorCategory = nil
            return
        }
        guard !isOffline else {
            translationErrorCategory = .offline
            translationErrorMessage = String(localized: "Connect to the internet to translate comments.")
            return
        }
        guard !isTranslatingComments else { return }

        isTranslatingComments = true
        translationErrorMessage = nil
        translationErrorCategory = nil
        defer { isTranslatingComments = false }

        let client = apiClientFactory()
        let batchSize = 25
        var startIndex = 0

        while startIndex < missingIDs.count {
            guard !Task.isCancelled, commentLanguageMode == .bilingual else { return }
            let endIndex = min(startIndex + batchSize, missingIDs.count)
            let batchIDs = Array(missingIDs[startIndex..<endIndex])
            do {
                let response = try await client.translateHNComments(
                    hnID: story.id,
                    commentIDs: batchIDs,
                    targetLang: targetLang
                )
                guard !Task.isCancelled else { return }
                var newlyDecoded: [Int: String] = [:]
                for commentID in batchIDs {
                    if let translated = response.translatedText(for: commentID) {
                        newlyDecoded[commentID] = translated
                        translationsByCommentID[commentID] = translated
                    }
                }
                if !newlyDecoded.isEmpty {
                    HackerNewsMemoryCache.shared.mergeTranslations(
                        newlyDecoded,
                        hnID: story.id,
                        targetLang: targetLang
                    )
                }
            } catch {
                if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled {
                    return
                }
                let category = AppNetworkErrorCategory.classify(error, isDeviceOffline: isOffline)
                guard category.shouldPresentToUser else { return }
                HackerNewsHTTP.logger.warning("HN comment translation failed: \(String(describing: error), privacy: .public)")
                translationErrorCategory = category
                translationErrorMessage = userFacingErrorMessage(
                    for: error,
                    category: category,
                    fallback: String(localized: "Could not translate comments right now.")
                )
                return
            }
            startIndex = endIndex
        }
    }

    public func toggleCollapse(commentID: Int) {
        if collapsedCommentIDs.contains(commentID) {
            collapsedCommentIDs.remove(commentID)
        } else {
            collapsedCommentIDs.insert(commentID)
        }
    }

    /// Expands any collapsed ancestor chain, switches to Comments, scrolls to `commentID`, and flashes it briefly.
    public func jumpToComment(_ commentID: Int) {
        let ancestors = HackerNewsURLDetector.ancestorIDs(for: commentID, in: comments)
        collapsedCommentIDs.subtract(ancestors)
        collapsedCommentIDs.remove(commentID)

        activeTab = .comments
        pendingScrollCommentID = commentID
        highlightedCommentID = commentID

        highlightClearTask?.cancel()
        highlightClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled, let self, self.highlightedCommentID == commentID else { return }
            withAnimation(.easeOut(duration: 0.3)) {
                self.highlightedCommentID = nil
            }
        }
    }

    private func userFacingErrorMessage(
        for error: Error,
        category: AppNetworkErrorCategory,
        fallback: String
    ) -> String {
        if let apiError = error as? ReaderPodAPIError {
            switch apiError {
            case .serverError(let statusCode, _) where statusCode == 429:
                return String(localized: "Too many requests. Please try again in a moment.")
            case .serverError(let statusCode, _) where statusCode == 402:
                return String(localized: "Upgrade to continue using AI discussion tools.")
            case .missingAuthToken:
                return String(localized: "Sign in to load AI discussion insights.")
            default:
                break
            }
        }
        switch category {
        case .offline, .timedOut, .rateLimited, .unauthorized, .membershipUnavailable, .connectionInterrupted:
            return category.presentation(context: .hackerNews).message
        case .serverUnavailable, .decodeFailed, .cancelled:
            return fallback
        }
    }
}
