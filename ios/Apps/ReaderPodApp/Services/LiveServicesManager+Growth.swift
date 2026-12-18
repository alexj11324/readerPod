import Foundation
import os
import ReaderPodCore
import RevenueCat

/// Concrete StoreKit 2 / RevenueCat purchase execution strategy resolved for a promotional offer popup.
@MainActor
public enum StoreKitPromoPurchaseStrategy {
    case packageOnly
    case promotional(PromotionalOffer)
    case winBack(WinBackOffer)
}

/// Verified, Apple-compliant StoreKit 2 / RevenueCat offer ready to present inside `PromotionalOfferPopupView`.
@MainActor
public struct ResolvedStoreKitPromoOffer: Identifiable, Equatable {
    public nonisolated let id: String
    public let package: Package?
    public let strategy: StoreKitPromoPurchaseStrategy
    public nonisolated let presentation: PromoOfferPresentationModel

    public init(
        id: String = UUID().uuidString,
        package: Package?,
        strategy: StoreKitPromoPurchaseStrategy,
        presentation: PromoOfferPresentationModel
    ) {
        self.id = id
        self.package = package
        self.strategy = strategy
        self.presentation = presentation
    }

    public nonisolated static func == (lhs: ResolvedStoreKitPromoOffer, rhs: ResolvedStoreKitPromoOffer) -> Bool {
        lhs.id == rhs.id && lhs.presentation == rhs.presentation
    }
}

public extension LiveServicesManager {
    private static let growthLogger = Logger(subsystem: "app.readerpod.ios", category: "GrowthPromotions")

