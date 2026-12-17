import Foundation
import os
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Single canonical X brand mark rendered from the bundled official `BrandX` asset.
///
/// Replaces all ad-hoc Unicode `𝕏` or serif `"X"` fallbacks across mastheads and embedded tweet cards.
public struct BrandXMarkView: View {
    public enum Style: Sendable {
        /// Seamless white X glyph blended onto dark masthead chrome (pure black matte disappears via `.screen`).
        case masthead
        /// Crisp rounded square X badge safe on every Light, Paper, Sepia, and Dark reader theme.
        case badge
    }

    public let size: CGFloat
    public let style: Style

    @Environment(\.colorScheme) private var colorScheme

    public init(size: CGFloat, style: Style = .badge) {
        self.size = size
        self.style = style
    }

    public var body: some View {
        switch style {
        case .masthead:
            Image("BrandX")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
                .blendMode(.screen)
                .accessibilityHidden(true)
        case .badge:
            let radius = max(4, size * 0.22)
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            Image("BrandX")
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(shape)
                .overlay(
                    shape.stroke(
                        Color.white.opacity(colorScheme == .dark ? 0.18 : 0.08),
                        lineWidth: DesignTokens.Border.hairline
                    )
                )
                .accessibilityHidden(true)
        }
    }
}

/// Signal-driven, zero-whitelist cache of publication brand metadata (`og:site_name` /
/// JSON-LD `publisher.name`, chromatic brand/theme colors, and permanent Cloudflare R2
/// wordmark/icon asset URLs) populated from Discover pre-hydration, Edge `/v1/publishers/brand`,
/// or on-device article extraction.
///
/// Persisted in a bounded LRU JSON file inside `Caches/` (never `UserDefaults`).
public enum EditorialBrandMetadataCache {
    public struct Entry: Codable, Sendable, Equatable {
        public var siteName: String?
        public var themeColorHex: String?
        public var darkSurfaceColorHex: String?
        public var logoLightURL: String?
        public var logoDarkURL: String?
        public var logoLightSVGURL: String?
        public var iconURL: String?
        public var brandColorSource: String?
        public var updatedAt: TimeInterval

        public init(
            siteName: String? = nil,
            themeColorHex: String? = nil,
            darkSurfaceColorHex: String? = nil,
            logoLightURL: String? = nil,
            logoDarkURL: String? = nil,
            logoLightSVGURL: String? = nil,
            iconURL: String? = nil,
            brandColorSource: String? = nil,
            updatedAt: TimeInterval = 0
        ) {
            self.siteName = siteName
            self.themeColorHex = themeColorHex
            self.darkSurfaceColorHex = darkSurfaceColorHex
            self.logoLightURL = logoLightURL
            self.logoDarkURL = logoDarkURL
            self.logoLightSVGURL = logoLightSVGURL
            self.iconURL = iconURL
            self.brandColorSource = brandColorSource
            self.updatedAt = updatedAt
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.siteName = try container.decodeIfPresent(String.self, forKey: .siteName)
            self.themeColorHex = try container.decodeIfPresent(String.self, forKey: .themeColorHex)
            self.darkSurfaceColorHex = try container.decodeIfPresent(String.self, forKey: .darkSurfaceColorHex)
            self.logoLightURL = try container.decodeIfPresent(String.self, forKey: .logoLightURL)
            self.logoDarkURL = try container.decodeIfPresent(String.self, forKey: .logoDarkURL)
            self.logoLightSVGURL = try container.decodeIfPresent(String.self, forKey: .logoLightSVGURL)
            self.iconURL = try container.decodeIfPresent(String.self, forKey: .iconURL)
            self.brandColorSource = try container.decodeIfPresent(String.self, forKey: .brandColorSource)
            self.updatedAt = try container.decodeIfPresent(TimeInterval.self, forKey: .updatedAt) ?? 0
        }
    }

    private struct CacheState: Sendable {
        var entries: [String: Entry] = [:]
        var isDiskLoaded: Bool = false
        var isDiskLoading: Bool = false
    }

    private static let maxEntries = 250
    private static let lock = OSAllocatedUnfairLock<CacheState>(initialState: CacheState())

    private static var cacheFileURL: URL? {
        FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("readerpod_pub_brand_meta_v2.json")
    }

