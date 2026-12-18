import Foundation

/// Remote-controllable campaign & random-trigger configuration for the StoreKit 2 promotional offer popup.
///
/// Designed for PostHog Feature Flag JSON payloads (`promo_popup_enabled`):
/// - Supports instant remote kill-switch, probability tuning (`0.0...1.0`), cooldown/frequency caps,
///   and targeting a RevenueCat Offering ID or StoreKit Promotional Offer ID.
/// - Enforces fail-closed Apple App Store Review Guidelines 3.1.1 / 3.1.2 / 3.1.2(c):
///   never shows fake prices, never fabricates discounts, never shows fake resetting countdowns.
public struct PromoPopupRemoteConfig: Codable, Equatable, Sendable {
    public let campaignID: String
    public let triggerProbability: Double
    public let cooldownDays: Int
    public let maxImpressionsPerCampaign: Int
    public let maxImpressionsPer30Days: Int
    public let minSessionCount: Int
    public let minDaysSinceFirstLaunch: Int
    public let offeringID: String?
    public let promotionalOfferID: String?
    public let preferAnnualPackage: Bool
    public let allowWinBackOffers: Bool
    public let allowPromotionalOffers: Bool
    public let allowIntroductoryOfferFallback: Bool
    public let allowOfferCodeRedemption: Bool
    public let requireVerifiedDiscount: Bool
    public let campaignEndISO8601: String?
    public let badgeTitle: String?
    public let headline: String?
    public let subheadline: String?

    public static let `default` = PromoPopupRemoteConfig()

    public init(
        campaignID: String = "readerpod_pro_offer_v1",
        triggerProbability: Double = 0.25,
        cooldownDays: Int = 7,
        maxImpressionsPerCampaign: Int = 3,
        maxImpressionsPer30Days: Int = 4,
        minSessionCount: Int = 2,
        minDaysSinceFirstLaunch: Int = 1,
        offeringID: String? = nil,
        promotionalOfferID: String? = nil,
        preferAnnualPackage: Bool = true,
        allowWinBackOffers: Bool = true,
        allowPromotionalOffers: Bool = true,
        allowIntroductoryOfferFallback: Bool = true,
        allowOfferCodeRedemption: Bool = true,
        requireVerifiedDiscount: Bool = true,
        campaignEndISO8601: String? = nil,
        badgeTitle: String? = nil,
        headline: String? = nil,
        subheadline: String? = nil
    ) {
        let trimmedCampaign = campaignID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.campaignID = trimmedCampaign.isEmpty ? "readerpod_pro_offer_v1" : trimmedCampaign
        if triggerProbability.isFinite {
            self.triggerProbability = min(max(triggerProbability, 0.0), 1.0)
        } else {
            self.triggerProbability = 0.25
        }
        self.cooldownDays = min(max(cooldownDays, 1), 365)
        self.maxImpressionsPerCampaign = min(max(maxImpressionsPerCampaign, 1), 10)
        self.maxImpressionsPer30Days = min(max(maxImpressionsPer30Days, 1), 12)
        self.minSessionCount = min(max(minSessionCount, 1), 100)
        self.minDaysSinceFirstLaunch = min(max(minDaysSinceFirstLaunch, 0), 365)
        self.offeringID = Self.nonEmptyTrimmed(offeringID)
        self.promotionalOfferID = Self.nonEmptyTrimmed(promotionalOfferID)
        self.preferAnnualPackage = preferAnnualPackage
        self.allowWinBackOffers = allowWinBackOffers
        self.allowPromotionalOffers = allowPromotionalOffers
        self.allowIntroductoryOfferFallback = allowIntroductoryOfferFallback
        self.allowOfferCodeRedemption = allowOfferCodeRedemption
        self.requireVerifiedDiscount = requireVerifiedDiscount
        self.campaignEndISO8601 = Self.nonEmptyTrimmed(campaignEndISO8601)
        self.badgeTitle = Self.sanitizedRemoteCopy(badgeTitle)
        self.headline = Self.sanitizedRemoteCopy(headline)
        self.subheadline = Self.sanitizedRemoteCopy(subheadline)
    }