    /// Resolves a verified, real-price Apple StoreKit 2 / RevenueCat offer following Apple's eligibility matrix:
    /// 1. Apple iOS 18+ Win-Back Offers (lapsed subscribers — Apple verifies eligibility natively)
    /// 2. Apple StoreKit Promotional Offers (existing/lapsed subscribers — RevenueCat signs via App Store Connect IAP key)
    /// 3. Dedicated Discounted RevenueCat Offering SKU (new & lapsed users — verified lower StoreKit price vs standard SKU)
    /// 4. Verified StoreKit Introductory Offer (new users — fail-closed via `checkTrialOrIntroDiscountEligibility`)
    ///
    /// Returns `nil` (fail-closed) when RevenueCat/StoreKit is unavailable, the user already has Pro,
    /// the campaign expired, or no verified StoreKit offer exists.
    static func resolveLivePromotionalOffer(
        config: PromoPopupRemoteConfig,
        now: Date = Date()
    ) async -> ResolvedStoreKitPromoOffer? {
        configureIfNeeded()
        guard Purchases.isConfigured else { return nil }

        if let endDate = config.parsedCampaignEndDate, endDate <= now {
            return nil
        }

        do {
            let customerInfo = try await Purchases.shared.customerInfo()
            guard let account = subscriptionVerification(from: customerInfo, allowingFree: true),
                  account.tier == .free, !account.hasComplimentaryPro() else {
                return nil
            }

            let offerings = try await Purchases.shared.offerings()
            let standardOffering = offerings.current
            let remoteOffering: Offering? = config.offeringID.flatMap { offerings.offering(identifier: $0) }
            guard let targetOffering = remoteOffering ?? standardOffering else {
                return nil
            }

            guard let targetPackage = selectTargetPackage(
                in: targetOffering,
                preferAnnual: config.preferAnnualPackage
            ) else {
                return nil
            }

            guard let targetProductSnapshot = makeProductSnapshot(from: targetPackage) else {
                return nil
            }

            // 1. iOS 18+ Apple Win-Back Offers (automatically eligibility-filtered by StoreKit 2)
            if config.allowWinBackOffers {
                if let resolvedWinBack = await resolveWinBackOffer(
                    for: targetPackage,
                    productSnapshot: targetProductSnapshot,
                    config: config,
                    now: now
                ) {
                    return resolvedWinBack
                }
            }

            // 2. Apple StoreKit Promotional Offers (signed via RevenueCat for existing/lapsed subscribers)
            if config.allowPromotionalOffers {
                if let resolvedPromo = await resolvePromotionalOffer(
                    for: targetPackage,
                    productSnapshot: targetProductSnapshot,
                    config: config,
                    now: now
                ) {
                    return resolvedPromo
                }
            }

            // 3. Dedicated lower-priced RevenueCat Offering SKU (works for both brand-new & lapsed users)
            if let remoteOffering,
               let standardOffering,
               remoteOffering.identifier != standardOffering.identifier,
               let standardReferencePackage = selectMatchingReferencePackage(
                   in: standardOffering,
                   matching: targetPackage
               ),
               let standardSnapshot = makeProductSnapshot(from: standardReferencePackage),
               let presentation = PromoPopupPolicyEngine.buildDiscountedOfferingPresentation(
                   promoProduct: targetProductSnapshot,
                   standardReferenceProduct: standardSnapshot,
                   config: config,
                   now: now
               )
            {
                return ResolvedStoreKitPromoOffer(
                    package: targetPackage,
                    strategy: .packageOnly,
                    presentation: presentation
                )
            }

            // 4. Verified StoreKit Introductory Offer (fail-closed via StoreKit eligibility check)
            if config.allowIntroductoryOfferFallback {
                if let resolvedIntro = await resolveIntroductoryOffer(
                    for: targetPackage,
                    productSnapshot: targetProductSnapshot,
                    config: config,
                    now: now
                ) {
                    return resolvedIntro
                }
            }

            // Fail-closed: never display an unverified or fabricated discount popup.
            return nil
        } catch {
            growthLogger.debug("Skipping promotional offer resolution: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Executes the exact StoreKit 2 / RevenueCat purchase flow for a resolved promotional offer.
    /// Returns `true` when Pro entitlement is active, `false` if the user cancelled or purchase is pending approval.
    static func purchaseResolvedPromoOffer(_ offer: ResolvedStoreKitPromoOffer) async throws -> Bool {
        configureIfNeeded()
        guard Purchases.isConfigured, let package = offer.package else {
            throw ProPurchaseError.packageUnavailable
        }

        let result: PurchaseResultData
        switch offer.strategy {
        case .winBack(let winBackOffer):
            let params = PurchaseParams.Builder(package: package)
                .with(winBackOffer: winBackOffer)
                .build()
            result = try await Purchases.shared.purchase(params)
        case .promotional(let promoOffer):
            result = try await Purchases.shared.purchase(package: package, promotionalOffer: promoOffer)
        case .packageOnly:
            result = try await Purchases.shared.purchase(package: package)
        }

        if result.userCancelled {
            return false
        }
        return !result.customerInfo.entitlements.active.isEmpty
    }

    /// Fetches the signed-in account's authoritative Edge quota & trial status from `GET /v1/quota/me`.
    /// Fails softly to `nil` when signed out, offline, or when the Edge quota endpoint is unavailable.
    static func fetchQuotaStatus() async -> UserQuotaStatusDTO? {
        configureIfNeeded()
        do {
            return try await ReaderPodQuotaClient.shared.fetchQuotaStatus()
        } catch is CancellationError {
            return nil
        } catch {
            growthLogger.debug("Quota status unavailable: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Private StoreKit / RevenueCat Offer Resolvers

    private static func selectTargetPackage(in offering: Offering, preferAnnual: Bool) -> Package? {
        if preferAnnual {
            return offering.annual
                ?? offering.availablePackages.first(where: { $0.packageType == .annual })
                ?? offering.monthly
                ?? offering.availablePackages.first(where: { $0.packageType == .monthly })
                ?? offering.availablePackages.first
        } else {
            return offering.monthly
                ?? offering.availablePackages.first(where: { $0.packageType == .monthly })
                ?? offering.annual
                ?? offering.availablePackages.first(where: { $0.packageType == .annual })
                ?? offering.availablePackages.first
        }
    }

    private static func selectMatchingReferencePackage(in standardOffering: Offering, matching target: Package) -> Package? {
        switch target.packageType {
        case .annual:
            return standardOffering.annual
                ?? standardOffering.availablePackages.first(where: { $0.packageType == .annual })
        case .monthly:
            return standardOffering.monthly
                ?? standardOffering.availablePackages.first(where: { $0.packageType == .monthly })
        default:
            return standardOffering.availablePackages.first(where: { $0.packageType == target.packageType })
                ?? standardOffering.annual
                ?? standardOffering.monthly
        }
    }

    private static func resolveWinBackOffer(
        for package: Package,
        productSnapshot: PromoStoreProductSnapshot,
        config: PromoPopupRemoteConfig,
        now: Date
    ) async -> ResolvedStoreKitPromoOffer? {
        do {
            let eligibleOffers = try await Purchases.shared.eligibleWinBackOffers(forProduct: package.storeProduct)
            guard !eligibleOffers.isEmpty else { return nil }

            let chosen: WinBackOffer?
            if let requestedID = config.promotionalOfferID {
                chosen = eligibleOffers.first(where: { $0.discount.offerIdentifier == requestedID })
                    ?? eligibleOffers.first
            } else {
                chosen = eligibleOffers.first
            }

            guard let winBackOffer = chosen,
                  let discountSnapshot = makeDiscountSnapshot(from: winBackOffer.discount),
                  let presentation = PromoPopupPolicyEngine.buildDiscountPresentation(
                      kind: .winBack,
                      product: productSnapshot,
                      discount: discountSnapshot,
                      config: config,
                      now: now
                  )
            else {
                return nil
            }

            return ResolvedStoreKitPromoOffer(
                package: package,
                strategy: .winBack(winBackOffer),
                presentation: presentation
            )
        } catch {
            growthLogger.debug("Win-back offer eligibility unavailable: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func resolvePromotionalOffer(
        for package: Package,
        productSnapshot: PromoStoreProductSnapshot,
        config: PromoPopupRemoteConfig,
        now: Date
    ) async -> ResolvedStoreKitPromoOffer? {
        let discounts = package.storeProduct.discounts
        guard !discounts.isEmpty else { return nil }

        let targetDiscount: StoreProductDiscount?
        if let requestedID = config.promotionalOfferID {
            targetDiscount = discounts.first(where: { $0.offerIdentifier == requestedID })
        } else {
            targetDiscount = discounts.first
        }
        guard let targetDiscount else { return nil }

        do {
            let signedOffer = try await Purchases.shared.promotionalOffer(
                forProductDiscount: targetDiscount,
                product: package.storeProduct
            )
            guard let discountSnapshot = makeDiscountSnapshot(from: signedOffer.discount),
                  let presentation = PromoPopupPolicyEngine.buildDiscountPresentation(
                      kind: .promotional,
                      product: productSnapshot,
                      discount: discountSnapshot,
                      config: config,
                      now: now
                  )
            else {
                return nil
            }

            return ResolvedStoreKitPromoOffer(
                package: package,
                strategy: .promotional(signedOffer),
                presentation: presentation
            )
        } catch {
            growthLogger.debug("Promotional offer not eligible or unsigned: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func resolveIntroductoryOffer(
        for package: Package,
        productSnapshot: PromoStoreProductSnapshot,
        config: PromoPopupRemoteConfig,
        now: Date
    ) async -> ResolvedStoreKitPromoOffer? {
        guard let introDiscount = package.storeProduct.introductoryDiscount else {
            return nil
        }

        let productID = package.storeProduct.productIdentifier
        let eligibilityMap = await Purchases.shared.checkTrialOrIntroDiscountEligibility(
            productIdentifiers: [productID]
        )
        // Fail-closed: ONLY show introductory offer when StoreKit explicitly confirms `.eligible`.
        guard eligibilityMap[productID]?.status == .eligible else {
            return nil
        }

        guard let discountSnapshot = makeDiscountSnapshot(from: introDiscount),
              let presentation = PromoPopupPolicyEngine.buildDiscountPresentation(
                  kind: .introductory,
                  product: productSnapshot,
                  discount: discountSnapshot,
                  config: config,
                  now: now
              )
        else {
            return nil
        }

        return ResolvedStoreKitPromoOffer(
            package: package,
            strategy: .packageOnly,
            presentation: presentation
        )
    }

    private static func makeProductSnapshot(from package: Package) -> PromoStoreProductSnapshot? {
        let product = package.storeProduct
        guard let subPeriod = product.subscriptionPeriod,
              let billingPeriod = mapSubscriptionPeriod(subPeriod)
        else {
            return nil
        }

        let rawTitle = product.localizedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? "ReaderPod Pro" : rawTitle
        return PromoStoreProductSnapshot(
            productID: product.productIdentifier,
            displayName: title,
            localizedPriceString: package.localizedPriceString,
            price: product.price as Decimal,
            period: billingPeriod
        )
    }

    private static func makeDiscountSnapshot(from discount: StoreProductDiscount) -> PromoDiscountSnapshot? {
        guard let billingPeriod = mapSubscriptionPeriod(discount.subscriptionPeriod) else {
            return nil
        }
        let mode: PromoStoreKitPaymentMode
        switch discount.paymentMode {
        case .freeTrial:
            mode = .freeTrial
        case .payUpFront:
            mode = .payUpFront
        case .payAsYouGo:
            mode = .payAsYouGo
        @unknown default:
            return nil
        }
        return PromoDiscountSnapshot(
            offerIdentifier: discount.offerIdentifier,
            localizedPriceString: discount.localizedPriceString,
            price: discount.price,
            paymentMode: mode,
            period: billingPeriod,
            numberOfPeriods: discount.numberOfPeriods
        )
    }

    private static func mapSubscriptionPeriod(_ period: SubscriptionPeriod) -> PromoBillingPeriod? {
        let unit: PromoBillingPeriodUnit
        switch period.unit {
        case .day: unit = .day
        case .week: unit = .week
        case .month: unit = .month
        case .year: unit = .year
        @unknown default: return nil
        }
        return PromoBillingPeriod(value: period.value, unit: unit)
    }
}
