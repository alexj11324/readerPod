import os
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Persists real podcast/video/article cover artwork URLs (e.g. iTunes `artworkUrl600`)
/// keyed by item ID, normalized canonical URL, and normalized episode title so Queue/Inbox/Reader
/// rows immediately render real show cover art instead of a generic platform icon.
public enum PodcastArtworkCache {
    private static let storageKey = "readerpod.podcast_artwork_cache.v1"
    private static let cacheLock = OSAllocatedUnfairLock<[String: String]?>(initialState: nil)

    private static func normalizedKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func loadLocked(_ state: inout [String: String]?) -> [String: String] {
        if let cached = state {
            return cached
        }
        let loaded = (UserDefaults.standard.dictionary(forKey: storageKey) as? [String: String]) ?? [:]
        state = loaded
        return loaded
    }

    public static func store(url: URL, itemID: String, canonicalURL: String, title: String) {
        let value = url.absoluteString
        guard !value.isEmpty else { return }
        let updated = cacheLock.withLock { state -> [String: String] in
            var dict = loadLocked(&state)
            if !itemID.isEmpty { dict["id:\(itemID)"] = value }
            let normURL = normalizedKey(canonicalURL)
            if !normURL.isEmpty { dict["url:\(normURL)"] = value }
            let normTitle = normalizedKey(title)
            if normTitle.count >= 6 { dict["title:\(normTitle)"] = value }
            state = dict
            return dict
        }
        UserDefaults.standard.set(updated, forKey: storageKey)
    }

    public static func url(itemID: String, canonicalURL: String, title: String) -> URL? {
        let dict = cacheLock.withLock { state in
            loadLocked(&state)
        }
        let candidates = [
            "id:\(itemID)",
            "url:\(normalizedKey(canonicalURL))",
            "title:\(normalizedKey(title))"
        ]
        for key in candidates {
            if let raw = dict[key], let url = URL(string: raw) {
                return url
            }
        }
        return nil
    }
}

/// Persists per-item / per-author avatar URLs (e.g. Author Registry portraits & X profile photos)
/// scoped by `author_id` and composite `(domain, authorName)` keys without colliding across
/// shared-hosting domains or multi-author publications.
public enum AuthorAvatarCache {
    private static let sharedStore = AuthorAvatarCacheStore(
        storageKey: AuthorAvatarCacheStore.defaultStorageKey,
        maxEntries: 300
    )

    public static func store(
        url: URL,
        authorID: String? = nil,
        itemID: String = "",
        authorName: String = "",
        domain: String? = nil
    ) {
        sharedStore.store(
            url: url,
            authorID: authorID,
            itemID: itemID,
            authorName: authorName,
            domain: domain
        )
    }

    public static func url(
        authorID: String? = nil,
        itemID: String = "",
        authorName: String = "",
        domain: String? = nil
    ) -> URL? {
        sharedStore.url(
            authorID: authorID,
            itemID: itemID,
            authorName: authorName,
            domain: domain
        )
    }

    public static func clearMemoryCache() {
        sharedStore.clear()
    }
}

/// Reusable website favicon / show artwork view that prioritizes real cover artwork when
/// available (e.g. podcast show `artworkUrl600`), then resolves known publications instantly
/// from bundled brand assets, and loads other sites via Google's high-resolution favicon service.
public struct SourceFaviconView: View {
    public let domain: String
    public let fallbackTitle: String
    public let artworkURL: URL?
    public let size: CGFloat
    public let cornerRadius: CGFloat
    public let isCircular: Bool
    public let preferSiteIconOnly: Bool

    @Environment(\.colorScheme) private var colorScheme

    private nonisolated static let bundledBrandMap: [(suffix: String, asset: String)] = [
        ("theatlantic.com", "BrandAtlantic"),
        ("substack.com", "BrandSubstack"),
        ("x.com", "BrandX"),
        ("twitter.com", "BrandX"),
        ("youtube.com", "BrandYouTube"),
        ("youtu.be", "BrandYouTube"),
        ("nytimes.com", "BrandNYT"),
        ("podcasts.apple.com", "BrandPodcasts"),
        ("wordpress.com", "BrandWordPress"),
        ("wsj.com", "BrandWSJ"),
        ("economist.com", "BrandEconomist"),
        ("newyorker.com", "BrandNewYorker"),
        ("bloomberg.com", "BrandBloomberg")
    ]