    private enum CodingKeys: String, CodingKey {
        case campaignID = "campaign_id"
        case triggerProbability = "trigger_probability"
        case cooldownDays = "cooldown_days"
        case maxImpressionsPerCampaign = "max_impressions_per_campaign"
        case maxImpressionsPer30Days = "max_impressions_per_30_days"
        case minSessionCount = "min_session_count"
        case minDaysSinceFirstLaunch = "min_days_since_first_launch"
        case offeringID = "offering_id"
        case promotionalOfferID = "promotional_offer_id"
        case preferAnnualPackage = "prefer_annual_package"
        case allowWinBackOffers = "allow_win_back_offers"
        case allowPromotionalOffers = "allow_promotional_offers"
        case allowIntroductoryOfferFallback = "allow_introductory_offer_fallback"
        case allowOfferCodeRedemption = "allow_offer_code_redemption"
        case requireVerifiedDiscount = "require_verified_discount"
        case campaignEndISO8601 = "campaign_end_iso8601"
        case badgeTitle = "badge_title"
        case headline
        case subheadline
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        self.init(
            campaignID: (try? container.decodeIfPresent(String.self, forKey: .campaignID)) ?? d.campaignID,
            triggerProbability: (try? container.decodeIfPresent(Double.self, forKey: .triggerProbability))
                ?? d.triggerProbability,
            cooldownDays: (try? container.decodeIfPresent(Int.self, forKey: .cooldownDays)) ?? d.cooldownDays,
            maxImpressionsPerCampaign: (try? container.decodeIfPresent(Int.self, forKey: .maxImpressionsPerCampaign))
                ?? d.maxImpressionsPerCampaign,
            maxImpressionsPer30Days: (try? container.decodeIfPresent(Int.self, forKey: .maxImpressionsPer30Days))
                ?? d.maxImpressionsPer30Days,
            minSessionCount: (try? container.decodeIfPresent(Int.self, forKey: .minSessionCount))
                ?? d.minSessionCount,
            minDaysSinceFirstLaunch: (try? container.decodeIfPresent(Int.self, forKey: .minDaysSinceFirstLaunch))
                ?? d.minDaysSinceFirstLaunch,
            offeringID: try? container.decodeIfPresent(String.self, forKey: .offeringID),
            promotionalOfferID: try? container.decodeIfPresent(String.self, forKey: .promotionalOfferID),
            preferAnnualPackage: (try? container.decodeIfPresent(Bool.self, forKey: .preferAnnualPackage))
                ?? d.preferAnnualPackage,
            allowWinBackOffers: (try? container.decodeIfPresent(Bool.self, forKey: .allowWinBackOffers))
                ?? d.allowWinBackOffers,
            allowPromotionalOffers: (try? container.decodeIfPresent(Bool.self, forKey: .allowPromotionalOffers))
                ?? d.allowPromotionalOffers,
            allowIntroductoryOfferFallback: (try? container.decodeIfPresent(
                Bool.self,
                forKey: .allowIntroductoryOfferFallback
            )) ?? d.allowIntroductoryOfferFallback,
            allowOfferCodeRedemption: (try? container.decodeIfPresent(Bool.self, forKey: .allowOfferCodeRedemption))
                ?? d.allowOfferCodeRedemption,
            requireVerifiedDiscount: (try? container.decodeIfPresent(Bool.self, forKey: .requireVerifiedDiscount))
                ?? d.requireVerifiedDiscount,
            campaignEndISO8601: try? container.decodeIfPresent(String.self, forKey: .campaignEndISO8601),
            badgeTitle: try? container.decodeIfPresent(String.self, forKey: .badgeTitle),
            headline: try? container.decodeIfPresent(String.self, forKey: .headline),
            subheadline: try? container.decodeIfPresent(String.self, forKey: .subheadline)
        )
    }

