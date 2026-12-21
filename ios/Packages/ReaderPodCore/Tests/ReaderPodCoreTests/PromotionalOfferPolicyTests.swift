import Foundation
import ReaderPodCore
import Testing

struct PromotionalOfferPolicyTests {
    private let baseNow = Date(timeIntervalSince1970: 1_797_400_000)

    private func eligibleHistory(
        launchCount: Int = 3,
        impressions: [Date] = [],
        byCampaign: [String: Int] = [:]
    ) -> PromoPopupHistorySnapshot {
        PromoPopupHistorySnapshot(
            firstLaunchAt: baseNow.addingTimeInterval(-3 * 86_400),
            launchCount: launchCount,
            impressionDates: impressions,
            impressionsByCampaignID: byCampaign
        )
    }

    private func calmContext(
        onboarding: Bool = true,
        calm: Bool = true,
        reviewShown: Bool = false,
        promoShown: Bool = false,
        alreadyRolled: Bool = false
    ) -> PromoPopupSurfaceContext {
        PromoPopupSurfaceContext(
            hasCompletedOnboarding: onboarding,
            isCalmSurface: calm,
            didShowReviewPromptThisSession: reviewShown,
            didShowPromoPopupThisSession: promoShown,
            hasEvaluatedPromoRollThisSession: alreadyRolled
        )
    }