    /// Single source of truth for resolving a bundled `.xcassets` brand icon asset name for `rawDomain`.
    public nonisolated static func bundledBrandAssetName(for rawDomain: String) -> String? {
        let normalized = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
        guard !normalized.isEmpty else { return nil }
        for entry in bundledBrandMap {
            if normalized == entry.suffix || normalized.hasSuffix(".\(entry.suffix)") {
                return entry.asset
            }
        }
        return nil
    }

    /// Single source of truth for whether the app bundle ships a bespoke brand asset for `rawDomain`.
    public nonisolated static func hasBundledBrand(for rawDomain: String) -> Bool {
        bundledBrandAssetName(for: rawDomain) != nil
    }

    public init(
        domain: String,
        fallbackTitle: String = "",
        artworkURL: URL? = nil,
        size: CGFloat = 40,
        cornerRadius: CGFloat = 10,
        isCircular: Bool = false,
        preferSiteIconOnly: Bool = false
    ) {
        self.domain = domain
        self.fallbackTitle = fallbackTitle
        self.artworkURL = artworkURL
        self.size = size
        self.cornerRadius = cornerRadius
        self.isCircular = isCircular
        self.preferSiteIconOnly = preferSiteIconOnly
    }

    private var cleanDomain: String {
        let trimmed = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"),
           let host = URL(string: trimmed)?.host?.lowercased() {
            return host.replacingOccurrences(of: "www.", with: "")
        }
        return trimmed
            .replacingOccurrences(of: "www.", with: "")
            .components(separatedBy: "/").first ?? trimmed
    }

    private var bundledBrandAssetName: String? {
        guard !cleanDomain.isEmpty else { return nil }
        for entry in Self.bundledBrandMap {
            if cleanDomain == entry.suffix || cleanDomain.hasSuffix(".\(entry.suffix)") {
                return entry.asset
            }
        }
        return nil
    }

    private var faviconURL: URL? {
        guard !cleanDomain.isEmpty, cleanDomain.contains(".") else { return nil }
        let encoded = cleanDomain.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? cleanDomain
        return URL(string: "https://www.google.com/s2/favicons?domain=\(encoded)&sz=128")
    }

    private var containerBackground: Color {
        Color(.secondarySystemGroupedBackground)
    }

    private var remoteFaviconBackground: Color {
        colorScheme == .dark ? Color.white.opacity(0.90) : containerBackground
    }

    private var fallbackInitial: String? {
        let candidate = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = candidate.first(where: { $0.isLetter || $0.isNumber }) {
            return String(first).uppercased()
        }
        if let first = cleanDomain.first(where: { $0.isLetter || $0.isNumber }) {
            return String(first).uppercased()
        }
        return nil
    }

    private var resolvedPersonalPortraitURL: URL? {
        guard !preferSiteIconOnly else { return nil }
        guard artworkURL == nil else { return nil }
        guard bundledBrandAssetName == nil else { return nil }
        if !cleanDomain.isEmpty,
           let seed = AuthorDirectory.curatedSeedProfile(forDomain: cleanDomain),
           seed.isPersonalSite,
           let raw = seed.avatarURL,
           let url = URL(string: raw) {
            return url
        }
        let trimmedFallback = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFallback.isEmpty {
            if let cached = AuthorAvatarCache.url(itemID: "", authorName: trimmedFallback, domain: cleanDomain) {
                return cached
            }
            if let seed = AuthorDirectory.curatedSeedProfile(forAuthorName: trimmedFallback),
               seed.isPersonalSite,
               let raw = seed.avatarURL,
               let url = URL(string: raw) {
                return url
            }
        }
        return nil
    }

    private var effectiveArtworkURL: URL? {
        artworkURL ?? resolvedPersonalPortraitURL
    }