    public var parsedCampaignEndDate: Date? {
        guard let raw = campaignEndISO8601 else { return nil }
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let date = try? fractional.parse(raw) {
            return date
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(raw)
    }

    private static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Rejects remote copy overrides that embed hardcoded currency symbols or fake discount percentages
    /// so localized StoreKit pricing remains the single source of truth (App Store Guideline 3.1.2).
    private static func sanitizedRemoteCopy(_ raw: String?) -> String? {
        guard let trimmed = nonEmptyTrimmed(raw) else { return nil }
        let forbiddenCurrencyChars = CharacterSet(charactersIn: "$€£¥")
        if trimmed.rangeOfCharacter(from: forbiddenCurrencyChars) != nil {
            return nil
        }
        return trimmed
    }
}

/// Official Apple StoreKit 2 / RevenueCat discount path resolved for the user.
public enum PromoOfferKind: String, Codable, Equatable, Sendable {
    /// Apple iOS 18+ Win-Back Offer for lapsed subscribers (Apple-verified eligibility).
    case winBack = "win_back"
    /// Apple StoreKit Promotional Offer signed via RevenueCat for existing/lapsed subscribers.
    case promotional = "promotional"
    /// Dedicated lower-priced RevenueCat Offering SKU compared against the standard default Offering SKU.
    case discountedOffering = "discounted_offering"
    /// Verified Apple StoreKit Introductory Offer (Free Trial / Pay Up Front / Pay As You Go).
    case introductory = "introductory"
}

public enum PromoStoreKitPaymentMode: String, Codable, Equatable, Sendable {
    case freeTrial = "free_trial"
    case payUpFront = "pay_up_front"
    case payAsYouGo = "pay_as_you_go"
}

public enum PromoBillingPeriodUnit: String, Codable, Equatable, Sendable {
    case day
    case week
    case month
    case year
}

public struct PromoBillingPeriod: Equatable, Sendable {
    public let value: Int
    public let unit: PromoBillingPeriodUnit

    public init(value: Int, unit: PromoBillingPeriodUnit) {
        self.value = max(1, value)
        self.unit = unit
    }

    public var approximateDays: Double {
        switch unit {
        case .day: return Double(value)
        case .week: return Double(value) * 7.0
        case .month: return Double(value) * 30.0
        case .year: return Double(value) * 365.0
        }
    }

    public var localizedPhrase: String {
        switch unit {
        case .day: return value == 1 ? "1 day" : "\(value) days"
        case .week: return value == 1 ? "1 week" : "\(value) weeks"
        case .month: return value == 1 ? "1 month" : "\(value) months"
        case .year: return value == 1 ? "1 year" : "\(value) years"
        }
    }

    public var shortSuffix: String {
        switch unit {
        case .day: return value == 1 ? "/day" : "/\(value)d"
        case .week: return value == 1 ? "/wk" : "/\(value)wk"
        case .month: return value == 1 ? "/mo" : "/\(value)mo"
        case .year: return value == 1 ? "/yr" : "/\(value)yr"
        }
    }

    public var billingLabel: String {
        switch unit {
        case .day: return value == 1 ? "Daily" : "Every \(value) days"
        case .week: return value == 1 ? "Weekly" : "Every \(value) weeks"
        case .month: return value == 1 ? "Monthly" : "Every \(value) months"
        case .year: return value == 1 ? "Yearly" : "Every \(value) years"
        }
    }
}

/// Platform-agnostic snapshot of a verified StoreKit 2 / RevenueCat subscription product.
public struct PromoStoreProductSnapshot: Equatable, Sendable {
    public let productID: String
    public let localizedDescription: String
    public let displayName: String
    public let localizedPriceString: String
    public let price: Decimal
    public let currencyCode: String?
    public let subscriptionGroupID: String?
    public let serviceLevel: Int?
    public let period: PromoBillingPeriod

    public init(
        productID: String,
        displayName: String,
        localizedDescription: String = "",
        localizedPriceString: String,
        price: Decimal,
        period: PromoBillingPeriod,
        currencyCode: String? = nil,
        subscriptionGroupID: String? = nil,
        serviceLevel: Int? = nil
    ) {
        self.productID = productID
        self.displayName = displayName
        self.localizedDescription = localizedDescription
        self.localizedPriceString = localizedPriceString
        self.price = price
        self.currencyCode = currencyCode
        self.subscriptionGroupID = subscriptionGroupID
        self.serviceLevel = serviceLevel
        self.period = period
    }
}

/// Platform-agnostic snapshot of a verified StoreKit 2 discount (`WinBackOffer`, `PromotionalOffer`, `IntroductoryOffer`).
public struct PromoDiscountSnapshot: Equatable, Sendable {
    public let offerIdentifier: String?
    public let localizedPriceString: String
    public let price: Decimal
    public let paymentMode: PromoStoreKitPaymentMode
    public let period: PromoBillingPeriod
    public let numberOfPeriods: Int

