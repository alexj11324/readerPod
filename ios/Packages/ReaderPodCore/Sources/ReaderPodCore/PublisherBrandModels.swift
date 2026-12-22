import Foundation

/// Single brand palette swatch returned by the Publisher Brand Registry (`/v1/publishers/brand`).
public struct PublisherBrandColorSwatch: Codable, Equatable, Hashable, Sendable {
    public let hex: String
    public let name: String?
    public let rgb: [Int]?
    public let role: String?
    public let isChromatic: Bool

    enum CodingKeys: String, CodingKey {
        case hex
        case name
        case rgb
        case role
        case isChromatic = "is_chromatic"
    }

    public init(
        hex: String,
        name: String? = nil,
        rgb: [Int]? = nil,
        role: String? = nil,
        isChromatic: Bool = false
    ) {
        self.hex = hex
        self.name = name
        self.rgb = rgb
        self.role = role
        self.isChromatic = isChromatic
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.hex = try container.decode(String.self, forKey: .hex)
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.rgb = try container.decodeIfPresent([Int].self, forKey: .rgb)
        self.role = try container.decodeIfPresent(String.self, forKey: .role)
        self.isChromatic = try container.decodeIfPresent(Bool.self, forKey: .isChromatic) ?? false
    }
}

/// Canonical Publisher Brand Registry V2 profile returned by `GET /v1/publishers/brand`.
///
/// Raster PNG URLs (`logoLightURL`, `logoDarkURL`, `iconURL`) are rendered directly by UIKit `UIImage`,
/// while lossless vector asset URLs (`logoLightSVGURL`, `logoDarkSVGURL`, `symbolSVGURL`) are preserved
/// as metadata for future vector rendering or multi-platform clients.
public struct PublisherBrandProfile: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let domain: String
    public let siteName: String?
    public let brandColorHex: String?
    public let brandColorSource: String?
    public let brandColors: [PublisherBrandColorSwatch]
    public let logoLightURL: String?
    public let logoDarkURL: String?
    public let logoLightSVGURL: String?
    public let logoDarkSVGURL: String?
    public let symbolSVGURL: String?
    public let iconURL: String?
    public let logoSource: String?
    public let brandDescription: String?
    public let brandIndustry: String?
    public let socialLinks: [String]
    public let status: String
    public let cacheStatus: String?
    public let firecrawlUsed: Bool
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case domain
        case siteName = "site_name"
        case brandColorHex = "brand_color_hex"
        case brandColorSource = "brand_color_source"
        case brandColors = "brand_colors"
        case logoLightURL = "logo_light_url"
        case logoDarkURL = "logo_dark_url"
        case logoLightSVGURL = "logo_light_svg_url"
        case logoDarkSVGURL = "logo_dark_svg_url"
        case symbolSVGURL = "symbol_svg_url"
        case iconURL = "icon_url"
        case logoSource = "logo_source"
        case brandDescription = "brand_description"
        case brandIndustry = "brand_industry"
        case socialLinks = "social_links"
        case status
        case cacheStatus = "cache_status"
        case firecrawlUsed = "firecrawl_used"
        case updatedAt = "updated_at"
    }

    public init(
        schemaVersion: Int = 1,
        domain: String,
        siteName: String? = nil,
        brandColorHex: String? = nil,
        brandColorSource: String? = nil,
        brandColors: [PublisherBrandColorSwatch] = [],
        logoLightURL: String? = nil,
        logoDarkURL: String? = nil,
        logoLightSVGURL: String? = nil,
        logoDarkSVGURL: String? = nil,
        symbolSVGURL: String? = nil,
        iconURL: String? = nil,
        logoSource: String? = nil,
        brandDescription: String? = nil,
        brandIndustry: String? = nil,
        socialLinks: [String] = [],
        status: String = "complete",
        cacheStatus: String? = nil,
        firecrawlUsed: Bool = false,
        updatedAt: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.domain = domain
        self.siteName = siteName
        self.brandColorHex = brandColorHex
        self.brandColorSource = brandColorSource
        self.brandColors = brandColors
        self.logoLightURL = logoLightURL
        self.logoDarkURL = logoDarkURL
        self.logoLightSVGURL = logoLightSVGURL
        self.logoDarkSVGURL = logoDarkSVGURL
        self.symbolSVGURL = symbolSVGURL
        self.iconURL = iconURL
        self.logoSource = logoSource
        self.brandDescription = brandDescription
        self.brandIndustry = brandIndustry
        self.socialLinks = socialLinks
        self.status = status
        self.cacheStatus = cacheStatus
        self.firecrawlUsed = firecrawlUsed
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.domain = try container.decode(String.self, forKey: .domain)
        self.siteName = try container.decodeIfPresent(String.self, forKey: .siteName)
        self.brandColorHex = try container.decodeIfPresent(String.self, forKey: .brandColorHex)
        self.brandColorSource = try container.decodeIfPresent(String.self, forKey: .brandColorSource)
        self.brandColors = try container.decodeIfPresent([PublisherBrandColorSwatch].self, forKey: .brandColors) ?? []
        self.logoLightURL = try container.decodeIfPresent(String.self, forKey: .logoLightURL)
        self.logoDarkURL = try container.decodeIfPresent(String.self, forKey: .logoDarkURL)
        self.logoLightSVGURL = try container.decodeIfPresent(String.self, forKey: .logoLightSVGURL)
        self.logoDarkSVGURL = try container.decodeIfPresent(String.self, forKey: .logoDarkSVGURL)
        self.symbolSVGURL = try container.decodeIfPresent(String.self, forKey: .symbolSVGURL)
        self.iconURL = try container.decodeIfPresent(String.self, forKey: .iconURL)
        self.logoSource = try container.decodeIfPresent(String.self, forKey: .logoSource)
        self.brandDescription = try container.decodeIfPresent(String.self, forKey: .brandDescription)
        self.brandIndustry = try container.decodeIfPresent(String.self, forKey: .brandIndustry)
        self.socialLinks = try container.decodeIfPresent([String].self, forKey: .socialLinks) ?? []
        self.status = try container.decodeIfPresent(String.self, forKey: .status) ?? "unknown"
        self.cacheStatus = try container.decodeIfPresent(String.self, forKey: .cacheStatus)
        self.firecrawlUsed = try container.decodeIfPresent(Bool.self, forKey: .firecrawlUsed) ?? false
        self.updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    /// Resolves the publisher's official deep-dark surface color (WCAG relative luminance <= 0.055)
    /// from `brandColorHex` or `brandColors` without mutating or darkening bright brand hues.
    public var resolvedDarkSurfaceColorHex: String? {
        EditorialMastheadPolicy.resolveDarkSurfaceHex(
            brandColorHex: brandColorHex,
            brandColors: brandColors
        )
    }
}