    /// Asynchronously hydrates the persistent brand metadata JSON cache off MainActor.
    /// Safe to invoke eagerly at app startup and lazily on first memory lookup.
    public nonisolated static func preloadFromDiskAsync() {
        let shouldStart = lock.withLock { state -> Bool in
            guard !state.isDiskLoaded, !state.isDiskLoading else { return false }
            state.isDiskLoading = true
            return true
        }
        guard shouldStart else { return }
        let fileURL = cacheFileURL
        // detached-justification: hydrate publication brand metadata JSON from Caches/ off MainActor.
        Task.detached(priority: .utility) {
            var decoded: [String: Entry] = [:]
            var needsRepersist = false
            if let fileURL,
               let data = try? Data(contentsOf: fileURL),
               var loaded = try? JSONDecoder().decode([String: Entry].self, from: data) {
                // Self-heal any legacy cache entries saved under subdomain aliases before canonicalization.
                let legacyPoisonedKeys = loaded.keys.filter { key in
                    EditorialMastheadPolicy.canonicalBrandDomain(for: key) != key
                        || EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: key)
                }
                if !legacyPoisonedKeys.isEmpty {
                    for key in legacyPoisonedKeys {
                        loaded.removeValue(forKey: key)
                    }
                    needsRepersist = true
                }
                decoded = loaded
            }

            let decodedSnapshot = decoded
            let shouldRepersist = needsRepersist
            let snapshotToPersist: [String: Entry]? = lock.withLock { state in
                let hadEarlyMutations = !state.entries.isEmpty
                var merged = decodedSnapshot
                for (domain, inMemoryEntry) in state.entries {
                    if let diskEntry = merged[domain], diskEntry.updatedAt > inMemoryEntry.updatedAt {
                        continue
                    }
                    merged[domain] = inMemoryEntry
                }
                state.entries = merged
                state.isDiskLoaded = true
                state.isDiskLoading = false
                return (shouldRepersist || hadEarlyMutations) ? merged : nil
            }

            if let snapshotToPersist {
                persistAsync(snapshotToPersist)
            }
        }
    }

    private static func readEntryMemoryOnly(for domain: String) -> Entry? {
        let (entry, needsPreload) = lock.withLock { state -> (Entry?, Bool) in
            let needs = !state.isDiskLoaded && !state.isDiskLoading
            return (state.entries[domain], needs)
        }
        if needsPreload {
            preloadFromDiskAsync()
        }
        return entry
    }

    private static func persistAsync(_ snapshot: [String: Entry]) {
        guard let url = cacheFileURL else { return }
        // detached-justification: Atomic JSON cache flush decouples disk I/O from synchronous lock-guarded cache mutations.
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// Normalizes a candidate hex color string (`#RGB` or `#RRGGBB`) and rejects neutral/achromatic values
    /// (such as `#ffffff`, `#000000`, or dark UI chrome grays like `#16171d`).
    public nonisolated static func normalizedChromaticHex(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return nil }
        let hexBody = String(trimmed.dropFirst()).lowercased()
        let expanded: String
        if hexBody.count == 3 {
            expanded = hexBody.map { "\($0)\($0)" }.joined()
        } else if hexBody.count == 6 {
            expanded = hexBody
        } else {
            return nil
        }
        guard let rgb = UInt32(expanded, radix: 16) else { return nil }
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        let delta = maxC - minC
        let saturation = maxC > 0 ? (delta / maxC) : 0
        guard maxC >= 0.12, saturation >= 0.18, !(maxC > 0.92 && saturation < 0.16) else {
            return nil
        }
        return "#\(expanded)"
    }

    private static func normalizedSiteName(_ raw: String?, domain: String) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 2, cleaned.count <= 60 else { return nil }
        let lower = cleaned.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower == "home" || lower == "index" {
            return nil
        }
        if lower == domain.lowercased() {
            return nil
        }
        return cleaned
    }

    private static func normalizedRemoteURLString(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url.absoluteString
    }

    /// Returns a verified raster asset URL safe for `UIImage(data:)` decoding (never `.svg`).
    private static func normalizedRasterAssetURL(_ raw: String?) -> URL? {
        guard let normalized = normalizedRemoteURLString(raw),
              let url = URL(string: normalized),
              url.pathExtension.lowercased() != "svg" else {
            return nil
        }
        return url
    }

    private static func normalizedColorSource(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }
        return trimmed
    }

    public nonisolated static func record(
        domain rawDomain: String,
        siteName rawSiteName: String?,
        themeColorHex rawThemeColor: String?
    ) {
        recordBrandProfile(
            domain: rawDomain,
            siteName: rawSiteName,
            brandColorHex: rawThemeColor
        )
    }

    public nonisolated static func recordBrandProfile(_ profile: PublisherBrandProfile) {
        recordBrandProfile(
            domain: profile.domain,
            siteName: profile.siteName,
            brandColorHex: profile.brandColorHex,
            darkSurfaceColorHex: profile.resolvedDarkSurfaceColorHex,
            brandColorSource: profile.brandColorSource,
            logoLightURL: profile.logoLightURL,
            logoDarkURL: profile.logoDarkURL,
            logoLightSVGURL: profile.logoLightSVGURL,
            iconURL: profile.iconURL
        )
    }

    private static func isAuthoritativeCloudColorSource(_ source: String?) -> Bool {
        guard let source else { return false }
        return source == "firecrawl_brandfetch" || source == "discover_r2" || source == "svg_fill"
    }

    public nonisolated static func recordBrandProfile(
        domain rawDomain: String,
        siteName rawSiteName: String? = nil,
        brandColorHex rawBrandColorHex: String? = nil,
        darkSurfaceColorHex rawDarkSurfaceColorHex: String? = nil,
        brandColorSource rawBrandColorSource: String? = nil,
        logoLightURL rawLogoLightURL: String? = nil,
        logoDarkURL rawLogoDarkURL: String? = nil,
        logoLightSVGURL rawLogoLightSVGURL: String? = nil,
        iconURL rawIconURL: String? = nil
    ) {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty, domain.contains(".") else { return }
        if EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: domain)
            && isAuthoritativeCloudColorSource(rawBrandColorSource) {
            return
        }

        let cleanSiteName = normalizedSiteName(rawSiteName, domain: domain)
        let cleanHex = normalizedChromaticHex(rawBrandColorHex)
        let cleanDarkSurfaceHex: String? = {
            guard let normalized = EditorialMastheadPolicy.normalizedHex(rawDarkSurfaceColorHex),
                  let lum = EditorialMastheadPolicy.relativeLuminance(ofHex: normalized),
                  lum <= EditorialMastheadPolicy.deepDarkBannerMaxLuminance else {
                return nil
            }
            return normalized
        }()
        let cleanColorSource = normalizedColorSource(rawBrandColorSource)
        let cleanLogoLightURL = normalizedRasterAssetURL(rawLogoLightURL)?.absoluteString
        let cleanLogoDarkURL = normalizedRasterAssetURL(rawLogoDarkURL)?.absoluteString
        let cleanLogoLightSVGURL = normalizedRemoteURLString(rawLogoLightSVGURL)
        let cleanIconURL = normalizedRasterAssetURL(rawIconURL)?.absoluteString

        guard cleanSiteName != nil
            || cleanHex != nil
            || cleanDarkSurfaceHex != nil
            || cleanColorSource != nil
            || cleanLogoLightURL != nil
            || cleanLogoDarkURL != nil
            || cleanLogoLightSVGURL != nil
            || cleanIconURL != nil else {
            return
        }

        struct MutationResult: Sendable {
            let snapshot: [String: Entry]?
            let colorChanged: Bool
            let logoChanged: Bool
            let needsPreload: Bool
        }

        let result: MutationResult = lock.withLock { state in
            let needsPreload = !state.isDiskLoaded && !state.isDiskLoading
            var dict = state.entries
            var existing = dict[domain] ?? Entry()
            var changed = false
            var colorChanged = false
            var logoChanged = false

            if let cleanSiteName, existing.siteName != cleanSiteName {
                existing.siteName = cleanSiteName
                changed = true
            }
            let incomingIsAuthoritative = isAuthoritativeCloudColorSource(cleanColorSource)
            let existingIsAuthoritative = isAuthoritativeCloudColorSource(existing.brandColorSource)
            let allowColorUpdate = incomingIsAuthoritative || !existingIsAuthoritative || existing.themeColorHex == nil
            if let cleanHex, allowColorUpdate, existing.themeColorHex != cleanHex {
                existing.themeColorHex = cleanHex
                changed = true
                colorChanged = true
            }
            if let cleanDarkSurfaceHex, existing.darkSurfaceColorHex != cleanDarkSurfaceHex {
                existing.darkSurfaceColorHex = cleanDarkSurfaceHex
                changed = true
                colorChanged = true
            }
            if let cleanColorSource,
               (incomingIsAuthoritative || !existingIsAuthoritative || existing.brandColorSource == nil),
               existing.brandColorSource != cleanColorSource {
                existing.brandColorSource = cleanColorSource
                changed = true
            }
            if let cleanLogoLightURL, existing.logoLightURL != cleanLogoLightURL {
                existing.logoLightURL = cleanLogoLightURL
                changed = true
                logoChanged = true
            }
            if let cleanLogoDarkURL, existing.logoDarkURL != cleanLogoDarkURL {
                existing.logoDarkURL = cleanLogoDarkURL
                changed = true
                logoChanged = true
            }
            if let cleanLogoLightSVGURL, existing.logoLightSVGURL != cleanLogoLightSVGURL {
                existing.logoLightSVGURL = cleanLogoLightSVGURL
                changed = true
            }
            if let cleanIconURL, existing.iconURL != cleanIconURL {
                existing.iconURL = cleanIconURL
                changed = true
            }

            guard changed else {
                return MutationResult(snapshot: nil, colorChanged: false, logoChanged: false, needsPreload: needsPreload)
            }
            existing.updatedAt = Date().timeIntervalSince1970
            dict[domain] = existing
            if dict.count > maxEntries {
                let overflow = dict.count - maxEntries
                let oldestKeys = dict
                    .sorted { $0.value.updatedAt < $1.value.updatedAt }
                    .prefix(overflow)
                    .map(\.key)
                for key in oldestKeys {
                    dict.removeValue(forKey: key)
                }
            }
            state.entries = dict
            return MutationResult(
                snapshot: state.isDiskLoaded ? dict : nil,
                colorChanged: colorChanged,
                logoChanged: logoChanged,
                needsPreload: needsPreload
            )
        }

        if result.needsPreload {
            preloadFromDiskAsync()
        }
        if result.colorChanged {
            EditorialBrandColorExtractor.invalidateColorCache(for: domain)
        }
        if result.logoChanged {
            #if canImport(UIKit)
            PublisherWordmarkService.invalidateWordmarkCache(for: domain)
            #endif
        }
        if let snapshot = result.snapshot {
            persistAsync(snapshot)
        }
    }

    public nonisolated static func siteName(for rawDomain: String) -> String? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return nil }
        return readEntryMemoryOnly(for: domain)?.siteName
    }

    public nonisolated static func themeColorHex(for rawDomain: String) -> String? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return nil }
        return readEntryMemoryOnly(for: domain)?.themeColorHex
    }

    public nonisolated static func darkSurfaceColorHex(for rawDomain: String) -> String? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return nil }
        return readEntryMemoryOnly(for: domain)?.darkSurfaceColorHex
    }

    /// Permanent Cloudflare R2 raster wordmark URL (`logo_light_url`) safe for `UIImage` rendering.
    public nonisolated static func logoLightURL(for rawDomain: String) -> URL? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return nil }
        let raw = readEntryMemoryOnly(for: domain)?.logoLightURL
        return normalizedRasterAssetURL(raw)
    }

    /// Permanent Cloudflare R2 dark-variant raster wordmark URL (`logo_dark_url`).
    public nonisolated static func logoDarkURL(for rawDomain: String) -> URL? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return nil }
        let raw = readEntryMemoryOnly(for: domain)?.logoDarkURL
        return normalizedRasterAssetURL(raw)
    }

    /// Permanent Cloudflare R2 lossless vector wordmark URL metadata (`logo_light_svg_url`).
    public nonisolated static func logoLightSVGURL(for rawDomain: String) -> URL? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return nil }
        let raw = readEntryMemoryOnly(for: domain)?.logoLightSVGURL
        guard let normalized = normalizedRemoteURLString(raw) else { return nil }
        return URL(string: normalized)
    }

    /// Permanent Cloudflare R2 raster square icon URL (`icon_url`) safe for `UIImage` rendering.
    public nonisolated static func iconURL(for rawDomain: String) -> URL? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return nil }
        let raw = readEntryMemoryOnly(for: domain)?.iconURL
        return normalizedRasterAssetURL(raw)
    }

    public nonisolated static func brandColorSource(for rawDomain: String) -> String? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return nil }
        return readEntryMemoryOnly(for: domain)?.brandColorSource
    }

    /// Returns `true` when this domain already holds permanent R2 brand metadata (from Discover
    /// pre-hydration or an earlier `/v1/publishers/brand` lookup), avoiding unnecessary Edge calls.
    /// Single-article `first_party_html` hints alone do NOT mark a domain permanent so cloud logos
    /// and canonical domain colors are always fetched once.
    public nonisolated static func hasPermanentBrandMetadata(for rawDomain: String) -> Bool {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return false }
        guard let entry = readEntryMemoryOnly(for: domain) else { return false }
        if entry.logoLightURL != nil || entry.logoDarkURL != nil || entry.iconURL != nil {
            return true
        }
        if isAuthoritativeCloudColorSource(entry.brandColorSource) || entry.brandColorSource == "none" {
            return true
        }
        return false
    }
}

