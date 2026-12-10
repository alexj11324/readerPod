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

/// Reactive revision broadcaster notifying mounted `AuthorPortraitAvatarView`s when
/// bounded read-only batch hydration resolves verified writer portraits.
@Observable
@MainActor
public final class AuthorAvatarRegistryObserver {
    public static let shared = AuthorAvatarRegistryObserver()
    public private(set) var revision: Int = 0

    private init() {}

    public func notifyUpdated() {
        revision &+= 1
    }
}

/// Persists per-item / per-author avatar URLs (e.g. Author Registry portraits & X profile photos)
/// scoped strictly by `author_id` and composite `(domain, authorName)` keys with positive/negative
/// TTL caching and zero cross-author collisions across shared-hosting or multi-author publications.
public enum AuthorAvatarCache {
    public static let sharedStore = AuthorAvatarCacheStore(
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
        Task { @MainActor in
            AuthorAvatarRegistryObserver.shared.notifyUpdated()
        }
    }

    public static func recordMissing(
        authorID: String? = nil,
        authorName: String = "",
        domain: String? = nil
    ) {
        sharedStore.recordMissing(
            authorID: authorID,
            authorName: authorName,
            domain: domain
        )
    }

    public static func invalidate(
        authorID: String? = nil,
        authorName: String = "",
        domain: String? = nil,
        itemID: String = ""
    ) {
        sharedStore.invalidate(
            authorID: authorID,
            authorName: authorName,
            domain: domain,
            itemID: itemID
        )
    }