// MARK: - Apple News–Aligned Signal-Driven Editorial Masthead Policy

/// Visual surface archetype for the Reader publication masthead band.
public enum EditorialMastheadSurfaceStyle: String, Sendable, Equatable {
    /// Clean seamless paper surface matching the article page (Apple News chromatic-wordmark style,
    /// e.g. a crimson wordmark rendered un-tinted on crisp white paper with no heavy dark banner).
    case seamlessLight
    /// Subtle elevated light editorial band (`#F3F4F6` in Light) with delicate bottom hairline
    /// (Apple News classic monochrome-wordmark style and clean light-theme fallback).
    case tintedLight
    /// Authentic deep-dark brand banner (`#000000` or genuine deep-dark brand hex with `L <= 0.055`)
    /// paired with a light/white wordmark (Apple News dark-canvas brands & Dark Reader themes).
    case darkBrand
}

/// Measured pixel metrics of a decoded transparent PNG wordmark.
public struct EditorialWordmarkVisualMetrics: Sendable, Equatable {
    public let meanLuminance: Double
    public let isChromaticInk: Bool
    /// True when the artwork combines both bright (`L >= 0.70`) and dark/mid (`L <= 0.35`)
    /// opaque regions (e.g. a colored or dark badge containing an internal white symbol/text),
    /// where `.renderingMode(.template)` would obliterate the internal contrast into a solid blob.
    public let hasMultiToneContrast: Bool

    public init(
        meanLuminance: Double,
        isChromaticInk: Bool,
        hasMultiToneContrast: Bool = false
    ) {
        self.meanLuminance = meanLuminance
        self.isChromaticInk = isChromaticInk
        self.hasMultiToneContrast = hasMultiToneContrast
    }

