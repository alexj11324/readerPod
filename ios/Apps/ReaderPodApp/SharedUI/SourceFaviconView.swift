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

/// Persists per-item / per-author avatar URLs (e.g. X author profile photos) without colliding
/// across shared-hosting domains like `x.com`, `substack.com`, or `youtube.com`.
public enum AuthorAvatarCache {
    private static let storageKey = "readerpod.author_avatar_cache.v1"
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

    public static func store(url: URL, itemID: String, authorName: String) {
        let value = url.absoluteString
        guard !value.isEmpty else { return }
        let updated = cacheLock.withLock { state -> [String: String] in
            var dict = loadLocked(&state)
            if !itemID.isEmpty { dict["id:\(itemID)"] = value }
            let normAuthor = normalizedKey(authorName)
            if !normAuthor.isEmpty && !normAuthor.contains(".") {
                dict["author:\(normAuthor)"] = value
            }
            state = dict
            return dict
        }
        UserDefaults.standard.set(updated, forKey: storageKey)
    }

    public static func url(itemID: String, authorName: String) -> URL? {
        let dict = cacheLock.withLock { state in
            loadLocked(&state)
        }
        for key in ["id:\(itemID)", "author:\(normalizedKey(authorName))"] {
            if let raw = dict[key], let url = URL(string: raw) {
                return url
            }
        }
        return nil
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

    @Environment(\.colorScheme) private var colorScheme

    private static let bundledBrandMap: [(suffix: String, asset: String)] = [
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

    /// Single source of truth for whether the app bundle ships a bespoke brand asset for `rawDomain`.
    public static func hasBundledBrand(for rawDomain: String) -> Bool {
        let normalized = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
        guard !normalized.isEmpty else { return false }
        return bundledBrandMap.contains { suffix, _ in
            normalized == suffix || normalized.hasSuffix(".\(suffix)")
        }
    }

    public init(
        domain: String,
        fallbackTitle: String = "",
        artworkURL: URL? = nil,
        size: CGFloat = 40,
        cornerRadius: CGFloat = 10,
        isCircular: Bool = false
    ) {
        self.domain = domain
        self.fallbackTitle = fallbackTitle
        self.artworkURL = artworkURL
        self.size = size
        self.cornerRadius = cornerRadius
        self.isCircular = isCircular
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
            if let cached = AuthorAvatarCache.url(itemID: "", authorName: trimmedFallback) {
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
        } else if let faviconURL {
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