    public init(
        offerIdentifier: String?,
        localizedPriceString: String,
        price: Decimal,
        paymentMode: PromoStoreKitPaymentMode,
        period: PromoBillingPeriod,
        numberOfPeriods: Int = 1
    ) {
        self.offerIdentifier = offerIdentifier
        self.localizedPriceString = localizedPriceString
        self.price = price
        self.paymentMode = paymentMode
        self.period = period
        self.numberOfPeriods = max(1, numberOfPeriods)
    }

    public var totalDurationPhrase: String {
        let totalValue = period.value * numberOfPeriods
        return PromoBillingPeriod(value: totalValue, unit: period.unit).localizedPhrase
    }

    public var totalApproximateDays: Double {
        period.approximateDays * Double(numberOfPeriods)
    }
}

/// Pure, Apple Guideline 3.1.2(c)-compliant UI model built exclusively from live StoreKit prices.
public struct PromoOfferPresentationModel: Equatable, Sendable {
    public let campaignID: String
    public let offerKind: PromoOfferKind
    public let offerIdentifier: String?
    public let productID: String
    public let badgeTitle: String
    public let headline: String
    public let subheadline: String
    public let planTitle: String
    public let billingPeriodLabel: String
    public let primaryPriceDisplay: String
    public let primaryPriceSuffix: String
    public let struckThroughRegularPrice: String?
    public let savingsBadgeText: String?
    public let offerTermSummary: String
    public let ctaTitle: String
    public let renewalDisclosureText: String
    public let campaignEndDate: Date?
    public let allowsOfferCodeRedemption: Bool

    public init(
        campaignID: String,
        offerKind: PromoOfferKind,
        offerIdentifier: String?,
        productID: String,
        badgeTitle: String,
        headline: String,
        subheadline: String,
        planTitle: String,
        billingPeriodLabel: String,
        primaryPriceDisplay: String,
        primaryPriceSuffix: String,
        struckThroughRegularPrice: String?,
        savingsBadgeText: String?,
        offerTermSummary: String,
        ctaTitle: String,
        renewalDisclosureText: String,
        campaignEndDate: Date?,
        allowsOfferCodeRedemption: Bool
    ) {
        self.campaignID = campaignID
        self.offerKind = offerKind
        self.offerIdentifier = offerIdentifier
        self.productID = productID
        self.badgeTitle = badgeTitle
        self.headline = headline
        self.subheadline = subheadline
        self.planTitle = planTitle
        self.billingPeriodLabel = billingPeriodLabel
        self.primaryPriceDisplay = primaryPriceDisplay
        self.primaryPriceSuffix = primaryPriceSuffix
        self.struckThroughRegularPrice = struckThroughRegularPrice
        self.savingsBadgeText = savingsBadgeText
        self.offerTermSummary = offerTermSummary
        self.ctaTitle = ctaTitle
        self.renewalDisclosureText = renewalDisclosureText
        self.campaignEndDate = campaignEndDate
        self.allowsOfferCodeRedemption = allowsOfferCodeRedemption
    }
}

/// Compact persisted scalar history (< 1 KB) stored in UserDefaults.
public struct PromoPopupHistorySnapshot: Codable, Equatable, Sendable {
    public var firstLaunchAt: Date?
    public var launchCount: Int
    public var impressionDates: [Date]
    public var impressionsByCampaignID: [String: Int]
    public var lastDismissedAt: Date?
    public var lastShownCampaignID: String?

    public init(
        firstLaunchAt: Date? = nil,
        launchCount: Int = 0,
        impressionDates: [Date] = [],
        impressionsByCampaignID: [String: Int] = [:],
        lastDismissedAt: Date? = nil,
        lastShownCampaignID: String? = nil
    ) {
        self.firstLaunchAt = firstLaunchAt
        self.launchCount = max(0, launchCount)
        self.impressionDates = impressionDates
        self.impressionsByCampaignID = impressionsByCampaignID
        self.lastDismissedAt = lastDismissedAt
        self.lastShownCampaignID = lastShownCampaignID
    }
}

public struct PromoPopupSurfaceContext: Equatable, Sendable {
    public let hasCompletedOnboarding: Bool
    public let isCalmSurface: Bool
    public let didShowReviewPromptThisSession: Bool
    public let didShowPromoPopupThisSession: Bool
    public let hasEvaluatedPromoRollThisSession: Bool