    /// Computes luminance, chromaticity, and multi-tone contrast metrics from a premultiplied
    /// 8-bit RGBA (`sRGB`) pixel buffer sampled from a transparent wordmark image.
    public static func fromPremultipliedSRGBPixels(_ pixels: [UInt8]) -> EditorialWordmarkVisualMetrics {
        var lumaSum: Double = 0
        var opaqueCount: Double = 0
        var chromaticCount: Double = 0
        var brightCount: Double = 0
        var darkOrMidCount: Double = 0
        let count = pixels.count - (pixels.count % 4)
        for i in stride(from: 0, to: count, by: 4) {
            let alpha = pixels[i + 3]
            guard alpha >= 180 else { continue }
            let a = Double(alpha) / 255.0
            let r = min(1.0, (Double(pixels[i]) / 255.0) / a)
            let g = min(1.0, (Double(pixels[i + 1]) / 255.0) / a)
            let b = min(1.0, (Double(pixels[i + 2]) / 255.0) / a)
            let luma = EditorialMastheadPolicy.relativeLuminance(r: r, g: g, b: b)
            lumaSum += luma
            opaqueCount += 1

            if luma >= 0.70 {
                brightCount += 1
            } else if luma <= 0.35 {
                darkOrMidCount += 1
            }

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
        let hasMultiToneContrast = (brightCount / opaqueCount) >= 0.08 && (darkOrMidCount / opaqueCount) >= 0.15
        return EditorialWordmarkVisualMetrics(
            meanLuminance: meanLum,
            isChromaticInk: isChromatic,
            hasMultiToneContrast: hasMultiToneContrast
        )
    }

    /// Legible against a light editorial canvas (`#F3F4F6` / `#FFFFFF`).
    public var isLegibleOnLightSurface: Bool {
        meanLuminance <= 0.56
    }

    /// Legible against a dark canvas without needing artificial white tinting.
    public var isLegibleOnDarkSurface: Bool {
        meanLuminance >= 0.30
    }

    /// Dark ink that must be tinted pure white when rendered on a dark masthead surface.
    /// Multi-tone badge/symbol logos and vibrant chromatic brand marks (`L >= 0.12`) are never
    /// flattened with `.renderingMode(.template)` so brand colors and internal symbols survive Dark Mode.
    public var needsWhiteTintOnDark: Bool {
        if hasMultiToneContrast {
            return false
        }
        if isChromaticInk && meanLuminance >= 0.12 {
            return false
        }
        return !isLegibleOnDarkSurface
    }

    /// Near-white monochrome ink that must be tinted dark charcoal if rendered on a light surface.
    public var needsDarkTintOnLight: Bool {
        if hasMultiToneContrast {
            return false
        }
        return meanLuminance >= 0.72 && !isChromaticInk
    }
}

/// Deterministic masthead presentation decision derived purely from WCAG luminance & logo signals.
public struct EditorialMastheadDecision: Sendable, Equatable {
    public let surfaceStyle: EditorialMastheadSurfaceStyle
    /// True when the masthead canvas is dark (drives `.toolbarColorScheme(.dark)` and white chrome).
    public let isDarkSurface: Bool
    /// True when the masthead should select `logo_dark` (light-canvas wordmark) over `logo_light`.
    public let preferDarkInkWordmark: Bool
    /// Exact unmodified deep-dark hex for `.darkBrand` (`L <= 0.055`), or `nil` for theme dark fallback.
    public let darkBannerHex: String?
    /// True unmodified chromatic hex usable as fallback editorial serif ink on light mastheads
    /// (only when WCAG contrast against `#F3F4F6` is >= 4.5:1).
    public let lightAccentInkHex: String?

