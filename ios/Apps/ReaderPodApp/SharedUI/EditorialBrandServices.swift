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

/// Signal-driven, zero-whitelist cache of first-party publication metadata (`og:site_name` /
/// JSON-LD `publisher.name` and chromatic `<meta name="theme-color">` / `<link rel="mask-icon" color>`)
/// discovered during Edge or on-device article extraction.
///
/// Persisted in a bounded LRU JSON file inside `Caches/` (never `UserDefaults`).
public enum EditorialBrandMetadataCache {
    public struct Entry: Codable, Sendable, Equatable {
        public var siteName: String?
        public var themeColorHex: String?
        public var updatedAt: TimeInterval
    }

    private static let maxEntries = 250
    private static let lock = OSAllocatedUnfairLock<[String: Entry]?>(initialState: nil)

    private static var cacheFileURL: URL? {
        FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("readerpod_pub_brand_meta_v1.json")
    }

    private static func loadLocked(_ state: inout [String: Entry]?) -> [String: Entry] {
        if let loaded = state {
            return loaded
        }
        guard let url = cacheFileURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            state = [:]
            return [:]
        }
        state = decoded
        return decoded
    }

    private static func persistAsync(_ snapshot: [String: Entry]) {
        guard let url = cacheFileURL else { return }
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

    public nonisolated static func record(
        domain rawDomain: String,
        siteName rawSiteName: String?,
        themeColorHex rawThemeColor: String?
    ) {
        let domain = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
        guard !domain.isEmpty, domain.contains(".") else { return }
        let cleanSiteName = normalizedSiteName(rawSiteName, domain: domain)
        let cleanHex = normalizedChromaticHex(rawThemeColor)
        guard cleanSiteName != nil || cleanHex != nil else { return }

        let snapshotToWrite: [String: Entry]? = lock.withLock { state in
            var dict = loadLocked(&state)
            var existing = dict[domain] ?? Entry(siteName: nil, themeColorHex: nil, updatedAt: 0)
            var changed = false
            if let cleanSiteName, existing.siteName != cleanSiteName {
                existing.siteName = cleanSiteName
                changed = true
            }
            if let cleanHex, existing.themeColorHex != cleanHex {
                existing.themeColorHex = cleanHex
                changed = true
            }
            guard changed else { return nil }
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
            state = dict
            return dict
        }

        if let snapshotToWrite {
            if cleanHex != nil {
                EditorialBrandColorExtractor.invalidateColorCache(for: domain)
            }
            persistAsync(snapshotToWrite)
        }
    }

    public nonisolated static func siteName(for rawDomain: String) -> String? {
        let domain = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
        guard !domain.isEmpty else { return nil }
        return lock.withLock { state in
            loadLocked(&state)[domain]?.siteName
        }
    }

    public nonisolated static func themeColorHex(for rawDomain: String) -> String? {
        let domain = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
        guard !domain.isEmpty else { return nil }
        return lock.withLock { state in
            loadLocked(&state)[domain]?.themeColorHex
        }
    }
}

/// Official Brandfetch Logo API integration (free 1M renders/month CDN tier, fail-closed when unconfigured).
///
/// Uses Brandfetch's documented Logo API path contract:
/// - Horizontal light wordmark: `https://cdn.brandfetch.io/domain/{domain}/w/520/h/120/theme/light/fallback/404/logo.png?c={clientID}`
/// - Square icon:               `https://cdn.brandfetch.io/domain/{domain}/w/128/h/128/fallback/404/icon.png?c={clientID}`
///
/// Negative 404 responses are cached in memory per session so independent blogs never incur repeated requests.
public enum BrandfetchLogoService {
    public struct ResolvedWordmark: Sendable {
        #if canImport(UIKit)
        public let image: UIImage
        #endif
        /// True when the returned wordmark is dark-ink only and should be rendered white on dark mastheads.
        public let needsWhiteTint: Bool
    }

    private enum WordmarkCacheState: Sendable {
        case found(ResolvedWordmark)
        case missing
    }

    private static let lock = OSAllocatedUnfairLock<[String: WordmarkCacheState]>(initialState: [:])

