import Foundation
import Testing
@testable import ReaderPodCore

struct AudioFailurePresentationTests {
    private func quota(_ tier: QuotaEffectiveTier?, _ recommendation: SubscriptionTier?, code: String = "QUOTA_EXCEEDED") -> AudioPlaybackFailure {
        .admission(.quotaExceeded(currentTier: tier, recommendedUpgradeTier: recommendation,
            resetAt: Date(timeIntervalSince1970: 1_800_000_000), retryAfterSeconds: nil, code: code, serverMessage: nil))
    }

    @Test func onlyExplicitHigherTierMayOpenCheckout() {
        #expect(quota(nil, nil).preferredUpgradeTier == nil)
        #expect(quota(nil, .pro).preferredUpgradeTier == nil)
        #expect(quota(.pro, .pro).preferredUpgradeTier == nil)
        #expect(quota(.plus, .plus).preferredUpgradeTier == nil)
        #expect(quota(.free, .free).preferredUpgradeTier == nil)
        #expect(quota(.free, .plus).preferredUpgradeTier == .plus)
        #expect(quota(.plus, .pro).preferredUpgradeTier == .pro)
        #expect(quota(.trial, .pro).preferredUpgradeTier == .pro)
        #expect(AudioPlaybackFailure.retryable("Temporary").preferredUpgradeTier == nil)
    }

    @Test func stoppedFrontierPreviewDoesNotPromiseContinuationOrTrialRenewal() {
        let code = "FRONTIER_TTS_DURATION_EXCEEDED"
        let trial = quota(.trial, .pro, code: code)
        let pro = quota(.pro, nil, code: code)
        let unknown = quota(nil, nil, code: code)
        #expect(trial.message == trial.compactMessage)
        #expect(pro.message == pro.compactMessage)
        #expect(trial.message != pro.message)
        #expect(unknown.message != pro.message)
        #expect(trial.isFrontierAllowanceExhausted)
        #expect(pro.isFrontierAllowanceExhausted)
        #expect(!unknown.isFrontierAllowanceExhausted)
        #expect(!trial.canRetry)
        #expect(!pro.canRetry)
    }

    @Test func localMembershipPresentationRequiresAuthoritativeEvidence() {
        func admission(_ signedIn: Bool = true, _ confirmedFree: Bool = false,
                       _ paid: SubscriptionTier? = nil, _ unavailable: Bool = false,
                       tier: SubscriptionTier = .plus, access: Bool = false) -> AudioPlaybackFailure? {
            AudioPlaybackFailure.localAdmission(requiredTier: tier, hasAccess: access,
                signedIn: signedIn, confirmedFree: confirmedFree,
                verifiedPaidTier: paid, verificationUnavailable: unavailable)
        }
        #expect(admission(false) == .signInRequired(reauthenticate: false))
        #expect(admission() == .membershipChecking)
        #expect(admission(true, false, .free, true) == .membershipCheckUnavailable)
        #expect(admission(true, false, .free) == .membershipChecking)
        #expect(admission(true, true)?.preferredUpgradeTier == .plus)
        #expect(admission(true, false, .plus, tier: .pro)?.preferredUpgradeTier == .pro)
        #expect(admission(true, false, .plus, access: true) == nil)
        #expect(admission(true, false, .free, tier: .pro, access: true) == nil)
        #expect(admission(true, false, .pro, tier: .pro, access: true) == nil)
        #expect(admission(true, false, .pro, tier: .pro) == .membershipChecking)
        // Standard Reader entry: Plus, Pro and an eligible free-account
        // trial can enter; confirmed free / expired trial cannot synthesize.
        #expect(admission(true, false, .pro, access: true) == nil)
        #expect(admission(true, false, .free, access: true) == nil)
        #expect(admission(true, true, .free, access: false)?.preferredUpgradeTier == .plus)
        #expect(admission(true, true, .free, tier: .pro, access: false)?.preferredUpgradeTier == .pro)
        #expect(admission(true, false, nil, true)?.preferredUpgradeTier == nil)
        #expect(admission(false, false, nil)?.signInAction == false)
        #expect(admission(false, false, nil)?.preferredUpgradeTier == nil)
        #expect(AudioPlaybackFailure.membershipCheckUnavailable.needsMembershipRefresh)
        #expect(AudioPlaybackFailure.membershipChecking.preferredUpgradeTier == nil)
        #expect(AudioPlaybackFailure.sessionVerificationFailed.canRetry)
        #expect(AudioPlaybackFailure.sessionVerificationFailed.signInAction == nil)
    }

    @Test func http401And403LeadToDifferentActions() {
        let auth = AudioPlaybackFailure.httpRefusal(statusCode: 401)
        let declined = AudioPlaybackFailure.httpRefusal(statusCode: 403)
        #expect(auth == .signInRequired(reauthenticate: true))
        #expect(auth?.signInAction == true)
        #expect(auth?.canRetry == false)
        #expect(auth?.preferredUpgradeTier == nil)
        #expect(declined == .voiceRequestDeclined)
        #expect(declined?.signInAction == nil)
        #expect(declined?.canRetry == false)
        #expect(declined?.preferredUpgradeTier == nil)
        #expect(AudioPlaybackFailure.httpRefusal(statusCode: 402) == .voiceRequestDeclined)
        #expect(AudioPlaybackFailure.httpRefusal(statusCode: 429) == nil)
    }
}