    @Test func respectsRemoteKillSwitchProStatusSurfaceAndMutualExclusion() {
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: false,
                isProEntitled: false,
                config: .default,
                history: eligibleHistory(),
                context: calmContext(),
                randomRoll: 0.01,
                now: baseNow
            ) == .skip(.disabledByRemoteFlag)
        )
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: true,
                config: .default,
                history: eligibleHistory(),
                context: calmContext(),
                randomRoll: 0.01,
                now: baseNow
            ) == .skip(.alreadyPro)
        )
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: .default,
                history: eligibleHistory(),
                context: calmContext(onboarding: false),
                randomRoll: 0.01,
                now: baseNow
            ) == .skip(.onboardingIncomplete)
        )
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: .default,
                history: eligibleHistory(),
                context: calmContext(calm: false),
                randomRoll: 0.01,
                now: baseNow
            ) == .skip(.busySurface)
        )
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: .default,
                history: eligibleHistory(),
                context: calmContext(reviewShown: true),
                randomRoll: 0.01,
                now: baseNow
            ) == .skip(.reviewShownThisSession)
        )
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: .default,
                history: eligibleHistory(),
                context: calmContext(alreadyRolled: true),
                randomRoll: 0.01,
                now: baseNow
            ) == .skip(.alreadyRolledThisSession)
        )
    }

    @Test func enforcesFirstLaunchSuppressionCooldownCapsExpiryAndProbabilityRoll() {
        // Never pop up on first launch
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: .default,
                history: eligibleHistory(launchCount: 1),
                context: calmContext(),
                randomRoll: 0.01,
                now: baseNow
            ) == .skip(.insufficientSessions)
        )

        // Expired campaign fails closed
        let expiredConfig = PromoPopupRemoteConfig(
            campaignID: "expired_sale",
            triggerProbability: 1.0,
            campaignEndISO8601: "2025-01-01T00:00:00Z"
        )
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: expiredConfig,
                history: eligibleHistory(),
                context: calmContext(),
                randomRoll: 0.01,
                now: baseNow
            ) == .skip(.campaignExpired)
        )

        // Random roll boundary: < 0.25 succeeds, >= 0.25 skips
        let config = PromoPopupRemoteConfig(campaignID: "winter_offer", triggerProbability: 0.25)
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: config,
                history: eligibleHistory(),
                context: calmContext(),
                randomRoll: 0.249,
                now: baseNow
            ) == .eligibleToFetchOffer(campaignID: "winter_offer")
        )
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: config,
                history: eligibleHistory(),
                context: calmContext(),
                randomRoll: 0.25,
                now: baseNow
            ) == .skip(.probabilityNotSelected)
        )

        // Cooldown enforced after impression
        var history = eligibleHistory()
        PromoPopupPolicyEngine.recordImpression(in: &history, campaignID: "winter_offer", now: baseNow)
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: config,
                history: history,
                context: calmContext(),
                randomRoll: 0.01,
                now: baseNow.addingTimeInterval(3 * 86_400)
            ) == .skip(.cooldownActive)
        )

        // Per-campaign cap enforced after cooldown passes
        let cappedHistory = eligibleHistory(
            impressions: [baseNow.addingTimeInterval(-10 * 86_400)],
            byCampaign: ["winter_offer": 3]
        )
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: config,
                history: cappedHistory,
                context: calmContext(),
                randomRoll: 0.01,
                now: baseNow
            ) == .skip(.campaignCapReached)
        )

        // Rolling 30-day cap enforced even on a new campaign ID
        let monthlyCappedHistory = eligibleHistory(
            impressions: [
                baseNow.addingTimeInterval(-28 * 86_400),
                baseNow.addingTimeInterval(-21 * 86_400),
                baseNow.addingTimeInterval(-14 * 86_400),
                baseNow.addingTimeInterval(-8 * 86_400)
            ],
            byCampaign: ["old_campaign": 4]
        )
        #expect(
            PromoPopupPolicyEngine.evaluateEligibility(
                isFeatureEnabled: true,
                isProEntitled: false,
                config: PromoPopupRemoteConfig(campaignID: "fresh_campaign", triggerProbability: 1.0),
                history: monthlyCappedHistory,
                context: calmContext(),
                randomRoll: 0.01,
                now: baseNow
            ) == .skip(.monthlyCapReached)
        )
    }

    @Test func buildsGuideline312CompliantDisclosuresForAllStoreKitOfferModes() throws {
        let annual = PromoStoreProductSnapshot(
            productID: "app.readerpod.pro.annual",
            displayName: "ReaderPod Pro Annual",
            localizedPriceString: "$59.99",
            price: Decimal(string: "59.99")!,
            period: PromoBillingPeriod(value: 1, unit: .year)
        )

        // 1. Promotional / Win-Back Pay Up Front
        let promoDiscount = PromoDiscountSnapshot(
            offerIdentifier: "readerpod_pro_annual_promo_30",
            localizedPriceString: "$39.99",
            price: Decimal(string: "39.99")!,
            paymentMode: .payUpFront,
            period: PromoBillingPeriod(value: 1, unit: .year),
            numberOfPeriods: 1
        )
        let promoModel = try #require(
            PromoPopupPolicyEngine.buildDiscountPresentation(
                kind: .winBack,
                product: annual,
                discount: promoDiscount,
                config: .default,
                now: baseNow
            )
        )
        #expect(promoModel.offerKind == .winBack)
        #expect(promoModel.savingsBadgeText == "Save 33%")
        #expect(promoModel.struckThroughRegularPrice == "$59.99/yr")
        #expect(promoModel.renewalDisclosureText.contains("$39.99"))
        #expect(promoModel.renewalDisclosureText.contains("$59.99/yr"))
        #expect(promoModel.renewalDisclosureText.contains("24 hours"))

        // 2. Introductory Free Trial
        let trialDiscount = PromoDiscountSnapshot(
            offerIdentifier: nil,
            localizedPriceString: "$0.00",
            price: 0,
            paymentMode: .freeTrial,
            period: PromoBillingPeriod(value: 1, unit: .week),
            numberOfPeriods: 1
        )
        let trialModel = try #require(
            PromoPopupPolicyEngine.buildDiscountPresentation(
                kind: .introductory,
                product: annual,
                discount: trialDiscount,
                config: .default,
                now: baseNow
            )
        )
        #expect(trialModel.primaryPriceDisplay == "Free")
        #expect(trialModel.struckThroughRegularPrice == nil)
        #expect(trialModel.savingsBadgeText == nil)
        #expect(trialModel.renewalDisclosureText.contains("$59.99/yr"))
        #expect(trialModel.renewalDisclosureText.contains("24 hours"))

        // 3. Pay As You Go
        let payAsYouGoDiscount = PromoDiscountSnapshot(
            offerIdentifier: "promo_monthly_half",
            localizedPriceString: "$3.99",
            price: Decimal(string: "3.99")!,
            paymentMode: .payAsYouGo,
            period: PromoBillingPeriod(value: 1, unit: .month),
            numberOfPeriods: 3
        )
        let monthly = PromoStoreProductSnapshot(
            productID: "app.readerpod.plus.monthly",
            displayName: "ReaderPod Plus Monthly",
            localizedDescription: "Listen with standard voices.",
            localizedPriceString: "$7.99",
            price: Decimal(string: "7.99")!,
            period: PromoBillingPeriod(value: 1, unit: .month)
        )
        let paygModel = try #require(
            PromoPopupPolicyEngine.buildDiscountPresentation(
                kind: .promotional,
                product: monthly,
                discount: payAsYouGoDiscount,
                config: .default,
                now: baseNow
            )
        )
        #expect(paygModel.headline == "Special savings on ReaderPod Plus Monthly")
        #expect(paygModel.subheadline == monthly.localizedDescription)
        #expect(paygModel.savingsBadgeText == "Save 50%")
        #expect(paygModel.struckThroughRegularPrice == "$7.99/mo")
        #expect(paygModel.renewalDisclosureText.contains("$3.99/mo for 3 months"))
        #expect(paygModel.renewalDisclosureText.contains("$7.99/mo"))
    }

    @Test func discountedOfferingFailsClosedWhenNotGenuinelyCheaperAndRejectsHardcodedCurrencyCopy() throws {
        let standardAnnual = PromoStoreProductSnapshot(
            productID: "app.readerpod.pro.annual",
            displayName: "ReaderPod Pro Annual",
            localizedPriceString: "$59.99",
            price: Decimal(string: "59.99")!,
            period: PromoBillingPeriod(value: 1, unit: .year),
            currencyCode: "USD", subscriptionGroupID: "reader", serviceLevel: 1
        )
        let promoAnnual = PromoStoreProductSnapshot(
            productID: "app.readerpod.pro.annual.promo",
            displayName: "ReaderPod Pro Annual",
            localizedPriceString: "$39.99",
            price: Decimal(string: "39.99")!,
            period: PromoBillingPeriod(value: 1, unit: .year),
            currencyCode: "USD", subscriptionGroupID: "reader", serviceLevel: 1
        )

        for (currency, group, level) in [("CAD", "reader", 1), ("USD", "other", 1), ("USD", "reader", 2)] {
            let other = PromoStoreProductSnapshot(
                productID: "other", displayName: "Other", localizedPriceString: "", price: 60,
                period: standardAnnual.period, currencyCode: currency, subscriptionGroupID: group, serviceLevel: level
            )
            #expect(PromoPopupPolicyEngine.discountedOfferingReference(for: promoAnnual, in: [other]) == nil)
            #expect(PromoPopupPolicyEngine.discountedOfferingReference(for: promoAnnual, in: [other, standardAnnual]) == standardAnnual)
        }

        // Same SKU fails closed
        #expect(
            PromoPopupPolicyEngine.buildDiscountedOfferingPresentation(
                promoProduct: standardAnnual,
                standardProducts: [standardAnnual],
                config: .default,
                now: baseNow
            ) == nil
        )

        // Higher or equal price fails closed (zero fake discounts)
        let overpricedSKU = PromoStoreProductSnapshot(
            productID: "app.readerpod.pro.annual.other",
            displayName: "ReaderPod Pro Annual",
            localizedPriceString: "$59.99",
            price: Decimal(string: "59.99")!,
            period: PromoBillingPeriod(value: 1, unit: .year),
            currencyCode: "USD", subscriptionGroupID: "reader", serviceLevel: 1
        )
        #expect(
            PromoPopupPolicyEngine.buildDiscountedOfferingPresentation(
                promoProduct: overpricedSKU,
                standardProducts: [standardAnnual],
                config: .default,
                now: baseNow
            ) == nil
        )

        // Real discounted SKU succeeds with computed savings
        let validConfig = PromoPopupRemoteConfig(
            campaignID: "holiday_2026",
            offeringID: "promo_offer",
            headline: "Only $19.99 today!", // MUST be rejected by currency sanitizer
            subheadline: "Read and listen without limits."
        )
        #expect(validConfig.headline == nil)
        #expect(validConfig.subheadline == "Read and listen without limits.")

        let built = try #require(
            PromoPopupPolicyEngine.buildDiscountedOfferingPresentation(
                promoProduct: promoAnnual,
                standardProducts: [standardAnnual],
                config: validConfig,
                now: baseNow
            )
        )
        #expect(built.offerKind == .discountedOffering)
        #expect(built.savingsBadgeText == "Save 33%")
        #expect(built.struckThroughRegularPrice == "$59.99/yr")
        #expect(built.headline == "Unlock \(promoAnnual.displayName) for less")
        #expect(built.renewalDisclosureText.contains("$39.99/yr"))
    }

    @Test("A discount needs one unambiguous standard price, regardless of package order (#656)")
    func discountedOfferingRequiresOneComparablePrice() throws {
        func product(
            _ id: String, _ price: Int, period: PromoBillingPeriod = .init(value: 1, unit: .month)
        ) -> PromoStoreProductSnapshot {
            PromoStoreProductSnapshot(
                productID: id, displayName: "ReaderPod Pro", localizedPriceString: "$\(price)",
                price: Decimal(price), period: period, currencyCode: "USD", subscriptionGroupID: "reader", serviceLevel: 1
            )
        }
        let promo = product("promo", 30)
        let standard = product("standard", 90)
        let config = PromoPopupRemoteConfig(offeringID: "monthly-sale")
        func presentation(_ products: [PromoStoreProductSnapshot]) -> PromoOfferPresentationModel? {
            PromoPopupPolicyEngine.buildDiscountedOfferingPresentation(
                promoProduct: promo, standardProducts: products, config: config, now: baseNow
            )
        }

        let offer = try #require(presentation([standard]))
        #expect(offer.productID == promo.productID)
        #expect(offer.offerIdentifier == config.offeringID)
        #expect(offer.primaryPriceDisplay == promo.localizedPriceString)
        #expect(offer.struckThroughRegularPrice == "\(standard.localizedPriceString)\(standard.period.shortSuffix)")
        #expect(presentation([standard, standard]) == offer)

        for period in [
            PromoBillingPeriod(value: 1, unit: .week),
            PromoBillingPeriod(value: 2, unit: .month),
            PromoBillingPeriod(value: 30, unit: .day)
        ] {
            let other = product("other", 90, period: period)
            #expect(presentation([other]) == nil)
            #expect(presentation([other, standard]) == offer)
            #expect(presentation([standard, other]) == offer)
            #expect(presentation([standard, other, standard]) == offer)
        }

        let sameSKU = product(promo.productID, 90)
        #expect(presentation([sameSKU]) == nil)
        for conflict in [sameSKU, product("alternative", 90), product(standard.productID, 120)] {
            #expect(presentation([standard, conflict]) == nil)
            #expect(presentation([conflict, standard]) == nil)
            #expect(presentation([standard, conflict, standard]) == nil)
        }
    }
}