    /// Reads the configured public Brandfetch Client ID from `Info.plist` (or `BRANDFETCH_CLIENT_ID` env override),
    /// returning `nil` fail-closed when unconfigured or left as an unexpanded Xcode build variable `$(...)`.
    public nonisolated static var clientID: String? {
        let candidates: [String?] = [
            ProcessInfo.processInfo.environment["BRANDFETCH_CLIENT_ID"],
            Bundle.main.object(forInfoDictionaryKey: "BRANDFETCH_CLIENT_ID") as? String
        ]
        for candidate in candidates {
            guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  !trimmed.contains("$("),
                  !trimmed.hasPrefix("YOUR_") else {
                continue
            }
            return trimmed
        }
        return nil
    }

    public nonisolated static var isConfigured: Bool {
        clientID != nil
    }

    public enum LogoTheme: String, Sendable {
        /// Light-colored logo intended for dark backgrounds (e.g. brand-colored editorial mastheads).
        case light
        /// Dark-colored logo intended for light backgrounds (converted to crisp white on dark mastheads if transparent).
        case dark
    }

    /// Official Brandfetch Logo API URL for a horizontal wordmark PNG sized by height (`h/84` = 3x Retina for 28pt),
    /// preserving the logo's native aspect ratio with `fallback/404` for clean degradation.
    public nonisolated static func wordmarkURL(for rawDomain: String, theme: LogoTheme = .light) -> URL? {
        guard let clientID,
              let domain = cleanLookupDomain(from: rawDomain),
              let encodedDomain = domain.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let encodedClient = clientID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        return URL(string: "https://cdn.brandfetch.io/domain/\(encodedDomain)/h/84/theme/\(theme.rawValue)/fallback/404/logo.png?c=\(encodedClient)")
    }

    /// Official Brandfetch Logo API URL for a crisp 128x128 square icon PNG (`fallback/404` for clean cascade to favicon).
    public nonisolated static func iconURL(for rawDomain: String) -> URL? {
        guard let clientID,
              let domain = cleanLookupDomain(from: rawDomain),
              let encodedDomain = domain.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let encodedClient = clientID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        return URL(string: "https://cdn.brandfetch.io/domain/\(encodedDomain)/w/128/h/128/fallback/404/icon.png?c=\(encodedClient)")
    }

    private nonisolated static func cleanLookupDomain(from rawDomain: String) -> String? {
        let normalized = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
        guard !normalized.isEmpty, normalized.contains(".") else { return nil }
        return normalized
    }

    #if canImport(UIKit)
    public static func cachedWordmark(for rawDomain: String) -> ResolvedWordmark? {
        guard let domain = cleanLookupDomain(from: rawDomain) else { return nil }
        if let state = lock.withLock({ $0[domain] }) {
            switch state {
            case .found(let mark): return mark
            case .missing: return nil
            }
        }
        if let lightURL = wordmarkURL(for: domain, theme: .light),
           let cachedLight = RemoteImageCache.shared.memoryImage(for: lightURL),
           let resolved = evaluateMastheadWordmark(cachedLight, forceWhiteTintIfTransparent: false) {
            lock.withLock { $0[domain] = .found(resolved) }
            return resolved
        }
        if let darkURL = wordmarkURL(for: domain, theme: .dark),
           let cachedDark = RemoteImageCache.shared.memoryImage(for: darkURL),
           let resolved = evaluateMastheadWordmark(cachedDark, forceWhiteTintIfTransparent: true) {
            lock.withLock { $0[domain] = .found(resolved) }
            return resolved
        }
        return nil
    }