    private var effectiveIsCircular: Bool {
        isCircular || resolvedPersonalPortraitURL != nil
    }

    private var badgeShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    private var containerShape: AnyShape {
        effectiveIsCircular
            ? AnyShape(Circle())
            : AnyShape(badgeShape)
    }

    private var strokeColor: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08)
    }

    public var body: some View {
        Group {
            if let effectiveArtworkURL {
                CachedRemoteImage(
                    url: effectiveArtworkURL,
                    content: { image in
                        image
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                            .frame(width: size, height: size)
                            .clipShape(containerShape)
                            .overlay(containerShape.stroke(strokeColor, lineWidth: 0.5))
                    },
                    placeholder: {
                        loadingSkeleton
                            .frame(width: size, height: size)
                            .clipShape(containerShape)
                    },
                    failure: {
                        styledDefaultBadge
                    }
                )
            } else {
                styledDefaultBadge
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var styledDefaultBadge: some View {
        defaultBadgeContent
            .frame(width: size, height: size)
            .clipShape(badgeShape)
            .overlay(
                badgeShape
                    .stroke(strokeColor, lineWidth: 0.5)
            )
    }

    @ViewBuilder
    private var defaultBadgeContent: some View {
        if let assetName = bundledBrandAssetName {
            Image(assetName)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
        } else if let r2IconURL = EditorialBrandMetadataCache.iconURL(for: cleanDomain) {
            CachedRemoteImage(
                url: r2IconURL,
                content: { image in
                    image
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                },
                placeholder: { loadingSkeleton },
                failure: { googleFaviconContent }
            )
        } else {
            googleFaviconContent
        }
    }

    @ViewBuilder
    private var googleFaviconContent: some View {
        if let faviconURL {
            CachedRemoteImage(
                url: faviconURL,
                content: { image in
                    image
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                },
                placeholder: { loadingSkeleton },
                failure: { fallbackGlobe }
            )
        } else {
            fallbackGlobe
        }
    }

    private var loadingSkeleton: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color(.secondarySystemFill))
    }

    private var fallbackGlobe: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color(.secondarySystemFill))

            if let initial = fallbackInitial {
                Text(initial)
                    .font(.system(size: max(12, size * 0.44), weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "globe")
                    .font(.system(size: max(12, size * 0.44), weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Canonical personal author avatar view used across Reader header and Author Detail screens.
///
/// Priority:
/// 1. Real verified author portrait (`avatarURL`)
/// 2. If representing an individual writer on a multi-author publication (`theguardian.com`, `nytimes.com`, `x.com`, etc.),
///    a clean editorial initials monogram (e.g. `HW`) — NEVER misrepresenting the newspaper's logo (`G`, `T`) as the author's face.
/// 3. Otherwise (for a publication or single-author blog site), `SourceFaviconView`.
public struct AuthorPortraitAvatarView: View {
    public let authorName: String
    public let domain: String
    public let avatarURL: URL?
    public let isPersonalSite: Bool
    public let size: CGFloat
    public let cornerRadius: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    public init(
        authorName: String,
        domain: String,
        avatarURL: URL?,
        isPersonalSite: Bool = false,
        size: CGFloat = 82,
        cornerRadius: CGFloat = 22
    ) {
        self.authorName = authorName
        self.domain = domain
        self.avatarURL = avatarURL
        self.isPersonalSite = isPersonalSite
        self.size = size
        self.cornerRadius = cornerRadius
    }

    private var cleanDomain: String {
        AuthorIdentityMatcher.normalizedDomain(from: domain)
    }

    /// Fail-closed signal: show personal monogram initials (never a newspaper/publication logo) whenever
    /// `authorName` is an individual writer whose name does NOT match `cleanDomain` and the host is not
    /// explicitly verified as a personal site — works for 100% of publications worldwide with zero domain lists.
    private var shouldUsePersonalMonogramFallback: Bool {
        guard !isPersonalSite else { return false }
        let trimmed = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(".") else { return false }
        return !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: trimmed, domain: cleanDomain)
    }

    private var monogramText: String {
        let cleaned = authorName
            .replacingOccurrences(of: "@", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let words = cleaned.split(whereSeparator: { $0.isWhitespace || $0 == "-" })
        if words.count >= 2,
           let first = words.first?.first(where: { $0.isLetter || $0.isNumber }),
           let last = words.last?.first(where: { $0.isLetter || $0.isNumber }) {
            return "\(first)\(last)".uppercased()
        }
        if let first = cleaned.first(where: { $0.isLetter || $0.isNumber }) {
            return String(first).uppercased()
        }
        return "?"
    }

    private var monogramFont: Font {
        size >= 64 ? .title.weight(.semibold) : .headline.weight(.semibold)
    }

    @ViewBuilder
    private var fallbackView: some View {
        if shouldUsePersonalMonogramFallback {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(DesignTokens.Colors.groupedSurface)
                Text(monogramText)
                    .font(monogramFont)
                    .fontDesign(.rounded)
                    .foregroundStyle(.secondary)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
            }
            .frame(width: size, height: size)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder(for: colorScheme), lineWidth: DesignTokens.Border.hairline)
            )
        } else {
            SourceFaviconView(domain: domain, fallbackTitle: authorName, size: size, cornerRadius: cornerRadius)
        }
    }

    public var body: some View {
        Group {
            if let avatarURL {
                FixedAspectImage(url: avatarURL, aspectRatio: 1, cornerRadius: cornerRadius) {
                    fallbackView
                } failure: {
                    fallbackView
                }
                .frame(width: size, height: size)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.hairlineBorder(for: colorScheme), lineWidth: DesignTokens.Border.hairline)
                )
            } else {
                fallbackView
            }
        }
    }
}

