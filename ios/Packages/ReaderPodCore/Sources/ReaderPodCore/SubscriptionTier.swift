import Foundation

/// Canonical ReaderPod paid subscription tiers.
/// - `free`: Queue, unlimited saves, offline reader mode, and tags.
/// - `plus`: Everything in Free, plus Discover, Inbox, newsletters, feeds, side-by-side translation,
///           Folio AI reader, Podcast & YouTube transcription, highlights & annotations,
///           and unlimited standard text-to-speech (Edge Neural).
/// - `pro`:  Everything in Plus, plus access to frontier TTS models (Fish Audio, MiMo, etc.).
public enum SubscriptionTier: String, Codable, Equatable, Hashable, CaseIterable, Sendable, Comparable {
    case free
    case plus
    case pro

    private var rank: Int {
        switch self {
        case .free: return 0
        case .plus: return 1
        case .pro: return 2
        }
    }

    public static func < (lhs: SubscriptionTier, rhs: SubscriptionTier) -> Bool {
        lhs.rank < rhs.rank
    }

    public var displayName: String {
        switch self {
        case .free: return "Free"
        case .plus: return "Plus"
        case .pro: return "Pro"
        }
    }

    public var badgeLabel: String {
        switch self {
        case .free: return "FREE"
        case .plus: return "PLUS"
        case .pro: return "PRO"
        }
    }

    public var isPaid: Bool {
        self != .free
    }
}

/// Single Source of Truth for App Store Connect Product IDs, RevenueCat Entitlements,
/// and RevenueCat Package identifiers across ReaderPod Plus and ReaderPod Pro.
public enum ReaderPodSubscriptionCatalog {
    public static let plusMonthlyProductID = "app.readerpod.plus.monthly"
    public static let plusAnnualProductID = "app.readerpod.plus.annual"
    public static let proMonthlyProductID = "app.readerpod.pro.monthly"
    public static let proAnnualProductID = "app.readerpod.pro.annual"

    public static let allKnownProductIDs: Set<String> = [
        plusMonthlyProductID,
        plusAnnualProductID,
        proMonthlyProductID,
        proAnnualProductID
    ]

    public static let plusEntitlementID = "plus"
    public static let proEntitlementID = "pro"

    public static let plusAnnualPackageID = "plus_annual"
    public static let plusMonthlyPackageID = "plus_monthly"
    public static let proAnnualPackageID = "$rc_annual"
    public static let proMonthlyPackageID = "$rc_monthly"

    /// Resolves the highest active subscription tier from RevenueCat active entitlement keys
    /// and/or verified StoreKit product identifiers.
    public static func resolveTier(
        activeEntitlementIDs: Set<String>,
        activeProductIDs: Set<String> = []
    ) -> SubscriptionTier {
        let lowerEntitlements = Set(activeEntitlementIDs.map { $0.lowercased() })
        if lowerEntitlements.contains(proEntitlementID) {
            return .pro
        }
        for pid in activeProductIDs where tier(forProductID: pid) == .pro {
            return .pro
        }
        if lowerEntitlements.contains(plusEntitlementID) {
            return .plus
        }
        for pid in activeProductIDs where tier(forProductID: pid) == .plus {
            return .plus
        }
        return .free
    }

    public static func tier(forProductID productID: String) -> SubscriptionTier {
        switch productID {
        case proAnnualProductID, proMonthlyProductID:
            return .pro
        case plusAnnualProductID, plusMonthlyProductID:
            return .plus
        default:
            return .free
        }
    }
}
