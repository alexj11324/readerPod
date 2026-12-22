import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Publisher Brand Registry V2 Wire Contracts & DiscoverCard Hydration")
struct PublisherBrandModelsTests {
    @Test("Decodes full The Verge PublisherBrandProfile payload and round-trips cleanly")
    func decodesFullVergePayload() throws {
        let json = """
        {
          "schema_version": 1,
          "domain": "theverge.com",
          "site_name": "The Verge",
          "brand_color_hex": "#3cffd0",
          "brand_color_source": "firecrawl_brandfetch",
          "brand_colors": [
            {
              "hex": "#3cffd0",
              "name": "Aquamarine",
              "rgb": [60, 255, 208],
              "role": "accent",
              "is_chromatic": true
            },
            {
              "hex": "#131313",
              "name": "Cod Gray",
              "rgb": [19, 19, 19],
              "role": "dark",
              "is_chromatic": false
            },
            {
              "hex": "#ffffff",
              "name": "White",
              "rgb": [255, 255, 255],
              "role": "light",
              "is_chromatic": false
            }
          ],
          "logo_light_url": "https://api.readerpod.app/v1/publishers/asset/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.png",
          "logo_dark_url": "https://api.readerpod.app/v1/publishers/asset/fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210.png",
          "logo_light_svg_url": "https://api.readerpod.app/v1/publishers/asset/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.svg",
          "logo_dark_svg_url": "https://api.readerpod.app/v1/publishers/asset/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.svg",
          "symbol_svg_url": "https://api.readerpod.app/v1/publishers/asset/cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc.svg",
          "icon_url": "https://api.readerpod.app/v1/publishers/asset/dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd.png",
          "logo_source": "brandfetch_logo_api",
          "brand_description": "Technology news, reviews, and culture.",
          "brand_industry": "Media & Publishing",
          "social_links": [
            "https://x.com/verge",
            "https://www.youtube.com/user/TheVerge"
          ],
          "status": "complete",
          "cache_status": "hit",
          "firecrawl_used": true,
          "updated_at": "2026-12-09T14:45:00Z"
        }
        """

        let decoded = try JSONDecoder().decode(PublisherBrandProfile.self, from: Data(json.utf8))
        #expect(decoded.schemaVersion == 1)
        #expect(decoded.domain == "theverge.com")
        #expect(decoded.siteName == "The Verge")
        #expect(decoded.brandColorHex == "#3cffd0")
        #expect(decoded.brandColorSource == "firecrawl_brandfetch")
        #expect(decoded.brandColors.count == 3)
        #expect(decoded.brandColors[0] == PublisherBrandColorSwatch(
            hex: "#3cffd0",
            name: "Aquamarine",
            rgb: [60, 255, 208],
            role: "accent",
            isChromatic: true
        ))
        #expect(decoded.brandColors[1].isChromatic == false)
        #expect(decoded.brandColors[1].role == "dark")
        #expect(decoded.logoLightURL?.hasSuffix(".png") == true)
        #expect(decoded.logoDarkURL?.hasSuffix(".png") == true)
        #expect(decoded.logoLightSVGURL?.hasSuffix(".svg") == true)
        #expect(decoded.logoDarkSVGURL?.hasSuffix(".svg") == true)
        #expect(decoded.symbolSVGURL?.hasSuffix(".svg") == true)
        #expect(decoded.iconURL?.hasSuffix(".png") == true)
        #expect(decoded.logoSource == "brandfetch_logo_api")
        #expect(decoded.brandDescription == "Technology news, reviews, and culture.")
        #expect(decoded.brandIndustry == "Media & Publishing")
        #expect(decoded.socialLinks == ["https://x.com/verge", "https://www.youtube.com/user/TheVerge"])
        #expect(decoded.status == "complete")
        #expect(decoded.cacheStatus == "hit")
        #expect(decoded.firecrawlUsed == true)
        #expect(decoded.updatedAt == "2026-12-09T14:45:00Z")

        let encoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(PublisherBrandProfile.self, from: encoded)
        #expect(roundTripped == decoded)
    }

    @Test("Decodes partial and minimal PublisherBrandProfile payloads resiliently without throwing")
    func decodesPartialPayloadResiliently() throws {
        let minimalJSON = """
        {
          "domain": "independent-blog.example"
        }
        """

        let minimal = try JSONDecoder().decode(PublisherBrandProfile.self, from: Data(minimalJSON.utf8))
        #expect(minimal.schemaVersion == 1)
        #expect(minimal.domain == "independent-blog.example")
        #expect(minimal.siteName == nil)
        #expect(minimal.brandColorHex == nil)
        #expect(minimal.brandColorSource == nil)
        #expect(minimal.brandColors.isEmpty)
        #expect(minimal.logoLightURL == nil)
        #expect(minimal.logoDarkURL == nil)
        #expect(minimal.logoLightSVGURL == nil)
        #expect(minimal.logoDarkSVGURL == nil)
        #expect(minimal.symbolSVGURL == nil)
        #expect(minimal.iconURL == nil)
        #expect(minimal.logoSource == nil)
        #expect(minimal.brandDescription == nil)
        #expect(minimal.brandIndustry == nil)
        #expect(minimal.socialLinks.isEmpty)
        #expect(minimal.status == "unknown")
        #expect(minimal.cacheStatus == nil)
        #expect(minimal.firecrawlUsed == false)
        #expect(minimal.updatedAt == nil)

        let partialSwatchJSON = """
        {
          "domain": "partial-brand.example",
          "brand_color_hex": "#1d4ed8",
          "brand_colors": [{"hex": "#1d4ed8"}],
          "brand_description": null,
          "social_links": []
        }
        """
        let partial = try JSONDecoder().decode(PublisherBrandProfile.self, from: Data(partialSwatchJSON.utf8))
        #expect(partial.brandColorHex == "#1d4ed8")
        #expect(partial.brandColors == [PublisherBrandColorSwatch(hex: "#1d4ed8", name: nil, rgb: nil, role: nil, isChromatic: false)])
        #expect(partial.brandDescription == nil)
    }

    @Test("DiscoverCard decodes legacy JSON without publisher_* fields and hydrated R2 brand fields cleanly")
    func decodesDiscoverCardBackwardCompatibleAndHydrated() throws {
        let legacyJSON = """
        {
          "catalog_item_id": "cat-legacy-1",
          "article_id": "art-legacy-1",
          "canonical_url": "https://example.org/essays/legacy",
          "title": "Legacy Card",
          "summary": "No publisher brand fields present.",
          "source_name": "Example Press",
          "source_domain": "example.org",
          "detected_language": "en",
          "reading_time_minutes": 6,
          "reason": {
            "reason_type": "editorial_pick",
            "label": "Editorial Pick",
            "is_external_signal": false
          },
          "is_saved": false
        }
        """

        let legacy = try ReaderPodAPIClient.makeDecoder().decode(DiscoverCard.self, from: Data(legacyJSON.utf8))
        #expect(legacy.publisherSiteName == nil)
        #expect(legacy.publisherBrandColor == nil)
        #expect(legacy.publisherDarkSurfaceColor == nil)
        #expect(legacy.publisherLogoURL == nil)
        #expect(legacy.publisherLogoDarkURL == nil)
        #expect(legacy.publisherLogoSVGURL == nil)
        #expect(legacy.publisherIconURL == nil)

        let hydratedJSON = """
        {
          "catalog_item_id": "cat-verge-1",
          "article_id": "art-verge-1",
          "canonical_url": "https://www.theverge.com/2026/12/09/browser-engines",
          "title": "The Next Decade of Browser Engines",
          "summary": "How rendering engines are evolving for local-first apps.",
          "source_name": "The Verge",
          "source_domain": "theverge.com",
          "detected_language": "en",
          "reading_time_minutes": 9,
          "reason": {
            "reason_type": "editorial_pick",
            "label": "Editorial Pick",
            "is_external_signal": false
          },
          "is_saved": false,
          "publisher_site_name": "The Verge",
          "publisher_brand_color": "#3cffd0",
          "publisher_dark_surface_color": "#131313",
          "publisher_logo_url": "https://api.readerpod.app/v1/publishers/asset/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.png",
          "publisher_logo_dark_url": "https://api.readerpod.app/v1/publishers/asset/fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210.png",
          "publisher_logo_svg_url": "https://api.readerpod.app/v1/publishers/asset/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.svg",
          "publisher_icon_url": "https://api.readerpod.app/v1/publishers/asset/dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd.png"
        }
        """

        let hydrated = try ReaderPodAPIClient.makeDecoder().decode(DiscoverCard.self, from: Data(hydratedJSON.utf8))
        #expect(hydrated.publisherSiteName == "The Verge")
        #expect(hydrated.publisherBrandColor == "#3cffd0")
        #expect(hydrated.publisherDarkSurfaceColor == "#131313")
        #expect(hydrated.publisherLogoURL?.hasSuffix(".png") == true)
        #expect(hydrated.publisherLogoDarkURL?.hasSuffix(".png") == true)
        #expect(hydrated.publisherLogoSVGURL?.hasSuffix(".svg") == true)
        #expect(hydrated.publisherIconURL?.hasSuffix(".png") == true)

        let roundTripped = try ReaderPodAPIClient.makeDecoder().decode(
            DiscoverCard.self,
            from: ReaderPodAPIClient.makeEncoder().encode(hydrated)
        )
        #expect(roundTripped == hydrated)
    }

    @Test("Apple News masthead policy reproduces seamless light, tinted light, and true dark brand archetypes with zero color crushing")
    func appleNewsMastheadArchetypesAndWCAGMath() {
        // WCAG 2.1 luminance sanity checks
        let deepTealLum = EditorialMastheadPolicy.relativeLuminance(ofHex: "#00262f") ?? 1.0
        let crimsonLum = EditorialMastheadPolicy.relativeLuminance(ofHex: "#9d1d20") ?? 1.0
        let brightOrangeLum = EditorialMastheadPolicy.relativeLuminance(ofHex: "#ff8600") ?? 0.0
        #expect(deepTealLum <= EditorialMastheadPolicy.deepDarkBannerMaxLuminance)
        #expect(crimsonLum > EditorialMastheadPolicy.deepDarkBannerMaxLuminance)
        #expect(brightOrangeLum > 0.25)

        // 1. Chromatic crimson wordmark on Light theme (Apple News Aeon style) -> seamless light paper, un-tinted logo
        let crimsonLogo = EditorialWordmarkVisualMetrics(meanLuminance: 0.082, isChromaticInk: true)
        let aeonLight = EditorialMastheadPolicy.decide(
            isXSource: false,
            isDarkReaderTheme: false,
            brandColorHex: "#9d1d20",
            darkSurfaceColorHex: nil,
            darkInkWordmarkMetrics: crimsonLogo,
            lightInkWordmarkMetrics: nil
        )
        #expect(aeonLight.surfaceStyle == .seamlessLight)
        #expect(aeonLight.isDarkSurface == false)
        #expect(aeonLight.preferDarkInkWordmark == true)
        #expect(aeonLight.darkBannerHex == nil)
        #expect(aeonLight.lightAccentInkHex == "#9d1d20")

        // 2. Monochrome black editorial wordmark on Light theme (Apple News WSJ style) -> subtle #F3F4F6 band
        let blackSerifLogo = EditorialWordmarkVisualMetrics(meanLuminance: 0.01, isChromaticInk: false)
        let wsjLight = EditorialMastheadPolicy.decide(
            isXSource: false,
            isDarkReaderTheme: false,
            brandColorHex: nil,
            darkSurfaceColorHex: "#000000",
            darkInkWordmarkMetrics: blackSerifLogo,
            lightInkWordmarkMetrics: nil
        )
        #expect(wsjLight.surfaceStyle == .tintedLight)
        #expect(wsjLight.isDarkSurface == false)
        #expect(wsjLight.preferDarkInkWordmark == true)
        #expect(wsjLight.darkBannerHex == nil)

        // 3. Genuine deep-dark chromatic brand color (#00262F) + light wordmark (Apple News TopGear style) -> exact unmodified hex
        let whiteLogo = EditorialWordmarkVisualMetrics(meanLuminance: 0.96, isChromaticInk: false)
        let topGearLight = EditorialMastheadPolicy.decide(
            isXSource: false,
            isDarkReaderTheme: false,
            brandColorHex: "#00262f",
            darkSurfaceColorHex: "#00262f",
            darkInkWordmarkMetrics: blackSerifLogo,
            lightInkWordmarkMetrics: whiteLogo
        )
        #expect(topGearLight.surfaceStyle == .darkBrand)
        #expect(topGearLight.isDarkSurface == true)
        #expect(topGearLight.preferDarkInkWordmark == false)
        #expect(topGearLight.darkBannerHex == "#00262f")

        // 4. Light-only high-contrast wordmark (Apple News WIRED style) -> jet black #000000 banner
        let wiredLight = EditorialMastheadPolicy.decide(
            isXSource: false,
            isDarkReaderTheme: false,
            brandColorHex: nil,
            darkSurfaceColorHex: "#000000",
            darkInkWordmarkMetrics: nil,
            lightInkWordmarkMetrics: whiteLogo
        )
        #expect(wiredLight.surfaceStyle == .darkBrand)
        #expect(wiredLight.isDarkSurface == true)
        #expect(wiredLight.preferDarkInkWordmark == false)
        #expect(wiredLight.darkBannerHex == "#000000")

        // 5. Vibrant bright orange (#FF8600, Quanta style) without wordmark yet -> clean tinted light, NEVER muddy dark brown
        let quantaFallback = EditorialMastheadPolicy.decide(
            isXSource: false,
            isDarkReaderTheme: false,
            brandColorHex: "#ff8600",
            darkSurfaceColorHex: nil,
            darkInkWordmarkMetrics: nil,
            lightInkWordmarkMetrics: nil
        )
        #expect(quantaFallback.surfaceStyle == .tintedLight)
        #expect(quantaFallback.isDarkSurface == false)
        #expect(quantaFallback.darkBannerHex == nil)
        #expect(quantaFallback.lightAccentInkHex == nil)

        // 6. Dark Reader theme ALWAYS uses dark masthead surface (never flashes blinding white)
        let aeonDarkMode = EditorialMastheadPolicy.decide(
            isXSource: false,
            isDarkReaderTheme: true,
            brandColorHex: "#9d1d20",
            darkSurfaceColorHex: nil,
            darkInkWordmarkMetrics: crimsonLogo,
            lightInkWordmarkMetrics: nil
        )
        #expect(aeonDarkMode.surfaceStyle == .darkBrand)
        #expect(aeonDarkMode.isDarkSurface == true)
        #expect(aeonDarkMode.preferDarkInkWordmark == false)
        #expect(crimsonLogo.needsWhiteTintOnDark == true)

        // 7. X source always renders pure #000000 dark brand
        let xDecision = EditorialMastheadPolicy.decide(
            isXSource: true,
            isDarkReaderTheme: false,
            brandColorHex: nil,
            darkSurfaceColorHex: nil,
            darkInkWordmarkMetrics: nil,
            lightInkWordmarkMetrics: nil
        )
        #expect(xDecision.surfaceStyle == .darkBrand)
        #expect(xDecision.darkBannerHex == "#000000")
    }

    @Test("Canonical brand domain maps WeChat mp.weixin.qq.com -> wechat.com and blocks parent-rollup unsafe subdomains")
    func canonicalBrandDomainAndRollupGuard() {
        #expect(EditorialMastheadPolicy.canonicalBrandDomain(for: "mp.weixin.qq.com", sourceType: .wechat) == "wechat.com")
        #expect(EditorialMastheadPolicy.canonicalBrandDomain(for: "mp.weixin.qq.com") == "wechat.com")
        #expect(EditorialMastheadPolicy.canonicalBrandDomain(for: "https://mp.weixin.qq.com/s/test123") == "wechat.com")
        #expect(EditorialMastheadPolicy.canonicalBrandDomain(for: "youtu.be", sourceType: .youtube) == "youtube.com")
        #expect(EditorialMastheadPolicy.canonicalBrandDomain(for: "mobile.twitter.com", sourceType: .xPost) == "x.com")

        #expect(EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: "mp.weixin.qq.com", sourceType: .wechat) == false)
        #expect(EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: "podcasts.apple.com", sourceType: .podcast) == true)
        #expect(EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: "apple.news", sourceType: .web) == true)
        #expect(EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: "c.apple.news", sourceType: .web) == true)
        #expect(EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: "karpathy.github.io", sourceType: .web) == true)
        #expect(EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: "astralcodexten.substack.com", sourceType: .web) == true)
        #expect(EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: "aeon.co", sourceType: .web) == false)
    }

    @Test("Wordmark template-tint rules preserve vibrant chromatic and multi-tone badge logos in Dark Mode while tinting pure dark monochrome marks")
    func wordmarkTintPreservesChromaticAndMultiToneLogos() {
        // 1. Vibrant red chromatic wordmark (e.g. #DA282A, L ≈ 0.16) -> keep brand color on dark masthead
        let vibrantRed = EditorialWordmarkVisualMetrics(
            meanLuminance: 0.16,
            isChromaticInk: true,
            hasMultiToneContrast: false
        )
        #expect(vibrantRed.needsWhiteTintOnDark == false)
        #expect(vibrantRed.needsDarkTintOnLight == false)

        // 2. Multi-tone badge + internal white symbol (e.g. colored disc with white glyph, L ≈ 0.20)
        //    must NEVER be flattened by .renderingMode(.template) on either dark or light surfaces
        let multiToneBadge = EditorialWordmarkVisualMetrics(
            meanLuminance: 0.20,
            isChromaticInk: true,
            hasMultiToneContrast: true
        )
        #expect(multiToneBadge.needsWhiteTintOnDark == false)
        #expect(multiToneBadge.needsDarkTintOnLight == false)

        // Even a high-luminance monochrome multi-tone badge (e.g. white box + black lettering)
        // must never be flattened on light surfaces
        let brightMultiToneBadge = EditorialWordmarkVisualMetrics(
            meanLuminance: 0.78,
            isChromaticInk: false,
            hasMultiToneContrast: true
        )
        #expect(brightMultiToneBadge.needsWhiteTintOnDark == false)
        #expect(brightMultiToneBadge.needsDarkTintOnLight == false)

        // 3. Pure dark monochrome wordmark (e.g. black serif text, L ≈ 0.02) -> tint white on dark surfaces
        let darkMonochrome = EditorialWordmarkVisualMetrics(
            meanLuminance: 0.02,
            isChromaticInk: false,
            hasMultiToneContrast: false
        )
        #expect(darkMonochrome.needsWhiteTintOnDark == true)
        #expect(darkMonochrome.needsDarkTintOnLight == false)

        // 4. Deep dark monochrome-like crimson (L = 0.08 < 0.12, single-tone) still tints white on dark
        let deepCrimson = EditorialWordmarkVisualMetrics(
            meanLuminance: 0.08,
            isChromaticInk: true,
            hasMultiToneContrast: false
        )
        #expect(deepCrimson.needsWhiteTintOnDark == true)

        // 5. Pixel-level measurement: red badge (#DA282A) + white inner symbol (#FFFFFF) on transparent canvas
        var badgePixels: [UInt8] = []
        // 80 opaque red pixels (#DA282A = 218, 40, 42) + 20 opaque white pixels (#FFFFFF) + 20 transparent pixels
        for _ in 0..<80 { badgePixels.append(contentsOf: [218, 40, 42, 255]) }
        for _ in 0..<20 { badgePixels.append(contentsOf: [255, 255, 255, 255]) }
        for _ in 0..<20 { badgePixels.append(contentsOf: [0, 0, 0, 0]) }
        let measuredBadge = EditorialWordmarkVisualMetrics.fromPremultipliedSRGBPixels(badgePixels)
        #expect(measuredBadge.hasMultiToneContrast == true)
        #expect(measuredBadge.isChromaticInk == true)
        #expect(measuredBadge.needsWhiteTintOnDark == false)
        #expect(measuredBadge.needsDarkTintOnLight == false)

        // 6. Pixel-level measurement: pure vibrant red wordmark (#DA282A) without white cutouts
        var vibrantRedPixels: [UInt8] = []
        for _ in 0..<100 { vibrantRedPixels.append(contentsOf: [218, 40, 42, 255]) }
        let measuredVibrantRed = EditorialWordmarkVisualMetrics.fromPremultipliedSRGBPixels(vibrantRedPixels)
        #expect(measuredVibrantRed.hasMultiToneContrast == false)
        #expect(measuredVibrantRed.isChromaticInk == true)
        #expect(measuredVibrantRed.meanLuminance >= 0.12)
        #expect(measuredVibrantRed.needsWhiteTintOnDark == false)

        // 7. Pixel-level measurement: pure black monochrome wordmark (#111111)
        var blackPixels: [UInt8] = []
        for _ in 0..<100 { blackPixels.append(contentsOf: [17, 17, 17, 255]) }
        let measuredBlack = EditorialWordmarkVisualMetrics.fromPremultipliedSRGBPixels(blackPixels)
        #expect(measuredBlack.hasMultiToneContrast == false)
        #expect(measuredBlack.isChromaticInk == false)
        #expect(measuredBlack.needsWhiteTintOnDark == true)
        #expect(measuredBlack.needsDarkTintOnLight == false)

        // 8. Pixel-level measurement: pure white monochrome wordmark (#FFFFFF)
        var whitePixels: [UInt8] = []
        for _ in 0..<100 { whitePixels.append(contentsOf: [255, 255, 255, 255]) }
        let measuredWhite = EditorialWordmarkVisualMetrics.fromPremultipliedSRGBPixels(whitePixels)
        #expect(measuredWhite.hasMultiToneContrast == false)
        #expect(measuredWhite.isChromaticInk == false)
        #expect(measuredWhite.needsWhiteTintOnDark == false)
        #expect(measuredWhite.needsDarkTintOnLight == true)

        // 9. Boundary pixel buffers: empty, short (< 6 opaque pixels), non-multiple-of-4, and premultiplied semi-transparent
        let emptyMetrics = EditorialWordmarkVisualMetrics.fromPremultipliedSRGBPixels([])
        #expect(emptyMetrics == EditorialWordmarkVisualMetrics(meanLuminance: 0.2, isChromaticInk: false, hasMultiToneContrast: false))

        var shortOpaquePixels: [UInt8] = []
        for _ in 0..<5 { shortOpaquePixels.append(contentsOf: [255, 255, 255, 255]) }
        let shortMetrics = EditorialWordmarkVisualMetrics.fromPremultipliedSRGBPixels(shortOpaquePixels)
        #expect(shortMetrics == EditorialWordmarkVisualMetrics(meanLuminance: 0.2, isChromaticInk: false, hasMultiToneContrast: false))

        var nonMultipleOf4Pixels: [UInt8] = []
        for _ in 0..<10 { nonMultipleOf4Pixels.append(contentsOf: [17, 17, 17, 255]) }
        nonMultipleOf4Pixels.append(contentsOf: [255, 255, 255]) // 3 trailing bytes safely ignored
        let nonMultipleMetrics = EditorialWordmarkVisualMetrics.fromPremultipliedSRGBPixels(nonMultipleOf4Pixels)
        #expect(nonMultipleMetrics.needsWhiteTintOnDark == true)
        #expect(nonMultipleMetrics.hasMultiToneContrast == false)

        // Semi-transparent premultiplied red (#DA282A @ alpha 200 -> 171, 31, 33, 200) plus low-alpha fringe (alpha 120 ignored)
        var premultipliedRedPixels: [UInt8] = []
        for _ in 0..<20 { premultipliedRedPixels.append(contentsOf: [171, 31, 33, 200]) }
        for _ in 0..<40 { premultipliedRedPixels.append(contentsOf: [120, 120, 120, 120]) }
        let measuredPremultiplied = EditorialWordmarkVisualMetrics.fromPremultipliedSRGBPixels(premultipliedRedPixels)
        #expect(measuredPremultiplied.isChromaticInk == true)
        #expect(measuredPremultiplied.meanLuminance >= 0.12)
        #expect(measuredPremultiplied.hasMultiToneContrast == false)
        #expect(measuredPremultiplied.needsWhiteTintOnDark == false)
    }
}