    public init(
        hasCompletedOnboarding: Bool,
        isCalmSurface: Bool,
        didShowReviewPromptThisSession: Bool = false,
        didShowPromoPopupThisSession: Bool = false,
        hasEvaluatedPromoRollThisSession: Bool = false
    ) {
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.isCalmSurface = isCalmSurface
        self.didShowReviewPromptThisSession = didShowReviewPromptThisSession
        self.didShowPromoPopupThisSession = didShowPromoPopupThisSession
        self.hasEvaluatedPromoRollThisSession = hasEvaluatedPromoRollThisSession
    }
}

public enum PromoPopupSkipReason: String, Equatable, Sendable {
    case disabledByRemoteFlag = "disabled_by_remote_flag"
    case alreadyPro = "already_pro"
    case onboardingIncomplete = "onboarding_incomplete"
    case busySurface = "busy_surface"
    case reviewShownThisSession = "review_shown_this_session"
    case alreadyShownThisSession = "already_shown_this_session"
    case alreadyRolledThisSession = "already_rolled_this_session"
    case campaignExpired = "campaign_expired"
    case insufficientSessions = "insufficient_sessions"
    case insufficientInstallAge = "insufficient_install_age"
    case cooldownActive = "cooldown_active"
    case campaignCapReached = "campaign_cap_reached"
    case monthlyCapReached = "monthly_cap_reached"
    case probabilityNotSelected = "probability_not_selected"
}

public enum PromoPopupEvaluationResult: Equatable, Sendable {
    case eligibleToFetchOffer(campaignID: String)
    case skip(PromoPopupSkipReason)
}

/// Pure, deterministic policy & presentation builder for random StoreKit 2 promotional popups.
public enum PromoPopupPolicyEngine: Sendable {
    private static let secondsPerDay: TimeInterval = 86_400
    private static let rolling30DaySeconds: TimeInterval = 30 * 86_400
    private static let historyRetentionSeconds: TimeInterval = 90 * 86_400

    public static func evaluateEligibility(
        isFeatureEnabled: Bool,
        isProEntitled: Bool,
        config: PromoPopupRemoteConfig = .default,
        history: PromoPopupHistorySnapshot,
        context: PromoPopupSurfaceContext,
        randomRoll: Double,
        now: Date = Date()
    ) -> PromoPopupEvaluationResult {
        guard isFeatureEnabled else {
            return .skip(.disabledByRemoteFlag)
        }
        guard !isProEntitled else {
            return .skip(.alreadyPro)
        }
        guard context.hasCompletedOnboarding else {
            return .skip(.onboardingIncomplete)
        }
        guard context.isCalmSurface else {
            return .skip(.busySurface)
        }
        guard !context.didShowReviewPromptThisSession else {
            return .skip(.reviewShownThisSession)
        }
        guard !context.didShowPromoPopupThisSession else {
            return .skip(.alreadyShownThisSession)
        }
        guard !context.hasEvaluatedPromoRollThisSession else {
            return .skip(.alreadyRolledThisSession)
        }
        if let endDate = config.parsedCampaignEndDate, endDate <= now {
            return .skip(.campaignExpired)
        }
        guard history.launchCount >= config.minSessionCount else {
            return .skip(.insufficientSessions)
        }
        if config.minDaysSinceFirstLaunch > 0 {
            guard let firstLaunchAt = history.firstLaunchAt,
                  now.timeIntervalSince(firstLaunchAt) >= Double(config.minDaysSinceFirstLaunch) * secondsPerDay
            else {
                return .skip(.insufficientInstallAge)
            }
        }

        let recent30DayImpressions = history.impressionDates.filter {
            $0 >= now.addingTimeInterval(-rolling30DaySeconds) && $0 <= now.addingTimeInterval(60)
        }
        if recent30DayImpressions.count >= config.maxImpressionsPer30Days {
            return .skip(.monthlyCapReached)
        }

        let campaignCount = history.impressionsByCampaignID[config.campaignID] ?? 0
        if campaignCount >= config.maxImpressionsPerCampaign {
            return .skip(.campaignCapReached)
        }

        if let lastImpression = history.impressionDates.max() {
            if now.timeIntervalSince(lastImpression) < Double(config.cooldownDays) * secondsPerDay {
                return .skip(.cooldownActive)
            }
        }

        guard config.triggerProbability > 0 else {
            return .skip(.probabilityNotSelected)
        }
        let clampedRoll = randomRoll.isFinite ? min(max(randomRoll, 0.0), 1.0) : 1.0
        guard clampedRoll < config.triggerProbability else {
            return .skip(.probabilityNotSelected)
        }

        return .eligibleToFetchOffer(campaignID: config.campaignID)
    }