    public init(
        surfaceStyle: EditorialMastheadSurfaceStyle,
        isDarkSurface: Bool,
        preferDarkInkWordmark: Bool,
        darkBannerHex: String?,
        lightAccentInkHex: String?
    ) {
        self.surfaceStyle = surfaceStyle
        self.isDarkSurface = isDarkSurface
        self.preferDarkInkWordmark = preferDarkInkWordmark
        self.darkBannerHex = darkBannerHex
        self.lightAccentInkHex = lightAccentInkHex
    }
}

/// Signal-driven, zero-whitelist Apple News masthead color & surface policy.
///
/// Enforces true WCAG 2.1 sRGB luminance math so vibrant brand colors are NEVER crushed into
/// muddy brown/plum rectangles, while genuine dark-canvas publishers retain their authentic
/// dark brand surfaces.
public enum EditorialMastheadPolicy {
    /// Maximum WCAG relative luminance for a genuine deep-dark brand banner (contrast vs white >= 10:1).
    public static let deepDarkBannerMaxLuminance: Double = 0.055
    /// Minimum WCAG AA normal-text contrast ratio for chromatic serif ink on a `#F3F4F6` light band.
    public static let lightInkMinContrastRatio: Double = 4.5
    /// Relative luminance of `#F3F4F6` (`#f3f4f6`), the Apple News light editorial masthead tint.
    public static let tintedLightBandLuminance: Double = 0.904

    /// Multi-tenant user-subdomain roots where Brandfetch's parent-domain rollup would stamp the
    /// hosting platform's brand onto an independent blog/newsletter.
    private static let rollupUnsafeSubdomainRoots: [String] = [
        "substack.com",
        "github.io",
        "medium.com",
        "wordpress.com",
        "blogspot.com",
        "notion.site",
        "ghost.io",
        "beehiiv.com",
        "pages.dev",
        "vercel.app",
        "netlify.app"
    ]

    /// Maps sanctioned protocol/platform hosts (`mp.weixin.qq.com`, `youtu.be`, `twitter.com`)
    /// to their canonical brand lookup domain so subdomains never roll up to unrelated parent
    /// brands (e.g. `mp.weixin.qq.com` -> `wechat.com`, NEVER `qq.com` / Tencent QQ).
    public static func canonicalBrandDomain(
        for rawDomain: String,
        sourceType: SourceType? = nil
    ) -> String {
        if let sourceType {
            switch sourceType {
            case .wechat:
                return "wechat.com"
            case .xPost, .xArticle:
                return "x.com"
            case .youtube:
                return "youtube.com"
            case .pdf, .epub:
                return ""
            case .podcast, .web:
                break
            }
        }
        let normalized = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
        guard !normalized.isEmpty else { return "" }
        if normalized == "mp.weixin.qq.com"
            || normalized == "weixin.qq.com"
            || normalized.hasSuffix(".weixin.qq.com") {
            return "wechat.com"
        }
        if normalized == "youtu.be" || normalized == "m.youtube.com" {
            return "youtube.com"
        }
        if normalized == "twitter.com" || normalized.hasSuffix(".twitter.com") {
            return "x.com"
        }
        return normalized
    }

    /// Returns `true` when the masthead should skip remote Brandfetch lookup and rely on either
    /// bundled platform marks (`BrandX`, `BrandPodcasts`) or the publication's own `og:site_name`
    /// + favicon (preventing Brandfetch parent-domain rollups like `podcasts.apple.com` -> Apple
    /// or `user.github.io` -> GitHub).
    public static func shouldSkipRemoteBrandRegistry(
        for rawDomain: String,
        sourceType: SourceType? = nil
    ) -> Bool {
        if let sourceType {
            switch sourceType {
            case .xPost, .xArticle, .pdf, .epub:
                return true
            case .podcast:
                let host = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
                if host == "podcasts.apple.com" || host == "open.spotify.com" || host == "podcasts.beehiiv.com" {
                    return true
                }
            case .wechat, .youtube, .web:
                break
            }
        }
        let host = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
        guard !host.isEmpty else { return true }
        if host == "podcasts.apple.com"
            || host == "open.spotify.com"
            || host == "podcasts.beehiiv.com"
            || host == "apple.news"
            || host.hasSuffix(".apple.news") {
            return true
        }
        for root in rollupUnsafeSubdomainRoots where host.hasSuffix(".\(root)") {
            return true
        }
        return false
    }