/// Concise, Matter-style relative and editorial date formatter for Queue, Inbox, and Discovery rows.
public enum EditorialDateFormatter {
    public static func calendarDateLabel(for date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    public static func inboxBucketLabel(for date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if date > now {
            return calendarDateLabel(for: date, now: now)
        }
        if calendar.isDate(date, inSameDayAs: now) {
            let seconds = now.timeIntervalSince(date)
            if seconds < 3600 {
                return "\(max(1, Int(seconds / 60)))m ago"
            }
            return "\(max(1, Int(seconds / 3600)))h ago"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let startOfDate = calendar.startOfDay(for: date)
        let startOfNow = calendar.startOfDay(for: now)
        let calendarDays = calendar.dateComponents([.day], from: startOfDate, to: startOfNow).day ?? 0
        if calendarDays >= 2 && calendarDays < 7 {
            return "\(calendarDays)d ago"
        }
        return calendarDateLabel(for: date, now: now)
    }

    public static func shortLabel(for date: Date, now: Date = Date()) -> String {
        if date > now {
            return calendarDateLabel(for: date, now: now)
        }
        let seconds = now.timeIntervalSince(date)
        if seconds < 3600 {
            return "\(max(1, Int(seconds / 60)))m ago"
        }
        if seconds < 86_400 {
            return "\(Int(seconds / 3600))h ago"
        }
        if seconds < 7 * 86_400 {
            return "\(Int(seconds / 86_400))d ago"
        }
        return calendarDateLabel(for: date, now: now)
    }
}

// MARK: - Signal-Driven True Editorial Brand Color Extraction (Zero Hardcoded Publisher Palettes)

/// Extracts a publication's authentic unmodified chromatic brand hex (`#rrggbb`) from permanent R2
/// brand metadata, bundled assets, or favicon hue clustering — NEVER artificially darkening bright
/// brand colors into muddy tones. Surface polarity & WCAG contrast are decided downstream by
/// `EditorialMastheadPolicy` in `ReaderPodCore`.
public enum EditorialBrandColorExtractor {
    private enum CacheEntry: Sendable {
        case chromatic(String)
        case monochrome
    }

    private static let cacheLock = OSAllocatedUnfairLock<[String: CacheEntry]>(initialState: [:])

    public nonisolated static func invalidateColorCache(for rawDomain: String) {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return }
        _ = cacheLock.withLock { $0.removeValue(forKey: domain) }
    }

    private static func faviconURL(for cleanDomain: String) -> URL? {
        guard !cleanDomain.isEmpty,
              let encoded = cleanDomain.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        return URL(string: "https://www.google.com/s2/favicons?domain=\(encoded)&sz=128")
    }

    private static func candidateBrandIconURLs(for domain: String) -> [URL] {
        var urls: [URL] = []
        if let r2URL = EditorialBrandMetadataCache.iconURL(for: domain) {
            urls.append(r2URL)
        }
        return urls
    }

    /// Synchronous Frame-0 lookup of the publication's true unmodified chromatic hex (`#rrggbb`).
    public static func cachedTrueBrandHex(for rawDomain: String) -> String? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return nil }