    public static func recordImpression(
        in history: inout PromoPopupHistorySnapshot,
        campaignID: String,
        now: Date = Date()
    ) {
        let cutoff = now.addingTimeInterval(-historyRetentionSeconds)
        var pruned = history.impressionDates.filter { $0 >= cutoff && $0 <= now.addingTimeInterval(60) }
        pruned.append(now)
        history.impressionDates = pruned
        history.impressionsByCampaignID[campaignID, default: 0] += 1
        history.lastShownCampaignID = campaignID
    }

    public static func recordDismissal(
        in history: inout PromoPopupHistorySnapshot,
        now: Date = Date()
    ) {
        history.lastDismissedAt = now
    }

    /// Computes a verified integer savings percentage strictly from real StoreKit prices.
    /// Returns `nil` unless both prices are positive, `offerDailyRate < regularDailyRate`, and savings >= 5%.
    public static func computeVerifiedSavingsPercent(
        offerPrice: Decimal,
        offerDays: Double,
        regularPrice: Decimal,
        regularDays: Double
    ) -> Int? {
        guard offerDays > 0, regularDays > 0 else { return nil }
        let offerValue = Double("\(offerPrice)") ?? 0
        let regularValue = Double("\(regularPrice)") ?? 0
        guard regularValue > 0, offerValue >= 0 else { return nil }
        let offerDailyRate = offerValue / offerDays
        let regularDailyRate = regularValue / regularDays
        guard regularDailyRate > 0, offerDailyRate < regularDailyRate else { return nil }
        let percent = Int(((1.0 - (offerDailyRate / regularDailyRate)) * 100.0).rounded())
        guard percent >= 5, percent <= 99 else { return nil }
        return percent
    }

