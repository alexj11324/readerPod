import SwiftUI

/// Persists real podcast/video/article cover artwork URLs (e.g. iTunes `artworkUrl600`)
/// keyed by item ID, normalized canonical URL, and normalized episode title so Queue/Inbox/Reader
/// rows immediately render real show cover art instead of a generic platform icon.
public enum PodcastArtworkCache {
    private static let storageKey = "readerpod.podcast_artwork_cache.v1"
    private static let lock = NSLock()

    private static func normalizedKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func store(url: URL, itemID: String, canonicalURL: String, title: String) {
        let value = url.absoluteString
        guard !value.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var dict = (UserDefaults.standard.dictionary(forKey: storageKey) as? [String: String]) ?? [:]
        if !itemID.isEmpty { dict["id:\(itemID)"] = value }
        let normURL = normalizedKey(canonicalURL)
        if !normURL.isEmpty { dict["url:\(normURL)"] = value }
        let normTitle = normalizedKey(title)
        if normTitle.count >= 6 { dict["title:\(normTitle)"] = value }
        UserDefaults.standard.set(dict, forKey: storageKey)
    }

    public static func url(itemID: String, canonicalURL: String, title: String) -> URL? {
        lock.lock()
        let dict = (UserDefaults.standard.dictionary(forKey: storageKey) as? [String: String]) ?? [:]
        lock.unlock()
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
    private static let lock = NSLock()

    private static func normalizedKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func store(url: URL, itemID: String, authorName: String) {
        let value = url.absoluteString
        guard !value.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var dict = (UserDefaults.standard.dictionary(forKey: storageKey) as? [String: String]) ?? [:]
        if !itemID.isEmpty { dict["id:\(itemID)"] = value }
        let normAuthor = normalizedKey(authorName)
        if !normAuthor.isEmpty && !normAuthor.contains(".") {
            dict["author:\(normAuthor)"] = value
        }
        UserDefaults.standard.set(dict, forKey: storageKey)
    }

    public static func url(itemID: String, authorName: String) -> URL? {
        lock.lock()
        let dict = (UserDefaults.standard.dictionary(forKey: storageKey) as? [String: String]) ?? [:]
        lock.unlock()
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

    public init(
        domain: String,
        fallbackTitle: String = "",
        artworkURL: URL? = nil,
        size: CGFloat = 40,
        cornerRadius: CGFloat = 10
    ) {
        self.domain = domain
        self.fallbackTitle = fallbackTitle
        self.artworkURL = artworkURL
        self.size = size
        self.cornerRadius = cornerRadius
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

    public var body: some View {
        ZStack {
            if let artworkURL {
                AsyncImage(url: artworkURL) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                    case .empty, .failure:
                        defaultBadgeContent
                    @unknown default:
                        defaultBadgeContent
                    }
                }
            } else {
                defaultBadgeContent
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 0.5)
        )
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var defaultBadgeContent: some View {
        if let assetName = bundledBrandAssetName {
            Image(assetName)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
        } else if let faviconURL {
            AsyncImage(url: faviconURL) { phase in
                switch phase {
                case .success(let image):
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(remoteFaviconBackground)

                        image
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .padding(max(3, size * 0.14))
                    }
                case .empty:
                    loadingSkeleton
                case .failure:
                    fallbackGlobe
                @unknown default:
                    fallbackGlobe
                }
            }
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