    /// Resolves a horizontal wordmark following Brandfetch's documented dark-background pattern:
    /// 1) Request `theme/light` (purpose-built light wordmark for dark mastheads).
    /// 2) If missing (404), fall back to `theme/dark` and tint transparent artwork pure white
    ///    (rejecting opaque non-transparent white boxes so we never render a solid white rectangle).
    public static func resolveWordmark(for rawDomain: String) async -> ResolvedWordmark? {
        guard let domain = cleanLookupDomain(from: rawDomain) else { return nil }
        if let state = lock.withLock({ $0[domain] }) {
            switch state {
            case .found(let mark): return mark
            case .missing: return nil
            }
        }
        guard let lightURL = wordmarkURL(for: domain, theme: .light) else { return nil }
        if let lightImage = await RemoteImageCache.shared.image(for: lightURL),
           let resolved = evaluateMastheadWordmark(lightImage, forceWhiteTintIfTransparent: false) {
            lock.withLock { $0[domain] = .found(resolved) }
            return resolved
        }
        if let darkURL = wordmarkURL(for: domain, theme: .dark),
           let darkImage = await RemoteImageCache.shared.image(for: darkURL),
           let resolved = evaluateMastheadWordmark(darkImage, forceWhiteTintIfTransparent: true) {
            lock.withLock { $0[domain] = .found(resolved) }
            return resolved
        }
        lock.withLock { $0[domain] = .missing }
        return nil
    }

    private static func evaluateMastheadWordmark(
        _ image: UIImage,
        forceWhiteTintIfTransparent: Bool
    ) -> ResolvedWordmark? {
        guard image.size.width >= 24, image.size.height >= 10 else { return nil }
        let analysis = analyzeWordmarkPixels(image)
        if forceWhiteTintIfTransparent {
            // Never apply `.renderingMode(.template)` to an opaque non-transparent rectangle (would render solid white box).
            guard analysis.hasTransparentBackdrop else { return nil }
            return ResolvedWordmark(image: image, needsWhiteTint: true)
        }
        let needsWhiteTint = analysis.averageLuminance < 0.42 && analysis.hasTransparentBackdrop
        // If `theme/light` is somehow an opaque dark-on-dark or dark-on-light box with no alpha, reject it cleanly.
        if analysis.averageLuminance < 0.30 && !analysis.hasTransparentBackdrop {
            return nil
        }
        return ResolvedWordmark(image: image, needsWhiteTint: needsWhiteTint)
    }

    private struct WordmarkPixelAnalysis {
        let averageLuminance: Double
        let hasTransparentBackdrop: Bool
    }

    private static func analyzeWordmarkPixels(_ image: UIImage) -> WordmarkPixelAnalysis {
        guard let cgImage = image.cgImage else {
            return WordmarkPixelAnalysis(averageLuminance: 1.0, hasTransparentBackdrop: false)
        }
        let sampleW = 32
        let sampleH = 16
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
            return WordmarkPixelAnalysis(averageLuminance: 1.0, hasTransparentBackdrop: false)
        }
        ctx.clear(CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var weightedLumaSum: Double = 0
        var opaqueCount: Double = 0
        var transparentBorderCount = 0
        var totalBorderCount = 0

        for y in 0..<sampleH {
            for x in 0..<sampleW {
                let i = (y * sampleW + x) * 4
                let alpha = pixels[i + 3]
                let isBorder = (x == 0 || x == sampleW - 1 || y == 0 || y == sampleH - 1)
                if isBorder {
                    totalBorderCount += 1
                    if alpha < 120 {
                        transparentBorderCount += 1
                    }
                }
                guard alpha >= 180 else { continue }
                let a = Double(alpha) / 255.0
                let r = min(1.0, (Double(pixels[i]) / 255.0) / a)
                let g = min(1.0, (Double(pixels[i + 1]) / 255.0) / a)
                let b = min(1.0, (Double(pixels[i + 2]) / 255.0) / a)
                weightedLumaSum += (0.2126 * r + 0.7152 * g + 0.0722 * b)
                opaqueCount += 1
            }
        }
        let avgLuma = opaqueCount >= 6 ? (weightedLumaSum / opaqueCount) : 1.0
        let hasTransparentBackdrop = totalBorderCount > 0 && (Double(transparentBorderCount) / Double(totalBorderCount)) >= 0.25
        return WordmarkPixelAnalysis(
            averageLuminance: avgLuma,
            hasTransparentBackdrop: hasTransparentBackdrop
        )
    }
    #endif
}
