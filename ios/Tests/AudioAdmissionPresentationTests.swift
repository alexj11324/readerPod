import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

/// #1100: exercise the real presentation policy, not a duplicate model.
/// These fixtures cover the production presentation owner.
@MainActor
final class AudioAdmissionPresentationTests: XCTestCase {
    private func frontierQuota(_ current: QuotaEffectiveTier, recommendation: SubscriptionTier?) -> AudioPlaybackFailure {
        .admission(.quotaExceeded(
            currentTier: current,
            recommendedUpgradeTier: recommendation,
            resetAt: Date(timeIntervalSince1970: 1_800_000_000),
            retryAfterSeconds: nil,
            code: "FRONTIER_TTS_DURATION_EXCEEDED",
            serverMessage: nil
        ))
    }

    func testNoUpgradeForAuthoritativeNoHigherTierOrUnknownAccount() {
        // A denied request alone is not an authoritative recommendation.
        let pro = frontierQuota(.pro, recommendation: nil)
        XCTAssertFalse(pro.showsUpgradeAction, "An already-entitled Pro account has no higher tier, even when a local label is stale.")
        let unknown: AudioPlaybackFailure = .admission(.quotaExceeded(
            currentTier: nil, recommendedUpgradeTier: nil,
            resetAt: nil, retryAfterSeconds: nil,
            code: "QUOTA_EXCEEDED", serverMessage: nil
        ))
        XCTAssertFalse(unknown.showsUpgradeAction, "A missing account/tier recommendation does not justify guessed Plus checkout.")
    }

    func testExplicitHigherTierDenialRetainsPlanAction() {
        let free: AudioPlaybackFailure = .admission(.tierRequired(
            requiredTier: .plus, currentTier: .free, code: "STANDARD_TTS_REQUIRES_PLUS", serverMessage: nil
        ))
        XCTAssertTrue(free.showsUpgradeAction)
        XCTAssertEqual(free.preferredUpgradeTier, .plus)
        let plus: AudioPlaybackFailure = .admission(.tierRequired(
            requiredTier: .pro, currentTier: .plus, code: "FRONTIER_TTS_REQUIRES_PRO", serverMessage: nil
        ))
        XCTAssertTrue(plus.showsUpgradeAction)
        XCTAssertEqual(plus.preferredUpgradeTier, .pro)
    }

    func testStoppedTrialFrontierPreviewIdentifiesTrialAllowance() {
        let trial = frontierQuota(.trial, recommendation: .pro)
        // A stopped trial preview reports the trial allowance specifically.
        XCTAssertEqual(trial.compactMessage, String(localized: "Trial Frontier allowance reached"))
        // The native stopped-preview alert should not promise that playback
        // continued or that another month's trial allowance will be available.
        XCTAssertEqual(trial.message, String(localized: "Trial Frontier allowance reached"))
    }

    func testFrontierQuotaOffersExistingStandardChoiceForEligibleTrialAndPro() {
        // The alert separately checks verified Standard access; these typed
        // cases should offer the choice without changing provider selection.
        XCTAssertTrue(frontierQuota(.trial, recommendation: .pro).showsChooseVoiceAction)
        XCTAssertTrue(frontierQuota(.pro, recommendation: nil).showsChooseVoiceAction)
    }

    func testAuthenticationAndMembershipActionsAreNotCheckout() {
        let auth = AudioPlaybackFailure.signInRequired(reauthenticate: true)
        XCTAssertEqual(auth.signInAction, true)
        XCTAssertFalse(auth.showsUpgradeAction)
        XCTAssertFalse(auth.showsChooseVoiceAction)
        XCTAssertFalse(auth.canRetry)
        let refusal = AudioPlaybackFailure.voiceRequestDeclined
        XCTAssertNil(refusal.signInAction)
        XCTAssertFalse(refusal.showsUpgradeAction)
        XCTAssertFalse(refusal.canRetry)
        let pending = AudioPlaybackFailure.membershipChecking
        XCTAssertFalse(pending.showsUpgradeAction)
        XCTAssertFalse(pending.showsChooseVoiceAction)
        XCTAssertTrue(AudioPlaybackFailure.membershipCheckUnavailable.needsMembershipRefresh)
    }
}
