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

/// What the current, authenticated ReaderPod account has actually verified.
public struct AccountSubscriptionStatus<Account: Equatable & Sendable>: Sendable {
    public struct Verification: Equatable, Sendable {
        public let tier: SubscriptionTier
        public let checkedAt: Date
        public let expiresAt: Date?
        public let willRenew: Bool
        public let isIntroductoryTrial: Bool
        public let complimentaryProGranted: Bool
        public let complimentaryProExpiresAt: Date?

        public func hasComplimentaryPro(at now: Date = Date()) -> Bool {
            complimentaryProGranted && (complimentaryProExpiresAt.map { now < $0 } ?? true)
        }

        public init(
            tier: SubscriptionTier,
            checkedAt: Date,
            expiresAt: Date? = nil,
            willRenew: Bool = false,
            isIntroductoryTrial: Bool = false,
            complimentaryProGranted: Bool = false,
            complimentaryProExpiresAt: Date? = nil
        ) {
            self.tier = tier
            self.checkedAt = checkedAt
            self.expiresAt = expiresAt
            self.willRenew = willRenew
            self.isIntroductoryTrial = isIntroductoryTrial
            self.complimentaryProGranted = complimentaryProGranted
            self.complimentaryProExpiresAt = complimentaryProExpiresAt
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
              !isUnavailable || lastVerification.tier.isPaid || lastVerification.hasComplimentaryPro(at: now) else { return nil }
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
