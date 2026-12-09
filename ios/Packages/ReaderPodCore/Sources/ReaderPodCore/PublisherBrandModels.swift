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
}
