import Foundation
import OSLog
import ReaderPodCore

// MARK: - Extracted Web / Podcast Model

public struct ExtractedWebArticle: Sendable, Equatable {
    public let title: String
    public let authors: [String]
    public let summary: String
    public let heroImageURL: URL?
    public let blocks: [ContentBlock]
    public let estimatedReadingMinutes: Int
    public let audioStreamURL: URL?
    public let isPodcast: Bool
    public let discoveredFeedURL: URL?
    public let authorID: String?
    public let authorAvatarURL: URL?
    public let authorProfileURL: URL?
    public let publishedAt: Date?
    public let accessState: AccessState
    public let paywallPolicy: String?
    public let fallbackReason: String?
    public let canonicalURL: URL?
    public let originalURL: URL?
    public let suggestedTags: [String]
    public let markdownBody: String?
    public let contentSha256: String?
    public let sidecar: MarkdownSidecar?
    public let projectedTables: [String: MarkdownTableData]
    public let projectedCodeLanguages: [String: String]

    public init(
        title: String,
        authors: [String],
        summary: String,
        heroImageURL: URL?,
        blocks: [ContentBlock],
        estimatedReadingMinutes: Int,
        audioStreamURL: URL?,
        isPodcast: Bool,
        discoveredFeedURL: URL? = nil,
        authorID: String? = nil,
        authorAvatarURL: URL? = nil,
        authorProfileURL: URL? = nil,
        publishedAt: Date? = nil,
        accessState: AccessState = .publicFull,
        paywallPolicy: String? = nil,
        fallbackReason: String? = nil,
        canonicalURL: URL? = nil,
        originalURL: URL? = nil,
        suggestedTags: [String] = [],
        markdownBody: String? = nil,
        contentSha256: String? = nil,
        sidecar: MarkdownSidecar? = nil,
        projectedTables: [String: MarkdownTableData] = [:],
        projectedCodeLanguages: [String: String] = [:]
    ) {
        self.title = title
        self.authors = authors
        self.summary = summary
        self.heroImageURL = heroImageURL
        self.blocks = blocks
        self.estimatedReadingMinutes = estimatedReadingMinutes
        self.audioStreamURL = audioStreamURL
        self.isPodcast = isPodcast
        self.discoveredFeedURL = discoveredFeedURL
        self.authorID = authorID
        self.authorAvatarURL = authorAvatarURL
        self.authorProfileURL = authorProfileURL
        self.publishedAt = publishedAt
        self.accessState = accessState
        self.paywallPolicy = paywallPolicy
        self.fallbackReason = fallbackReason
        self.canonicalURL = canonicalURL
        self.originalURL = originalURL
        self.suggestedTags = suggestedTags
        self.markdownBody = markdownBody
        self.contentSha256 = contentSha256
        self.sidecar = sidecar
        self.projectedTables = projectedTables
        self.projectedCodeLanguages = projectedCodeLanguages
    }
}

// MARK: - Extraction Error

public enum ExtractionError: LocalizedError, Sendable, Equatable {
    case invalidURL
    case networkFailure(String)
    case httpStatus(Int)
    case emptyResponse
    case unreadableContent

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return String(localized: "This link is not a valid web address.")
        case .networkFailure(let detail):
            return String(localized: "Couldn't reach the page (\(detail)).")
        case .httpStatus(let code):
            if code == 404 {
                return String(localized: "Page not found (HTTP 404).")
            } else if code == 401 || code == 402 || code == 403 {
                return String(localized: "This page requires sign-in or blocked access (HTTP \(code)).")
            }
            return String(localized: "Server returned HTTP \(code).")
        case .emptyResponse:
            return String(localized: "The page returned an empty response.")
        case .unreadableContent:
            return String(localized: "Couldn't extract readable article text from this page.")
        }
    }
}

// MARK: - On-Device Live Web Article & Podcast Extractor

