import ReaderPodCore
import Testing

struct SubscriptionTierTests {
    @Test func tierOrderingAndEntitlementResolutionAreDeterministic() {
        #expect(SubscriptionTier.free < SubscriptionTier.plus)
        #expect(SubscriptionTier.plus < SubscriptionTier.pro)
        #expect(SubscriptionTier.free.isPaid == false)
        #expect(SubscriptionTier.plus.isPaid == true)
        #expect(SubscriptionTier.pro.isPaid == true)

        #expect(ReaderPodSubscriptionCatalog.resolveTier(activeEntitlementIDs: []) == .free)
        #expect(ReaderPodSubscriptionCatalog.resolveTier(activeEntitlementIDs: ["plus"]) == .plus)
        #expect(ReaderPodSubscriptionCatalog.resolveTier(activeEntitlementIDs: ["plus", "pro"]) == .pro)
        #expect(ReaderPodSubscriptionCatalog.resolveTier(activeEntitlementIDs: ["pro"]) == .pro)

        // Product-ID fallback works even if entitlement keys are custom or empty
        #expect(
            ReaderPodSubscriptionCatalog.resolveTier(
                activeEntitlementIDs: [],
                activeProductIDs: [ReaderPodSubscriptionCatalog.plusAnnualProductID]
            ) == .plus
        )
        #expect(
            ReaderPodSubscriptionCatalog.resolveTier(
                activeEntitlementIDs: [],
                activeProductIDs: [ReaderPodSubscriptionCatalog.proMonthlyProductID]
            ) == .pro
        )
        #expect(
            ReaderPodSubscriptionCatalog.resolveTier(
                activeEntitlementIDs: [],
                activeProductIDs: ["app.unknown.product"]
            ) == .free
        )
    }
}