    public static func status(
        authorID: String? = nil,
        itemID: String = "",
        authorName: String = "",
        domain: String? = nil
    ) -> AuthorAvatarLookupStatus {
        sharedStore.status(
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
        Task { @MainActor in
            AuthorAvatarRegistryObserver.shared.notifyUpdated()
        }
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

    private var effectiveArtworkURL: URL? {
        preferSiteIconOnly ? nil : artworkURL
    }

    private var effectiveIsCircular: Bool {
        isCircular && effectiveArtworkURL != nil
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
        let ink: Color = colorScheme == .dark ? .white : .black
        return ink.opacity(colorScheme == .dark ? 0.16 : 0.14)
    }

    @ViewBuilder
    private var containerStrokeOverlay: some View {
        if effectiveIsCircular {
            Circle().strokeBorder(strokeColor, lineWidth: 0.75)
        } else {
            badgeShape.strokeBorder(strokeColor, lineWidth: 0.75)
        }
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
                            .overlay(containerStrokeOverlay)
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
                    .strokeBorder(strokeColor, lineWidth: 0.75)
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
            TrimmedRemoteIconView(
                url: r2IconURL,
                backdropColor: remoteFaviconBackground,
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
            TrimmedRemoteIconView(
                url: faviconURL,
                backdropColor: remoteFaviconBackground,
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

#if canImport(UIKit)
private enum RemoteIconTrimCache {
    struct ProcessedIcon: Sendable {
        let image: UIImage
        let hasAlphaTransparency: Bool
    }

    private struct CacheState: Sendable {
        var entries: [String: ProcessedIcon] = [:]
        var order: [String] = []
    }

    private static let maxCacheEntries = 256
    private static let lock = OSAllocatedUnfairLock<CacheState>(initialState: CacheState())

    static func cachedIcon(for key: String) -> ProcessedIcon? {
        lock.withLock { $0.entries[key] }
    }

    static func storeIcon(_ value: ProcessedIcon, for key: String) {
        lock.withLock { state in
            if state.entries[key] == nil {
                state.order.append(key)
                if state.order.count > maxCacheEntries {
                    let evicted = state.order.removeFirst()
                    state.entries.removeValue(forKey: evicted)
                }
            }
            state.entries[key] = value
        }
    }

    static nonisolated func trimTransparentMarginsAsync(_ image: UIImage) async -> ProcessedIcon {
        trimTransparentMargins(image)
    }

    /// Inspects real RGBA alpha bounds and crops excess transparent margins (`< 86%` fill)
    /// into a centered square so small favicons fill their container edge-to-edge.
    static nonisolated func trimTransparentMargins(_ image: UIImage) -> ProcessedIcon {
        guard let cgImage = image.cgImage,
              cgImage.width >= 16,
              cgImage.height >= 16 else {
            return ProcessedIcon(image: image, hasAlphaTransparency: false)
        }
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixels,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return ProcessedIcon(image: image, hasAlphaTransparency: false)
        }
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1
        var transparentCornerPixels = 0

        for y in 0..<height {
            let rowOffset = y * bytesPerRow
            for x in 0..<width {
                let alpha = pixels[rowOffset + x * 4 + 3]
                if alpha >= 24 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                } else if (x < 2 || x >= width - 2) && (y < 2 || y >= height - 2) {
                    transparentCornerPixels += 1
                }
            }
        }

        let hasAlpha = transparentCornerPixels >= 4
        guard maxX >= minX, maxY >= minY else {
            return ProcessedIcon(image: image, hasAlphaTransparency: hasAlpha)
        }

        let contentW = maxX - minX + 1
        let contentH = maxY - minY + 1
        let fillRatio = max(Double(contentW) / Double(width), Double(contentH) / Double(height))
        guard fillRatio < 0.86, contentW >= 8, contentH >= 8 else {
            return ProcessedIcon(image: image, hasAlphaTransparency: hasAlpha)
        }

        let side = max(contentW, contentH)
        let centerX = (minX + maxX) / 2
        let centerY = (minY + maxY) / 2
        let cropX = max(0, min(width - side, centerX - side / 2))
        let cropY = max(0, min(height - side, centerY - side / 2))
        let cropW = min(side, width - cropX)
        let cropH = min(side, height - cropY)
        guard cropW >= 8, cropH >= 8,
              let croppedCG = cgImage.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH)) else {
            return ProcessedIcon(image: image, hasAlphaTransparency: hasAlpha)
        }
        return ProcessedIcon(
            image: UIImage(cgImage: croppedCG, scale: image.scale, orientation: image.imageOrientation),
            hasAlphaTransparency: hasAlpha
        )
    }
}
#endif

/// Signal-driven remote icon renderer that trims excess transparent padding from downloaded
/// favicons/R2 icons so emblems fill their rounded-square container cleanly edge-to-edge
/// instead of floating small inside an empty dark border.
private struct TrimmedRemoteIconView<Placeholder: View, Failure: View>: View {
    let url: URL
    let backdropColor: Color
    @ViewBuilder let placeholder: () -> Placeholder
    @ViewBuilder let failure: () -> Failure

    #if canImport(UIKit)
    @State private var processed: RemoteIconTrimCache.ProcessedIcon?
    @State private var didFail: Bool = false

    init(
        url: URL,
        backdropColor: Color,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.backdropColor = backdropColor
        self.placeholder = placeholder
        self.failure = failure
        let key = url.absoluteString
        if let cached = RemoteIconTrimCache.cachedIcon(for: key) {
            self._processed = State(initialValue: cached)
        } else {
            self._processed = State(initialValue: nil)
        }
    }

    var body: some View {
        Group {
            if let processed {
                ZStack {
                    if processed.hasAlphaTransparency {
                        backdropColor
                    }
                    Image(uiImage: processed.image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                }
            } else if didFail {
                failure()
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            let key = url.absoluteString
            if let cached = RemoteIconTrimCache.cachedIcon(for: key) {
                processed = cached
                didFail = false
                return
            }
            processed = nil
            didFail = false
            guard let raw = await RemoteImageCache.shared.image(for: url, maxPixelSize: 256) else {
                didFail = true
                return
            }
            guard !Task.isCancelled else { return }
            let trimmed = await RemoteIconTrimCache.trimTransparentMarginsAsync(raw)
            guard !Task.isCancelled else { return }
            RemoteIconTrimCache.storeIcon(trimmed, for: key)
            processed = trimmed
            didFail = false
        }
    }
    #else
    var body: some View {
        CachedRemoteImage(
            url: url,
            content: { image in
                image
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            },
            placeholder: placeholder,
            failure: failure
        )
    }
    #endif
}

/// Class 1 (Writer) canonical personal author avatar view used across Discover Writers,
/// Following, Search, Reader bylines, X embeds, and Author Detail screens.
///
/// Strict 4-Class Separation Contract (ADR-0012 & Issue #12):
/// 1. Verified personal portrait (`avatarURL` -> canonical `author_id` / `(domain, name)` Registry V2 cache -> verified personal-site portrait).
/// 2. Clean editorial initials monogram (e.g. `AL`, `DT`, `EK`, `JL`) — NEVER falling back to
///    multi-author publisher logos (`BrandAtlantic`, `BrandNYT`, `BrandSubstack`, `BrandX`) or
///    domain favicons for an individual writer.
/// 3. ONLY when `isOrganization == true` (representing a publication/organization, NOT a human writer)
///    may it fall back to `SourceFaviconView`.
public struct AuthorPortraitAvatarView: View {
    public let authorName: String
    public let domain: String
    public let avatarURL: URL?
    public let authorID: String?
    public let isPersonalSite: Bool
    public let isOrganization: Bool
    public let size: CGFloat
    public let cornerRadius: CGFloat
    public let isCircular: Bool

    @Environment(\.colorScheme) private var colorScheme

    public init(
        authorName: String,
        domain: String,
        avatarURL: URL? = nil,
        authorID: String? = nil,
        isPersonalSite: Bool = false,
        isOrganization: Bool = false,
        size: CGFloat = 82,
        cornerRadius: CGFloat = 22,
        isCircular: Bool = false
    ) {
        self.authorName = authorName
        self.domain = domain
        self.avatarURL = avatarURL
        self.authorID = authorID
        self.isPersonalSite = isPersonalSite
        self.isOrganization = isOrganization
        self.size = size
        self.cornerRadius = cornerRadius
        self.isCircular = isCircular
    }

    private var cleanDomain: String {
        AuthorIdentityMatcher.normalizedDomain(from: domain)
    }

    private var effectiveAuthorID: String? {
        if let explicit = authorID?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        let trimmedName = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanDomain.isEmpty, !trimmedName.isEmpty, !isOrganization else { return nil }
        return AuthorIdentityMatcher.deterministicAuthorID(domain: cleanDomain, authorName: trimmedName)
    }

    /// Resolves verified writer portrait strictly via canonical `author_id` / composite `(domain, authorName)` cache
    /// or name-compatible personal-site seed — NEVER returning a publisher logo or multi-author favicon.
    private var resolvedPortraitURL: URL? {
        // Subscribe to batch hydration updates without per-cell network calls.
        _ = AuthorAvatarRegistryObserver.shared.revision

        if let avatarURL, !LiveWebArticleExtractor.isWrapperAppIconURL(avatarURL) {
            return avatarURL
        }
        guard !isOrganization else { return nil }

        let trimmedName = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cached = AuthorAvatarCache.url(
            authorID: effectiveAuthorID,
            itemID: "",
            authorName: trimmedName,
            domain: cleanDomain.isEmpty ? nil : cleanDomain
        ) {
            return cached
        }
        if !cleanDomain.isEmpty,
           let seed = AuthorDirectory.curatedSeedProfile(forDomain: cleanDomain),
           seed.isPersonalSite,
           AuthorRegistryCacheStore.isAuthorNameCompatible(requested: trimmedName, candidate: seed.displayName),
           let raw = seed.avatarURL,
           let url = URL(string: raw) {
            return url
        }
        return nil
    }

    private var shouldUsePersonalMonogramFallback: Bool {
        if isOrganization { return false }
        let trimmed = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !(trimmed.contains(".") && !trimmed.contains(" ")) else { return false }
        if isPersonalSite { return true }
        if AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: trimmed, domain: cleanDomain) {
            return false
        }
        if let resolvedDomain = LiveWebArticleExtractor.canonicalPublisherDomain(forDisplayName: trimmed),
           resolvedDomain == cleanDomain {
            return false
        }
        if let cachedSiteName = EditorialBrandMetadataCache.siteName(for: cleanDomain),
           cachedSiteName.caseInsensitiveCompare(trimmed) == .orderedSame {
            return false
        }
        return true
    }

    private var shouldUsePublisherLogoFallback: Bool {
        if isOrganization { return true }
        let trimmed = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || (trimmed.contains(".") && !trimmed.contains(" ")) { return true }
        return !shouldUsePersonalMonogramFallback
    }

    private var avatarShape: AnyShape {
        isCircular
            ? AnyShape(Circle())
            : AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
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
        if size >= 64 {
            return .title.weight(.semibold)
        }
        if size >= 36 {
            return .headline.weight(.semibold)
        }
        if size >= 24 {
            return .caption.weight(.semibold)
        }
        return .caption2.weight(.semibold)
    }

    private var avatarBorderColor: Color {
        let ink: Color = colorScheme == .dark ? .white : .black
        return ink.opacity(colorScheme == .dark ? 0.16 : 0.14)
    }

    private var prefersBundledPublicationAsset: Bool {
        shouldUsePublisherLogoFallback && SourceFaviconView.hasBundledBrand(for: cleanDomain)
    }

    @ViewBuilder
    private var fallbackView: some View {
        if shouldUsePublisherLogoFallback {
            SourceFaviconView(
                domain: domain,
                fallbackTitle: authorName,
                size: size,
                cornerRadius: isCircular ? size / 2 : cornerRadius,
                preferSiteIconOnly: true
            )
        } else {
            ZStack {
                avatarShape
                    .fill(DesignTokens.Colors.groupedSurface)
                Text(monogramText)
                    .font(monogramFont)
                    .fontDesign(.rounded)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .minimumScaleFactor(0.55)
                    .lineLimit(1)
                    .padding(.horizontal, max(2, size * 0.08))
            }
            .frame(width: size, height: size)
            .overlay(
                avatarShape
                    .stroke(avatarBorderColor, lineWidth: DesignTokens.Border.hairline)
            )
            .accessibilityHidden(true)
        }
    }

    public var body: some View {
        Group {
            if let portraitURL = resolvedPortraitURL {
                CachedRemoteImage(
                    url: portraitURL,
                    content: { image in
                        image
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                            .frame(width: size, height: size)
                            .clipShape(avatarShape)
                            .overlay(
                                avatarShape
                                    .stroke(avatarBorderColor, lineWidth: DesignTokens.Border.hairline)
                            )
                    },
                    placeholder: {
                        fallbackView
                    },
                    failure: {
                        fallbackView
                    }
                )
            } else {
                fallbackView
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Class 3 (Newsletter) canonical badge view for email/forwarded/hosted newsletters.
/// Renders the sender/newsletter brand icon with a subtle envelope indicator so Newsletters stay
/// visually distinct from circular Writer portraits and Publisher/RSS feeds without polluting author caches.
public struct NewsletterSenderBadgeView: View {
    public let senderName: String
    public let domain: String
    public let iconURL: URL?
    public let size: CGFloat
    public let cornerRadius: CGFloat
    public let showNewsletterIndicator: Bool

    @Environment(\.colorScheme) private var colorScheme

    public init(
        senderName: String,
        domain: String,
        iconURL: URL? = nil,
        size: CGFloat = 44,
        cornerRadius: CGFloat = 11,
        showNewsletterIndicator: Bool = true
    ) {
        self.senderName = senderName
        self.domain = domain
        self.iconURL = iconURL
        self.size = size
        self.cornerRadius = cornerRadius
        self.showNewsletterIndicator = showNewsletterIndicator
    }

    public var body: some View {
        ZStack(alignment: .bottomTrailing) {
            SourceFaviconView(
                domain: domain,
                fallbackTitle: senderName,
                artworkURL: iconURL,
                size: size,
                cornerRadius: cornerRadius,
                isCircular: false,
                preferSiteIconOnly: iconURL == nil
            )

            if showNewsletterIndicator && size >= 34 {
                Image(systemName: "envelope.fill")
                    .font(.caption2.weight(.semibold))
                    .imageScale(.small)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .frame(width: 18, height: 18)
                    .background(DesignTokens.Colors.canvas(for: colorScheme), in: Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(DesignTokens.Colors.hairlineBorder(for: colorScheme), lineWidth: DesignTokens.Border.hairline)
                    )
                    .offset(x: 3, y: 3)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Explicit 4-Class leading media descriptor for article rows across Inbox, Queue, Search, and Notebook.
public enum EntityRowImageDescriptor: Equatable, Sendable {
    case articleArtwork(URL)
    case writerPortrait(authorID: String?, authorName: String, domain: String, avatarURL: URL?)
    case newsletterSender(senderName: String, domain: String, iconURL: URL?)
    case publisherLogo(domain: String, title: String)
}

/// Strict 4-Class renderer dispatching each article/source row to its exact semantic image class.
public struct EntityLeadingArtworkView: View {
    public let descriptor: EntityRowImageDescriptor
    public let size: CGFloat
    public let cornerRadius: CGFloat

    public init(
        descriptor: EntityRowImageDescriptor,
        size: CGFloat = 40,
        cornerRadius: CGFloat = 10
    ) {
        self.descriptor = descriptor
        self.size = size
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        switch descriptor {
        case .articleArtwork(let url):
            SourceFaviconView(
                domain: "",
                fallbackTitle: "",
                artworkURL: url,
                size: size,
                cornerRadius: cornerRadius,
                isCircular: false
            )
        case .writerPortrait(let authorID, let authorName, let domain, let avatarURL):
            AuthorPortraitAvatarView(
                authorName: authorName,
                domain: domain,
                avatarURL: avatarURL,
                authorID: authorID,
                size: size,
                cornerRadius: size / 2,
                isCircular: true
            )
        case .newsletterSender(let senderName, let domain, let iconURL):
            NewsletterSenderBadgeView(
                senderName: senderName,
                domain: domain,
                iconURL: iconURL,
                size: size,
                cornerRadius: cornerRadius
            )
        case .publisherLogo(let domain, let title):
            SourceFaviconView(
                domain: domain,
                fallbackTitle: title,
                artworkURL: nil,
                size: size,
                cornerRadius: cornerRadius,
                isCircular: false,
                preferSiteIconOnly: true
            )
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
