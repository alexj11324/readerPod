import Testing
@testable import ReaderPod

struct PaywallPurchaseResolutionTests {
    @Test func askToBuyAndSCAAwaitAppleWithoutGrant() {
        for _ in ["Ask to Buy", "Strong Customer Authentication"] {
            #expect(PaywallPurchaseResolution.resolve(.approvalPending, started: "owner-a/session-1", current: "owner-a/session-1") == .pendingApproval)
        }
    }

    @Test func staleCallbacksAreIgnoredEvenWhenStoreReportsActive() {
        for result in [PaywallPurchaseResolution.Observation.approvalPending, .verifiedActive, .cancelled, .notVerified] {
            #expect(PaywallPurchaseResolution.resolve(result, started: "owner-a/session-1", current: "owner-b/session-2") == .changedAccount)
            #expect(PaywallPurchaseResolution.resolve(result, started: "owner-a/session-1", current: nil) == .changedAccount)
            #expect(PaywallPurchaseResolution.resolve(result, started: "owner-a/session-1", current: "owner-a/session-2") == .changedAccount)
        }
    }

    @Test func explicitCancelAndUnverifiedResultAreNotConfusedWithPendingOrActive() {
        #expect(PaywallPurchaseResolution.resolve(.cancelled, started: "owner-a", current: "owner-a") == .cancelled)
        #expect(PaywallPurchaseResolution.resolve(.notVerified, started: "owner-a", current: "owner-a") == .unverified)
    }

    @Test func delayedVerifiedActiveResultCanUnlockOnlyForMatchingLease() {
        #expect(PaywallPurchaseResolution.resolve(.verifiedActive, started: "owner-a/session-1", current: "owner-a/session-1") == .active)
    }
}