        if let metadataHex = EditorialBrandMetadataCache.themeColorHex(for: domain),
           let normalized = EditorialBrandMetadataCache.normalizedChromaticHex(metadataHex) {
            return cacheHexAndReturn(normalized, for: domain)
        }

        if let hit = cacheLock.withLock({ $0[domain] }) {
            switch hit {
            case .chromatic(let hex): return hex
            case .monochrome: return nil
            }
        }

        #if canImport(UIKit)
        if let assetName = SourceFaviconView.bundledBrandAssetName(for: domain),
           let bundledImage = UIImage(named: assetName) {
            return cacheHexAndReturn(extractTrueDominantHex(from: bundledImage), for: domain)
        }
        for iconURL in candidateBrandIconURLs(for: domain) {
            if let cachedIcon = RemoteImageCache.shared.cachedImage(for: iconURL) {
                return cacheHexAndReturn(extractTrueDominantHex(from: cachedIcon), for: domain)
            }
        }
        if let url = faviconURL(for: domain),
           let cachedImage = RemoteImageCache.shared.cachedImage(for: url) {
            return cacheHexAndReturn(extractTrueDominantHex(from: cachedImage), for: domain)
        }
        #endif
        return nil
    }

    /// Asynchronous extraction of the publication's true unmodified chromatic hex (`#rrggbb`).
    public static func resolveTrueBrandHex(for rawDomain: String) async -> String? {
        let domain = EditorialMastheadPolicy.canonicalBrandDomain(for: rawDomain)
        guard !domain.isEmpty else { return nil }

        if let metadataHex = EditorialBrandMetadataCache.themeColorHex(for: domain),
           let normalized = EditorialBrandMetadataCache.normalizedChromaticHex(metadataHex) {
            return cacheHexAndReturn(normalized, for: domain)
        }

        if let hit = cacheLock.withLock({ $0[domain] }) {
            switch hit {
            case .chromatic(let hex): return hex
            case .monochrome: return nil
            }
        }

        #if canImport(UIKit)
        if let assetName = SourceFaviconView.bundledBrandAssetName(for: domain),
           let bundledImage = UIImage(named: assetName) {
            return cacheHexAndReturn(extractTrueDominantHex(from: bundledImage), for: domain)
        }
        for iconURL in candidateBrandIconURLs(for: domain) {
            if let iconImage = await RemoteImageCache.shared.image(for: iconURL) {
                return cacheHexAndReturn(extractTrueDominantHex(from: iconImage), for: domain)
            }
        }
        guard let url = faviconURL(for: domain),
              let image = await RemoteImageCache.shared.image(for: url) else {
            return nil
        }
        return cacheHexAndReturn(extractTrueDominantHex(from: image), for: domain)
        #else
        return nil
        #endif
    }

    /// Returns a SwiftUI `Color` only when the publication's true brand color is genuinely deep-dark
    /// (`WCAG luminance <= 0.055`, e.g. deep teal `#00262F`), avoiding artificial darkening.
    public static func cachedBannerColor(for rawDomain: String) -> Color? {
        guard let hex = cachedTrueBrandHex(for: rawDomain),
              let lum = EditorialMastheadPolicy.relativeLuminance(ofHex: hex),
              lum <= EditorialMastheadPolicy.deepDarkBannerMaxLuminance else {
            return nil
        }
        return DesignTokens.Colors.color(fromVerifiedHex: hex)
    }

    /// Asynchronous counterpart to `cachedBannerColor(for:)`.
    public static func resolveBannerColor(for rawDomain: String) async -> Color? {
        guard let hex = await resolveTrueBrandHex(for: rawDomain),
              let lum = EditorialMastheadPolicy.relativeLuminance(ofHex: hex),
              lum <= EditorialMastheadPolicy.deepDarkBannerMaxLuminance else {
            return nil
        }
        return DesignTokens.Colors.color(fromVerifiedHex: hex)
    }

    private static func cacheHexAndReturn(_ hex: String?, for domain: String) -> String? {
        cacheLock.withLock { state in
            state[domain] = hex.map(CacheEntry.chromatic) ?? .monochrome
        }
        return hex
    }

    #if canImport(UIKit)
    /// Extracts the true dominant chromatic `#rrggbb` hex via 36-bucket hue clustering without
    /// artificially crushing brightness or saturation.
    private static func extractTrueDominantHex(from image: UIImage) -> String? {
        guard let cgImage = image.cgImage else { return nil }
        let sampleSize = 24
        let bytesPerPixel = 4
        let bytesPerRow = sampleSize * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: sampleSize * bytesPerRow)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixels,
                  width: sampleSize,
                  height: sampleSize,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .medium
        ctx.clear(CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

        let bucketCount = 36
        var bucketWeight = [Double](repeating: 0, count: bucketCount)
        var bucketCountPixels = [Int](repeating: 0, count: bucketCount)
        var bucketRedSum = [Double](repeating: 0, count: bucketCount)
        var bucketGreenSum = [Double](repeating: 0, count: bucketCount)
        var bucketBlueSum = [Double](repeating: 0, count: bucketCount)

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = pixels[i + 3]
            guard alpha >= 180 else { continue }
            let alphaNorm = Double(alpha) / 255.0
            let r = min(1.0, (Double(pixels[i]) / 255.0) / alphaNorm)
            let g = min(1.0, (Double(pixels[i + 1]) / 255.0) / alphaNorm)
            let b = min(1.0, (Double(pixels[i + 2]) / 255.0) / alphaNorm)

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let delta = maxC - minC
            let brightness = maxC
            let saturation = maxC > 0 ? (delta / maxC) : 0

            if brightness < 0.12 || (brightness > 0.92 && saturation < 0.14) || saturation < 0.18 {
                continue
            }

            var hue: Double
            if delta == 0 {
                hue = 0
            } else if maxC == r {
                hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0) / 6.0
            } else if maxC == g {
                hue = (((b - r) / delta) + 2.0) / 6.0
            } else {
                hue = (((r - g) / delta) + 4.0) / 6.0
            }
            if hue < 0 { hue += 1.0 }

            let idx = min(bucketCount - 1, max(0, Int(hue * Double(bucketCount))))
            let weight = saturation * saturation * (0.4 + 0.6 * brightness)

            bucketWeight[idx] += weight
            bucketCountPixels[idx] += 1
            bucketRedSum[idx] += r * weight
            bucketGreenSum[idx] += g * weight
            bucketBlueSum[idx] += b * weight
        }

        guard let bestIdx = bucketWeight.indices.max(by: { bucketWeight[$0] < bucketWeight[$1] }),
              bucketCountPixels[bestIdx] >= 10,
              bucketWeight[bestIdx] > 0.4 else {
            return nil
        }

        let totalW = bucketWeight[bestIdx]
        let avgR = Int((min(max(bucketRedSum[bestIdx] / totalW, 0), 1) * 255.0).rounded())
        let avgG = Int((min(max(bucketGreenSum[bestIdx] / totalW, 0), 1) * 255.0).rounded())
        let avgB = Int((min(max(bucketBlueSum[bestIdx] / totalW, 0), 1) * 255.0).rounded())
        let hex = String(format: "#%02x%02x%02x", avgR, avgG, avgB)
        return EditorialBrandMetadataCache.normalizedChromaticHex(hex)
    }
    #endif
}