/// Resilient Edge client for `GET /v1/publishers/brand?domain=...` with in-flight request
/// deduplication and per-session negative caching so failed/offline lookups never hammer the Edge.
public actor PublisherBrandRegistryClient {
    public static let shared = PublisherBrandRegistryClient()

    private enum SessionCacheState: Sendable {
        case found(PublisherBrandProfile)
        case negative
    }

    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "PublisherBrandRegistry")

    private let baseURLProvider: @Sendable () -> URL
    private var inFlight: [String: Task<PublisherBrandProfile?, Never>] = [:]
    private var sessionCache: [String: SessionCacheState] = [:]
    private var cacheLease: LiveServicesManager.ProductReadLease?

    public init(
        baseURLProvider: @escaping @Sendable () -> URL = { LiveServicesManager.apiBaseURL }
    ) {
        self.baseURLProvider = baseURLProvider
    }

    public static func resolve(
        domain: String,
        themeColorHint: String? = nil,
        siteNameHint: String? = nil,
        forceRefresh: Bool = false
    ) async -> PublisherBrandProfile? {
        await shared.resolve(
            domain: domain,
            themeColorHint: themeColorHint,
            siteNameHint: siteNameHint,
            forceRefresh: forceRefresh
        )
    }

    public func resolve(
        domain rawDomain: String,
        themeColorHint: String? = nil,
        siteNameHint: String? = nil,
        forceRefresh: Bool = false
    ) async -> PublisherBrandProfile? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty,
              domain.contains("."),
              !EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: domain) else {
            return nil
        }

        guard let lease = await LiveServicesManager.productReadLease else { return nil }
        if cacheLease != lease {
            inFlight.values.forEach { $0.cancel() }
            inFlight.removeAll()
            sessionCache.removeAll()
            cacheLease = lease
        }
        if !forceRefresh, let cached = sessionCache[domain] {
            switch cached {
            case .found(let profile):
                return profile
            case .negative:
                return nil
            }
        }

        if let existingTask = inFlight[domain] {
            let existing = await existingTask.value
            guard await LiveServicesManager.productReadLease == lease, cacheLease == lease else { return nil }
            return existing
        }

        let resolvedThemeColor = EditorialBrandMetadataCache.normalizedChromaticHex(themeColorHint)
            ?? EditorialBrandMetadataCache.themeColorHex(for: domain)
        let trimmedSiteHint = siteNameHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSiteName = (trimmedSiteHint?.isEmpty == false ? trimmedSiteHint : nil)
            ?? EditorialBrandMetadataCache.siteName(for: domain)

        let task = Task<PublisherBrandProfile?, Never> { [baseURLProvider] in
            await Self.fetchFromEdge(
                domain: domain,
                themeColorHint: resolvedThemeColor,
                siteNameHint: resolvedSiteName,
                baseURL: baseURLProvider()
            )
        }
        inFlight[domain] = task
        let profile = await task.value
        guard await LiveServicesManager.productReadLease == lease, cacheLease == lease else { return nil }
        inFlight.removeValue(forKey: domain)

        if let profile {
            sessionCache[domain] = .found(profile)
            EditorialBrandMetadataCache.recordBrandProfile(profile)
        } else {
            sessionCache[domain] = .negative
        }
        return profile
    }

    public func clearSessionCache() {
        sessionCache.removeAll()
    }

    private static func fetchFromEdge(
        domain: String,
        themeColorHint: String?,
        siteNameHint: String?,
        baseURL: URL
    ) async -> PublisherBrandProfile? {
        let endpoint = baseURL
            .appendingPathComponent("publishers")
            .appendingPathComponent("brand")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var queryItems = [URLQueryItem(name: "domain", value: domain)]
        if let themeColorHint, !themeColorHint.isEmpty {
            queryItems.append(URLQueryItem(name: "theme_color", value: themeColorHint))
        }
        if let siteNameHint, !siteNameHint.isEmpty {
            queryItems.append(URLQueryItem(name: "site_name", value: siteNameHint))
        }
        components.queryItems = queryItems
        guard let requestURL = components.url else { return nil }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 14
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await LiveServicesManager.dataForProductRead(request, purpose: .publisher)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                logger.debug("Publisher brand lookup returned HTTP \(status) for \(domain, privacy: .public)")
                return nil
            }
            return try JSONDecoder().decode(PublisherBrandProfile.self, from: data)
        } catch {
            logger.debug("Publisher brand lookup failed for \(domain, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}

/// Permanent Cloudflare R2 publisher wordmark & icon resolver (100% decoupled from Brandfetch Logo API).
///
/// Resolution priority:
/// - Horizontal wordmark: Permanent Cloudflare R2 PNGs (`logoLightURL`, then `logoDarkURL`) generated
///   once at the Edge via Firecrawl + `@resvg/resvg-wasm` SVG->PNG rasterization and cached in
///   `EditorialBrandMetadataCache` (hydrated on Frame 0 from Discover or `PublisherBrandRegistryClient`).
/// - Square icon: Permanent Cloudflare R2 PNG icon (`EditorialBrandMetadataCache.iconURL`).
///
/// Zero `BRANDFETCH_CLIENT_ID` or direct `cdn.brandfetch.io` requests from iOS.
public enum PublisherWordmarkService {
    public struct ResolvedWordmark: Sendable {
        #if canImport(UIKit)
        public let image: UIImage
        #endif
        public let metrics: EditorialWordmarkVisualMetrics
        /// True when the returned wordmark is dark-ink only and should be rendered white on dark mastheads.
        public var needsWhiteTint: Bool { metrics.needsWhiteTintOnDark }
        /// True when the returned wordmark is near-white monochrome ink and should be rendered dark on light mastheads.
        public var needsDarkTintOnLight: Bool { metrics.needsDarkTintOnLight }
    }

    public struct ResolvedWordmarkSet: Sendable {
        /// Wordmark suitable for light paper/tinted editorial mastheads (e.g. crimson Aeon, black WSJ).
        public let lightCanvasLogo: ResolvedWordmark?
        /// Wordmark suitable for dark brand mastheads & Dark Mode (e.g. white TopGear, white-tile WIRED).
        public let darkCanvasLogo: ResolvedWordmark?

        public var isEmpty: Bool {
            lightCanvasLogo == nil && darkCanvasLogo == nil
        }

        /// Selects the optimal wordmark for a resolved Apple News masthead decision.
        public func preferredWordmark(preferDarkInk: Bool) -> ResolvedWordmark? {
            if preferDarkInk {
                return lightCanvasLogo ?? darkCanvasLogo
            }
            return darkCanvasLogo ?? lightCanvasLogo
        }
    }

    private enum WordmarkCacheState: Sendable {
        case found(ResolvedWordmarkSet)
        case missing
    }

    private static let lock = OSAllocatedUnfairLock<[String: WordmarkCacheState]>(initialState: [:])

    /// Preferred horizontal wordmark PNG URL from permanent Cloudflare R2 (`logoDarkURL` -> `logoLightURL`).
    public nonisolated static func wordmarkURL(for rawDomain: String) -> URL? {
        guard let domain = cleanLookupDomain(from: rawDomain) else { return nil }
        return EditorialBrandMetadataCache.logoDarkURL(for: domain)
            ?? EditorialBrandMetadataCache.logoLightURL(for: domain)
    }

    /// Preferred square icon PNG URL from permanent Cloudflare R2 (`EditorialBrandMetadataCache.iconURL`).
    public nonisolated static func iconURL(for rawDomain: String) -> URL? {
        guard let domain = cleanLookupDomain(from: rawDomain) else { return nil }
        return EditorialBrandMetadataCache.iconURL(for: domain)
    }

    private nonisolated static func cleanLookupDomain(from rawDomain: String) -> String? {
        let normalized = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !normalized.isEmpty,
              normalized.contains("."),
              !EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: normalized) else {
            return nil
        }
        return normalized
    }

    #if canImport(UIKit)
    public nonisolated static func invalidateWordmarkCache(for rawDomain: String) {
        guard let domain = cleanLookupDomain(from: rawDomain) else { return }
        _ = lock.withLock { $0.removeValue(forKey: domain) }
    }

    public static func cachedWordmarkSet(for rawDomain: String) -> ResolvedWordmarkSet? {
        guard let domain = cleanLookupDomain(from: rawDomain) else { return nil }
        if let state = lock.withLock({ $0[domain] }) {
            switch state {
            case .found(let set): return set
            case .missing: return nil
            }
        }
        let darkURL = EditorialBrandMetadataCache.logoDarkURL(for: domain)
        let lightURL = EditorialBrandMetadataCache.logoLightURL(for: domain)
        let cachedDark = darkURL.flatMap { RemoteImageCache.shared.memoryImage(for: $0) }
        let cachedLight: UIImage? = {
            guard let lightURL else { return nil }
            if lightURL == darkURL { return cachedDark }
            return RemoteImageCache.shared.memoryImage(for: lightURL)
        }()
        let built = buildWordmarkSet(darkVariantImage: cachedDark, lightVariantImage: cachedLight)
        if !built.isEmpty {
            // Only lock-cache if all configured variants are already hydrated so a partial memory hit
            // does not prevent the sibling variant from loading asynchronously.
            let darkReady = (darkURL == nil) || (cachedDark != nil)
            let lightReady = (lightURL == nil) || (cachedLight != nil)
            if darkReady && lightReady {
                lock.withLock { $0[domain] = .found(built) }
            }
            return built
        }
        return nil
    }

    public static func resolveWordmarkSet(for rawDomain: String) async -> ResolvedWordmarkSet? {
        guard let domain = cleanLookupDomain(from: rawDomain) else { return nil }
        if let state = lock.withLock({ $0[domain] }) {
            switch state {
            case .found(let set): return set
            case .missing: return nil
            }
        }
        let darkURL = EditorialBrandMetadataCache.logoDarkURL(for: domain)
        let lightURL = EditorialBrandMetadataCache.logoLightURL(for: domain)
        guard darkURL != nil || lightURL != nil else { return nil }

        async let darkImageTask: UIImage? = fetchValidWordmarkImage(for: darkURL)
        async let lightImageTask: UIImage? = (lightURL == darkURL) ? nil : fetchValidWordmarkImage(for: lightURL)

        let darkImage = await darkImageTask
        let lightImage = (lightURL == darkURL) ? darkImage : await lightImageTask

        let set = buildWordmarkSet(darkVariantImage: darkImage, lightVariantImage: lightImage)
        if !set.isEmpty {
            lock.withLock { $0[domain] = .found(set) }
            return set
        }
        lock.withLock { $0[domain] = .missing }
        return nil
    }

    public static func cachedWordmark(for rawDomain: String) -> ResolvedWordmark? {
        cachedWordmarkSet(for: rawDomain)?.preferredWordmark(preferDarkInk: true)
    }

    public static func resolveWordmark(for rawDomain: String) async -> ResolvedWordmark? {
        await resolveWordmarkSet(for: rawDomain)?.preferredWordmark(preferDarkInk: true)
    }

    /// Minimum width-to-height ratio required for a horizontal publication wordmark.
    /// Square icons (`~1:1`, e.g. app icons or favicons returned as logos) must NOT float alone
    /// inside the 54pt masthead band without a publication title.
    public nonisolated static let minimumHorizontalWordmarkAspectRatio: CGFloat = 1.55

    private static func isHorizontalWordmark(_ image: UIImage) -> Bool {
        guard image.size.width >= 24, image.size.height >= 10 else { return false }
        return (image.size.width / image.size.height) >= minimumHorizontalWordmarkAspectRatio
    }

    private static func fetchValidWordmarkImage(for url: URL?) async -> UIImage? {
        guard let url,
              let image = await RemoteImageCache.shared.image(for: url),
              isHorizontalWordmark(image) else {
            return nil
        }
        return image
    }

    /// Classifies downloaded wordmark variants using real pixel luminance & chromaticity so
    /// single-variant domains (or fallback URLs) are always paired with the right light/dark canvas.
    private static func buildWordmarkSet(
        darkVariantImage: UIImage?,
        lightVariantImage: UIImage?
    ) -> ResolvedWordmarkSet {
        var lightCanvas: ResolvedWordmark?
        var darkCanvas: ResolvedWordmark?

        if let darkImg = darkVariantImage, isHorizontalWordmark(darkImg) {
            let resolved = ResolvedWordmark(image: darkImg, metrics: measureWordmarkMetrics(darkImg))
            if resolved.metrics.isLegibleOnLightSurface {
                lightCanvas = resolved
            } else if darkCanvas == nil {
                darkCanvas = resolved
            }
        }

        if let lightImg = lightVariantImage, isHorizontalWordmark(lightImg) {
            let resolved = ResolvedWordmark(image: lightImg, metrics: measureWordmarkMetrics(lightImg))
            if resolved.metrics.isLegibleOnDarkSurface {
                darkCanvas = resolved
            } else if lightCanvas == nil {
                // `publisher_logo_url` fallback pointed at a dark-ink logo (e.g. Discover summary
                // when only `logo_dark_r2_key` existed) — route it accurately to `lightCanvasLogo`.
                lightCanvas = resolved
            } else if darkCanvas == nil {
                darkCanvas = resolved
            }
        }

        return ResolvedWordmarkSet(lightCanvasLogo: lightCanvas, darkCanvasLogo: darkCanvas)
    }

    /// Background-warms permanent R2 wordmarks (both light & dark variants) & icons for hydrated
    /// Discover domains so tapping any article renders its Apple News masthead on Frame 0.
    public static func warmPermanentR2Assets(forDomains rawDomains: [String]) {
        var seen = Set<String>()
        var domainsToWarm: [String] = []
        for rawDomain in rawDomains {
            guard let domain = cleanLookupDomain(from: rawDomain),
                  seen.insert(domain).inserted else {
                continue
            }
            if EditorialBrandMetadataCache.logoDarkURL(for: domain) != nil
                || EditorialBrandMetadataCache.logoLightURL(for: domain) != nil
                || EditorialBrandMetadataCache.iconURL(for: domain) != nil {
                domainsToWarm.append(domain)
                if domainsToWarm.count >= 40 {
                    break
                }
            }
        }
        guard !domainsToWarm.isEmpty else { return }

        // detached-justification: Bounded (maxConcurrent = 4) background R2 asset pre-warming decoupled from UI launch path.
        Task.detached(priority: .utility) {
            let maxConcurrent = 4
            await withTaskGroup(of: Void.self) { group in
                var nextIndex = 0
                while nextIndex < min(maxConcurrent, domainsToWarm.count) {
                    let domain = domainsToWarm[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await Self.warmSingleDomainR2Assets(domain)
                    }
                }
                while await group.next() != nil {
                    guard nextIndex < domainsToWarm.count else { continue }
                    let domain = domainsToWarm[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await Self.warmSingleDomainR2Assets(domain)
                    }
                }
            }
        }
    }

    private static func warmSingleDomainR2Assets(_ domain: String) async {
        _ = await resolveWordmarkSet(for: domain)
        if let r2IconURL = EditorialBrandMetadataCache.iconURL(for: domain) {
            _ = await RemoteImageCache.shared.image(for: r2IconURL)
        }
    }

    /// Measures real sRGB WCAG luminance and chromaticity of opaque wordmark pixels so chromatic
    /// logos (e.g. crimson Aeon) stay un-tinted on light paper while dark monochrome marks tint white
    /// only when rendered on dark surfaces.
    private static func measureWordmarkMetrics(_ image: UIImage) -> EditorialWordmarkVisualMetrics {
        guard let cgImage = image.cgImage else {
            return EditorialWordmarkVisualMetrics(meanLuminance: 0.2, isChromaticInk: false)
        }
        let sampleW = 48
        let sampleH = 20
        let bytesPerRow = sampleW * 4
        var pixels = [UInt8](repeating: 0, count: sampleH * bytesPerRow)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixels,
                  width: sampleW,
                  height: sampleH,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return EditorialWordmarkVisualMetrics(meanLuminance: 0.2, isChromaticInk: false)
        }
        ctx.clear(CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var lumaSum: Double = 0
        var opaqueCount: Double = 0
        var chromaticCount: Double = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = pixels[i + 3]
            guard alpha >= 180 else { continue }
            let a = Double(alpha) / 255.0
            let r = min(1.0, (Double(pixels[i]) / 255.0) / a)
            let g = min(1.0, (Double(pixels[i + 1]) / 255.0) / a)
            let b = min(1.0, (Double(pixels[i + 2]) / 255.0) / a)
            lumaSum += EditorialMastheadPolicy.relativeLuminance(r: r, g: g, b: b)
            opaqueCount += 1

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let saturation = maxC > 0 ? ((maxC - minC) / maxC) : 0
            if maxC >= 0.14 && saturation >= 0.22 {
                chromaticCount += 1
            }
        }
        guard opaqueCount >= 6 else {
            return EditorialWordmarkVisualMetrics(meanLuminance: 0.2, isChromaticInk: false)
        }
        let meanLum = lumaSum / opaqueCount
        let isChromatic = (chromaticCount / opaqueCount) >= 0.25
        return EditorialWordmarkVisualMetrics(meanLuminance: meanLum, isChromaticInk: isChromatic)
    }
    #endif
}
