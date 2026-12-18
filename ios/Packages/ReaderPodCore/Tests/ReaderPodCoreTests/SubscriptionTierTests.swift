import Foundation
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

    private typealias Status = AccountSubscriptionStatus<String>
    private let checkTime = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func promotionalProIsNotABilledSubscriptionAndCannotCrossAccounts() {
        var status = Status()
        let expiry = checkTime.addingTimeInterval(86_400)
        let gift = Status.Verification(tier: .free, checkedAt: checkTime,
                                       complimentaryProGranted: true, complimentaryProExpiresAt: expiry)
        status.switchAccount(to: "first-session")
        status.apply(.verified(gift), for: "first-session")
        #expect(status.verification(at: checkTime)?.hasComplimentaryPro(at: checkTime) == true)
        #expect(gift.tier == .free && !gift.willRenew && !gift.isIntroductoryTrial)
        #expect(!gift.hasComplimentaryPro(at: expiry))
        status.switchAccount(to: "second-session")
        #expect(status.verification(at: checkTime) == nil)

        let both = Status.Verification(tier: .plus, checkedAt: checkTime, willRenew: true,
                                       complimentaryProGranted: true, complimentaryProExpiresAt: expiry)
        #expect(both.tier == .plus && both.willRenew && both.hasComplimentaryPro(at: checkTime))
    }

    @Test func unavailabilityIsNotFreeAndCannotStartCheckout() {
        var status = Status()
        status.switchAccount(to: "account-a.session-1")
        #expect(status.verification(at: checkTime) == nil)
        #expect(!status.canCheckOut(at: checkTime))
        #expect(!status.isUnavailable)

        status.apply(.unavailable, for: "account-a.session-1")
        #expect(status.isUnavailable)
        #expect(status.verification(at: checkTime) == nil)
        #expect(!status.canCheckOut(at: checkTime))

        let verifiedAbsence = Status.Verification(tier: .free, checkedAt: checkTime)
        status.apply(.verified(verifiedAbsence), for: "account-a.session-1")
        #expect(status.verification(at: checkTime)?.tier == .free)
        #expect(status.canCheckOut(at: checkTime))

        status.apply(.unavailable, for: "account-a.session-1")
        #expect(status.verification(at: checkTime) == nil)
        #expect(!status.canCheckOut(at: checkTime))
    }

    @Test(arguments: [SubscriptionTier.plus, .pro])
    func sameAccountKeepsPreviouslyVerifiedPaidAccessUntilExpiry(_ paidTier: SubscriptionTier) {
        var status = Status()
        status.switchAccount(to: "account-a.session-1")
        let expiresAt = checkTime.addingTimeInterval(3_600)
        let paid = Status.Verification(tier: paidTier, checkedAt: checkTime, expiresAt: expiresAt)
        status.apply(.verified(paid), for: "account-a.session-1")
        status.apply(.unavailable, for: "account-a.session-1")

        #expect(status.isUnavailable)
        #expect(status.verification(at: checkTime)?.tier == paidTier)
        #expect(!status.canCheckOut(at: checkTime))
        #expect(status.verification(at: expiresAt) == nil)
        #expect(!status.canCheckOut(at: expiresAt))

        status.apply(.verified(.init(tier: .free, checkedAt: expiresAt)), for: "account-a.session-1")
        #expect(status.verification(at: expiresAt)?.tier == .free)
        #expect(status.canCheckOut(at: expiresAt))
    }

    @Test func lateOldAccountAndPriorSignInCannotOverwriteCurrentAccount() {
        var status = Status()
        let paid = Status.Verification(tier: .pro, checkedAt: checkTime)
        let free = Status.Verification(tier: .free, checkedAt: checkTime)
        status.switchAccount(to: "account-a.session-1")
        status.apply(.verified(paid), for: "account-a.session-1")

        status.switchAccount(to: nil)
        #expect(status.verification(at: checkTime) == nil)
        status.switchAccount(to: "account-b.session-1")
        status.apply(.verified(paid), for: "account-a.session-1")
        #expect(status.verification(at: checkTime) == nil)
        status.apply(.verified(free), for: "account-b.session-1")
        status.apply(.unavailable, for: "account-a.session-1")
        #expect(status.verification(at: checkTime)?.tier == .free)

        status.switchAccount(to: "account-a.session-2")
        status.apply(.verified(paid), for: "account-a.session-1")
        #expect(status.verification(at: checkTime) == nil)
        #expect(!status.canCheckOut(at: checkTime))
    }

    @Test func olderSameAccountResultCannotUndoARestore() {
        var status = Status()
        status.switchAccount(to: "account-a.session-1")
        let earlier = checkTime.addingTimeInterval(-60)
        status.apply(.verified(.init(tier: .pro, checkedAt: checkTime)), for: "account-a.session-1")
        status.apply(.verified(.init(tier: .free, checkedAt: earlier)), for: "account-a.session-1")
        #expect(status.verification(at: checkTime)?.tier == .pro)
    }

    @Test func aReceiptWithoutAnAccountEntitlementIsNotProofOfFreeOrPaid() {
        let absence = Status.Verification(tier: .free, checkedAt: checkTime)
        let unresolved = Status.confirmed(absence, unresolvedStoreKitSubscription: true)
        #expect(unresolved == .unresolvedReceipt(checkedAt: checkTime))
        #expect(Status.confirmed(absence, unresolvedStoreKitSubscription: false) == .verified(absence))

        var status = Status()
        status.switchAccount(to: "account-a.session-1")
        let expiredAuthority = Status.Verification(tier: .plus, checkedAt: checkTime.addingTimeInterval(-60))
        status.apply(.verified(expiredAuthority), for: "account-a.session-1")
        status.apply(unresolved, for: "account-a.session-1")
        status.apply(.verified(expiredAuthority), for: "account-a.session-1")
        #expect(status.verification(at: checkTime) == nil)
        #expect(status.isUnavailable)
        #expect(!status.canCheckOut(at: checkTime))
    }
}
