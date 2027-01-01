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

    func testStoppedTrialFrontierPreviewIdentifiesTrialAllowance() throws {
        let trial = frontierQuota(.trial, recommendation: .pro)
        // Independent literal expectations for the supported ReaderPodCore
        // localizations. The app bundle does not own this string key.
        let expectedByLocalization = [
            "en": "Trial Frontier allowance reached",
            "es": "Límite de Frontier de prueba alcanzado",
            "fr": "Limite Frontier de l’essai atteinte",
            "ja": "試用中の Frontier 音声利用上限に達しました",
            "ko": "체험판 Frontier 음성 한도 도달",
            "zh-Hans": "试用 Frontier 音色额度已用完",
            "zh-Hant": "試用 Frontier 音色額度已用完"
        ]
        let localization = try XCTUnwrap(Bundle.main.preferredLocalizations.first)
        let expected = try XCTUnwrap(expectedByLocalization[localization], "Unexpected app localization: \(localization)")
        // A stopped trial preview reports the trial allowance specifically.
        XCTAssertEqual(trial.compactMessage, expected)
        // The native stopped-preview alert should not promise that playback
        // continued or that another month's trial allowance will be available.
        XCTAssertEqual(trial.message, expected)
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