    /// Normalizes `#RGB` or `#RRGGBB` into lowercase `#rrggbb`, returning `nil` if malformed.
    public static func normalizedHex(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return nil }
        let body = String(trimmed.dropFirst()).lowercased()
        let expanded: String
        if body.count == 3 {
            expanded = body.map { "\($0)\($0)" }.joined()
        } else if body.count == 6 {
            expanded = body
        } else {
            return nil
        }
        guard UInt32(expanded, radix: 16) != nil else { return nil }
        return "#\(expanded)"
    }

    /// Parses `#rrggbb` into normalized sRGB channels `[0.0, 1.0]`.
    public static func srgbComponents(ofHex raw: String?) -> (r: Double, g: Double, b: Double)? {
        guard let hex = normalizedHex(raw),
              let rgb = UInt32(hex.dropFirst(), radix: 16) else {
            return nil
        }
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        return (r, g, b)
    }

    /// Exact WCAG 2.1 sRGB relative luminance (`0.0` pure black ... `1.0` pure white).
    public static func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
        @inline(__always)
        func linear(_ c: Double) -> Double {
            let clamped = min(max(c, 0), 1)
            return clamped <= 0.03928 ? (clamped / 12.92) : pow((clamped + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// Exact WCAG 2.1 relative luminance for `#RGB` / `#RRGGBB`.
    public static func relativeLuminance(ofHex raw: String?) -> Double? {
        guard let rgb = srgbComponents(ofHex: raw) else { return nil }
        return relativeLuminance(r: rgb.r, g: rgb.g, b: rgb.b)
    }

    /// Exact WCAG 2.1 contrast ratio (`1.0 ... 21.0`).
    public static func contrastRatio(luminanceA: Double, luminanceB: Double) -> Double {
        let hi = max(luminanceA, luminanceB)
        let lo = min(luminanceA, luminanceB)
        return (hi + 0.05) / (lo + 0.05)
    }

    /// Exact WCAG 2.1 contrast ratio between two hex colors.
    public static func contrastRatio(hexA: String?, hexB: String?) -> Double? {
        guard let lumA = relativeLuminance(ofHex: hexA),
              let lumB = relativeLuminance(ofHex: hexB) else {
            return nil
        }
        return contrastRatio(luminanceA: lumA, luminanceB: lumB)
    }

    /// True when the hex is genuinely chromatic (not white, black, or neutral UI gray).
    public static func isChromaticHex(_ raw: String?) -> Bool {
        guard let rgb = srgbComponents(ofHex: raw) else { return false }
        let maxC = max(rgb.r, rgb.g, rgb.b)
        let minC = min(rgb.r, rgb.g, rgb.b)
        let delta = maxC - minC
        let saturation = maxC > 0 ? (delta / maxC) : 0
        return maxC >= 0.12 && saturation >= 0.18 && !(maxC > 0.92 && saturation < 0.16)
    }

    /// Extracts an unmodified deep-dark surface hex (`L <= 0.055`) from brand palette signals.
    public static func resolveDarkSurfaceHex(
        brandColorHex: String?,
        brandColors: [PublisherBrandColorSwatch] = []
    ) -> String? {
        if let primary = normalizedHex(brandColorHex),
           let lum = relativeLuminance(ofHex: primary),
           lum <= deepDarkBannerMaxLuminance {
            return primary
        }
        var neutralDarkFallback: String?
        for swatch in brandColors {
            guard let hex = normalizedHex(swatch.hex),
                  let lum = relativeLuminance(ofHex: hex),
                  lum <= deepDarkBannerMaxLuminance else {
                continue
            }
            if swatch.isChromatic {
                return hex
            }
            if neutralDarkFallback == nil && swatch.role?.lowercased() == "dark" {
                neutralDarkFallback = hex
            }
        }
        return neutralDarkFallback
    }

    /// Computes the Apple News–aligned masthead surface, ink polarity, and brand color decision.
    public static func decide(
        isXSource: Bool,
        isDarkReaderTheme: Bool,
        brandColorHex: String?,
        darkSurfaceColorHex: String?,
        darkInkWordmarkMetrics: EditorialWordmarkVisualMetrics?,
        lightInkWordmarkMetrics: EditorialWordmarkVisualMetrics?
    ) -> EditorialMastheadDecision {
        // 1. X Posts & X Articles always render official BrandX on pure black.
        if isXSource {
            return EditorialMastheadDecision(
                surfaceStyle: .darkBrand,
                isDarkSurface: true,
                preferDarkInkWordmark: false,
                darkBannerHex: "#000000",
                lightAccentInkHex: nil
            )
        }

        let normalizedBrand = normalizedHex(brandColorHex)
        let normalizedDarkSurface = normalizedHex(darkSurfaceColorHex)
        let primaryBrandLuminance = relativeLuminance(ofHex: normalizedBrand)
        let isPrimaryDeepDarkBrand: Bool = {
            guard let primaryBrandLuminance, isChromaticHex(normalizedBrand) else { return false }
            return primaryBrandLuminance <= deepDarkBannerMaxLuminance
        }()
        let verifiedDarkSurfaceHex: String? = {
            if isPrimaryDeepDarkBrand {
                return normalizedBrand
            }
            if let normalizedDarkSurface,
               let lum = relativeLuminance(ofHex: normalizedDarkSurface),
               lum <= deepDarkBannerMaxLuminance {
                return normalizedDarkSurface
            }
            return nil
        }()

        // 2. Dark Reader themes never flash a bright white masthead strip.
        if isDarkReaderTheme {
            return EditorialMastheadDecision(
                surfaceStyle: .darkBrand,
                isDarkSurface: true,
                preferDarkInkWordmark: false,
                darkBannerHex: verifiedDarkSurfaceHex,
                lightAccentInkHex: nil
            )
        }

        // 3. Light / Paper / Sepia Reader themes — Apple News 3-archetype model:
        let hasUsableLightCanvasLogo = darkInkWordmarkMetrics?.isLegibleOnLightSurface == true
        let hasUsableDarkCanvasLogo = lightInkWordmarkMetrics?.isLegibleOnDarkSurface == true

        // 3a. True deep-dark chromatic brand color (e.g. deep editorial teal `#00262f`)
        //     keeps its authentic unmodified dark canvas + light wordmark.
        if isPrimaryDeepDarkBrand, let deepBrandHex = normalizedBrand {
            return EditorialMastheadDecision(
                surfaceStyle: .darkBrand,
                isDarkSurface: true,
                preferDarkInkWordmark: false,
                darkBannerHex: deepBrandHex,
                lightAccentInkHex: nil
            )
        }

        // 3b. Dark-canvas-only publisher (has crisp light-on-dark wordmark, no usable light-canvas wordmark)
        //     renders on its official dark surface or jet black `#000000` (Apple News WIRED style).
        if !hasUsableLightCanvasLogo && hasUsableDarkCanvasLogo {
            return EditorialMastheadDecision(
                surfaceStyle: .darkBrand,
                isDarkSurface: true,
                preferDarkInkWordmark: false,
                darkBannerHex: verifiedDarkSurfaceHex ?? "#000000",
                lightAccentInkHex: nil
            )
        }

        // 3c. Chromatic brand-ink wordmark on light paper (Apple News Aeon style):
        //     seamless paper canvas lets the authentic colored wordmark breathe un-tinted.
        if let darkLogo = darkInkWordmarkMetrics,
           darkLogo.isLegibleOnLightSurface,
           darkLogo.isChromaticInk {
            return EditorialMastheadDecision(
                surfaceStyle: .seamlessLight,
                isDarkSurface: false,
                preferDarkInkWordmark: true,
                darkBannerHex: nil,
                lightAccentInkHex: lightEligibleAccentInk(normalizedBrand)
            )
        }

        // 3d. Monochrome black editorial wordmark (Apple News WSJ style) or clean fallback:
        //     refined `#F3F4F6` light editorial band + crisp dark ink / optional WCAG-AA chromatic serif ink.
        return EditorialMastheadDecision(
            surfaceStyle: .tintedLight,
            isDarkSurface: false,
            preferDarkInkWordmark: true,
            darkBannerHex: nil,
            lightAccentInkHex: lightEligibleAccentInk(normalizedBrand)
        )
    }

    private static func lightEligibleAccentInk(_ hex: String?) -> String? {
        guard let hex,
              isChromaticHex(hex),
              let lum = relativeLuminance(ofHex: hex),
              contrastRatio(luminanceA: lum, luminanceB: tintedLightBandLuminance) >= lightInkMinContrastRatio else {
            return nil
        }
        return hex
    }
}
