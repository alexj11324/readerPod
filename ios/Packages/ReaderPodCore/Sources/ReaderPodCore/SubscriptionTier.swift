import Foundation

/// Canonical ReaderPod paid subscription tiers.
/// - `free`: Queue, offline reader & highlights, up to 50 RSS feeds & Following,
///           15 bilingual translations/mo, 30 Folio AI prompts/mo, and 5 MCP requests/day (OAuth).
/// - `plus`: Everything in Free, plus up to 500 RSS feeds, newsletter forwarding & Gmail sync,
///           Discover editorial picks, unlimited MCP access (OAuth), 150 bilingual translations/mo,
///           200 Folio AI prompts/mo, and unlimited Standard AI voices.
/// - `pro`:  Everything in Plus, plus up to 2,000 RSS feeds, 500 bilingual translations/mo,
///           600 Folio AI prompts/mo, and 5h/mo of Frontier AI voices (auto fallback to unlimited Standard voices).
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
        case .free:
            return String(localized: "Free", bundle: .module, comment: "Subscription tier name for the free plan")
        case .plus:
            return "Plus"
        case .pro:
            return "Pro"
        }
    }

    public var badgeLabel: String {
        switch self {
        case .free:
            return String(localized: "FREE", bundle: .module, comment: "Short uppercase badge label for the free plan")
        case .plus:
            return "PLUS"
        case .pro:
            return "PRO"
        }
    }

    public var isPaid: Bool {
        self != .free
    }
}

/// What the current, authenticated ReaderPod account has actually verified.
public struct AccountSubscriptionStatus<Account: Equatable & Sendable>: Sendable {
    public struct Verification: Equatable, Sendable {
        public let tier: SubscriptionTier
        public let checkedAt: Date
        public let expiresAt: Date?
        public let willRenew: Bool
        public let isIntroductoryTrial: Bool

        public init(
            tier: SubscriptionTier,
            checkedAt: Date,
            expiresAt: Date? = nil,
            willRenew: Bool = false,
            isIntroductoryTrial: Bool = false
        ) {
            self.tier = tier
            self.checkedAt = checkedAt
            self.expiresAt = expiresAt
            self.willRenew = willRenew
            self.isIntroductoryTrial = isIntroductoryTrial
        }

        fileprivate func isCurrent(at now: Date) -> Bool {
            expiresAt.map { $0 > now } ?? true
        }
    }

    public enum Check: Equatable, Sendable {
        case verified(Verification)
        case unavailable
        case unresolvedReceipt(checkedAt: Date)

        public var verification: Verification? {
            if case .verified(let value) = self { return value }
            return nil
        }
    }

    public private(set) var account: Account?
    public private(set) var isUnavailable = false
    private var lastVerification: Verification?
    private var lastCheckedAt: Date?

    public init() {}

    public mutating func switchAccount(to account: Account?) {
        guard self.account != account else { return }
        self.account = account
        isUnavailable = false
        lastVerification = nil
        lastCheckedAt = nil
    }

    public mutating func apply(_ result: Check, for account: Account) {
        guard account == self.account else { return }
        switch result {
        case .verified(let verification):
            if let lastCheckedAt, verification.checkedAt < lastCheckedAt { return }
            lastCheckedAt = verification.checkedAt
            lastVerification = verification
            isUnavailable = false
        case .unavailable:
            isUnavailable = true
        case .unresolvedReceipt(let checkedAt):
            if let lastCheckedAt, checkedAt < lastCheckedAt { return }
            lastCheckedAt = checkedAt
            lastVerification = nil
            isUnavailable = true
        }
    }

    public func verification(at now: Date = Date()) -> Verification? {
        guard let lastVerification, lastVerification.isCurrent(at: now),
              !isUnavailable || lastVerification.tier.isPaid else { return nil }
        return lastVerification
    }

    /// Seeing a previously verified plan is safe during a transient failure; starting new billing isn't.
    public func canCheckOut(at now: Date = Date()) -> Bool {
        !isUnavailable && verification(at: now) != nil
    }

    /// Only a fresh successful absence with no unresolved StoreKit evidence confirms Free.
    public static func confirmed(
        _ result: Verification, unresolvedStoreKitSubscription: Bool
    ) -> Check {
        if !result.tier.isPaid && unresolvedStoreKitSubscription {
            return .unresolvedReceipt(checkedAt: result.checkedAt)
        }
        return .verified(result)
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

    #if DEBUG
    public static let devTestStoreOfferingID = "readerpod_dev_test_store"
    public static let devProEntitlementID = "dev_pro"
    public static let devPlusEntitlementID = "dev_plus"
    #endif

    /// Resolve access from RevenueCat's exact active entitlement IDs, independently of the product sold.
    public static func resolveTier(activeEntitlementIDs: Set<String>) -> SubscriptionTier {
        if activeEntitlementIDs.contains(proEntitlementID) { return .pro }
        if activeEntitlementIDs.contains(plusEntitlementID) { return .plus }
        return .free
    }

    public static func tier(forProductID productID: String) -> SubscriptionTier {
        switch productID {
        case proAnnualProductID, proMonthlyProductID:
            return .pro
        case plusAnnualProductID, plusMonthlyProductID:
            return .plus
        default:
            #if DEBUG
            if productID == "app.readerpod.ios.dev.pro.annual"
                || productID == "app.readerpod.ios.dev.pro.monthly" {
                return .pro
            }
            if productID == "app.readerpod.ios.dev.plus.annual"
                || productID == "app.readerpod.ios.dev.plus.monthly" {
                return .plus
            }
            #endif
            return .free
        }
    }
}

/// Canonical App Store legal & subscription-management URLs shared across paywall, promo, and profile surfaces.
public enum ReaderPodLegalURLs {
    public static let privacy = URL(string: "https://getreaderpod.app/privacy")
    public static let terms = URL(string: "https://getreaderpod.app/terms")
    public static let manageSubscriptions = URL(string: "https://apps.apple.com/account/subscriptions")
}