public enum LiveWebArticleExtractor {
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "LiveWebArticleExtractor")
    private static let directAudioExtensions: Set<String> = ["mp3", "m4a", "wav", "aac"]
    private static let browserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    /// Factual paywall teaser strings mirrored from Edge `PAYWALL_TEASER_MARKERS`
    /// (signal-driven, zero publisher domain hardcoding).
    private static let paywallTeaserMarkers: [String] = [
        "subscribe to continue reading",
        "subscribe to read the full",
        "already a subscriber",
        "create a free account to continue",
        "become a member to read",
        "this article is for subscribers only",
        "continue reading your article with a",
        "continue reading with a"
    ]

    /// Returns `true` when `rawHost` belongs to a known branded publication in
    /// `knownPublisherDisplayNames` (used for display-name normalization and writer-avatar fallback
    /// guards — never as a paywall gate).
    public static func isKnownPublisherDisplayHost(_ rawHost: String) -> Bool {
        let host = cleanPublisherHost(for: rawHost)
        guard !host.isEmpty else { return false }
        return knownPublisherDisplayNames.contains { entry in
            host == entry.domain || host.hasSuffix(".\(entry.domain)")
        }
    }

    public static func cleanPublisherHost(for rawHost: String) -> String {
        let lower = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("www.") {
            return String(lower.dropFirst(4))
        }
        if lower.hasPrefix("m.") {
            return String(lower.dropFirst(2))
        }
        return lower
    }

    /// Single source of truth for known publication display names
    /// (paired 1:1 with Edge `PUBLISHER_DISPLAY_NAMES`).
    private static let knownPublisherDisplayNames: [(domain: String, name: String)] = [
        ("wsj.com", "The Wall Street Journal"),
        ("washingtonpost.com", "The Washington Post"),
        ("ft.com", "Financial Times"),
        ("economist.com", "The Economist"),
        ("bloomberg.com", "Bloomberg"),
        ("barrons.com", "Barron's"),
        ("theathletic.com", "The Athletic"),
        ("theinformation.com", "The Information"),
        ("hbr.org", "Harvard Business Review"),
        ("stratechery.com", "Stratechery"),
        ("scmp.com", "South China Morning Post"),
        ("nikkei.com", "Nikkei Asia"),
        ("asia.nikkei.com", "Nikkei Asia"),
        ("caixin.com", "Caixin"),
        ("caixinglobal.com", "Caixin Global"),
        ("nytimes.com", "The New York Times"),
        ("newyorker.com", "The New Yorker"),
        ("theatlantic.com", "The Atlantic"),
        ("wired.com", "WIRED")
    ]

    /// True when `rawHost` is a link aggregator/wrapper (e.g. `apple.news`) rather than the
    /// underlying publisher's own domain.
    public static func isAggregatorWrapperHost(_ rawHost: String) -> Bool {
        let host = cleanPublisherHost(for: rawHost)
        return host == "apple.news" || host.hasSuffix(".apple.news")
    }

    /// True when `url` points at a known wrapper app-icon placeholder rather than an editorial cover photo.
    public static func isWrapperAppIconURL(_ url: URL) -> Bool {
        let lower = url.absoluteString.lowercased()
        return lower.contains("apple.news/images/")
            || lower.contains("appicon_v")
            || lower.contains("apple-touch-icon")
            || lower.contains("/images/favicon.ico")
    }

    /// True when `text` is a wrapper interstitial shell line or legacy paywall boilerplate rather than
    /// authentic publisher prose.
    public static func isInterstitialOrPaywallBoilerplate(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        if lower == "apple news"
            || lower.hasPrefix("opening story")
            || lower.contains("if the story doesn’t open")
            || lower.contains("if the story doesn't open")
            || lower.contains("learn more about apple news")
            || lower.hasPrefix("subscriber-only article on ")
            || lower.contains("requires a publisher subscription")
            || lower.contains("continue in safari with your subscription")
            || lower.hasPrefix("queued for extraction from ")
            || lower.hasPrefix("unable to resolve the original publisher article") {
            return true
        }
        return false
    }

    /// True when a title appears to be an uncleaned URL slug ending in a publisher hash (e.g. `... 7Ae7665B`).
    public static func hasOpaqueTrailingSlugHash(_ title: String) -> Bool {
        let tokens = title.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 3, let tail = tokens.last else { return false }
        let s = String(tail)
        let isHexHash = (6...16).contains(s.count)
            && s.allSatisfy({ $0.isHexDigit })
            && s.contains(where: \.isNumber)
            && s.contains(where: \.isLetter)
        let isLongNumber = s.count >= 6 && s.allSatisfy(\.isNumber)
        return isHexHash || isLongNumber
    }

    public static func publisherDisplayName(for rawHost: String) -> String {
        let host = cleanPublisherHost(for: rawHost)
        if let discovered = EditorialBrandMetadataCache.siteName(for: host), !discovered.isEmpty {
            return discovered
        }
        for entry in knownPublisherDisplayNames where host == entry.domain {
            return entry.name
        }
        for entry in knownPublisherDisplayNames where host.hasSuffix(".\(entry.domain)") {
            return entry.name
        }
        return host.isEmpty ? "Publisher" : host
    }

    /// Inverse lookup from a verified publication display name (e.g. `"The Wall Street Journal"`
    /// extracted from an Apple News wrapper) back to its canonical publisher domain (`"wsj.com"`).
    public static func canonicalPublisherDomain(forDisplayName rawName: String) -> String? {
        let normalized = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty, normalized != "apple news" else { return nil }
        let strippedLeadingThe = normalized.hasPrefix("the ")
            ? String(normalized.dropFirst(4))
            : normalized
        for entry in knownPublisherDisplayNames {
            let entryLower = entry.name.lowercased()
            let entryStripped = entryLower.hasPrefix("the ")
                ? String(entryLower.dropFirst(4))
                : entryLower
            if normalized == entryLower || strippedLeadingThe == entryStripped {
                return entry.domain
            }
        }
        return nil
    }

    /// Fetches and extracts a real webpage article, RSS/Atom podcast episode, or direct audio stream on-device.
    public static func fetchAndExtract(url: URL) async -> ExtractedWebArticle? {
        try? await fetchAndExtractResult(url: url).get()
    }

    /// Typed extraction entrypoint returning `Result<ExtractedWebArticle, ExtractionError>` so callers can
    /// mark unreachable/404/unreadable items as `"failed"` instead of leaving them stuck in `"queued"`.
    public static func fetchAndExtractResult(url: URL) async -> Result<ExtractedWebArticle, ExtractionError> {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .failure(.invalidURL)
        }

        do {
            let lease = try await LiveServicesManager.requireProductAdmission()
            let result = try await ReaderPodProductRequest.withCurrentAdmission({
                await LiveServicesManager.hasProductAdmission(lease)
            }) {
                try await fetchAndExtractForAdmittedSession(url: url, lease: lease)
            }
            return result
        } catch let error as URLError where error.code == .userAuthenticationRequired {
            return .failure(.httpStatus(401))
        } catch {
            return .failure(.networkFailure(error.localizedDescription))
        }
    }

    private static func fetchAndExtractForAdmittedSession(
        url: URL, lease: LiveServicesManager.ProductReadLease
    ) async throws -> Result<ExtractedWebArticle, ExtractionError> {
        // 1. Direct audio file URLs (.mp3, .m4a, .wav, .aac) — avoid downloading full media payload.
        if isDirectAudioURL(url) {
            return .success(makeDirectAudioArticle(url: url))
        }

        // 1b. Apple Podcasts URLs (podcasts.apple.com/.../id123456?i=...) — resolve real show/episode
        // title, author, artwork, duration, direct MP3/M4A episodeUrl, and show notes via iTunes Lookup API.
        if let host = url.host?.lowercased(), host.contains("podcasts.apple.com"),
           let applePodcast = await extractApplePodcast(url: url) {
            return .success(applePodcast)
        }

        // 1c. YouTube URLs (youtube.com / youtu.be) — extract video metadata and captionTracks.
        if let host = url.host?.lowercased(),
           (host.contains("youtube.com") || host == "youtu.be" || host.hasSuffix(".youtu.be")),
           let ytArticle = await extractYouTube(url: url) {
            return .success(ytArticle)
        }

        // 1d. X / Twitter Posts & X Articles (x.com / twitter.com) — resolve clean title, real author,
        // cover artwork, Draft.js paragraph/list/heading/code blocks, and inline images & MP4 videos via FxTwitter API.
        if let host = url.host?.lowercased(),
           (host == "x.com" || host.hasSuffix(".x.com") || host == "twitter.com" || host.hasSuffix(".twitter.com")),
           let xArticle = await extractXPostOrArticle(url: url) {
            return .success(xArticle)
        }

        // 1f. Primary HTML extractor: Cloudflare Edge Worker DOM-tree + Readability extraction (`POST /v1/extract`).
        // Falls back to local on-device fetch + factual per-article HTML/HTTP paywall checks if offline,
        // non-HTML (RSS/audio), or unavailable.
        if let edgeExtracted = try await extractViaEdgeWorker(url: url, lease: lease) {
            return .success(edgeExtracted)
        }

        // 2. Fetch live remote resource with browser-like User-Agent and 15s timeout (offline/fallback path).
        guard await LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { throw CancellationError() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(
            "text/html,application/xhtml+xml,application/rss+xml,application/atom+xml,application/xml;q=0.9,*/*;q=0.8",
            forHTTPHeaderField: "Accept"
        )
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await ResilientHTTPClient.shared.data(for: request)
        } catch {
            logger.warning("Failed to fetch \(url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .failure(.networkFailure(error.localizedDescription))
        }

        let effectiveURL = response.url ?? url
        let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 200
        let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
        return classifyDirectHTTPResponse(
            statusCode: httpStatus,
            data: data,
            contentType: contentType,
            effectiveURL: effectiveURL
        )
    }

    /// Classifies a direct/offline HTTP response using factual per-article HTTP status (401/402/403 ->
    /// clean Safari paywall handoff) and per-article HTML/RSS extraction without any hardcoded domain list.
    internal static func classifyDirectHTTPResponse(
        statusCode: Int,
        data: Data,
        contentType: String,
        effectiveURL: URL
    ) -> Result<ExtractedWebArticle, ExtractionError> {
        let lowerContentType = contentType.lowercased()

        if statusCode == 401 || statusCode == 402 || statusCode == 403 {
            logger.warning("HTTP \(statusCode) access wall fetching \(effectiveURL.absoluteString, privacy: .public)")
            let htmlPayload: String? = (
                !data.isEmpty
                    && (lowerContentType.isEmpty || lowerContentType.contains("html") || lowerContentType.contains("xhtml"))
            ) ? decodeText(from: data) : nil
            if statusCode == 403, let htmlPayload, isWAFOrBotChallengeHTML(htmlPayload) {
                return .success(
                    makeFetchFailedArticle(
                        url: effectiveURL,
                        html: htmlPayload,
                        fallbackReason: "http_403_waf_challenge"
                    )
                )
            }
            return .success(
                makePaywallHandoffArticle(
                    url: effectiveURL,
                    html: htmlPayload,
                    fallbackReason: "http_\(statusCode)_paywall"
                )
            )
        }

        if !(200...299).contains(statusCode) {
            logger.warning("HTTP \(statusCode) fetching \(effectiveURL.absoluteString, privacy: .public)")
            return .failure(.httpStatus(statusCode))
        }

        // 3. Server responded directly with an audio MIME type (e.g. redirect to MP3/M4A).
        if lowerContentType.hasPrefix("audio/") || isDirectAudioURL(effectiveURL) {
            return .success(makeDirectAudioArticle(url: effectiveURL))
        }

        guard !data.isEmpty else { return .failure(.emptyResponse) }

        let text = decodeText(from: data)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.emptyResponse)
        }

        // 4. RSS / Atom XML feed (including podcast feeds with <enclosure>).
        if isRSSOrAtomXML(text: text, contentType: lowerContentType) {
            if let extractedFeed = extractRSSOrAtom(data: data, baseURL: effectiveURL) {
                return .success(extractedFeed)
            }
        }

        // 5. Standard HTML webpage extraction (local offline fallback).
        if let extracted = extractHTML(html: text, baseURL: effectiveURL) {
            return .success(extracted)
        }
        return .failure(.unreadableContent)
    }

    private static func isGenericAccessWallTitle(_ rawTitle: String) -> Bool {
        let lower = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return true }
        if lower == "401 unauthorized"
            || lower == "402 payment required"
            || lower == "403 forbidden"
            || lower == "forbidden"
            || lower == "unauthorized"
            || lower == "access denied"
            || lower == "sign in"
            || lower == "log in"
            || lower == "subscribe" {
            return true
        }
        if lower.hasPrefix("attention required")
            || lower.hasPrefix("just a moment")
            || lower.hasPrefix("access denied")
            || lower.hasPrefix("403 forbidden")
            || lower.hasPrefix("401 unauthorized")
            || lower.hasPrefix("402 payment required")
            || lower.contains("verify you are human")
            || lower.contains("checking your browser")
            || lower.contains("pardon our interruption")
            || lower.contains("robot or human")
            || lower.contains("ddos-guard") {
            return true
        }
        return lower.contains("cloudflare")
            && (lower.contains("blocked") || lower.contains("challenge") || lower.contains("verify"))
    }

    private static func isWAFOrBotChallengeHTML(_ html: String) -> Bool {
        let lower = html.lowercased()
        if let rawTitle = extractFirstTagText(in: html, tag: "title")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawTitle.isEmpty {
            if rawTitle.hasPrefix("attention required")
                || rawTitle.hasPrefix("just a moment")
                || rawTitle.contains("verify you are human")
                || rawTitle.contains("checking your browser")
                || rawTitle.contains("pardon our interruption")
                || rawTitle.contains("robot or human")
                || rawTitle.contains("ddos-guard") {
                return true
            }
        }
        let wafMarkers = [
            "/cdn-cgi/challenge-platform",
            "cf-browser-verification",
            "cf-error-details",
            "cf-chl-",
            "checking your browser before accessing",
            "verify you are human",
            "please enable js and disable any ad blocker",
            "px-captcha",
            "perimeterx",
            "pardon our interruption"
        ]
        if wafMarkers.contains(where: { lower.contains($0) }) {
            return true
        }
        if lower.contains("cloudflare") && lower.contains("ray id") {
            return true
        }
        return lower.contains("datadome") && lower.contains("captcha")
    }

    private static func makeFetchFailedArticle(
        url: URL,
        html: String?,
        fallbackReason: String
    ) -> ExtractedWebArticle {
        let cleanHost = cleanPublisherHost(for: url.host ?? "")
        let publisher = publisherDisplayName(for: cleanHost)
        var resolvedTitle = cleanFallbackTitle(for: url)
        if let html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let ogTitle = extractMetaContent(in: html, keys: ["og:title", "twitter:title"])
            let tagTitle = extractFirstTagText(in: html, tag: "title")
            for candidate in [ogTitle, tagTitle].compactMap({ $0 }) {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty,
                   !hasOpaqueTrailingSlugHash(trimmed),
                   !isGenericAccessWallTitle(trimmed),
                   !isInterstitialOrPaywallBoilerplate(trimmed) {
                    resolvedTitle = trimmed
                    break
                }
            }
        }
        return ExtractedWebArticle(
            title: resolvedTitle,
            authors: [publisher],
            summary: "",
            heroImageURL: nil,
            blocks: [],
            estimatedReadingMinutes: 0,
            audioStreamURL: nil,
            isPodcast: false,
            discoveredFeedURL: nil,
            authorAvatarURL: nil,
            publishedAt: nil,
            accessState: .fetchFailed,
            paywallPolicy: nil,
            fallbackReason: fallbackReason
        )
    }

    private static func makePaywallHandoffArticle(
        url: URL,
        html: String?,
        fallbackReason: String
    ) -> ExtractedWebArticle {
        let cleanHost = cleanPublisherHost(for: url.host ?? "")
        let publisher = publisherDisplayName(for: cleanHost)

        var resolvedTitle = cleanFallbackTitle(for: url)
        var authors: [String] = [publisher]
        var heroImageURL: URL?
        var cleanedPreview: String?

        if let html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let ogTitle = extractMetaContent(in: html, keys: ["og:title", "twitter:title"])
            let tagTitle = extractFirstTagText(in: html, tag: "title")
            for candidate in [ogTitle, tagTitle].compactMap({ $0 }) {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty,
                   !hasOpaqueTrailingSlugHash(trimmed),
                   !isGenericAccessWallTitle(trimmed),
                   !isInterstitialOrPaywallBoilerplate(trimmed) {
                    resolvedTitle = trimmed
                    break
                }
            }

            let jsonLD = extractJSONLDMetadata(in: html, baseURL: url)
            if !jsonLD.authorNames.isEmpty {
                authors = jsonLD.authorNames
            } else if let siteName = extractMetaContent(in: html, keys: ["og:site_name", "application-name"]),
                      !siteName.isEmpty {
                authors = [siteName]
            } else if let pubName = jsonLD.publisherName, !pubName.isEmpty {
                authors = [pubName]
            }

            if let rawImage = extractMetaContent(in: html, keys: ["og:image", "og:image:secure_url", "twitter:image"]),
               let resolved = resolveHTTPURL(rawImage, relativeTo: url),
               !isWrapperAppIconURL(resolved) {
                heroImageURL = resolved
            }

            if let metaDesc = extractMetaContent(in: html, keys: ["og:description", "description", "twitter:description"]),
               !metaDesc.isEmpty,
               !isInterstitialOrPaywallBoilerplate(metaDesc),
               !containsPaywallTeaserMarker(metaDesc) {
                cleanedPreview = metaDesc
            }
        }

        var blocks: [ContentBlock] = []
        if let heroImageURL {
            blocks.append(
                ContentBlock(
                    locatorID: "blk_paywall_cover",
                    position: 0,
                    blockType: "cover",
                    plainText: "",
                    mediaRef: heroImageURL.absoluteString
                )
            )
        }
        if let cleanedPreview {
            blocks.append(
                ContentBlock(
                    locatorID: "blk_paywall_preview_0",
                    position: blocks.count,
                    blockType: "paragraph",
                    plainText: cleanedPreview
                )
            )
        }

        return ExtractedWebArticle(
            title: resolvedTitle,
            authors: authors,
            summary: cleanedPreview ?? "",
            heroImageURL: heroImageURL,
            blocks: blocks,
            estimatedReadingMinutes: 0,
            audioStreamURL: nil,
            isPodcast: false,
            discoveredFeedURL: nil,
            authorAvatarURL: nil,
            publishedAt: nil,
            accessState: .paywallPreview,
            paywallPolicy: "http_status_handoff",
            fallbackReason: fallbackReason
        )
    }

    private static func containsPaywallTeaserMarker(_ text: String) -> Bool {
        let lower = text.lowercased()
        if paywallTeaserMarkers.contains(where: { lower.contains($0) }) {
            return true
        }
        let signInToReadRegex = #/\bsign[ \t]+in[ \t]+to[ \t]+read(?:[ \t]+(?:the[ \t]+)?(?:full|rest|entire|this|more)\b|[ \t]*[.!?:]?(?=$|\n))/#.ignoresCase()
        return lower.firstMatch(of: signInToReadRegex) != nil
    }

    /// Primary HTML extraction via Cloudflare Edge Worker DOM-tree + Readability (`POST <apiBaseURL>/extract`).
    /// Returns `nil` on network error, non-HTML content (e.g. RSS/audio 422), or empty blocks so callers fall back locally.
    private static func extractViaEdgeWorker(
        url: URL, lease: LiveServicesManager.ProductReadLease
    ) async throws -> ExtractedWebArticle? {
        let endpoint = LiveServicesManager.apiBaseURL.appendingPathComponent("extract")

        struct EdgeExtractRequest: Encodable {
            let url: String
        }

        do {
            var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONEncoder().encode(
                EdgeExtractRequest(url: url.absoluteString)
            )

            let (data, response) = try await LiveServicesManager.dataForProductRead(
                request, purpose: .extract, expectedLease: lease
            )
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }

            return try decodeEdgeExtractResponse(data: data, requestedURL: url)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .userAuthenticationRequired || error.code == .cancelled {
            throw error
        } catch {
            logger.debug("Edge /v1/extract unavailable for \(url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Decodes a `/v1/extract` JSON payload into an `ExtractedWebArticle`, trusting the server's
    /// factual per-article `access_state` (`public_full` renders full blocks; `paywall_preview` /
    /// `paywall_direct` renders the Safari handoff card) with zero domain-level paywall overrides.
    internal static func decodeEdgeExtractResponse(
        data: Data,
        requestedURL url: URL
    ) throws -> ExtractedWebArticle? {
        struct EdgeExtractBlock: Decodable {
            let locator_id: String?
            let position: Int?
            let block_type: String?
            let type: String?
            let level: Int?
            let plain_text: String?
            let media_ref: String?
            let rich_spans: [RichSpan]?
            let video_url: String?
            let embed_url: String?
            let poster_url: String?
            let poster: String?
            let image_url: String?
            let duration_seconds: Double?
            let provider: String?
        }

        struct EdgeExtractResponse: Decodable {
            let title: String?
            let authors: [String]?
            let site_name: String?
            let theme_color: String?
            let author_id: String?
            let author_avatar_url: String?
            let author_profile_url: String?
            let summary: String?
            let lead_excerpt: String?
            let hero_image_url: String?
            let hero_video_url: String?
            let hero_video_embed_url: String?
            let hero_video_poster_url: String?
            let hero_video_duration_seconds: Double?
            let hero_video_provider: String?
            let published_at: String?
            let estimated_reading_minutes: Int?
            let blocks: [EdgeExtractBlock]?
            let content_format: String?
            let markdown_body: String?
            let content_sha256: String?
            let sidecar: MarkdownSidecar?
            let access_state: String?
            let fallback_reason: String?
            let paywall_policy: String?
            let canonical_url: String?
            let original_url: String?
            let suggested_tags: [String]?
        }

        let decoded = try JSONDecoder().decode(EdgeExtractResponse.self, from: data)
        let resolvedCanonicalURL = trimmedNonEmpty(decoded.canonical_url).flatMap { URL(string: $0) }
        let resolvedOriginalURL = trimmedNonEmpty(decoded.original_url).flatMap { URL(string: $0) }
            ?? (resolvedCanonicalURL != nil && resolvedCanonicalURL != url ? url : nil)
        let effectiveTargetURL = resolvedCanonicalURL ?? url
        let rawAccessState = decoded.access_state?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let paywallPolicy = decoded.paywall_policy?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fallbackReason = trimmedNonEmpty(decoded.fallback_reason)
        let isPaywallHandoff = rawAccessState == "paywall_preview"
            || rawAccessState == "paywall_direct"
            || (rawAccessState != "public_full"
                && rawAccessState != "authorized_full"
                && rawAccessState != "fetch_failed"
                && rawAccessState != "partial_extraction"
                && paywallPolicy == "allowlist_handoff")
        let isAuthorizedFull = rawAccessState == "authorized_full"
        let isFetchFailed = rawAccessState == "fetch_failed"
        let isPartialExtraction = rawAccessState == "partial_extraction"

        let heroImageString = trimmedNonEmpty(decoded.hero_image_url)
        let heroVideoPosterString = trimmedNonEmpty(decoded.hero_video_poster_url) ?? heroImageString
        let heroVideoDirectURL = trimmedNonEmpty(decoded.hero_video_url)
        let heroVideoEmbedURL = trimmedNonEmpty(decoded.hero_video_embed_url)
        let heroVideoPrimaryURL = heroVideoDirectURL ?? heroVideoEmbedURL
        let heroVideoDuration = decoded.hero_video_duration_seconds.map { max(0, Int($0.rounded())) }
        let heroVideoProvider = trimmedNonEmpty(decoded.hero_video_provider)

        let markdownBody = trimmedNonEmpty(decoded.markdown_body)
        let projectedFromMarkdown: ProjectedArticleDocument? = {
            guard decoded.content_format == MarkdownBlockProjector.canonicalContentFormat,
                  let markdownBody else {
                return nil
            }
            return MarkdownBlockProjector.project(markdown: markdownBody, sidecar: decoded.sidecar)
        }()
        let projectedSpansByLocator: [String: [RichSpan]] = Dictionary(
            (projectedFromMarkdown?.blocks ?? []).compactMap { block -> (String, [RichSpan])? in
                guard let spans = block.richSpans, !spans.isEmpty else { return nil }
                return (block.locatorID, spans)
            },
            uniquingKeysWith: { first, _ in first }
        )

        var rawBlocks: [ContentBlock] = (decoded.blocks ?? []).enumerated().map { idx, block in
            let resolvedType = trimmedNonEmpty(block.block_type) ?? trimmedNonEmpty(block.type) ?? "paragraph"
            let pos = block.position ?? idx
            if resolvedType == "video" {
                let directURL = trimmedNonEmpty(block.video_url)
                let embedURL = trimmedNonEmpty(block.embed_url)
                let fallbackRef = trimmedNonEmpty(block.media_ref)
                let primaryRef = directURL ?? embedURL ?? fallbackRef
                let rawPlain = trimmedNonEmpty(block.plain_text)
                let posterFromPlain = (rawPlain?.hasPrefix("http://") == true || rawPlain?.hasPrefix("https://") == true) ? rawPlain : nil
                let poster = trimmedNonEmpty(block.poster_url)
                    ?? trimmedNonEmpty(block.poster)
                    ?? trimmedNonEmpty(block.image_url)
                    ?? posterFromPlain
                    ?? heroVideoPosterString
                let duration = block.duration_seconds.map { max(0, Int($0.rounded())) } ?? block.level
                let provider = trimmedNonEmpty(block.provider)
                let plainText = encodeVideoBlockPlainText(
                    posterURL: poster,
                    embedURL: embedURL,
                    provider: provider,
                    durationSeconds: duration
                )
                let locator = trimmedNonEmpty(block.locator_id)
                    ?? LocatorBuilder.blockLocator(position: pos, plainText: primaryRef ?? plainText)
                return ContentBlock(
                    locatorID: locator,
                    position: pos,
                    blockType: "video",
                    level: duration,
                    plainText: plainText,
                    mediaRef: primaryRef
                )
            }
            let plainText = block.plain_text ?? ""
            let locator = trimmedNonEmpty(block.locator_id)
                ?? LocatorBuilder.blockLocator(position: pos, plainText: plainText)
            let resolvedSpans = (block.rich_spans?.isEmpty == false)
                ? block.rich_spans
                : projectedSpansByLocator[locator]
            return ContentBlock(
                locatorID: locator,
                position: pos,
                blockType: resolvedType,
                level: block.level,
                plainText: plainText,
                mediaRef: block.media_ref,
                richSpans: resolvedSpans
            )
        }

        if rawBlocks.isEmpty, !isFetchFailed, let projectedBlocks = projectedFromMarkdown?.blocks, !projectedBlocks.isEmpty {
            rawBlocks = projectedBlocks
        }

        if !isPaywallHandoff && !isFetchFailed {
            if let heroVideoPrimaryURL {
                rawBlocks.removeAll { $0.blockType == "video" && $0.mediaRef == heroVideoPrimaryURL }
                let heroPlainText = encodeVideoBlockPlainText(
                    posterURL: heroVideoPosterString,
                    embedURL: heroVideoEmbedURL,
                    provider: heroVideoProvider,
                    durationSeconds: heroVideoDuration
                )
                let heroVideoBlock = ContentBlock(
                    locatorID: "hero-video",
                    position: 0,
                    blockType: "video",
                    level: heroVideoDuration,
                    plainText: heroPlainText,
                    mediaRef: heroVideoPrimaryURL
                )
                rawBlocks.insert(heroVideoBlock, at: 0)
            } else if ArticleHeroVideoDescriptor.isKnownVideoArticleURL(effectiveTargetURL.absoluteString),
                      let firstVideoIndex = rawBlocks.firstIndex(where: { $0.blockType == "video" && trimmedNonEmpty($0.mediaRef) != nil }) {
                let existing = rawBlocks.remove(at: firstVideoIndex)
                let promoted = ContentBlock(
                    locatorID: "hero-video",
                    position: 0,
                    blockType: "video",
                    level: existing.level ?? heroVideoDuration,
                    plainText: existing.plainText.isEmpty ? (heroVideoPosterString ?? "") : existing.plainText,
                    mediaRef: existing.mediaRef
                )
                rawBlocks.insert(promoted, at: 0)
            }
        }

        let heroImageURL: URL? = {
            guard let raw = heroImageString ?? heroVideoPosterString,
                  let parsed = URL(string: raw),
                  !isWrapperAppIconURL(parsed) else {
                return nil
            }
            return parsed
        }()

        let cleanedLeadExcerpt: String? = {
            for candidate in [decoded.lead_excerpt, decoded.summary] {
                guard let trimmed = trimmedNonEmpty(candidate),
                      !isInterstitialOrPaywallBoilerplate(trimmed) else {
                    continue
                }
                return trimmed
            }
            return nil
        }()

        let blocks: [ContentBlock]
        if isPaywallHandoff {
            var paywallBlocks: [ContentBlock] = []
            if let heroImageURL {
                paywallBlocks.append(
                    ContentBlock(
                        locatorID: "blk_paywall_cover",
                        position: 0,
                        blockType: "cover",
                        plainText: "",
                        mediaRef: heroImageURL.absoluteString
                    )
                )
            }
            let cleanPreviewTextBlocks = rawBlocks.filter { block in
                block.blockType != "image"
                    && block.blockType != "video"
                    && block.blockType != "cover"
                    && !isInterstitialOrPaywallBoilerplate(block.plainText)
            }.prefix(2)

            if !cleanPreviewTextBlocks.isEmpty {
                for preview in cleanPreviewTextBlocks {
                    paywallBlocks.append(
                        ContentBlock(
                            locatorID: preview.locatorID,
                            position: paywallBlocks.count,
                            blockType: preview.blockType,
                            level: preview.level,
                            plainText: preview.plainText,
                            mediaRef: preview.mediaRef,
                            richSpans: preview.richSpans
                        )
                    )
                }
            } else if let lead = cleanedLeadExcerpt {
                paywallBlocks.append(
                    ContentBlock(
                        locatorID: "blk_paywall_preview_0",
                        position: paywallBlocks.count,
                        blockType: "paragraph",
                        plainText: lead
                    )
                )
            }
            blocks = paywallBlocks
        } else if isFetchFailed {
            blocks = []
        } else if isPartialExtraction {
            blocks = rawBlocks
        } else {
            guard !rawBlocks.isEmpty else {
                return nil
            }
            blocks = rawBlocks
        }

        let rawDecodedTitle = decoded.title?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle: String? = {
            guard let raw = rawDecodedTitle, !raw.isEmpty else { return nil }
            if hasOpaqueTrailingSlugHash(raw) {
                return cleanFallbackTitle(for: effectiveTargetURL)
            }
            return raw
        }()
        let finalTitle = resolvedTitle ?? cleanFallbackTitle(for: effectiveTargetURL)
        var authors = (decoded.authors ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if authors.isEmpty && isPaywallHandoff, let host = effectiveTargetURL.host {
            authors = [publisherDisplayName(for: host)]
        }
        let summary = decoded.summary?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalSummary: String
        if isPaywallHandoff {
            finalSummary = cleanedLeadExcerpt ?? ""
        } else {
            finalSummary = (summary?.isEmpty == false && !isInterstitialOrPaywallBoilerplate(summary ?? "") ? summary : nil)
                ?? firstParagraphSummary(in: blocks)
                ?? finalTitle
        }
        if let host = effectiveTargetURL.host {
            EditorialBrandMetadataCache.record(
                domain: host,
                siteName: trimmedNonEmpty(decoded.site_name),
                themeColorHex: trimmedNonEmpty(decoded.theme_color)
            )
        }
        let authorID = trimmedNonEmpty(decoded.author_id)
        let authorAvatarURL = decoded.author_avatar_url
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : URL(string: $0) }
        let authorProfileURL = decoded.author_profile_url
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : URL(string: $0) }
        let publishedAt = parseEdgeISO8601Date(decoded.published_at)
        let fullBody = !isPaywallHandoff && !isFetchFailed && !isPartialExtraction
        let bodyMinutes = fullBody ? Int(ceil(Double(totalWordCount(in: blocks)) / 225)) : 0
        let reportedMinutes = decoded.estimated_reading_minutes ?? 0
        let readingMinutes = reportedMinutes > 0 ? reportedMinutes : bodyMinutes

        var seenSuggestedTags = Set<String>()
        let suggestedTags = (decoded.suggested_tags ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && seenSuggestedTags.insert($0).inserted }

        let finalAccessState: AccessState
        if isPaywallHandoff {
            finalAccessState = .paywallPreview
        } else if isFetchFailed {
            finalAccessState = .fetchFailed
        } else if isPartialExtraction {
            finalAccessState = .partialExtraction
        } else if isAuthorizedFull {
            finalAccessState = .authorizedFull
        } else {
            finalAccessState = .publicFull
        }

        return ExtractedWebArticle(
            title: finalTitle,
            authors: authors,
            summary: finalSummary,
            heroImageURL: heroImageURL,
            blocks: blocks,
            estimatedReadingMinutes: readingMinutes,
            audioStreamURL: nil,
            isPodcast: false,
            discoveredFeedURL: nil,
            authorID: authorID,
            authorAvatarURL: authorAvatarURL,
            authorProfileURL: authorProfileURL,
            publishedAt: publishedAt,
            accessState: finalAccessState,
            paywallPolicy: isPaywallHandoff ? (paywallPolicy ?? "paywall_handoff") : paywallPolicy,
            fallbackReason: fallbackReason,
            canonicalURL: resolvedCanonicalURL,
            originalURL: resolvedOriginalURL,
            suggestedTags: suggestedTags,
            markdownBody: markdownBody,
            contentSha256: trimmedNonEmpty(decoded.content_sha256),
            sidecar: decoded.sidecar,
            projectedTables: projectedFromMarkdown?.tablesByLocator ?? [:],
            projectedCodeLanguages: projectedFromMarkdown?.codeLanguageByLocator ?? [:]
        )
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func encodeVideoBlockPlainText(
        posterURL: String?,
        embedURL: String?,
        provider: String?,
        durationSeconds: Int?
    ) -> String {
        if embedURL != nil || provider != nil || durationSeconds != nil {
            let metadata = HeroVideoBlockMetadata(
                posterURL: posterURL,
                embedURL: embedURL,
                provider: provider,
                durationSeconds: durationSeconds
            )
            if let encoded = metadata.encodedJSONString() {
                return encoded
            }
        }
        return posterURL ?? ""
    }

    private static func parseEdgeISO8601Date(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let parsed = try? fractionalStyle.parse(trimmed) {
            return parsed
        }
        let standardStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        return try? standardStyle.parse(trimmed)
    }

    /// Produces a clean optimistic title from a URL path before network extraction finishes.
    public static func cleanFallbackTitle(for url: URL) -> String {
        let cleanHost = (url.host?.lowercased() ?? "Article").replacingOccurrences(of: "www.", with: "")
        let components = url.pathComponents
            .map { $0.removingPercentEncoding ?? $0 }
            .filter { !$0.isEmpty && $0 != "/" }
        guard !components.isEmpty else { return cleanHost }

        // For Apple Podcasts URLs like /us/podcast/show-name/id1674008350, skip trailing numeric id\d+
        var rawComponent = components.last ?? ""
        if rawComponent.lowercased().hasPrefix("id"),
           rawComponent.dropFirst(2).allSatisfy(\.isNumber),
           components.count >= 2 {
            rawComponent = components[components.count - 2]
        }
        guard !rawComponent.isEmpty, rawComponent != "/" else {
            return cleanHost
        }
        let strippedExtension = stripCommonWebExtensions(from: rawComponent)
        let lower = strippedExtension.lowercased()
        if lower.isEmpty || lower == "index" || lower == "default" || lower == "home" || lower == "podcast" {
            return cleanHost
        }
        var tokens = strippedExtension
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        if tokens.count >= 3, let tail = tokens.last {
            let isOpaqueHexId = (6...16).contains(tail.count)
                && tail.allSatisfy(\.isHexDigit)
                && tail.contains(where: \.isNumber)
            let isLongNumericId = tail.count >= 6 && tail.allSatisfy(\.isNumber)
            if isOpaqueHexId || isLongNumericId {
                tokens.removeLast()
            }
        }
        let spaced = tokens
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spaced.isEmpty else { return cleanHost }
        return spaced.capitalized
    }

    /// Extracts X (Twitter) Posts and X Long Articles via the public FxTwitter JSON API
    /// (`api.fxtwitter.com`), preserving clean titles, real author names & avatars, cover artwork,
    /// exact Draft.js paragraph/heading/list/code splits, and inline images + MP4 videos.
    private static func extractXPostOrArticle(url: URL) async -> ExtractedWebArticle? {
        let components = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let explicitStatusIndex = components.firstIndex(where: {
            let lower = $0.lowercased()
            return lower == "status" || lower == "statuses"
        })
        let articleIndex = components.firstIndex(where: { $0.lowercased() == "article" })
        guard let statusIndex = explicitStatusIndex ?? articleIndex,
              statusIndex + 1 < components.count else {
            return nil
        }
        let marker = components[statusIndex].lowercased()
        if marker == "article", statusIndex == 0 || components[statusIndex - 1].lowercased() == "i" {
            return nil
        }
        let statusID = components[statusIndex + 1]
        guard statusID.allSatisfy(\.isNumber), !statusID.isEmpty else { return nil }
        let screenName = statusIndex > 0 ? components[statusIndex - 1] : "i"

        guard let apiURL = URL(string: "https://api.fxtwitter.com/\(screenName)/status/\(statusID)") else {
            return nil
        }

        struct FXResponse: Decodable {
            let tweet: FXTweet?
        }
        struct FXTweet: Decodable {
            let id: String?
            let text: String?
            let created_timestamp: Double?
            let author: FXAuthor?
            let media: FXMediaContainer?
            let article: FXArticle?
            let quote: FXQuotedTweet?
        }
        struct FXQuotedTweet: Decodable {
            let id: String?
            let url: String?
            let text: String?
            let created_timestamp: Double?
            let author: FXAuthor?
            let media: FXMediaContainer?
        }
        struct FXAuthor: Decodable {
            let name: String?
            let screen_name: String?
            let avatar_url: String?
        }
        struct FXMediaContainer: Decodable {
            let photos: [FXPhoto]?
            let videos: [FXVideo]?
        }
        struct FXPhoto: Decodable {
            let url: String?
            let altText: String?
        }
        struct FXVideo: Decodable {
            let url: String?
            let thumbnail_url: String?
        }
        struct FXArticle: Decodable {
            let title: String?
            let preview_text: String?
            let created_at: String?
            let cover_media: FXMediaEntity?
            let content: FXArticleContent?
            let media_entities: [FXMediaEntity]?
        }
        struct FXArticleContent: Decodable {
            let blocks: [FXDraftBlock]?
            let entityMap: [FXEntityMapEntry]?
        }
        struct FXDraftBlock: Decodable {
            let type: String?
            let text: String?
            let entityRanges: [FXEntityRange]?
        }
        struct FXEntityRange: Decodable {
            let key: Int?
        }
        struct FXEntityMapEntry: Decodable {
            let key: String?
            let value: FXEntityValue?
        }
        struct FXEntityValue: Decodable {
            let type: String?
            let data: FXEntityData?
        }
        struct FXEntityData: Decodable {
            let mediaItems: [FXMediaItemRef]?
            let markdown: String?
            let tweetId: String?
            let tweet_id: String?
            let url: String?
        }
        struct FXMediaItemRef: Decodable {
            let mediaId: String?
        }
        struct FXMediaEntity: Decodable {
            let media_id: String?
            let media_info: FXMediaInfo?
        }
        struct FXMediaInfo: Decodable {
            let __typename: String?
            let original_img_url: String?
            let preview_image: FXPreviewImage?
            let variants: [FXVideoVariant]?
        }
        struct FXPreviewImage: Decodable {
            let original_img_url: String?
        }
        struct FXVideoVariant: Decodable {
            let bit_rate: Int?
            let content_type: String?
            let url: String?
        }

        var request = URLRequest(url: apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("ReaderPod/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        guard let (data, response) = try? await ResilientHTTPClient.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(FXResponse.self, from: data),
              let tweet = decoded.tweet else {
            return nil
        }

        let authorName: String = {
            if let name = tweet.author?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return name
            }
            if let handle = tweet.author?.screen_name?.trimmingCharacters(in: .whitespacesAndNewlines), !handle.isEmpty {
                return "@\(handle)"
            }
            return "X"
        }()
        let authorAvatarURL = tweet.author?.avatar_url.flatMap(URL.init(string:))

        func bestMP4URL(from variants: [FXVideoVariant]?) -> String? {
            let mp4s = (variants ?? []).filter {
                $0.content_type?.lowercased() == "video/mp4" && ($0.url?.isEmpty == false)
            }
            if let ideal = mp4s
                .filter({ ($0.bit_rate ?? 0) <= 12_000_000 })
                .max(by: { ($0.bit_rate ?? 0) < ($1.bit_rate ?? 0) })?.url {
                return ideal
            }
            return mp4s.max(by: { ($0.bit_rate ?? 0) < ($1.bit_rate ?? 0) })?.url
        }

        // Case A: X Long Article (`tweet.article`)
        if let article = tweet.article {
            let title = article.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "X Article"
            let coverURLString = article.cover_media?.media_info?.original_img_url
            let heroURL = coverURLString.flatMap(URL.init(string:))

            var mediaLookup: [String: FXMediaInfo] = [:]
            for entity in article.media_entities ?? [] {
                if let id = entity.media_id, let info = entity.media_info {
                    mediaLookup[id] = info
                }
            }
            var entityLookup: [String: FXEntityValue] = [:]
            for entry in article.content?.entityMap ?? [] {
                if let key = entry.key, let val = entry.value {
                    entityLookup[key] = val
                }
            }

            func extractEmbeddedTweetID(from data: FXEntityData?) -> String? {
                if let tid = data?.tweetId?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
                    return tid
                }
                if let tid = data?.tweet_id?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
                    return tid
                }
                if let rawURL = data?.url, let parsed = URL(string: rawURL) {
                    let parts = parsed.pathComponents.filter { $0 != "/" && !$0.isEmpty }
                    if let idx = parts.firstIndex(where: { $0.lowercased() == "status" || $0.lowercased() == "statuses" }),
                       idx + 1 < parts.count,
                       parts[idx + 1].allSatisfy(\.isNumber) {
                        return parts[idx + 1]
                    }
                }
                return nil
            }

            var referencedTweetIDs: [String] = []
            for draft in article.content?.blocks ?? [] where (draft.type ?? "").lowercased() == "atomic" {
                for range in draft.entityRanges ?? [] {
                    guard let key = range.key,
                          let entity = entityLookup[String(key)],
                          (entity.type ?? "").uppercased() == "TWEET",
                          let tid = extractEmbeddedTweetID(from: entity.data),
                          !referencedTweetIDs.contains(tid) else { continue }
                    referencedTweetIDs.append(tid)
                }
            }

            var resolvedTweets: [String: EmbeddedTweetPayload] = [:]
            if !referencedTweetIDs.isEmpty {
                resolvedTweets = await fetchEmbeddedTweets(ids: referencedTweetIDs)
            }

            var blocks: [ContentBlock] = []
            func appendBlock(
                type: String,
                level: Int? = nil,
                text: String,
                mediaRef: String? = nil,
                richSpans: [RichSpan]? = nil
            ) {
                let pos = blocks.count
                let locatorSeed = !text.isEmpty ? text : (mediaRef ?? "\(type)-\(pos)")
                blocks.append(
                    ContentBlock(
                        locatorID: LocatorBuilder.blockLocator(position: pos, plainText: locatorSeed),
                        position: pos,
                        blockType: type,
                        level: level,
                        plainText: text,
                        mediaRef: mediaRef,
                        richSpans: richSpans
                    )
                )
            }

            if let coverURLString, !coverURLString.isEmpty {
                appendBlock(type: "cover", text: "", mediaRef: coverURLString)
            }

            for draft in article.content?.blocks ?? [] {
                let rawType = (draft.type ?? "unstyled").lowercased()
                let rawText = draft.text ?? ""

                if rawType == "atomic" {
                    for range in draft.entityRanges ?? [] {
                        guard let key = range.key,
                              let entity = entityLookup[String(key)] else { continue }
                        let entityType = (entity.type ?? "").uppercased()
                        if entityType == "MEDIA" {
                            for mediaItem in entity.data?.mediaItems ?? [] {
                                guard let mediaID = mediaItem.mediaId,
                                      let info = mediaLookup[mediaID] else { continue }
                                let typename = info.__typename ?? ""
                                if typename == "ApiVideo" || typename == "ApiGif",
                                   let mp4 = bestMP4URL(from: info.variants) {
                                    let poster = info.preview_image?.original_img_url ?? ""
                                    appendBlock(type: "video", text: poster, mediaRef: mp4)
                                } else if let imgURL = info.original_img_url ?? info.preview_image?.original_img_url {
                                    appendBlock(type: "image", text: "", mediaRef: imgURL)
                                }
                            }
                        } else if entityType == "TWEET",
                                  let tid = extractEmbeddedTweetID(from: entity.data) {
                            let payload = resolvedTweets[tid] ?? EmbeddedTweetPayload(
                                tweetID: tid,
                                authorName: authorName,
                                screenName: tweet.author?.screen_name ?? "x",
                                avatarURL: tweet.author?.avatar_url,
                                text: "View post on X",
                                createdTimestamp: nil,
                                imageURLs: [],
                                videoURL: nil,
                                videoPosterURL: nil,
                                tweetURL: "https://x.com/i/status/\(tid)",
                                schemaVersion: 3
                            )
                            appendBlock(
                                type: "tweet",
                                text: payload.text,
                                mediaRef: payload.encodedJSONString()
                            )
                        } else if entityType == "DIVIDER" {
                            appendBlock(type: "divider", text: "")
                        } else if entityType == "MARKDOWN",
                                  let md = entity.data?.markdown?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !md.isEmpty {
                            let projected = MarkdownBlockProjector.project(markdown: md)
                            for projectedBlock in projected.blocks {
                                appendBlock(
                                    type: projectedBlock.blockType,
                                    level: projectedBlock.level,
                                    text: projectedBlock.plainText,
                                    mediaRef: projectedBlock.mediaRef,
                                    richSpans: projectedBlock.richSpans
                                )
                            }
                        }
                    }
                    continue
                }

                let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }

                switch rawType {
                case "header-one":
                    appendBlock(type: "heading", level: 1, text: trimmed)
                case "header-two":
                    appendBlock(type: "heading", level: 2, text: trimmed)
                case "header-three":
                    appendBlock(type: "heading", level: 3, text: trimmed)
                case "unordered-list-item", "ordered-list-item":
                    appendBlock(type: "list_item", text: trimmed)
                case "blockquote":
                    appendBlock(type: "blockquote", text: trimmed)
                case "code-block":
                    appendBlock(type: "code", text: trimmed)
                default:
                    // Preserve intentional line breaks inside unstyled Draft.js blocks as separate paragraphs
                    let subParagraphs = rawText
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    for para in subParagraphs {
                        appendBlock(type: "paragraph", text: para)
                    }
                }
            }

            let wordCount = blocks
                .filter { $0.blockType != "image" && $0.blockType != "video" }
                .reduce(0) { $0 + $1.plainText.split(whereSeparator: \.isWhitespace).count }
            let summary = article.preview_text?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? blocks.first(where: { $0.blockType == "paragraph" })?.plainText
                ?? title

            let articlePublishedAt: Date? = {
                if let iso = article.created_at {
                    if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(iso) { return parsed }
                    if let parsed = try? Date.ISO8601FormatStyle().parse(iso) { return parsed }
                }
                return tweet.created_timestamp.map { Date(timeIntervalSince1970: $0) }
            }()

            return ExtractedWebArticle(
                title: title,
                authors: [authorName],
                summary: summary,
                heroImageURL: heroURL,
                blocks: blocks,
                estimatedReadingMinutes: Int(ceil(Double(wordCount) / 225.0)),
                audioStreamURL: nil,
                isPodcast: false,
                authorAvatarURL: authorAvatarURL,
                publishedAt: articlePublishedAt
            )
        }

        // Case B: Regular X Post / Thread
        let fullText = tweet.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let paragraphs = fullText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var blocks: [ContentBlock] = []
        for para in paragraphs {
            let pos = blocks.count
            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: pos, plainText: para),
                    position: pos,
                    blockType: "paragraph",
                    plainText: para
                )
            )
        }
        var heroURL: URL?
        for photo in tweet.media?.photos ?? [] {
            guard let img = photo.url, !img.isEmpty else { continue }
            if heroURL == nil { heroURL = URL(string: img) }
            let pos = blocks.count
            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: pos, plainText: img),
                    position: pos,
                    blockType: "image",
                    plainText: photo.altText ?? "",
                    mediaRef: img
                )
            )
        }
        for video in tweet.media?.videos ?? [] {
            guard let mp4 = video.url, !mp4.isEmpty else { continue }
            if heroURL == nil, let thumb = video.thumbnail_url { heroURL = URL(string: thumb) }
            let pos = blocks.count
            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: pos, plainText: mp4),
                    position: pos,
                    blockType: "video",
                    plainText: video.thumbnail_url ?? "",
                    mediaRef: mp4
                )
            )
        }
        if let quote = tweet.quote, let qText = quote.text?.trimmingCharacters(in: .whitespacesAndNewlines), !qText.isEmpty {
            let qID = quote.id ?? "\(statusID)-quote"
            let qHandle = quote.author?.screen_name ?? "x"
            let qPayload = EmbeddedTweetPayload(
                tweetID: qID,
                authorName: quote.author?.name ?? "@\(qHandle)",
                screenName: qHandle,
                avatarURL: quote.author?.avatar_url,
                text: qText,
                createdTimestamp: quote.created_timestamp,
                imageURLs: (quote.media?.photos ?? []).compactMap(\.url),
                videoURL: quote.media?.videos?.first?.url,
                videoPosterURL: quote.media?.videos?.first?.thumbnail_url,
                tweetURL: quote.url ?? "https://x.com/\(qHandle)/status/\(qID)",
                schemaVersion: 3
            )
            let pos = blocks.count
            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: pos, plainText: qText),
                    position: pos,
                    blockType: "tweet",
                    plainText: qText,
                    mediaRef: qPayload.encodedJSONString()
                )
            )
        }
        guard !blocks.isEmpty else { return nil }

        let titleCandidate = paragraphs.first ?? String(localized: "Post by \(authorName)")
        let cleanTitle = titleCandidate.count > 90
            ? String(titleCandidate.prefix(87)) + "…"
            : titleCandidate
        let wordCount = fullText.split(whereSeparator: \.isWhitespace).count

        return ExtractedWebArticle(
            title: cleanTitle,
            authors: [authorName],
            summary: paragraphs.first ?? cleanTitle,
            heroImageURL: heroURL,
            blocks: blocks,
            estimatedReadingMinutes: Int(ceil(Double(wordCount) / 225.0)),
            audioStreamURL: nil,
            isPodcast: false,
            authorAvatarURL: authorAvatarURL,
            publishedAt: tweet.created_timestamp.map { Date(timeIntervalSince1970: $0) }
        )
    }

    /// Returns `true` when `block` is an embedded X tweet block that fell back to the
    /// `"View post on X"` placeholder copy instead of hydrated tweet content.
    public static func isPlaceholderTweetBlock(_ block: ContentBlock) -> Bool {
        guard block.blockType == "tweet" else { return false }
        if block.plainText.trimmingCharacters(in: .whitespacesAndNewlines) == "View post on X" {
            return true
        }
        if let payload = EmbeddedTweetPayload.decode(from: block.mediaRef),
           payload.text.trimmingCharacters(in: .whitespacesAndNewlines) == "View post on X" {
            return true
        }
        return false
    }

    /// Returns `true` if any block in `blocks` is an unhydrated `"View post on X"` tweet placeholder.
    public static func hasPlaceholderTweetBlocks(_ blocks: [ContentBlock]) -> Bool {
        blocks.contains(where: isPlaceholderTweetBlock)
    }

    /// Self-healing re-hydration for already-saved articles: detects any `"tweet"` blocks
    /// stuck on the `"View post on X"` placeholder, fetches their real payloads with bounded
    /// concurrency + fallback, and returns updated blocks preserving original `locatorID` and `position`.
    public static func rehydratePlaceholderTweetBlocks(_ blocks: [ContentBlock]) async -> [ContentBlock] {
        var placeholderIDs: [String] = []
        var seen = Set<String>()
        for block in blocks where isPlaceholderTweetBlock(block) {
            if let tid = placeholderTweetID(for: block), seen.insert(tid).inserted {
                placeholderIDs.append(tid)
            }
        }
        guard !placeholderIDs.isEmpty else { return blocks }

        let resolved = await fetchEmbeddedTweets(ids: placeholderIDs)
        guard !resolved.isEmpty else { return blocks }

        return blocks.map { block in
            guard isPlaceholderTweetBlock(block),
                  let tid = placeholderTweetID(for: block),
                  let hydrated = resolved[tid] else {
                return block
            }
            return ContentBlock(
                locatorID: block.locatorID,
                position: block.position,
                blockType: "tweet",
                level: block.level,
                plainText: hydrated.text,
                mediaRef: hydrated.encodedJSONString()
            )
        }
    }

    private static func placeholderTweetID(for block: ContentBlock) -> String? {
        guard let payload = EmbeddedTweetPayload.decode(from: block.mediaRef) else { return nil }
        let directID = payload.tweetID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !directID.isEmpty, directID.allSatisfy(\.isNumber) {
            return directID
        }
        if let parsed = URL(string: payload.tweetURL) {
            let parts = parsed.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if let idx = parts.firstIndex(where: { $0.lowercased() == "status" || $0.lowercased() == "statuses" }),
               idx + 1 < parts.count,
               parts[idx + 1].allSatisfy(\.isNumber) {
                return parts[idx + 1]
            }
        }
        return directID.isEmpty ? nil : directID
    }

    private static func hasUsableTweetContent(_ payload: EmbeddedTweetPayload) -> Bool {
        let trimmedText = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty && trimmedText != "View post on X" {
            return true
        }
        return !payload.imageURLs.isEmpty || payload.videoURL != nil || payload.quotedTweet != nil
    }

    private static func fetchEmbeddedTweetData(
        from url: URL,
        cachePolicy: URLRequest.CachePolicy,
        timeout: TimeInterval = 15
    ) async throws -> (Data, URLResponse) {
        var req = URLRequest(url: url, cachePolicy: cachePolicy, timeoutInterval: timeout)
        req.setValue("ReaderPod/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await ResilientHTTPClient.shared.data(for: req)
    }

    private static func fetchSingleEmbeddedTweetViaFX(tid: String) async -> EmbeddedTweetPayload? {
        struct MiniFXResponse: Decodable {
            let tweet: MiniFXTweet?
        }
        struct MiniFXTweet: Decodable {
            let id: String?
            let url: String?
            let text: String?
            let created_timestamp: Double?
            let author: MiniFXAuthor?
            let media: MiniFXMedia?
            let quote: MiniFXQuotedTweet?
        }
        struct MiniFXQuotedTweet: Decodable {
            let id: String?
            let url: String?
            let text: String?
            let created_timestamp: Double?
            let author: MiniFXAuthor?
            let media: MiniFXMedia?
            let article: MiniFXArticlePreview?
        }
        struct MiniFXArticlePreview: Decodable {
            let title: String?
            let preview_text: String?
            let cover_media: MiniFXCoverMedia?
        }
        struct MiniFXCoverMedia: Decodable {
            let media_info: MiniFXCoverInfo?
        }
        struct MiniFXCoverInfo: Decodable {
            let original_img_url: String?
        }
        struct MiniFXAuthor: Decodable {
            let name: String?
            let screen_name: String?
            let avatar_url: String?
        }
        struct MiniFXMedia: Decodable {
            let photos: [MiniFXPhoto]?
            let videos: [MiniFXVideo]?
        }
        struct MiniFXPhoto: Decodable {
            let url: String?
        }
        struct MiniFXVideo: Decodable {
            let url: String?
            let thumbnail_url: String?
        }

        guard let apiURL = URL(string: "https://api.fxtwitter.com/i/status/\(tid)") else {
            return nil
        }

        for attempt in 0..<2 {
            let cachePolicy: URLRequest.CachePolicy = attempt == 0 ? .returnCacheDataElseLoad : .reloadIgnoringLocalCacheData
            do {
                let (data, resp) = try await fetchEmbeddedTweetData(from: apiURL, cachePolicy: cachePolicy)
                guard let http = resp as? HTTPURLResponse else {
                    if attempt == 0 {
                        try? await Task.sleep(for: .milliseconds(350))
                        continue
                    }
                    return nil
                }
                if http.statusCode == 429 || (500...599).contains(http.statusCode) {
                    if attempt == 0 {
                        try? await Task.sleep(for: .milliseconds(350))
                        continue
                    }
                    return nil
                }
                guard (200...299).contains(http.statusCode),
                      let decoded = try? JSONDecoder().decode(MiniFXResponse.self, from: data),
                      let tw = decoded.tweet else {
                    return nil
                }
                let handle = tw.author?.screen_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "x"
                let name = tw.author?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayName = (name?.isEmpty == false) ? name! : "@\(handle)"
                let text = tw.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let photos = (tw.media?.photos ?? []).compactMap(\.url).filter { !$0.isEmpty }
                let firstVideo = tw.media?.videos?.first
                let nestedQuote: EmbeddedQuotedTweet? = tw.quote.flatMap { q in
                    let qHandle = q.author?.screen_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "x"
                    let qNameRaw = q.author?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let qName = (qNameRaw?.isEmpty == false) ? qNameRaw! : "@\(qHandle)"
                    let rawQText = q.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let qArticleTitle = q.article?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let qArticlePreview = q.article?.preview_text?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let qArticleCover = q.article?.cover_media?.media_info?.original_img_url
                    let qText: String = {
                        if qArticleTitle?.isEmpty == false,
                           rawQText.contains("x.com/i/article/") {
                            return ""
                        }
                        return rawQText
                    }()
                    let qPhotos = (q.media?.photos ?? []).compactMap(\.url).filter { !$0.isEmpty }
                    let qVideo = q.media?.videos?.first
                    guard !qText.isEmpty || !qPhotos.isEmpty || qVideo?.url != nil || qArticleTitle?.isEmpty == false else {
                        return nil
                    }
                    let qID = q.id ?? "\(tid)-quote"
                    return EmbeddedQuotedTweet(
                        tweetID: qID,
                        authorName: qName,
                        screenName: qHandle,
                        avatarURL: q.author?.avatar_url,
                        text: qText,
                        createdTimestamp: q.created_timestamp,
                        imageURLs: qPhotos,
                        videoURL: qVideo?.url,
                        videoPosterURL: qVideo?.thumbnail_url,
                        tweetURL: q.url ?? "https://x.com/\(qHandle)/status/\(qID)",
                        articleTitle: qArticleTitle,
                        articlePreview: qArticlePreview,
                        articleCoverURL: qArticleCover
                    )
                }
                let payload = EmbeddedTweetPayload(
                    tweetID: tw.id ?? tid,
                    authorName: displayName,
                    screenName: handle,
                    avatarURL: tw.author?.avatar_url,
                    text: text,
                    createdTimestamp: tw.created_timestamp,
                    imageURLs: photos,
                    videoURL: firstVideo?.url,
                    videoPosterURL: firstVideo?.thumbnail_url,
                    tweetURL: tw.url ?? "https://x.com/\(handle)/status/\(tid)",
                    quotedTweet: nestedQuote,
                    schemaVersion: 3
                )
                return hasUsableTweetContent(payload) ? payload : nil
            } catch {
                if attempt == 0 {
                    try? await Task.sleep(for: .milliseconds(350))
                    continue
                }
                return nil
            }
        }
        return nil
    }

    private static func fetchSingleEmbeddedTweetViaVX(tid: String) async -> EmbeddedTweetPayload? {
        struct MiniVXMediaItem: Decodable {
            let type: String?
            let url: String?
            let thumbnail_url: String?
        }
        struct MiniVXResponse: Decodable {
            let tweetID: String?
            let text: String?
            let user_name: String?
            let user_screen_name: String?
            let user_profile_image_url: String?
            let mediaURLs: [String]?
            let media_extended: [MiniVXMediaItem]?
            let tweetURL: String?
            let date_epoch: Double?
        }

        guard let apiURL = URL(string: "https://api.vxtwitter.com/i/status/\(tid)") else {
            return nil
        }
        guard let (data, resp) = try? await fetchEmbeddedTweetData(from: apiURL, cachePolicy: .returnCacheDataElseLoad),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(MiniVXResponse.self, from: data) else {
            return nil
        }

        let handleRaw = decoded.user_screen_name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let handle = (handleRaw?.isEmpty == false) ? handleRaw! : "x"
        let nameRaw = decoded.user_name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (nameRaw?.isEmpty == false) ? nameRaw! : "@\(handle)"
        let text = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let extended = decoded.media_extended ?? []
        let videoItem = extended.first {
            let kind = $0.type?.lowercased()
            return (kind == "video" || kind == "gif") && ($0.url?.isEmpty == false)
        }
        var imageURLs = extended
            .filter { ($0.type?.lowercased() ?? "image") == "image" }
            .compactMap(\.url)
            .filter { !$0.isEmpty }
        var videoURL = videoItem?.url
        let videoPosterURL = videoItem?.thumbnail_url

        if imageURLs.isEmpty && videoURL == nil {
            for mediaURL in decoded.mediaURLs ?? [] where !mediaURL.isEmpty {
                if mediaURL.lowercased().contains(".mp4") {
                    if videoURL == nil {
                        videoURL = mediaURL
                    }
                } else {
                    imageURLs.append(mediaURL)
                }
            }
        }

        let resolvedTweetID = decoded.tweetID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTweetID = (resolvedTweetID?.isEmpty == false) ? resolvedTweetID! : tid
        let resolvedURL = decoded.tweetURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTweetURL = (resolvedURL?.isEmpty == false) ? resolvedURL! : "https://x.com/\(handle)/status/\(finalTweetID)"

        let payload = EmbeddedTweetPayload(
            tweetID: finalTweetID,
            authorName: displayName,
            screenName: handle,
            avatarURL: decoded.user_profile_image_url,
            text: text,
            createdTimestamp: decoded.date_epoch,
            imageURLs: imageURLs,
            videoURL: videoURL,
            videoPosterURL: videoPosterURL,
            tweetURL: finalTweetURL,
            quotedTweet: nil,
            schemaVersion: 3
        )
        return hasUsableTweetContent(payload) ? payload : nil
    }

    private static func fetchSingleEmbeddedTweet(tid: String) async -> EmbeddedTweetPayload? {
        if let fxPayload = await fetchSingleEmbeddedTweetViaFX(tid: tid) {
            return fxPayload
        }
        return await fetchSingleEmbeddedTweetViaVX(tid: tid)
    }

    private static func fetchEmbeddedTweets(ids: [String]) async -> [String: EmbeddedTweetPayload] {
        let cappedIDs = Array(ids.prefix(40))
        guard !cappedIDs.isEmpty else { return [:] }
        let maxConcurrency = 3

        return await withTaskGroup(of: (String, EmbeddedTweetPayload?).self) { group in
            var nextIndex = 0
            let initialCount = min(maxConcurrency, cappedIDs.count)
            while nextIndex < initialCount {
                let tid = cappedIDs[nextIndex]
                nextIndex += 1
                group.addTask {
                    (tid, await fetchSingleEmbeddedTweet(tid: tid))
                }
            }

            var result: [String: EmbeddedTweetPayload] = [:]
            while let (tid, payload) = await group.next() {
                if let payload {
                    result[tid] = payload
                }
                if nextIndex < cappedIDs.count {
                    let nextID = cappedIDs[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        (nextID, await fetchSingleEmbeddedTweet(tid: nextID))
                    }
                }
            }
            return result
        }
    }

    /// Resolves an Apple Podcasts URL (`podcasts.apple.com/.../id<showID>?i=<episodeID>`) via Apple's
    /// official public iTunes Lookup API so we get the real episode title, show/artist name, artwork,
    /// direct playable MP3/M4A `episodeUrl`, duration, and episode show notes.
    static func extractApplePodcast(url: URL, lookupClient: ResilientHTTPClient = .shared) async -> ExtractedWebArticle? {
        guard let showID = url.pathComponents.reversed().first(where: {
            $0.lowercased().hasPrefix("id") && $0.dropFirst(2).allSatisfy(\.isNumber) && $0.count > 2
        }).map({ String($0.dropFirst(2)) }) else {
            return nil
        }
        let requestedEpisodeID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "i" })?
            .value

        guard let lookupURL = URL(string: "https://itunes.apple.com/lookup?id=\(showID)&entity=podcastEpisode&limit=50") else {
            return nil
        }

        struct ITunesLookupResponse: Decodable {
            let results: [ITunesItem]
        }
        struct ITunesItem: Decodable {
            let wrapperType: String?
            let kind: String?
            let trackId: Int?
            let collectionName: String?
            let trackName: String?
            let artistName: String?
            let description: String?
            let shortDescription: String?
            let episodeUrl: String?
            let feedUrl: String?
            let artworkUrl600: String?
            let trackTimeMillis: Int?
            let releaseDate: String?
        }

        do {
            var request = URLRequest(url: lookupURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.httpMethod = "GET"
            let (data, response) = try await lookupClient.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(ITunesLookupResponse.self, from: data)
            let show = decoded.results.first(where: { $0.wrapperType == "track" || $0.kind == "podcast" })
            let episodes = decoded.results.filter { $0.wrapperType == "podcastEpisode" }
            var targetEpisode: ITunesItem?
            if let reqID = requestedEpisodeID.flatMap(Int.init) {
                if let exact = episodes.first(where: { $0.trackId == reqID }) {
                    targetEpisode = exact
                } else if let directLookupURL = URL(string: "https://itunes.apple.com/lookup?id=\(reqID)") {
                    var epReq = URLRequest(url: directLookupURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                    epReq.httpMethod = "GET"
                    if let (epData, epResp) = try? await lookupClient.data(for: epReq),
                       let epHTTP = epResp as? HTTPURLResponse,
                       (200...299).contains(epHTTP.statusCode),
                       let epDecoded = try? JSONDecoder().decode(ITunesLookupResponse.self, from: epData) {
                        targetEpisode = epDecoded.results.first(where: { $0.trackId == reqID || $0.wrapperType == "podcastEpisode" })
                            ?? epDecoded.results.first
                    }
                }
            }
            if targetEpisode == nil && requestedEpisodeID == nil {
                targetEpisode = episodes.first
            }

            let resolvedTitle = targetEpisode?.trackName
                ?? show?.collectionName
                ?? cleanFallbackTitle(for: url)
            let author = show?.artistName ?? show?.collectionName ?? "Apple Podcasts"
            let rawDescription = (targetEpisode?.description ?? targetEpisode?.shortDescription ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let paragraphs = rawDescription
                .components(separatedBy: CharacterSet.newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            var blocks: [ContentBlock] = []
            // 1. Fetch official Podcasting 2.0 <podcast:transcript> (WebVTT / SRT / plain text) from the show's RSS feed!
            if let feedURL = show?.feedUrl.flatMap(URL.init(string:)) {
                let transcriptBlocks = await fetchRSSTranscriptBlocks(
                    feedURL: feedURL,
                    episodeAudioURL: targetEpisode?.episodeUrl,
                    episodeTitle: resolvedTitle
                )
                if !transcriptBlocks.isEmpty {
                    blocks = transcriptBlocks
                }
            }

            // 2. Fallback to episode description paragraphs if RSS feed has no <podcast:transcript>
            if blocks.isEmpty {
                for (idx, para) in paragraphs.prefix(40).enumerated() {
                    blocks.append(
                        ContentBlock(
                            locatorID: LocatorBuilder.blockLocator(position: idx, plainText: para),
                            position: idx,
                            blockType: "paragraph",
                            plainText: para
                        )
                    )
                }
            }
            if blocks.isEmpty {
                let fallback = "\(resolvedTitle) — \(author)"
                blocks = [
                    ContentBlock(
                        locatorID: LocatorBuilder.blockLocator(position: 0, plainText: fallback),
                        position: 0,
                        blockType: "paragraph",
                        plainText: fallback
                    )
                ]
            }

            let durationMinutes: Int = {
                if let ms = targetEpisode?.trackTimeMillis, ms > 0 {
                    return Int(ceil(Double(ms) / 60_000))
                }
                return 0
            }()
            let audioURL = targetEpisode?.episodeUrl.flatMap(URL.init(string:))
            let artworkURL = (targetEpisode?.artworkUrl600 ?? show?.artworkUrl600).flatMap(URL.init(string:))
            let feedURL = show?.feedUrl.flatMap(URL.init(string:))

            let releaseDate: Date? = {
                guard let raw = targetEpisode?.releaseDate ?? show?.releaseDate else { return nil }
                if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) { return parsed }
                return try? Date.ISO8601FormatStyle().parse(raw)
            }()

            return ExtractedWebArticle(
                title: resolvedTitle,
                authors: [author],
                summary: paragraphs.first ?? "\(resolvedTitle) — \(author)",
                heroImageURL: artworkURL,
                blocks: blocks,
                estimatedReadingMinutes: durationMinutes,
                audioStreamURL: audioURL,
                isPodcast: true,
                discoveredFeedURL: feedURL,
                authorAvatarURL: artworkURL,
                publishedAt: releaseDate
            )
        } catch {
            logger.error("Apple Podcasts iTunes lookup failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Looks up the real podcast show/episode cover artwork (`artworkUrl600`) from iTunes
    /// using either the Apple Podcasts collection ID in `canonicalURL` or a title/author search.
    public static func fetchPodcastArtworkURL(
        title: String,
        author: String,
        canonicalURL: String
    ) async -> URL? {
        struct LookupResponse: Decodable {
            struct Item: Decodable {
                let trackName: String?
                let collectionName: String?
                let artistName: String?
                let artworkUrl600: String?
                let artworkUrl100: String?
            }
            let results: [Item]
        }

        // 1. If canonicalURL has an Apple Podcasts collection id (`id1234567890`), look up directly
        if let match = canonicalURL.firstMatch(of: /id(\d{6,})/) {
            let collectionID = String(match.output.1)
            if let lookupURL = URL(string: "https://itunes.apple.com/lookup?id=\(collectionID)&entity=podcast") {
                var request = URLRequest(url: lookupURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                request.httpMethod = "GET"
                if let (data, response) = try? await ResilientHTTPClient.shared.data(for: request),
                   let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   let decoded = try? JSONDecoder().decode(LookupResponse.self, from: data),
                   let raw = decoded.results.first?.artworkUrl600 ?? decoded.results.first?.artworkUrl100,
                   let url = URL(string: raw) {
                    return url
                }
            }
        }

        // 2. Search iTunes by episode title + author (ignoring generic domain authors like podcasts.apple.com)
        let cleanAuthor = author.contains(".") ? "" : author
        let episodeQuery = "\(title) \(cleanAuthor)"
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if !episodeQuery.isEmpty,
           let searchURL = URL(string: "https://itunes.apple.com/search?term=\(episodeQuery)&entity=podcastEpisode&limit=5") {
            var request = URLRequest(url: searchURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.httpMethod = "GET"
            if let (data, response) = try? await ResilientHTTPClient.shared.data(for: request),
               let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let decoded = try? JSONDecoder().decode(LookupResponse.self, from: data) {
                let lowerTitle = title.lowercased()
                let best = decoded.results.first(where: {
                    ($0.trackName?.lowercased().contains(String(lowerTitle.prefix(20))) == true)
                }) ?? decoded.results.first
                if let raw = best?.artworkUrl600 ?? best?.artworkUrl100, let url = URL(string: raw) {
                    return url
                }
            }
        }

        // 3. Fallback: search iTunes by show/author name
        let showTerm = (!cleanAuthor.isEmpty ? cleanAuthor : title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if !showTerm.isEmpty,
           let showURL = URL(string: "https://itunes.apple.com/search?term=\(showTerm)&entity=podcast&limit=3") {
            var request = URLRequest(url: showURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.httpMethod = "GET"
            if let (data, response) = try? await ResilientHTTPClient.shared.data(for: request),
               let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let decoded = try? JSONDecoder().decode(LookupResponse.self, from: data),
               let raw = decoded.results.first?.artworkUrl600 ?? decoded.results.first?.artworkUrl100,
               let url = URL(string: raw) {
                return url
            }
        }
        return nil
    }

    /// Fallback for already-saved podcast items whose URL was replaced by a direct .mp3 enclosure:
    /// searches iTunes by episode title + author to locate `feedUrl` and download the full RSS transcript.
    public static func fetchPodcastTranscriptBySearch(title: String, author: String) async -> [ContentBlock] {
        let query = "\(title) \(author)"
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        guard !query.isEmpty,
              let searchURL = URL(string: "https://itunes.apple.com/search?term=\(query)&entity=podcastEpisode&limit=5") else {
            return []
        }
        struct SearchResp: Decodable {
            let results: [SearchItem]
        }
        struct SearchItem: Decodable {
            let trackName: String?
            let episodeUrl: String?
            let feedUrl: String?
        }
        do {
            var searchRequest = URLRequest(url: searchURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            searchRequest.httpMethod = "GET"
            let (data, response) = try await ResilientHTTPClient.shared.data(for: searchRequest)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
            let decoded = try JSONDecoder().decode(SearchResp.self, from: data)
            for item in decoded.results {
                if let feedStr = item.feedUrl, let feedURL = URL(string: feedStr) {
                    let blocks = await fetchRSSTranscriptBlocks(
                        feedURL: feedURL,
                        episodeAudioURL: item.episodeUrl,
                        episodeTitle: item.trackName ?? title
                    )
                    if !blocks.isEmpty {
                        return blocks
                    }
                }
            }
        } catch {
            logger.error("Podcast transcript search failed: \(error.localizedDescription, privacy: .public)")
        }
        return []
    }

    /// Fetches a podcast RSS feed, locates the matching `<item>`, extracts `<podcast:transcript url="..."/>`
    /// (WebVTT / SRT / plain text), and parses it into clean grouped `ContentBlock` paragraphs.
    private static func fetchRSSTranscriptBlocks(
        feedURL: URL,
        episodeAudioURL: String?,
        episodeTitle: String
    ) async -> [ContentBlock] {
        do {
            var req = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            req.httpMethod = "GET"
            let (data, response) = try await ResilientHTTPClient.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let xml = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                return []
            }

            // Split RSS into <item>...</item> chunks and find the best match for this episode
            let rawItems = xml.components(separatedBy: "<item>").dropFirst()
            let normalizedTitleWords = Set(
                episodeTitle.lowercased()
                    .components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { $0.count >= 4 }
            )

            var bestChunk: String?
            var bestScore = -1
            var exactAudioMatch = false
            for chunk in rawItems.prefix(80) {
                let itemXML = chunk.components(separatedBy: "</item>").first ?? chunk
                if let audio = episodeAudioURL, !audio.isEmpty, itemXML.contains(audio) {
                    bestChunk = itemXML
                    exactAudioMatch = true
                    break
                }
                let lowerXML = itemXML.lowercased()
                let overlap = normalizedTitleWords.reduce(0) { $0 + (lowerXML.contains($1) ? 1 : 0) }
                if overlap > bestScore {
                    bestScore = overlap
                    bestChunk = itemXML
                }
            }

            guard exactAudioMatch || bestScore >= 2,
                  let matchedXML = bestChunk,
                  let transcriptURL = extractPodcastTranscriptURL(from: matchedXML) else {
                return []
            }

            var tReq = URLRequest(url: transcriptURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            tReq.httpMethod = "GET"
            let (tData, tResp) = try await ResilientHTTPClient.shared.data(for: tReq)
            guard let tHTTP = tResp as? HTTPURLResponse, (200...299).contains(tHTTP.statusCode),
                  let vttText = String(data: tData, encoding: .utf8) else {
                return []
            }

            return parseWebVTTOrSRTToBlocks(vttText)
        } catch {
            logger.error("RSS transcript fetch failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    private static func extractPodcastTranscriptURL(from itemXML: String) -> URL? {
        let regex = #/<podcast:transcript[^>]*url\s*=\s*["']([^"']+)["'][^>]*>/#.ignoresCase()
        var fallbackURL: URL?
        for match in itemXML.matches(of: regex) {
            let rawURL = String(match.output.1).replacingOccurrences(of: "&amp;", with: "&")
            guard let url = URL(string: rawURL) else { continue }
            let tag = String(match.output.0).lowercased()
            if tag.contains("vtt") || tag.contains("srt") || tag.contains("text/plain") {
                return url
            }
            if fallbackURL == nil { fallbackURL = url }
        }
        return fallbackURL
    }

    /// Parses WebVTT or SRT into readable grouped paragraphs (every ~4 cues or ~420 chars)
    /// prefixed with crisp `[MM:SS]` timestamps so they read effortlessly in ArticleReaderView.
    private static func parseWebVTTOrSRTToBlocks(_ raw: String) -> [ContentBlock] {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var cues: [(timestamp: String, text: String)] = []
        var currentTimestamp: String?
        var currentBuffer: [String] = []

        func flushCue() {
            let joined = currentBuffer
                .joined(separator: " ")
                .replacing(/<v\s+([^>]+)>/, with: { "\($0.output.1): " })
                .replacing(/<[^>]+>/, with: "")
                .replacing(/\s+/, with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                cues.append((currentTimestamp ?? "00:00", joined))
            }
            currentBuffer.removeAll()
        }

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                flushCue()
                continue
            }
            if line == "WEBVTT" || line.hasPrefix("NOTE") || line.hasPrefix("STYLE") {
                continue
            }
            if line.allSatisfy(\.isNumber) && currentBuffer.isEmpty {
                continue
            }
            if line.contains("-->") {
                flushCue()
                let startPart = line.components(separatedBy: "-->").first?.trimmingCharacters(in: .whitespaces) ?? "00:00"
                currentTimestamp = formatShortTimestamp(startPart)
                continue
            }
            currentBuffer.append(line)
        }
        flushCue()

        guard !cues.isEmpty else { return [] }

        // Group cues into comfortable reading paragraphs (~3-4 cues / ~450 chars)
        var blocks: [ContentBlock] = []
        var groupStart = cues[0].timestamp
        var groupTexts: [String] = []
        var groupChars = 0

        func emitParagraph() {
            let body = groupTexts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return }
            let formatted = "[\(groupStart)]  \(body)"
            let idx = blocks.count
            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: idx, plainText: formatted),
                    position: idx,
                    blockType: "paragraph",
                    plainText: formatted
                )
            )
            groupTexts.removeAll()
            groupChars = 0
        }

        for cue in cues {
            if groupTexts.isEmpty {
                groupStart = cue.timestamp
            }
            groupTexts.append(cue.text)
            groupChars += cue.text.count
            if groupTexts.count >= 4 || groupChars >= 420 {
                emitParagraph()
            }
        }
        emitParagraph()
        return blocks
    }

    private static func formatShortTimestamp(_ raw: String) -> String {
        let noMillis = raw.components(separatedBy: ".").first?
            .components(separatedBy: ",").first ?? raw
        let parts = noMillis.components(separatedBy: ":")
        if parts.count == 3, parts[0] == "00" {
            return "\(parts[1]):\(parts[2])"
        }
        return noMillis
    }

    public static func isDirectAudioURL(_ url: URL) -> Bool {
        directAudioExtensions.contains(url.pathExtension.lowercased())
    }

    // MARK: - YouTube Caption Extraction

    private static func extractYouTube(url: URL) async -> ExtractedWebArticle? {
        let videoID = extractYouTubeVideoID(from: url)
        let watchURL = videoID.flatMap { URL(string: "https://www.youtube.com/watch?v=\($0)") } ?? url

        let desktopUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        var request = URLRequest(url: watchURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let html: String
        do {
            let (data, response) = try await ResilientHTTPClient.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            html = decodeText(from: data)
        } catch {
            logger.warning("YouTube watch fetch failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        guard let playerJSON = extractBalancedJSONObject(in: html, afterMarker: "ytInitialPlayerResponse =")
                ?? extractBalancedJSONObject(in: html, afterMarker: "var ytInitialPlayerResponse =")
                ?? extractBalancedJSONObject(in: html, afterMarker: "ytInitialPlayerResponse="),
              let jsonData = playerJSON.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            return nil
        }

        let videoDetails = root["videoDetails"] as? [String: Any]
        let title = (videoDetails?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? extractMetaContent(in: html, keys: ["og:title", "twitter:title"])
            ?? cleanFallbackTitle(for: url)
        let author = (videoDetails?["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "YouTube"
        let shortDescription = (videoDetails?["shortDescription"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lengthSeconds = Int((videoDetails?["lengthSeconds"] as? String) ?? "") ?? 0

        let thumbnailURL: URL? = {
            if let thumbObj = videoDetails?["thumbnail"] as? [String: Any],
               let thumbs = thumbObj["thumbnails"] as? [[String: Any]],
               let bestURLStr = thumbs.last?["url"] as? String,
               let resolved = URL(string: bestURLStr) {
                return resolved
            }
            return extractMetaContent(in: html, keys: ["og:image"]).flatMap(URL.init(string:))
        }()

        var blocks: [ContentBlock] = []
        if let captions = root["captions"] as? [String: Any],
           let renderer = captions["playerCaptionsTracklistRenderer"] as? [String: Any],
           let tracks = renderer["captionTracks"] as? [[String: Any]] {
            for candidateURL in orderedYouTubeCaptionURLs(from: tracks) {
                var capReq = URLRequest(url: candidateURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                capReq.httpMethod = "GET"
                capReq.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
                capReq.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
                if let (capData, capResp) = try? await ResilientHTTPClient.shared.data(for: capReq),
                   let capHTTP = capResp as? HTTPURLResponse,
                   (200...299).contains(capHTTP.statusCode) {
                    let captionBody = decodeText(from: capData)
                    let parsed = parseYouTubeCaptionXMLToBlocks(captionBody)
                    if !parsed.isEmpty {
                        blocks = parsed
                        break
                    }
                }
            }
        }

        if blocks.isEmpty && !shortDescription.isEmpty {
            let paras = shortDescription
                .components(separatedBy: CharacterSet.newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for (idx, para) in paras.prefix(40).enumerated() {
                blocks.append(
                    ContentBlock(
                        locatorID: LocatorBuilder.blockLocator(position: idx, plainText: para),
                        position: idx,
                        blockType: "paragraph",
                        plainText: para
                    )
                )
            }
        }

        // Return a clean metadata stub instead of nil when valid videoDetails exist without captions/description,
        // so YouTube pages never fall through to raw HTML scraping.
        if blocks.isEmpty {
            guard videoDetails != nil else { return nil }
            let resolvedVideoID = videoID ?? (videoDetails?["videoId"] as? String)
            let embedURL = resolvedVideoID.map { "https://www.youtube.com/embed/\($0)" }
            let durationVal = lengthSeconds > 0 ? lengthSeconds : nil
            let plainText = encodeVideoBlockPlainText(
                posterURL: thumbnailURL?.absoluteString,
                embedURL: embedURL,
                provider: "YouTube",
                durationSeconds: durationVal
            )
            blocks.append(
                ContentBlock(
                    locatorID: "hero-video",
                    position: 0,
                    blockType: "video",
                    level: durationVal,
                    plainText: plainText,
                    mediaRef: watchURL.absoluteString
                )
            )
        }

        let estimatedMinutes: Int = {
            if lengthSeconds > 0 {
                return max(1, Int(ceil(Double(lengthSeconds) / 60.0)))
            }
            return 0
        }()
        let cleanShortDescription: String? = {
            let firstLine = shortDescription
                .components(separatedBy: CharacterSet.newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty && !$0.lowercased().hasPrefix("http://") && !$0.lowercased().hasPrefix("https://") })
            guard let firstLine, !firstLine.isEmpty else { return nil }
            let stripped = firstLine
                .replacing(/^\[[\d:]+\]\s*/, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stripped.isEmpty else { return nil }
            if stripped.count <= 260 { return stripped }
            let endIdx = stripped.index(stripped.startIndex, offsetBy: 257)
            return String(stripped[..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }()
        let summary = cleanShortDescription ?? firstParagraphSummary(in: blocks) ?? title

        return ExtractedWebArticle(
            title: title,
            authors: author.isEmpty ? ["YouTube"] : [author],
            summary: summary,
            heroImageURL: thumbnailURL,
            blocks: blocks,
            estimatedReadingMinutes: estimatedMinutes,
            audioStreamURL: nil,
            isPodcast: false,
            discoveredFeedURL: nil,
            authorAvatarURL: nil
        )
    }

    private static func extractYouTubeVideoID(from url: URL) -> String? {
        let host = url.host?.lowercased() ?? ""
        if host == "youtu.be" || host.hasSuffix(".youtu.be") {
            return url.pathComponents.first(where: { !$0.isEmpty && $0 != "/" })
        }
        if let v = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "v" })?
            .value, !v.isEmpty {
            return v
        }
        let parts = url.pathComponents.filter { !$0.isEmpty && $0 != "/" }
        if parts.count >= 2, ["shorts", "embed", "live", "v"].contains(parts[0].lowercased()) {
            return parts[1]
        }
        return nil
    }

    private static func extractBalancedJSONObject(in text: String, afterMarker marker: String) -> String? {
        guard let markerRange = text.range(of: marker) else { return nil }
        guard let openBrace = text[markerRange.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var idx = openBrace
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(text[openBrace...idx])
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func orderedYouTubeCaptionURLs(from tracks: [[String: Any]]) -> [URL] {
        func trackURL(_ track: [String: Any]) -> URL? {
            guard let raw = track["baseUrl"] as? String else { return nil }
            let unescaped = raw
                .replacingOccurrences(of: "\\u0026", with: "&")
                .replacingOccurrences(of: "&amp;", with: "&")
            return URL(string: unescaped)
        }
        func isASR(_ track: [String: Any]) -> Bool {
            (track["kind"] as? String)?.lowercased() == "asr"
        }
        func lang(_ track: [String: Any]) -> String {
            (track["languageCode"] as? String)?.lowercased() ?? ""
        }

        var ordered: [URL] = []
        var seen = Set<String>()
        func appendUnique(_ url: URL?) {
            guard let url else { return }
            if seen.insert(url.absoluteString).inserted {
                ordered.append(url)
            }
        }

        // Priority: preferred track (manual en -> manual zh -> any manual -> asr en -> first),
        // then remaining English tracks, then any remaining available tracks.
        appendUnique(selectPreferredYouTubeCaptionURL(from: tracks))
        for track in tracks where !isASR(track) && lang(track).hasPrefix("en") {
            appendUnique(trackURL(track))
        }
        for track in tracks where isASR(track) && lang(track).hasPrefix("en") {
            appendUnique(trackURL(track))
        }
        for track in tracks {
            appendUnique(trackURL(track))
        }
        return ordered
    }

    private static func selectPreferredYouTubeCaptionURL(from tracks: [[String: Any]]) -> URL? {
        func trackURL(_ track: [String: Any]) -> URL? {
            guard let raw = track["baseUrl"] as? String else { return nil }
            let unescaped = raw
                .replacingOccurrences(of: "\\u0026", with: "&")
                .replacingOccurrences(of: "&amp;", with: "&")
            return URL(string: unescaped)
        }
        func isASR(_ track: [String: Any]) -> Bool {
            (track["kind"] as? String)?.lowercased() == "asr"
        }
        func lang(_ track: [String: Any]) -> String {
            (track["languageCode"] as? String)?.lowercased() ?? ""
        }

        if let manualEn = tracks.first(where: { !isASR($0) && lang($0).hasPrefix("en") }), let u = trackURL(manualEn) {
            return u
        }
        if let manualZh = tracks.first(where: { !isASR($0) && lang($0).hasPrefix("zh") }), let u = trackURL(manualZh) {
            return u
        }
        if let anyManual = tracks.first(where: { !isASR($0) }), let u = trackURL(anyManual) {
            return u
        }
        if let asrEn = tracks.first(where: { lang($0).hasPrefix("en") }), let u = trackURL(asrEn) {
            return u
        }
        return tracks.first.flatMap(trackURL)
    }

    private static func parseYouTubeJSON3Cues(from raw: String) -> [(startSec: Int, text: String)] {
        guard let braceIdx = raw.firstIndex(of: "{"),
              let jsonData = String(raw[braceIdx...]).data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any],
              let events = root["events"] as? [[String: Any]] else {
            return []
        }
        var cues: [(startSec: Int, text: String)] = []
        for event in events {
            guard let segs = event["segs"] as? [[String: Any]], !segs.isEmpty else { continue }
            let startMS: Int = {
                if let ms = event["tStartMs"] as? Int { return ms }
                if let ms = event["tStartMs"] as? Double { return Int(ms) }
                if let msStr = event["tStartMs"] as? String, let ms = Int(msStr) { return ms }
                return 0
            }()
            let rawJoined = segs.compactMap { $0["utf8"] as? String }.joined()
            let cleaned = normalizeWhitespace(
                decodeHTMLEntities(rawJoined.replacingOccurrences(of: "\n", with: " "))
            )
            if !cleaned.isEmpty {
                cues.append((max(0, startMS / 1000), cleaned))
            }
        }
        return cues
    }

    private static func parseYouTubeCaptionXMLToBlocks(_ xml: String) -> [ContentBlock] {
        var cues: [(startSec: Int, text: String)] = []
        let trimmedInput = xml.trimmingCharacters(in: .whitespacesAndNewlines)

        // YouTube `json3` caption payload: {"events":[{"tStartMs":12340,"segs":[{"utf8":"..."}]}]}
        if trimmedInput.hasPrefix("{") {
            cues = parseYouTubeJSON3Cues(from: trimmedInput)
        }

        // Standard YouTube timedtext XML: <text start="12.34" dur="3.5">...</text>
        if cues.isEmpty {
            let textRegex = #/<text\b[^>]*start\s*=\s*["']([0-9.]+)["'][^>]*>([\s\S]*?)</text>/#.ignoresCase()
            for match in xml.matches(of: textRegex) {
                let startSec = max(0, Int((Double(match.output.1) ?? 0).rounded(.down)))
                let rawBody = String(match.output.2)
                let cleaned = normalizeWhitespace(decodeHTMLEntities(stripHTMLTags(decodeHTMLEntities(rawBody))))
                if !cleaned.isEmpty {
                    cues.append((startSec, cleaned))
                }
            }
        }

        // Fallback srv3 XML: <p t="12340" d="3500">...</p>
        if cues.isEmpty {
            let pRegex = #/<p\b[^>]*t\s*=\s*["']([0-9]+)["'][^>]*>([\s\S]*?)</p>/#.ignoresCase()
            for match in xml.matches(of: pRegex) {
                let startSec = max(0, (Int(match.output.1) ?? 0) / 1000)
                let rawBody = String(match.output.2)
                let cleaned = normalizeWhitespace(decodeHTMLEntities(stripHTMLTags(decodeHTMLEntities(rawBody))))
                if !cleaned.isEmpty {
                    cues.append((startSec, cleaned))
                }
            }
        }

        // Fallback json3 when response had leading BOM/prefix before `{`
        if cues.isEmpty && trimmedInput.contains("\"events\"") {
            cues = parseYouTubeJSON3Cues(from: trimmedInput)
        }

        guard !cues.isEmpty else { return [] }

        var blocks: [ContentBlock] = []
        var groupStartSec = cues[0].startSec
        var groupTexts: [String] = []
        var groupChars = 0

        func formatSec(_ sec: Int) -> String {
            if sec >= 3600 {
                return String(format: "%d:%02d:%02d", sec / 3600, (sec % 3600) / 60, sec % 60)
            }
            return String(format: "%02d:%02d", sec / 60, sec % 60)
        }

        func emitParagraph() {
            let body = groupTexts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return }
            let formatted = "[\(formatSec(groupStartSec))]  \(body)"
            let idx = blocks.count
            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: idx, plainText: formatted),
                    position: idx,
                    blockType: "paragraph",
                    plainText: formatted
                )
            )
            groupTexts.removeAll()
            groupChars = 0
        }

        for cue in cues {
            if groupTexts.isEmpty {
                groupStartSec = cue.startSec
            }
            groupTexts.append(cue.text)
            groupChars += cue.text.count
            if groupTexts.count >= 4 || groupChars >= 420 {
                emitParagraph()
            }
        }
        emitParagraph()
        return blocks
    }

    // MARK: - Direct Audio

    private static func makeDirectAudioArticle(url: URL) -> ExtractedWebArticle {
        let cleanHost = (url.host?.lowercased() ?? "podcast").replacingOccurrences(of: "www.", with: "")
        let filename = url.deletingPathExtension().lastPathComponent
            .removingPercentEncoding ?? url.deletingPathExtension().lastPathComponent
        let cleanedFilename = filename
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String = {
            guard !cleanedFilename.isEmpty, cleanedFilename != "/" else { return cleanHost }
            if cleanedFilename == cleanedFilename.lowercased() {
                return cleanedFilename.capitalized
            }
            return cleanedFilename
        }()

        let summary = String(localized: "Direct audio stream from \(cleanHost). Play audio or generate a synced AI transcript.")
        let block = ContentBlock(
            locatorID: LocatorBuilder.blockLocator(position: 0, plainText: summary),
            position: 0,
            blockType: "paragraph",
            plainText: summary
        )
        return ExtractedWebArticle(
            title: title,
            authors: [cleanHost],
            summary: summary,
            heroImageURL: nil,
            blocks: [block],
            estimatedReadingMinutes: 0,
            audioStreamURL: url,
            isPodcast: true
        )
    }

    // MARK: - RSS / Atom Extraction

    private static func isRSSOrAtomXML(text: String, contentType: String) -> Bool {
        if contentType.contains("application/rss") ||
            contentType.contains("application/atom") ||
            contentType.contains("text/xml") ||
            contentType.contains("application/xml") {
            return true
        }
        let prefix = String(text.prefix(2048)).lowercased()
        if prefix.contains("<rss") || prefix.contains("<feed") || prefix.contains("<rdf:rdf") {
            return true
        }
        return false
    }

    private static func extractRSSOrAtom(data: Data, baseURL: URL) -> ExtractedWebArticle? {
        let delegate = LatestFeedEpisodeParserDelegate(baseURL: baseURL)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        _ = parser.parse()

        guard let episodeTitle = delegate.episodeTitle ?? delegate.feedTitle,
              !episodeTitle.isEmpty else {
            return nil
        }

        let cleanHost = (baseURL.host?.lowercased() ?? "").replacingOccurrences(of: "www.", with: "")
        let authorName = delegate.episodeAuthor ?? delegate.feedAuthor ?? delegate.feedTitle ?? cleanHost
        let authors = authorName.isEmpty ? [] : [authorName]
        let heroImageURL = delegate.episodeImageURL ?? delegate.feedImageURL

        var rawBlocks: [(type: String, level: Int?, text: String, mediaRef: String?)] = []
        if let heroImageURL {
            rawBlocks.append(("image", nil, "", heroImageURL.absoluteString))
        }

        let bodySource = delegate.episodeContent ?? delegate.episodeDescription ?? ""
        if !bodySource.isEmpty {
            let extracted = extractStructuredBlocks(
                from: bodySource,
                baseURL: baseURL,
                heroImageURL: heroImageURL
            )
            if !extracted.isEmpty {
                for item in extracted {
                    rawBlocks.append(item)
                }
            } else {
                let plain = normalizeWhitespace(decodeHTMLEntities(stripHTMLTags(bodySource)))
                if !plain.isEmpty {
                    rawBlocks.append(("paragraph", nil, plain, nil))
                }
            }
        }

        if rawBlocks.filter({ $0.type != "image" }).isEmpty {
            let fallbackText = delegate.enclosureURL != nil
                ? String(localized: "Podcast episode from \(delegate.feedTitle ?? cleanHost). Press Play to stream audio.")
                : episodeTitle
            rawBlocks.append(("paragraph", nil, fallbackText, nil))
        }

        let blocks = buildContentBlocks(from: rawBlocks)
        let wordCount = totalWordCount(in: blocks)
        let minutes = Int(ceil(Double(wordCount) / 225.0))
        let summary = firstParagraphSummary(in: blocks) ?? episodeTitle

        return ExtractedWebArticle(
            title: episodeTitle,
            authors: authors,
            summary: summary,
            heroImageURL: heroImageURL,
            blocks: blocks,
            estimatedReadingMinutes: delegate.enclosureURL == nil && delegate.episodeContent != nil ? minutes : 0,
            audioStreamURL: delegate.enclosureURL,
            isPodcast: delegate.enclosureURL != nil
        )
    }

    // MARK: - HTML Extraction

    /// Public HTML extractor for captured Safari DOM or offline HTML payloads.
    /// Pass `isAuthorizedCapture: true` only when the caller holds an explicitly user-authorized
    /// Safari DOM capture; anonymous offline fetches (`false`, the default) fail closed on paid metadata.
    public static func extractFromCapturedHTML(
        html: String,
        baseURL: URL,
        isAuthorizedCapture: Bool = false
    ) -> ExtractedWebArticle? {
        extractHTML(html: html, baseURL: baseURL, isAuthorizedCapture: isAuthorizedCapture)
    }

    private static func extractHTML(
        html: String,
        baseURL: URL,
        isAuthorizedCapture: Bool = false
    ) -> ExtractedWebArticle? {
        let cleanHost = AuthorDirectory.normalizedDomain(from: baseURL.host ?? "")

        // Metadata
        let ogTitle = extractMetaContent(in: html, keys: ["og:title", "twitter:title"])
        let tagTitle = extractFirstTagText(in: html, tag: "title")
        let h1Title = extractFirstTagText(in: html, tag: "h1")
        let resolvedTitle = firstNonEmpty([ogTitle, tagTitle, h1Title]) ?? cleanFallbackTitle(for: baseURL)

        let jsonLD = extractJSONLDMetadata(in: html, baseURL: baseURL)
        let discoveredFeedURL = extractAlternateFeedURL(in: html, baseURL: baseURL)

        let rawAuthor = extractMetaContent(in: html, keys: ["author", "article:author", "parsely-author", "dc.creator"])
        let siteName = extractMetaContent(in: html, keys: ["og:site_name", "application-name"])
        let themeColorHex = extractFirstPartyThemeColorHex(in: html)
        EditorialBrandMetadataCache.record(
            domain: cleanHost,
            siteName: siteName ?? jsonLD.publisherName,
            themeColorHex: themeColorHex
        )
        var authors: [String] = []
        if !jsonLD.authorNames.isEmpty {
            authors = jsonLD.authorNames
        } else if let rawAuthor,
                  !rawAuthor.lowercased().hasPrefix("http://"),
                  !rawAuthor.lowercased().hasPrefix("https://") {
            let parts = rawAuthor
                .split(separator: ",")
                .map { normalizeWhitespace(String($0)) }
                .filter { !$0.isEmpty }
            authors = parts
        } else if let siteName, !siteName.isEmpty {
            authors = [siteName]
        } else if let publisherName = jsonLD.publisherName, !publisherName.isEmpty {
            authors = [publisherName]
        } else if !cleanHost.isEmpty {
            authors = [cleanHost]
        }

        if cleanHost.contains("weixin.qq.com") {
            let wechatNickname: String? = {
                let patterns: [Regex<(Substring, Substring)>] = [
                    #/var\s+nickname\s*=\s*htmlDecode\(["']([^"']+)["']\)/#,
                    #/var\s+nickname\s*=\s*["']([^"']+)["']/#,
                    #/<a[^>]*id=["']js_name["'][^>]*>([\s\S]*?)</a>/#
                ]
                for pattern in patterns {
                    if let match = html.firstMatch(of: pattern) {
                        let cleaned = normalizeWhitespace(decodeHTMLEntities(stripHTMLTags(String(match.output.1))))
                        if !cleaned.isEmpty { return cleaned }
                    }
                }
                return nil
            }()
            if let wechatNickname {
                let existingAuthor = authors.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !existingAuthor.isEmpty,
                   existingAuthor.caseInsensitiveCompare(wechatNickname) != .orderedSame,
                   !existingAuthor.lowercased().contains("weixin.qq.com") {
                    authors = ["\(wechatNickname) · \(existingAuthor)"]
                } else {
                    authors = [wechatNickname]
                }
            }
        }

        let wechatHeadImgURL: URL? = {
            guard cleanHost.contains("weixin.qq.com") else { return nil }
            let patterns: [Regex<(Substring, Substring)>] = [
                #/ori_head_img_url\s*=\s*["'](https?:[^"']+)["']/#,
                #/round_head_img\s*=\s*["'](https?:[^"']+)["']/#,
                #/hd_head_img\s*=\s*["'](https?:[^"']+)["']/#
            ]
            for pattern in patterns {
                if let match = html.firstMatch(of: pattern) {
                    var raw = String(match.output.1)
                        .replacingOccurrences(of: "\\/", with: "/")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if raw.hasPrefix("http:") {
                        raw = "https:" + raw.dropFirst(5)
                    }
                    if let url = URL(string: raw) {
                        return url
                    }
                }
            }
            return nil
        }()

        let authorAvatarURL: URL? = wechatHeadImgURL ?? jsonLD.authorAvatarURL

        let heroImageURL: URL? = {
            guard let rawImage = extractMetaContent(in: html, keys: ["og:image", "og:image:secure_url", "twitter:image"]),
                  let resolved = resolveHTTPURL(rawImage, relativeTo: baseURL) else {
                return nil
            }
            return resolved
        }()

        let metaDescription = extractMetaContent(in: html, keys: ["og:description", "description", "twitter:description"])
        let articleAudioURL: URL? = {
            guard let rawAudio = extractMetaContent(in: html, keys: ["readerpod:audio-url", "og:audio", "og:audio:secure_url"]),
                  let resolved = resolveHTTPURL(rawAudio, relativeTo: baseURL) else {
                return nil
            }
            return resolved
        }()

        let visibleHTML = stripInertNonVisibleHTML(from: html)
        let paywallScanHTML = stripSiteChromeAndCodeForPaywallScan(from: visibleHTML)
        let hasVisiblePaywallDOM = hasVisiblePaywallBanner(in: paywallScanHTML)
        let primaryPaywallScanScope = selectPrimaryContentContainer(from: paywallScanHTML)
        let primaryVisibleTextLower = extractVisibleBodyText(from: primaryPaywallScanScope).lowercased()
        let fullPaywallScanTextLower = extractVisibleBodyText(from: paywallScanHTML).lowercased()
        let microdataAccessibleForFree = extractMicrodataAccessibleForFree(in: visibleHTML)

        // Strip scripts, styles, templates, nav, footer, header, comments, aside, forms
        let cleanedHTML = stripNoiseElements(from: html)

        // Prefer <article> or <main> container when it has substantial content
        let contentScope = selectPrimaryContentContainer(from: cleanedHTML)

        // Universal cover-banner detection (zero domain hardcoding):
        // Only promote an image to a top full-bleed `cover` block when the page itself renders it
        // as an editorial lead/hero image before body prose (e.g., matching `og:image` in HTML `<header>`
        // or hero container, or leading `<img>` matching `og:image`). Never fabricate a top banner from a
        // hidden social-share-only `<meta property="og:image">` (like WeChat/GitHub/arXiv share cards).
        var parsedBlocks = extractStructuredBlocks(
            from: contentScope,
            baseURL: baseURL,
            heroImageURL: nil
        )

        // Fallback for simple/classic HTML pages (e.g. Paul Graham essays using <br><br> inside <td>)
        let extractedCharCount = parsedBlocks.filter { $0.type != "image" && $0.type != "cover" }.reduce(0) { $0 + $1.text.count }
        if parsedBlocks.filter({ $0.type != "image" && $0.type != "cover" }).count < 2 || extractedCharCount < 160 {
            let brBlocks = extractBreakDelimitedParagraphs(from: contentScope)
            if brBlocks.reduce(0, { $0 + $1.text.count }) > extractedCharCount {
                parsedBlocks = brBlocks.map { ($0.type, $0.level, $0.text, nil) }
            }
        }

        // Remove duplicate leading title heading if it matches the article title verbatim
        if let first = parsedBlocks.first,
           first.type == "heading",
           first.text.caseInsensitiveCompare(resolvedTitle) == .orderedSame {
            parsedBlocks.removeFirst()
        }

        // Strip leading title prefix and standalone Month YYYY / Month DD, YYYY dateline from first paragraph
        if !parsedBlocks.isEmpty, parsedBlocks[0].type == "paragraph" {
            let cleanedFirst = stripLeadingTitleAndDateline(from: parsedBlocks[0].text, title: resolvedTitle)
            if !cleanedFirst.isEmpty {
                parsedBlocks[0].text = cleanedFirst
            }
        }

        var rawBlocks: [(type: String, level: Int?, text: String, mediaRef: String?)] = []
        if let heroImageURL {
            let heroKey = normalizedImageDedupKey(heroImageURL)
            // Check if the publisher's `og:image` actually appears as the leading image before prose
            // or inside an explicit hero/cover/featured container in the document HTML.
            let firstIsMatchingHero = parsedBlocks.first?.type == "image"
                && parsedBlocks.first?.mediaRef.flatMap(URL.init(string:)).map(normalizedImageDedupKey) == heroKey
            let hasExplicitHeroContainer = htmlContainsExplicitHeroImage(html, matchingKey: heroKey, baseURL: baseURL)
            if firstIsMatchingHero {
                let lead = parsedBlocks.removeFirst()
                rawBlocks.append(("cover", nil, lead.text, lead.mediaRef))
            } else if hasExplicitHeroContainer {
                rawBlocks.append(("cover", nil, "", heroImageURL.absoluteString))
                parsedBlocks.removeAll { block in
                    block.type == "image"
                        && block.mediaRef.flatMap(URL.init(string:)).map(normalizedImageDedupKey) == heroKey
                }
            }
        }
        for item in parsedBlocks {
            rawBlocks.append(item)
        }

        let articleAccess = extractMetaContent(
            in: visibleHTML,
            keys: ["lp.article:access", "article:access", "article.access"]
        )?.lowercased()
        let contentTier = extractMetaContent(
            in: visibleHTML,
            keys: ["article:content_tier", "article.content_tier", "content_tier"]
        )?.lowercased()
        let articleTemplate = extractMetaContent(
            in: visibleHTML,
            keys: ["article.template", "article:template"]
        )?.lowercased()
        let hasExplicitPaidAccessMeta = isPaidAccessMetaValue(articleAccess)
            || isPaidAccessMetaValue(contentTier)
            || isPaidAccessMetaValue(articleTemplate)
        let declaredNotFree = jsonLD.isAccessibleForFree == false || microdataAccessibleForFree == false
        let isPaidMeta = declaredNotFree
            || hasExplicitPaidAccessMeta
            || articleTemplate == "preview"

        let hasPrimaryPaywallTeaser = containsPaywallTeaserMarker(primaryVisibleTextLower)
            || containsExplicitPaywallActionPhrase(primaryVisibleTextLower)
            || containsStandaloneSubscribersOnlyLine(primaryVisibleTextLower)
        let hasOverlayExplicitPaywallCTA = containsExplicitPaywallActionPhrase(fullPaywallScanTextLower)
        let hasVisiblePaywallTeaser = hasPrimaryPaywallTeaser || hasOverlayExplicitPaywallCTA
        let hasExtractedText = rawBlocks.contains { $0.type != "image" && $0.type != "cover" && !$0.text.isEmpty }
        if !hasExtractedText {
            if let metaDescription, !metaDescription.isEmpty {
                rawBlocks.append(("paragraph", nil, metaDescription, nil))
            } else if !isPaidMeta && !hasVisiblePaywallDOM && !hasVisiblePaywallTeaser {
                return nil
            }
        }

        let blocks = buildContentBlocks(from: rawBlocks)
        let wordCount = totalWordCount(in: blocks)
        let combinedProseLower = blocks
            .filter { $0.blockType != "image" && $0.blockType != "cover" && $0.blockType != "video" }
            .map(\.plainText)
            .joined(separator: "\n")
            .lowercased()
        let hasProsePaywallTeaser = containsPaywallTeaserMarker(combinedProseLower)
            || containsExplicitPaywallActionPhrase(combinedProseLower)
            || containsStandaloneSubscribersOnlyLine(combinedProseLower)
        let hasShortBodyOverlayTeaser = wordCount < 220
            && jsonLD.isAccessibleForFree != true
            && (containsPaywallTeaserMarker(fullPaywallScanTextLower)
                || containsStandaloneSubscribersOnlyLine(fullPaywallScanTextLower))
        let hasExplicitPaywallWall = hasVisiblePaywallDOM
            || hasVisiblePaywallTeaser
            || hasProsePaywallTeaser
            || hasShortBodyOverlayTeaser
        let paywallFallbackReason: String? = {
            if isAuthorizedCapture {
                return nil
            }
            if jsonLD.isAccessibleForFree == false {
                return "jsonld_not_accessible_for_free"
            }
            if microdataAccessibleForFree == false {
                return "microdata_not_accessible_for_free"
            }
            if isPaidMeta,
               let declaredWords = jsonLD.declaredWordCount,
               declaredWords >= 300,
               wordCount < Int(Double(declaredWords) * 0.35) {
                return "metadata_preview_truncated"
            }
            if articleTemplate == "preview" && wordCount < 250 {
                return "publisher_preview_template"
            }
            if hasExplicitPaywallWall {
                return "paywall_teaser_detected"
            }
            if isPaidMeta {
                return "publisher_paid_metadata"
            }
            return nil
        }()

        if let paywallFallbackReason {
            let safeHeroURL = heroImageURL.flatMap { isWrapperAppIconURL($0) ? nil : $0 }
            let cleanMetaPreview: String? = {
                guard let metaDescription,
                      !metaDescription.isEmpty,
                      !isInterstitialOrPaywallBoilerplate(metaDescription),
                      !containsPaywallTeaserMarker(metaDescription) else {
                    return nil
                }
                return metaDescription
            }()
            var paywallBlocks: [ContentBlock] = []
            if let safeHeroURL {
                paywallBlocks.append(
                    ContentBlock(
                        locatorID: "blk_paywall_cover",
                        position: 0,
                        blockType: "cover",
                        plainText: "",
                        mediaRef: safeHeroURL.absoluteString
                    )
                )
            }
            let cleanPreviewBlocks = blocks.filter { block in
                block.blockType != "image"
                    && block.blockType != "video"
                    && block.blockType != "cover"
                    && !isInterstitialOrPaywallBoilerplate(block.plainText)
                    && !containsPaywallTeaserMarker(block.plainText)
            }.prefix(2)
            if !cleanPreviewBlocks.isEmpty {
                for preview in cleanPreviewBlocks {
                    paywallBlocks.append(
                        ContentBlock(
                            locatorID: preview.locatorID,
                            position: paywallBlocks.count,
                            blockType: preview.blockType,
                            level: preview.level,
                            plainText: preview.plainText,
                            mediaRef: preview.mediaRef,
                            richSpans: preview.richSpans
                        )
                    )
                }
            } else if let cleanMetaPreview {
                paywallBlocks.append(
                    ContentBlock(
                        locatorID: "blk_paywall_preview_0",
                        position: paywallBlocks.count,
                        blockType: "paragraph",
                        plainText: cleanMetaPreview
                    )
                )
            }
            let paywallSummary = cleanMetaPreview
                ?? cleanPreviewBlocks.first?.plainText
                ?? ""
            return ExtractedWebArticle(
                title: resolvedTitle,
                authors: authors,
                summary: paywallSummary,
                heroImageURL: safeHeroURL,
                blocks: paywallBlocks,
                estimatedReadingMinutes: 0,
                audioStreamURL: nil,
                isPodcast: false,
                discoveredFeedURL: discoveredFeedURL,
                authorAvatarURL: authorAvatarURL,
                accessState: .paywallPreview,
                paywallPolicy: "html_paywall_handoff",
                fallbackReason: paywallFallbackReason
            )
        }

        let estimatedMinutes = hasExtractedText ? Int(ceil(Double(wordCount) / 225)) : 0
        let summary = firstParagraphSummary(in: blocks) ?? metaDescription ?? resolvedTitle

        return ExtractedWebArticle(
            title: resolvedTitle,
            authors: authors,
            summary: summary,
            heroImageURL: heroImageURL,
            blocks: blocks,
            estimatedReadingMinutes: estimatedMinutes,
            audioStreamURL: articleAudioURL,
            isPodcast: false,
            discoveredFeedURL: discoveredFeedURL,
            authorAvatarURL: authorAvatarURL,
            accessState: (isAuthorizedCapture && (isPaidMeta || hasExplicitPaywallWall)) ? .authorizedFull : .publicFull
        )
    }

    private static func stripInertNonVisibleHTML(from html: String) -> String {
        var result = html
        result = regexReplace(#"<!--[\s\S]*?-->"#, in: result, with: " ")
        for tag in ["script", "style", "template", "noscript", "svg"] {
            result = regexReplace(#"<\s*"# + tag + #"\b[^>]*>[\s\S]*?</\s*"# + tag + #"\s*>"#, in: result, with: " ")
        }
        return result
    }

    private static func stripSiteChromeAndCodeForPaywallScan(from visibleHTML: String) -> String {
        var result = visibleHTML
        for tag in ["header", "nav", "footer", "aside", "pre", "code"] {
            result = regexReplace(#"<\s*"# + tag + #"\b[^>]*>[\s\S]*?</\s*"# + tag + #"\s*>"#, in: result, with: "\n")
        }
        return result
    }

    private static let paywallBannerDOMTokens: Set<String> = [
        "paywall",
        "paywall-banner",
        "paywall-modal",
        "paywall-gate",
        "paywall-overlay",
        "subscriber-wall",
        "meter-paywall"
    ]

    private static func hasVisiblePaywallBanner(in paywallScanHTML: String) -> Bool {
        let openingTagRegex = #/<[a-z][a-z0-9:-]*\b[^>]*>/#.ignoresCase()
        let hiddenAttrRegex = #/\s+hidden(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s/>]+))?(?=$|[\s/>])/#.ignoresCase()
        let ariaHiddenTrueRegex = #/\s+aria-hidden\s*=\s*(?:"\s*true\s*"|'\s*true\s*'|true(?=$|[\s/>]))/#.ignoresCase()
        let dataPaywallTrueRegex = #/\s+data-paywall\s*=\s*(?:"\s*true\s*"|'\s*true\s*'|true(?=$|[\s/>]))/#.ignoresCase()
        let classOrIDAttrRegex = #/\s+(?:class|id)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s/>]+))/#.ignoresCase()

        for match in paywallScanHTML.matches(of: openingTagRegex) {
            let tag = String(match.output)
            if tag.firstMatch(of: hiddenAttrRegex) != nil || tag.firstMatch(of: ariaHiddenTrueRegex) != nil {
                continue
            }
            if tag.firstMatch(of: dataPaywallTrueRegex) != nil {
                return true
            }
            for attrMatch in tag.matches(of: classOrIDAttrRegex) {
                let rawValue: String? = attrMatch.output.1.map(String.init)
                    ?? attrMatch.output.2.map(String.init)
                    ?? attrMatch.output.3.map(String.init)
                guard let rawValue else { continue }
                let tokens = rawValue
                    .lowercased()
                    .split(whereSeparator: \.isWhitespace)
                    .map(String.init)
                if tokens.contains(where: { paywallBannerDOMTokens.contains($0) }) {
                    return true
                }
            }
        }
        return false
    }

    private static func extractVisibleBodyText(from html: String) -> String {
        let bodyScope: String
        if let bodyMatch = html.firstMatch(of: #/<body\b[^>]*>([\s\S]*?)</body>/#.ignoresCase()) {
            bodyScope = String(bodyMatch.output.1)
        } else {
            bodyScope = regexReplace(#"<head\b[^>]*>[\s\S]*?</head>"#, in: html, with: "\n")
        }
        let withBoundaryNewlines = regexReplace(
            #"</?(?:p|div|section|article|main|aside|header|footer|nav|h[1-6]|li|ul|ol|tr|td|th|dt|dd|figcaption|blockquote|form|label|button|a|br|hr)\b[^>]*>"#,
            in: bodyScope,
            with: "\n"
        )
        let withoutInline = regexReplace(
            #"</?(?:span|strong|b|em|i|font|u|small|sub|sup|mark|abbr|cite|time|ins|del|s|strike)\b[^>]*>"#,
            in: withBoundaryNewlines,
            with: ""
        )
        let tagsStripped = regexReplace(#"<[^>]+>"#, in: withoutInline, with: "\n")
        let decoded = decodeHTMLEntities(tagsStripped)
        return decoded
            .components(separatedBy: .newlines)
            .map { line in
                line.replacingOccurrences(of: #"[ \t\r]+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func containsExplicitPaywallActionPhrase(_ lowerText: String) -> Bool {
        let phraseRegex = #/\b(?:subscribe|sign[ \t]+in|register|log[ \t]+in)(?:[ \t]+[^\s.,;!?]+){0,7}[ \t]+to[ \t]+(?:(?:continue|keep|finish)[ \t]+reading|read[ \t]+(?:the[ \t]+)?(?:full|rest|entire|this)(?:[ \t]+(?:of[ \t]+this[ \t]+)?(?:article|story|piece))?\b)|\bunlock[ \t]+(?:the|this)[ \t]+(?:full[ \t]+)?(?:article|story|piece)\b/#.ignoresCase()
        return lowerText.firstMatch(of: phraseRegex) != nil
    }

    private static func containsStandaloneSubscribersOnlyLine(_ lowerText: String) -> Bool {
        let badgeRegex = #/(?m)^[ \t]*(?:for[ \t]+)?subscribers?[ \t]+only[.!?:]?[ \t]*$/#.ignoresCase()
        return lowerText.firstMatch(of: badgeRegex) != nil
    }

    private static func isPaidAccessMetaValue(_ rawValue: String?) -> Bool {
        guard let rawValue else { return false }
        let paidValueRegex = #/(?:^|[^a-z])(?:paid|subscriber|subscribers|premium|metered|locked)(?:$|[^a-z])/#.ignoresCase()
        return rawValue.firstMatch(of: paidValueRegex) != nil
    }

    private static func extractMicrodataAccessibleForFree(in visibleHTML: String) -> Bool? {
        let metaRegex = /<meta\b[^>]*>/.ignoresCase()
        var resolved: Bool?
        for match in visibleHTML.matches(of: metaRegex) {
            let tag = String(match.output)
            guard let itemprop = extractHTMLAttribute("itemprop", from: tag)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
                  itemprop == "isaccessibleforfree",
                  let content = extractHTMLAttribute("content", from: tag)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() else {
                continue
            }
            if content == "false" {
                return false
            }
            if content == "true", resolved == nil {
                resolved = true
            }
        }
        return resolved
    }

    // MARK: - JSON-LD & RSS/Atom Discovery

    private struct JSONLDMetadata {
        var authorNames: [String] = []
        var authorAvatarURL: URL?
        var publisherName: String?
        var isAccessibleForFree: Bool?
        var declaredWordCount: Int?
    }

    private static func extractJSONLDMetadata(in html: String, baseURL: URL) -> JSONLDMetadata {
        var result = JSONLDMetadata()
        let regex = #/<script\b[^>]*type\s*=\s*(?:"[^"]*application/ld\+json[^"]*"|'[^']*application/ld\+json[^']*'|application/ld\+json)[^>]*>([\s\S]*?)</script>/#.ignoresCase()

        for match in html.matches(of: regex) {
            let rawJSON = String(match.output.1).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawJSON.isEmpty, let data = rawJSON.data(using: .utf8) else { continue }
            do {
                let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                collectJSONLDMetadata(from: obj, baseURL: baseURL, into: &result)
            } catch {
                logger.debug("Skipped malformed JSON-LD block on \(baseURL.host ?? "unknown", privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return result
    }

    private static func collectJSONLDMetadata(
        from node: Any,
        baseURL: URL,
        into result: inout JSONLDMetadata,
        depth: Int = 0
    ) {
        guard depth < 8 else { return }
        if let array = node as? [Any] {
            for element in array {
                collectJSONLDMetadata(from: element, baseURL: baseURL, into: &result, depth: depth + 1)
            }
            return
        }

        guard let dict = node as? [String: Any] else { return }

        if let graph = dict["@graph"] as? [Any] {
            for element in graph {
                collectJSONLDMetadata(from: element, baseURL: baseURL, into: &result, depth: depth + 1)
            }
        }
        if let mainEntity = dict["mainEntity"] {
            collectJSONLDMetadata(from: mainEntity, baseURL: baseURL, into: &result, depth: depth + 1)
        }
        if let mainEntityOfPage = dict["mainEntityOfPage"], !(mainEntityOfPage is String) {
            collectJSONLDMetadata(from: mainEntityOfPage, baseURL: baseURL, into: &result, depth: depth + 1)
        }

        if let authorField = dict["author"] {
            extractAuthors(from: authorField, baseURL: baseURL, into: &result)
        }

        let nodeType: String = {
            if let s = dict["@type"] as? String { return s.lowercased() }
            if let arr = dict["@type"] as? [String] { return arr.map { $0.lowercased() }.joined(separator: ",") }
            return ""
        }()
        if !nodeType.contains("webpageelement"), let rawFree = dict["isAccessibleForFree"] {
            if let str = rawFree as? String {
                let lower = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower == "false" {
                    result.isAccessibleForFree = false
                } else if lower == "true", result.isAccessibleForFree == nil {
                    result.isAccessibleForFree = true
                }
            } else if let boolVal = rawFree as? Bool {
                if !boolVal {
                    result.isAccessibleForFree = false
                } else if result.isAccessibleForFree == nil {
                    result.isAccessibleForFree = true
                }
            }
        }

        if result.declaredWordCount == nil, let rawWordCount = dict["wordCount"] {
            if let intVal = rawWordCount as? Int, intVal > 0 {
                result.declaredWordCount = intVal
            } else if let strVal = rawWordCount as? String {
                let normalized = strVal
                    .replacingOccurrences(of: ",", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let intVal = Int(normalized), intVal > 0 {
                    result.declaredWordCount = intVal
                }
            }
        }

        if result.publisherName == nil, let publisherField = dict["publisher"] {
            if let pubName = publisherField as? String {
                let cleaned = normalizeWhitespace(decodeHTMLEntities(pubName))
                if !cleaned.isEmpty, !cleaned.lowercased().hasPrefix("http://"), !cleaned.lowercased().hasPrefix("https://") {
                    result.publisherName = cleaned
                }
            } else if let pubDict = publisherField as? [String: Any],
                      let pubName = pubDict["name"] as? String {
                let cleaned = normalizeWhitespace(decodeHTMLEntities(pubName))
                if !cleaned.isEmpty, !cleaned.lowercased().hasPrefix("http://"), !cleaned.lowercased().hasPrefix("https://") {
                    result.publisherName = cleaned
                }
            }
        }
    }

    private static func extractAuthors(from field: Any, baseURL: URL, into result: inout JSONLDMetadata) {
        if let name = field as? String {
            appendValidAuthorName(name, into: &result)
        } else if let dict = field as? [String: Any] {
            if let name = dict["name"] as? String {
                appendValidAuthorName(name, into: &result)
            }
            if result.authorAvatarURL == nil, let imageField = dict["image"] {
                result.authorAvatarURL = extractImageURL(from: imageField, baseURL: baseURL)
            }
        } else if let array = field as? [Any] {
            for item in array {
                extractAuthors(from: item, baseURL: baseURL, into: &result)
            }
        }
    }

    private static func appendValidAuthorName(_ raw: String, into result: inout JSONLDMetadata) {
        let cleaned = normalizeWhitespace(decodeHTMLEntities(raw))
        let lower = cleaned.lowercased()
        guard !cleaned.isEmpty,
              !lower.hasPrefix("http://"),
              !lower.hasPrefix("https://"),
              !result.authorNames.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame }) else {
            return
        }
        result.authorNames.append(cleaned)
    }

    private static func extractImageURL(from field: Any, baseURL: URL) -> URL? {
        if let urlString = field as? String {
            return resolveHTTPURL(urlString, relativeTo: baseURL)
        }
        if let dict = field as? [String: Any] {
            if let urlString = dict["url"] as? String {
                return resolveHTTPURL(urlString, relativeTo: baseURL)
            }
            if let contentURL = dict["contentUrl"] as? String {
                return resolveHTTPURL(contentURL, relativeTo: baseURL)
            }
        }
        if let array = field as? [Any] {
            for item in array {
                if let resolved = extractImageURL(from: item, baseURL: baseURL) {
                    return resolved
                }
            }
        }
        return nil
    }

    private static func extractAlternateFeedURL(in html: String, baseURL: URL) -> URL? {
        let linkRegex = /<link\b[^>]*>/.ignoresCase()
        let headScope = String(html.prefix(65_536))

        for match in headScope.matches(of: linkRegex) {
            let tag = String(match.output)
            let relTokens = extractHTMLAttribute("rel", from: tag)?
                .lowercased()
                .split(whereSeparator: \.isWhitespace)
            guard relTokens?.contains("alternate") == true else {
                continue
            }
            guard let type = extractHTMLAttribute("type", from: tag)?.lowercased(),
                  type.contains("application/rss+xml") || type.contains("application/atom+xml") else {
                continue
            }
            if let href = extractHTMLAttribute("href", from: tag),
               let resolved = resolveHTTPURL(href, relativeTo: baseURL) {
                return resolved
            }
        }
        return nil
    }

    // MARK: - Block Builders & HTML Utilities

    private static func buildContentBlocks(
        from rawBlocks: [(type: String, level: Int?, text: String, mediaRef: String?)]
    ) -> [ContentBlock] {
        var result: [ContentBlock] = []
        result.reserveCapacity(rawBlocks.count)
        for (index, item) in rawBlocks.enumerated() {
            let locatorSeed = item.text.isEmpty ? (item.mediaRef ?? "block_\(index)") : item.text
            let locatorID = LocatorBuilder.blockLocator(position: index, plainText: locatorSeed)
            result.append(
                ContentBlock(
                    locatorID: locatorID,
                    position: index,
                    blockType: item.type,
                    level: item.level,
                    plainText: item.text,
                    mediaRef: item.mediaRef
                )
            )
        }
        return result
    }

    private static func totalWordCount(in blocks: [ContentBlock]) -> Int {
        blocks.reduce(0) { count, block in
            guard block.blockType != "image" else { return count }
            return count + block.plainText.split(whereSeparator: \.isWhitespace).count
        }
    }

    private static func firstParagraphSummary(in blocks: [ContentBlock]) -> String? {
        guard let rawText = blocks.first(where: { $0.blockType == "paragraph" && !$0.plainText.isEmpty })?.plainText else {
            return nil
        }
        let text = rawText
            .replacing(/^\[[\d:]+\]\s*/, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.count <= 260 {
            return text
        }
        let endIdx = text.index(text.startIndex, offsetBy: 257)
        return String(text[..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func stripLeadingTitleAndDateline(from text: String, title: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty,
           result.count > cleanTitle.count,
           result.lowercased().hasPrefix(cleanTitle.lowercased()) {
            let afterTitle = result.dropFirst(cleanTitle.count)
            if let nextChar = afterTitle.first,
               nextChar.isWhitespace || nextChar == ":" || nextChar == "-" || nextChar == "—" || nextChar == "–" {
                result = String(afterTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let datelinePattern = #"^(?:(?:January|February|March|April|May|June|July|August|September|October|November|December|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec)\.?\s+(?:\d{1,2},?\s+)?\d{4})\b[\s—–:\-]*"#
        if let regex = try? Regex(datelinePattern).ignoresCase() {
            let stripped = result.replacing(regex, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                result = stripped
            }
        }
        return result
    }

    private static func stripNoiseElements(from html: String) -> String {
        var cleaned = html
        let patterns = [
            #"<!--[\s\S]*?-->"#,
            #"<script\b[^>]*>[\s\S]*?</script>"#,
            #"<style\b[^>]*>[\s\S]*?</style>"#,
            #"<template\b[^>]*>[\s\S]*?</template>"#,
            #"<noscript\b[^>]*>[\s\S]*?</noscript>"#,
            #"<svg\b[^>]*>[\s\S]*?</svg>"#,
            #"<nav\b[^>]*>[\s\S]*?</nav>"#,
            #"<footer\b[^>]*>[\s\S]*?</footer>"#,
            #"<header\b[^>]*>[\s\S]*?</header>"#,
            #"<aside\b[^>]*>[\s\S]*?</aside>"#,
            #"<form\b[^>]*>[\s\S]*?</form>"#,
            #"<iframe\b[^>]*>[\s\S]*?</iframe>"#
        ]
        for pattern in patterns {
            cleaned = regexReplace(pattern, in: cleaned, with: " ")
        }
        return cleaned
    }

    private static func selectPrimaryContentContainer(from cleanedHTML: String) -> String {
        for tag in ["article", "main"] {
            let pattern = #"<\#(tag)\b[^>]*>([\s\S]*?)</\#(tag)>"#
            if let regex = try? Regex(pattern).ignoresCase() {
                var bestMatch = ""
                for match in cleanedHTML.matches(of: regex) where match.output.count > 1 {
                    if let inner = match.output[1].substring {
                        let candidate = String(inner)
                        if candidate.count > bestMatch.count {
                            bestMatch = candidate
                        }
                    }
                }
                if stripHTMLTags(bestMatch).trimmingCharacters(in: .whitespacesAndNewlines).count >= 200 {
                    return bestMatch
                }
            }
        }
        if let match = cleanedHTML.firstMatch(of: #/<body\b[^>]*>([\s\S]*?)</body>/#.ignoresCase()) {
            return String(match.output.1)
        }
        return cleanedHTML
    }

    /// Detects whether the document HTML explicitly renders an image matching `matchingKey` inside a
    /// structural hero/cover/featured/lead container (e.g., `<header>`, `.hero`, `.cover`, `.featured`,
    /// `.wp-post-image`) rather than only hiding it in `<meta property="og:image">`.
    private static func htmlContainsExplicitHeroImage(_ html: String, matchingKey: String, baseURL: URL) -> Bool {
        let heroContainerRegex = #/<(?:header|figure|div)\b[^>]*(?:class|id)\s*=\s*["'][^"']*(?:hero|cover|featured|lead[-_]?image|post[-_]?image|article[-_]?image|banner)[^"']*["'][^>]*>([\s\S]{0,4000}?)</(?:header|figure|div)>/#.ignoresCase()
        for match in html.matches(of: heroContainerRegex) {
            let inner = String(match.output.1)
            if let imgURL = extractBestImageURL(from: inner, baseURL: baseURL),
               normalizedImageDedupKey(imgURL) == matchingKey {
                return true
            }
        }
        let headerRegex = #/<header\b[^>]*>([\s\S]{0,6000}?)</header>/#.ignoresCase()
        for match in html.matches(of: headerRegex) {
            let inner = String(match.output.1)
            if let imgURL = extractBestImageURL(from: inner, baseURL: baseURL),
               normalizedImageDedupKey(imgURL) == matchingKey {
                return true
            }
        }
        return false
    }

    private static func extractStructuredBlocks(
        from html: String,
        baseURL: URL,
        heroImageURL: URL?
    ) -> [(type: String, level: Int?, text: String, mediaRef: String?)] {
        // Match figures, standalone images, and text blocks in exact document order.
        let regex = #/(?:<figure\b[^>]*>([\s\S]*?)</figure>|<img\b([^>]*)>|<(h[1-3]|p|blockquote|li)\b[^>]*>([\s\S]*?)</\3>)/#.ignoresCase()

        var blocks: [(type: String, level: Int?, text: String, mediaRef: String?)] = []
        var lastText = ""
        var seenImageKeys: Set<String> = []
        if let heroImageURL {
            seenImageKeys.insert(normalizedImageDedupKey(heroImageURL))
        }

        for match in html.matches(of: regex) {
            // 1. <figure>...</figure>
            if let figureInner = match.output.1 {
                let figureHTML = String(figureInner)
                if let imgURL = extractBestImageURL(from: figureHTML, baseURL: baseURL) {
                    let key = normalizedImageDedupKey(imgURL)
                    if !seenImageKeys.contains(key) {
                        seenImageKeys.insert(key)
                        let caption = extractFirstTagText(in: figureHTML, tag: "figcaption") ?? ""
                        blocks.append(("image", nil, caption, imgURL.absoluteString))
                    }
                }
                continue
            }

            // 2. Standalone <img ...>
            if let imgAttrs = match.output.2 {
                let imgTag = "<img \(imgAttrs)>"
                let alt = extractHTMLAttribute("alt", from: imgTag)
                    .map { normalizeWhitespace(decodeHTMLEntities($0)) } ?? ""
                if let imgURL = extractBestImageURL(from: imgTag, baseURL: baseURL),
                   !isNoiseInlineImage(imgTag: imgTag, alt: alt, url: imgURL) {
                    let key = normalizedImageDedupKey(imgURL)
                    if !seenImageKeys.contains(key) {
                        seenImageKeys.insert(key)
                        blocks.append(("image", nil, alt, imgURL.absoluteString))
                    }
                }
                continue
            }

            // 3. Text block (<h1-h3>, <p>, <blockquote>, <li>)
            guard let tagSub = match.output.3, let innerSub = match.output.4 else { continue }
            let tag = tagSub.lowercased()
            let innerHTML = String(innerSub)

            // Many CMSs (WeChat, WordPress, Ghost, Medium) wrap inline article photos inside `<p><img ...></p>`.
            // Extract any non-noise images nested inside `<p>` before stripping HTML tags.
            if tag == "p", innerHTML.range(of: "<img", options: [.caseInsensitive]) != nil {
                for imgMatch in innerHTML.matches(of: #/<img\b([^>]*)>/#.ignoresCase()) {
                    let imgTag = "<img \(imgMatch.output.1)>"
                    let alt = extractHTMLAttribute("alt", from: imgTag)
                        .map { normalizeWhitespace(decodeHTMLEntities($0)) } ?? ""
                    if let imgURL = extractBestImageURL(from: imgTag, baseURL: baseURL),
                       !isNoiseInlineImage(imgTag: imgTag, alt: alt, url: imgURL) {
                        let key = normalizedImageDedupKey(imgURL)
                        if !seenImageKeys.contains(key) {
                            seenImageKeys.insert(key)
                            blocks.append(("image", nil, alt, imgURL.absoluteString))
                        }
                    }
                }
            }

            let text = normalizeWhitespace(decodeHTMLEntities(stripHTMLTags(innerHTML)))
            guard !text.isEmpty, text != lastText else { continue }

            // Skip recirculation headings ("Related Content", "More in ...") without cutting off
            // the rest of the article (news sites like NYT often place Related Content boxes mid-article).
            if (tag == "h2" || tag == "h3") && isTrailingSectionHeading(text) {
                continue
            }
            if isBoilerplateChromeLine(text) {
                continue
            }

            switch tag {
            case "h1":
                guard text.count >= 2 else { continue }
                blocks.append(("heading", 1, text, nil))
            case "h2":
                guard text.count >= 2 else { continue }
                blocks.append(("heading", 2, text, nil))
            case "h3":
                guard text.count >= 2 else { continue }
                blocks.append(("heading", 3, text, nil))
            case "blockquote":
                guard text.count >= 12 else { continue }
                blocks.append(("blockquote", nil, text, nil))
            case "li":
                guard text.count >= 12 else { continue }
                blocks.append(("list_item", nil, text, nil))
            default:
                guard text.count >= 20 else { continue }
                blocks.append(("paragraph", nil, text, nil))
            }
            lastText = text
        }
        return blocks
    }

    private static func isNoiseInlineImage(imgTag: String, alt: String, url: URL) -> Bool {
        let lowerAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let noiseAlts: Set<String> = [
            "作者头像", "头像", "avatar", "author avatar", "profile", "profile picture",
            "logo", "icon", "qr code", "qrcode", "二维码"
        ]
        if noiseAlts.contains(lowerAlt) {
            return true
        }
        let lowerTag = imgTag.lowercased()
        let noiseTagHints = ["avatar", "headimg", "profile_pic", "qr_code", "qrcode", "emoji", "wx_fmt=svg"]
        if noiseTagHints.contains(where: { lowerTag.contains($0) }) {
            return true
        }
        let lowerURL = url.absoluteString.lowercased()
        if lowerURL.contains("headimg") || lowerURL.contains("avatar") || lowerURL.contains("qrcode") || lowerURL.hasSuffix(".svg") {
            return true
        }
        return false
    }

    private static func isTrailingSectionHeading(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let exact: Set<String> = [
            "related content",
            "related articles",
            "related stories",
            "more coverage",
            "recommended for you",
            "most popular",
            "editors' picks",
            "editors’ picks",
            "trending in the times"
        ]
        if exact.contains(lower) { return true }
        return lower.hasPrefix("more in ") || lower.hasPrefix("more on ")
    }

    private static func isBoilerplateChromeLine(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let exact: Set<String> = [
            "share full article",
            "gift this article",
            "give this article",
            "related content",
            "advertisement",
            "supported by",
            "skip to content",
            "skip to site index",
            "continue reading the main story",
            "read in app",
            "already a subscriber?",
            "want all of the times?",
            "subscribe",
            "log in",
            "sign in",
            "image",
            "credit...",
            "credit"
        ]
        if exact.contains(lower) { return true }
        let prefixes = [
            "share full article",
            "thank you for your patience while we verify access",
            "we are having trouble retrieving the article content",
            "please enable javascript in your browser settings",
            "already a subscriber? log in",
            "want all of the times? subscribe"
        ]
        return prefixes.contains { lower.hasPrefix($0) }
    }

    private static func normalizedImageDedupKey(_ url: URL) -> String {
        let host = (url.host ?? "").lowercased()
        let last = url.lastPathComponent.lowercased()
        if !last.isEmpty && last != "/" {
            // Strip size suffixes like "-articleLarge.jpg" / "-superJumbo.jpg" so hero & inline variants dedupe cleanly
            let stem = last.split(separator: "-").first.map(String.init) ?? last
            return "\(host)/\(stem)"
        }
        return url.absoluteString.lowercased()
    }

    private static func extractBestImageURL(from htmlSnippet: String, baseURL: URL) -> URL? {
        var rawCandidate: String?

        if let imgMatch = htmlSnippet.firstMatch(of: #/<img\b[^>]*>/#.ignoresCase()) {
            let imgTag = String(imgMatch.output)
            // Skip explicit tiny icons/avatars/trackers
            if let widthStr = extractHTMLAttribute("width", from: imgTag),
               let width = Int(widthStr.trimmingCharacters(in: .whitespacesAndNewlines)),
               width > 0 && width < 120 {
                return nil
            }
            if let srcset = extractHTMLAttribute("srcset", from: imgTag) ?? extractHTMLAttribute("data-srcset", from: imgTag),
               let bestFromSrcset = largestURLFromSrcset(srcset) {
                rawCandidate = bestFromSrcset
            } else {
                for attr in ["data-src", "data-original", "src"] {
                    if let val = extractHTMLAttribute(attr, from: imgTag),
                       !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       !val.hasPrefix("data:") {
                        rawCandidate = val
                        break
                    }
                }
            }
        }

        // Fallback for <picture><source srcset="..."></picture> where <img> lacks src/srcset
        if rawCandidate == nil {
            for sourceMatch in htmlSnippet.matches(of: #/<source\b[^>]*>/#.ignoresCase()) {
                let sourceTag = String(sourceMatch.output)
                if let srcset = extractHTMLAttribute("srcset", from: sourceTag) ?? extractHTMLAttribute("data-srcset", from: sourceTag),
                   let best = largestURLFromSrcset(srcset) {
                    rawCandidate = best
                    break
                }
            }
        }

        guard let rawCandidate,
              let resolved = resolveHTTPURL(rawCandidate, relativeTo: baseURL) else {
            return nil
        }
        let lower = resolved.absoluteString.lowercased()
        if lower.hasSuffix(".svg") || lower.contains(".svg?")
            || lower.contains("favicon")
            || lower.contains("/avatar")
            || lower.contains("profile_images")
            || lower.contains("1x1")
            || lower.contains("pixel.")
            || lower.contains("doubleclick")
            || lower.contains("scorecardresearch") {
            return nil
        }
        return resolved
    }

    private static func largestURLFromSrcset(_ srcset: String) -> String? {
        var bestURL: String?
        var bestWidth = -1
        for entry in srcset.split(separator: ",") {
            let parts = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isWhitespace)
            guard let urlPart = parts.first else { continue }
            let urlString = String(urlPart)
            guard !urlString.hasPrefix("data:") else { continue }
            var width = 0
            if parts.count >= 2 {
                let descriptor = String(parts[1]).lowercased()
                if descriptor.hasSuffix("w"), let parsed = Int(descriptor.dropLast()) {
                    width = parsed
                } else if descriptor.hasSuffix("x"), let scale = Double(descriptor.dropLast()) {
                    width = Int(scale * 500)
                }
            }
            if width >= bestWidth {
                bestWidth = width
                bestURL = urlString
            }
        }
        return bestURL
    }

    private static func extractBreakDelimitedParagraphs(
        from html: String
    ) -> [(type: String, level: Int?, text: String)] {
        let withNewlines = regexReplace(
            #"(?:<br\s*/?>\s*){2,}|</(?:p|div|tr|td|section|blockquote)>"#,
            in: html,
            with: "\n\n"
        )
        let stripped = decodeHTMLEntities(stripHTMLTags(withNewlines))
        let chunks = stripped.components(separatedBy: "\n\n")
        var blocks: [(type: String, level: Int?, text: String)] = []
        var lastText = ""

        for chunk in chunks {
            let text = normalizeWhitespace(chunk)
            guard text.count >= 30, text != lastText else { continue }
            blocks.append(("paragraph", nil, text))
            lastText = text
        }
        return blocks
    }

    private static func extractMetaContent(in html: String, keys: [String]) -> String? {
        let metaRegex = /<meta\b[^>]*>/.ignoresCase()
        let headScope = String(html.prefix(65_536))

        var found: [String: String] = [:]
        for match in headScope.matches(of: metaRegex) {
            let tag = String(match.output)
            let key = (extractHTMLAttribute("property", from: tag) ?? extractHTMLAttribute("name", from: tag))?.lowercased()
            guard let key, keys.contains(key), found[key] == nil else { continue }
            if let content = extractHTMLAttribute("content", from: tag) {
                let cleaned = normalizeWhitespace(decodeHTMLEntities(content))
                if !cleaned.isEmpty {
                    found[key] = cleaned
                }
            }
        }
        for key in keys {
            if let value = found[key] {
                return value
            }
        }
        return nil
    }

    private static func extractFirstPartyThemeColorHex(in html: String) -> String? {
        let headScope = String(html.prefix(65_536))
        let metaRegex = /<meta\b[^>]*>/.ignoresCase()
        for match in headScope.matches(of: metaRegex) {
            let tag = String(match.output)
            let name = extractHTMLAttribute("name", from: tag)?.lowercased()
            guard name == "theme-color" || name == "msapplication-tilecolor" else { continue }
            if let content = extractHTMLAttribute("content", from: tag),
               let normalized = EditorialBrandMetadataCache.normalizedChromaticHex(content) {
                return normalized
            }
        }
        let linkRegex = /<link\b[^>]*>/.ignoresCase()
        for match in headScope.matches(of: linkRegex) {
            let tag = String(match.output)
            guard extractHTMLAttribute("rel", from: tag)?.lowercased() == "mask-icon" else { continue }
            if let color = extractHTMLAttribute("color", from: tag),
               let normalized = EditorialBrandMetadataCache.normalizedChromaticHex(color) {
                return normalized
            }
        }
        return nil
    }

    private static func extractHTMLAttribute(_ attribute: String, from tag: String) -> String? {
        let pattern = #"\b\#(attribute)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        guard let regex = try? Regex(pattern).ignoresCase(),
              let match = tag.firstMatch(of: regex) else {
            return nil
        }
        for groupIndex in 1...3 where groupIndex < match.output.count {
            if let value = match.output[groupIndex].substring {
                return String(value)
            }
        }
        return nil
    }

    private static func extractFirstTagText(in html: String, tag: String) -> String? {
        let scope = String(html.prefix(65_536))
        let pattern = #"<\#(tag)\b[^>]*>([\s\S]*?)</\#(tag)>"#
        guard let regex = try? Regex(pattern).ignoresCase(),
              let match = scope.firstMatch(of: regex),
              match.output.count > 1,
              let inner = match.output[1].substring else {
            return nil
        }
        let text = normalizeWhitespace(decodeHTMLEntities(stripHTMLTags(String(inner))))
        return text.isEmpty ? nil : text
    }

    private static func stripHTMLTags(_ input: String) -> String {
        let withoutInline = regexReplace(
            #"</?(?:span|strong|b|em|i|a|font|u|small|sub|sup|mark|code|label|abbr|cite|time|ins|del|s|strike)\b[^>]*>"#,
            in: input,
            with: ""
        )
        return regexReplace(#"<[^>]+>"#, in: withoutInline, with: " ")
    }

    private static func regexReplace(_ pattern: String, in input: String, with replacement: String) -> String {
        guard let regex = try? Regex(pattern).ignoresCase() else {
            return input
        }
        return input.replacing(regex, with: replacement)
    }

    fileprivate static func decodeHTMLEntities(_ input: String) -> String {
        var result = input
        let namedEntities: [(String, String)] = [
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&nbsp;", " "),
            ("&mdash;", "—"),
            ("&ndash;", "–"),
            ("&rsquo;", "’"),
            ("&lsquo;", "‘"),
            ("&rdquo;", "”"),
            ("&ldquo;", "“"),
            ("&hellip;", "…"),
            ("&copy;", "©"),
            ("&middot;", "·")
        ]
        for (entity, replacement) in namedEntities {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }

        // Numeric decimal & hex entities (e.g. &#8217; or &#x2019;)
        result = result.replacing(/&#(x[0-9a-fA-F]+|[0-9]+);/) { match in
            let code = match.output.1
            let scalarValue: UInt32?
            if code.hasPrefix("x") || code.hasPrefix("X") {
                scalarValue = UInt32(code.dropFirst(), radix: 16)
            } else {
                scalarValue = UInt32(code, radix: 10)
            }
            if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                return String(scalar)
            }
            return String(match.output.0)
        }
        return result
    }

    fileprivate static func normalizeWhitespace(_ input: String) -> String {
        var cleaned = input
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Collapse erroneous spaces between CJK characters, CJK punctuation, and Chinese date/age units
        // (common in WeChat `mp.weixin.qq.com` HTML where phrases are split across adjacent <span> elements).
        let cjkSpace = /([\p{Han}，。！？；：、（）《》「」【】“”‘’])\s+([\p{Han}，。！？；：、（）《》「」【】“”‘’])/
        cleaned = cleaned.replacing(cjkSpace) { "\($0.output.1)\($0.output.2)" }
        cleaned = cleaned.replacing(cjkSpace) { "\($0.output.1)\($0.output.2)" }
        cleaned = cleaned.replacing(/(\d)\s+([年月日点分秒岁位名条次个家])/) { "\($0.output.1)\($0.output.2)" }
        cleaned = cleaned.replacing(/([\p{Han}])\s+(\d)/) { "\($0.output.1)\($0.output.2)" }
        return cleaned
    }

    private static func decodeText(from data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return latin1
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func stripCommonWebExtensions(from filename: String) -> String {
        let lower = filename.lowercased()
        let suffixes = [".html", ".htm", ".php", ".aspx", ".asp", ".jsp", ".shtml"]
        for suffix in suffixes where lower.hasSuffix(suffix) {
            return String(filename.dropLast(suffix.count))
        }
        return filename
    }

    private static func firstNonEmpty(_ candidates: [String?]) -> String? {
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    fileprivate static func resolveHTTPURL(_ raw: String, relativeTo baseURL: URL) -> URL? {
        let trimmed = decodeHTMLEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL,
              let scheme = resolved.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return resolved
    }
}

// MARK: - RSS / Atom Latest Episode XML Parser

private final class LatestFeedEpisodeParserDelegate: NSObject, XMLParserDelegate {
    private let baseURL: URL

    var feedTitle: String?
    var feedAuthor: String?
    var feedImageURL: URL?

    var episodeTitle: String?
    var episodeAuthor: String?
    var episodeDescription: String?
    var episodeContent: String?
    var episodeImageURL: URL?
    var enclosureURL: URL?

    private var inEntry = false
    private var capturedFirstEntry = false
    private var inChannelImage = false
    private var currentText = ""

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = localName(elementName)
        currentText = ""

        if name == "item" || name == "entry" {
            if capturedFirstEntry {
                parser.abortParsing()
                return
            }
            inEntry = true
            return
        }

        if !inEntry && name == "image" {
            inChannelImage = true
        }

        if name == "image", let href = attributeDict["href"],
           let resolved = LiveWebArticleExtractor.resolveHTTPURL(href, relativeTo: baseURL) {
            if inEntry {
                if episodeImageURL == nil { episodeImageURL = resolved }
            } else if feedImageURL == nil {
                feedImageURL = resolved
            }
        }

        if inEntry {
            if name == "enclosure", let urlString = attributeDict["url"],
               let resolved = LiveWebArticleExtractor.resolveHTTPURL(urlString, relativeTo: baseURL) {
                let type = attributeDict["type"]?.lowercased() ?? ""
                if enclosureURL == nil || type.hasPrefix("audio/") {
                    enclosureURL = resolved
                }
            } else if name == "link",
                      attributeDict["rel"]?.lowercased() == "enclosure",
                      let href = attributeDict["href"],
                      let resolved = LiveWebArticleExtractor.resolveHTTPURL(href, relativeTo: baseURL) {
                let type = attributeDict["type"]?.lowercased() ?? ""
                if enclosureURL == nil || type.hasPrefix("audio/") {
                    enclosureURL = resolved
                }
            } else if name == "content",
                      let urlString = attributeDict["url"],
                      (attributeDict["medium"]?.lowercased() == "audio" || (attributeDict["type"]?.lowercased().hasPrefix("audio/") == true)),
                      let resolved = LiveWebArticleExtractor.resolveHTTPURL(urlString, relativeTo: baseURL) {
                if enclosureURL == nil {
                    enclosureURL = resolved
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let str = String(data: CDATABlock, encoding: .utf8) {
            currentText += str
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = localName(elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if inEntry {
            switch name {
            case "item", "entry":
                inEntry = false
                capturedFirstEntry = true
                parser.abortParsing()
            case "title":
                if episodeTitle == nil && !trimmed.isEmpty {
                    episodeTitle = LiveWebArticleExtractor.normalizeWhitespace(
                        LiveWebArticleExtractor.decodeHTMLEntities(trimmed)
                    )
                }
            case "description", "summary":
                if episodeDescription == nil && !trimmed.isEmpty {
                    episodeDescription = trimmed
                }
            case "encoded", "content":
                if episodeContent == nil && !trimmed.isEmpty {
                    episodeContent = trimmed
                }
            case "author", "creator", "name":
                if episodeAuthor == nil && !trimmed.isEmpty {
                    episodeAuthor = LiveWebArticleExtractor.normalizeWhitespace(
                        LiveWebArticleExtractor.decodeHTMLEntities(trimmed)
                    )
                }
            default:
                break
            }
        } else {
            switch name {
            case "image":
                inChannelImage = false
            case "url":
                if inChannelImage && feedImageURL == nil && !trimmed.isEmpty {
                    feedImageURL = LiveWebArticleExtractor.resolveHTTPURL(trimmed, relativeTo: baseURL)
                }
            case "title":
                if !inChannelImage && feedTitle == nil && !trimmed.isEmpty {
                    feedTitle = LiveWebArticleExtractor.normalizeWhitespace(
                        LiveWebArticleExtractor.decodeHTMLEntities(trimmed)
                    )
                }
            case "author", "creator":
                if feedAuthor == nil && !trimmed.isEmpty {
                    feedAuthor = LiveWebArticleExtractor.normalizeWhitespace(
                        LiveWebArticleExtractor.decodeHTMLEntities(trimmed)
                    )
                }
            default:
                break
            }
        }

        currentText = ""
    }

    private func localName(_ elementName: String) -> String {
        if let colon = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: colon)...]).lowercased()
        }
        return elementName.lowercased()
    }
}
