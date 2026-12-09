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
        #expect(legacy.publisherLogoURL == nil)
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
          "publisher_logo_url": "https://api.readerpod.app/v1/publishers/asset/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.png",
          "publisher_logo_svg_url": "https://api.readerpod.app/v1/publishers/asset/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.svg",
          "publisher_icon_url": "https://api.readerpod.app/v1/publishers/asset/dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd.png"
        }
        """

        let hydrated = try ReaderPodAPIClient.makeDecoder().decode(DiscoverCard.self, from: Data(hydratedJSON.utf8))
        #expect(hydrated.publisherSiteName == "The Verge")
        #expect(hydrated.publisherBrandColor == "#3cffd0")
        #expect(hydrated.publisherLogoURL?.hasSuffix(".png") == true)
        #expect(hydrated.publisherLogoSVGURL?.hasSuffix(".svg") == true)
        #expect(hydrated.publisherIconURL?.hasSuffix(".png") == true)

        let roundTripped = try ReaderPodAPIClient.makeDecoder().decode(
            DiscoverCard.self,
            from: ReaderPodAPIClient.makeEncoder().encode(hydrated)
        )
        #expect(roundTripped == hydrated)
    }
}