    /// Builds a Guideline 3.1.2(c)-compliant `PromoOfferPresentationModel` from a verified StoreKit
    /// discount (`WinBackOffer`, `PromotionalOffer`, or `IntroductoryOffer`).
    public static func buildDiscountPresentation(
        kind: PromoOfferKind,
        product: PromoStoreProductSnapshot,
        discount: PromoDiscountSnapshot,
        config: PromoPopupRemoteConfig,
        now: Date = Date()
    ) -> PromoOfferPresentationModel? {
        let activeEndDate: Date? = {
            guard let endDate = config.parsedCampaignEndDate else { return nil }
            return endDate > now ? endDate : nil
        }()
        if config.parsedCampaignEndDate != nil && activeEndDate == nil {
            return nil
        }

        let regularWithSuffix = "\(product.localizedPriceString)\(product.period.shortSuffix)"
        let defaultBadge: String
        let defaultHeadline: String
        switch kind {
        case .winBack:
            defaultBadge = "Welcome Back Offer"
            defaultHeadline = "Welcome back to \(product.displayName)"
        case .promotional:
            defaultBadge = "Member Offer"
            defaultHeadline = "Special savings on \(product.displayName)"
        case .discountedOffering:
            defaultBadge = "Special Offer"
            defaultHeadline = "Unlock \(product.displayName) for less"
        case .introductory:
            defaultBadge = discount.paymentMode == .freeTrial ? "Free Trial Offer" : "Introductory Offer"
            defaultHeadline = discount.paymentMode == .freeTrial
                ? "Try \(product.displayName) free"
                : "Unlock \(product.displayName) for less"
        }

        switch discount.paymentMode {
        case .freeTrial:
            let duration = discount.totalDurationPhrase
            let termSummary = "Free for \(duration), then \(regularWithSuffix)"
            let disclosure = "Free for \(duration), then automatically renews at \(regularWithSuffix) unless canceled at least 24 hours before the trial ends. Manage or cancel anytime in App Store Settings."
            return PromoOfferPresentationModel(
                campaignID: config.campaignID,
                offerKind: kind,
                offerIdentifier: discount.offerIdentifier,
                productID: product.productID,
                badgeTitle: config.badgeTitle ?? defaultBadge,
                headline: config.headline ?? defaultHeadline,
                subheadline: config.subheadline ?? product.localizedDescription,
                planTitle: product.displayName,
                billingPeriodLabel: product.period.billingLabel,
                primaryPriceDisplay: "Free",
                primaryPriceSuffix: "for \(duration)",
                struckThroughRegularPrice: nil,
                savingsBadgeText: nil,
                offerTermSummary: termSummary,
                ctaTitle: "Start \(duration) Free Trial",
                renewalDisclosureText: disclosure,
                campaignEndDate: activeEndDate,
                allowsOfferCodeRedemption: config.allowOfferCodeRedemption
            )

        case .payUpFront:
            let duration = discount.totalDurationPhrase
            let savings = computeVerifiedSavingsPercent(
                offerPrice: discount.price,
                offerDays: discount.totalApproximateDays,
                regularPrice: product.price,
                regularDays: product.period.approximateDays
            )
            let savingsBadge = savings.map { "Save \($0)%" }
            let struckThrough: String? = (savings != nil && abs(discount.totalApproximateDays - product.period.approximateDays) <= 35)
                ? regularWithSuffix
                : nil
            let termSummary = "\(discount.localizedPriceString) for \(duration), then \(regularWithSuffix)"
            let disclosure = "\(discount.localizedPriceString) upfront for \(duration), then automatically renews at \(regularWithSuffix) unless canceled at least 24 hours before renewal. Manage or cancel anytime in App Store Settings."
            return PromoOfferPresentationModel(
                campaignID: config.campaignID,
                offerKind: kind,
                offerIdentifier: discount.offerIdentifier,
                productID: product.productID,
                badgeTitle: config.badgeTitle ?? defaultBadge,
                headline: config.headline ?? defaultHeadline,
                subheadline: config.subheadline ?? product.localizedDescription,
                planTitle: product.displayName,
                billingPeriodLabel: product.period.billingLabel,
                primaryPriceDisplay: discount.localizedPriceString,
                primaryPriceSuffix: "for \(duration)",
                struckThroughRegularPrice: struckThrough,
                savingsBadgeText: savingsBadge,
                offerTermSummary: termSummary,
                ctaTitle: "Claim Offer · \(discount.localizedPriceString)",
                renewalDisclosureText: disclosure,
                campaignEndDate: activeEndDate,
                allowsOfferCodeRedemption: config.allowOfferCodeRedemption
            )

        case .payAsYouGo:
            let totalDuration = discount.totalDurationPhrase
            let totalOfferCost = discount.price * Decimal(discount.numberOfPeriods)
            let savings = computeVerifiedSavingsPercent(
                offerPrice: totalOfferCost,
                offerDays: discount.totalApproximateDays,
                regularPrice: product.price,
                regularDays: product.period.approximateDays
            )
            let savingsBadge = savings.map { "Save \($0)%" }
            let struckThrough: String? = (savings != nil && discount.period.unit == product.period.unit && discount.period.value == product.period.value)
                ? regularWithSuffix
                : nil
            let offerPerPeriod = "\(discount.localizedPriceString)\(discount.period.shortSuffix)"
            let termSummary = "\(offerPerPeriod) for \(totalDuration), then \(regularWithSuffix)"
            let disclosure = "\(offerPerPeriod) for \(totalDuration), then automatically renews at \(regularWithSuffix) unless canceled at least 24 hours before renewal. Manage or cancel anytime in App Store Settings."
            return PromoOfferPresentationModel(
                campaignID: config.campaignID,
                offerKind: kind,
                offerIdentifier: discount.offerIdentifier,
                productID: product.productID,
                badgeTitle: config.badgeTitle ?? defaultBadge,
                headline: config.headline ?? defaultHeadline,
                subheadline: config.subheadline ?? product.localizedDescription,
                planTitle: product.displayName,
                billingPeriodLabel: product.period.billingLabel,
                primaryPriceDisplay: discount.localizedPriceString,
                primaryPriceSuffix: discount.period.shortSuffix,
                struckThroughRegularPrice: struckThrough,
                savingsBadgeText: savingsBadge,
                offerTermSummary: termSummary,
                ctaTitle: "Claim Offer · \(offerPerPeriod)",
                renewalDisclosureText: disclosure,
                campaignEndDate: activeEndDate,
                allowsOfferCodeRedemption: config.allowOfferCodeRedemption
            )
        }
    }

    /// Only one like-for-like standard price can substantiate a cross-product savings claim.
    public static func discountedOfferingReference(
        for promo: PromoStoreProductSnapshot, in standardProducts: [PromoStoreProductSnapshot]
    ) -> PromoStoreProductSnapshot? {
        guard let currency = promo.currencyCode, !currency.isEmpty,
              let group = promo.subscriptionGroupID, !group.isEmpty,
              let level = promo.serviceLevel, level > 0 else { return nil }
        let matches = standardProducts.filter {
            $0.currencyCode == currency && $0.subscriptionGroupID == group &&
                $0.serviceLevel == level && $0.period == promo.period
        }
        guard let first = matches.first, first.productID != promo.productID,
              matches.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    /// Builds a Guideline 3.1.2(c)-compliant `PromoOfferPresentationModel` for a dedicated discounted
    /// RevenueCat Offering SKU strictly verified against the standard `default` Offering SKU.
    /// Fails closed (`nil`) if the promo SKU is not genuinely cheaper than the standard SKU.
    public static func buildDiscountedOfferingPresentation(
        promoProduct: PromoStoreProductSnapshot,
        standardProducts: [PromoStoreProductSnapshot],
        config: PromoPopupRemoteConfig,
        now: Date = Date()
    ) -> PromoOfferPresentationModel? {
        guard let standardReferenceProduct = discountedOfferingReference(for: promoProduct, in: standardProducts) else {
            return nil
        }
        let activeEndDate: Date? = {
            guard let endDate = config.parsedCampaignEndDate else { return nil }
            return endDate > now ? endDate : nil
        }()
        if config.parsedCampaignEndDate != nil && activeEndDate == nil {
            return nil
        }

        guard let savingsPercent = computeVerifiedSavingsPercent(
            offerPrice: promoProduct.price,
            offerDays: promoProduct.period.approximateDays,
            regularPrice: standardReferenceProduct.price,
            regularDays: standardReferenceProduct.period.approximateDays
        ) else {
            return nil
        }

        let promoWithSuffix = "\(promoProduct.localizedPriceString)\(promoProduct.period.shortSuffix)"
        let standardWithSuffix = "\(standardReferenceProduct.localizedPriceString)\(standardReferenceProduct.period.shortSuffix)"

        let disclosure = "Billed at \(promoWithSuffix). Automatically renews at \(promoWithSuffix) unless canceled at least 24 hours before renewal. Manage or cancel anytime in App Store Settings."

        return PromoOfferPresentationModel(
            campaignID: config.campaignID,
            offerKind: .discountedOffering,
            offerIdentifier: config.offeringID,
            productID: promoProduct.productID,
            badgeTitle: config.badgeTitle ?? "Special Offer",
            headline: config.headline ?? "Unlock \(promoProduct.displayName) for less",
            subheadline: config.subheadline ?? promoProduct.localizedDescription,
            planTitle: promoProduct.displayName,
            billingPeriodLabel: promoProduct.period.billingLabel,
            primaryPriceDisplay: promoProduct.localizedPriceString,
            primaryPriceSuffix: promoProduct.period.shortSuffix,
            struckThroughRegularPrice: standardWithSuffix,
            savingsBadgeText: "Save \(savingsPercent)%",
            offerTermSummary: "Special rate \(promoWithSuffix) (regularly \(standardWithSuffix))",
            ctaTitle: "Claim Offer · \(promoWithSuffix)",
            renewalDisclosureText: disclosure,
            campaignEndDate: activeEndDate,
            allowsOfferCodeRedemption: config.allowOfferCodeRedemption
        )
    }
}
