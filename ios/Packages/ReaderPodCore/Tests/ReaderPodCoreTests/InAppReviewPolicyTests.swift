import Foundation
import ReaderPodCore
import Testing

struct InAppReviewPolicyTests {
    private let baseNow = Date(timeIntervalSince1970: 1_797_400_000)

    private func matureSnapshot(
        completedArticles: Int = 2,
        highlights: Int = 1,
        pending: InAppReviewTriggerReason? = .articleCompleted,
        promptHistory: [Date] = [],
        lastPromptedVersion: String? = nil
    ) -> InAppReviewEngagementSnapshot {
        InAppReviewEngagementSnapshot(
            firstLaunchAt: baseNow.addingTimeInterval(-5 * 86_400),
            completedArticleCount: completedArticles,
            highlightCount: highlights,
            folioSuccessCount: 0,
            savedArticleCount: 1,
            promptHistoryDates: promptHistory,
            lastPromptedAppVersion: lastPromptedVersion,
            pendingTriggerReason: pending
        )
    }

    private func calmContext(
        onboarding: Bool = true,
        calm: Bool = true,
        version: String = "1.0.0",
        shownReview: Bool = false,
        shownPromo: Bool = false
    ) -> InAppReviewSurfaceContext {
        InAppReviewSurfaceContext(
            hasCompletedOnboarding: onboarding,
            isCalmSurface: calm,
            currentAppVersion: version,
            didShowReviewPromptThisSession: shownReview,
            didShowPromoPopupThisSession: shownPromo
        )
    }

    @Test func remoteKillSwitchSuppressesReviewPrompt() {
        let result = InAppReviewPolicyEngine.evaluate(
            isFeatureEnabled: false,
            config: .default,
            snapshot: matureSnapshot(),
            context: calmContext(),
            now: baseNow
        )
        #expect(result == .skip(.disabledByRemoteFlag))
    }

    @Test func suppressesDuringOnboardingBusySurfaceAndMutualExclusion() {
        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                snapshot: matureSnapshot(),
                context: calmContext(onboarding: false),
                now: baseNow
            ) == .skip(.onboardingIncomplete)
        )
        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                snapshot: matureSnapshot(),
                context: calmContext(calm: false),
                now: baseNow
            ) == .skip(.busySurface)
        )
        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                snapshot: matureSnapshot(),
                context: calmContext(shownReview: true),
                now: baseNow
            ) == .skip(.alreadyPromptedThisSession)
        )
        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                snapshot: matureSnapshot(),
                context: calmContext(shownPromo: true),
                now: baseNow
            ) == .skip(.promoShownThisSession)
        )
    }

    @Test func enforcesInstallAgeAndEngagementMilestonesPerAppleHIG() {
        var freshInstall = matureSnapshot()
        freshInstall.firstLaunchAt = baseNow.addingTimeInterval(-12 * 3_600)
        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                snapshot: freshInstall,
                context: calmContext(),
                now: baseNow
            ) == .skip(.insufficientInstallAge)
        )

        let lowEngagement = InAppReviewEngagementSnapshot(
            firstLaunchAt: baseNow.addingTimeInterval(-10 * 86_400),
            completedArticleCount: 1,
            highlightCount: 0,
            folioSuccessCount: 0,
            savedArticleCount: 1,
            pendingTriggerReason: .articleCompleted
        )
        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                snapshot: lowEngagement,
                context: calmContext(),
                now: baseNow
            ) == .skip(.insufficientEngagement)
        )

        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                snapshot: matureSnapshot(),
                context: calmContext(),
                now: baseNow
            ) == .requestReview(reason: .articleCompleted)
        )
    }

    @Test func enforcesAppleCooldownFloorYearlyCapAndOncePerVersion() {
        // Remote config attempting aggressive spam (1-day cooldown, 10 prompts/year) MUST clamp to Apple HIG bounds
        let clampedConfig = InAppReviewRemoteConfig(
            minDaysSinceFirstLaunch: 0,
            minCompletedArticles: 0,
            minPositiveEvents: 0,
            minDaysBetweenPrompts: 1,
            maxPromptsPerYear: 10,
            maxOncePerVersion: true
        )
        #expect(clampedConfig.minDaysSinceFirstLaunch == 1)
        #expect(clampedConfig.minDaysBetweenPrompts == 14)
        #expect(clampedConfig.maxPromptsPerYear == 3)

        // Same marketing version skipped when maxOncePerVersion == true
        let sameVersionSnap = matureSnapshot(
            promptHistory: [baseNow.addingTimeInterval(-120 * 86_400)],
            lastPromptedVersion: "1.0.0"
        )
        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                config: .default,
                snapshot: sameVersionSnap,
                context: calmContext(version: "1.0.0"),
                now: baseNow
            ) == .skip(.alreadyPromptedThisVersion)
        )

        // Cooldown active on newer version still skips
        let cooldownSnap = matureSnapshot(
            promptHistory: [baseNow.addingTimeInterval(-30 * 86_400)],
            lastPromptedVersion: "1.0.0"
        )
        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                config: .default,
                snapshot: cooldownSnap,
                context: calmContext(version: "1.1.0"),
                now: baseNow
            ) == .skip(.cooldownActive)
        )

        // Rolling 365-day cap of 3 prompts enforced
        let cappedSnap = matureSnapshot(
            promptHistory: [
                baseNow.addingTimeInterval(-300 * 86_400),
                baseNow.addingTimeInterval(-200 * 86_400),
                baseNow.addingTimeInterval(-100 * 86_400)
            ],
            lastPromptedVersion: "1.0.0"
        )
        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                config: .default,
                snapshot: cappedSnap,
                context: calmContext(version: "1.2.0"),
                now: baseNow
            ) == .skip(.yearlyCapReached)
        )

        // Once an older prompt ages past 365 days, eligibility re-opens cleanly
        var agingSnap = cappedSnap
        agingSnap.promptHistoryDates[0] = baseNow.addingTimeInterval(-370 * 86_400)
        #expect(
            InAppReviewPolicyEngine.evaluate(
                isFeatureEnabled: true,
                config: .default,
                snapshot: agingSnap,
                context: calmContext(version: "1.2.0"),
                now: baseNow
            ) == .requestReview(reason: .articleCompleted)
        )

        InAppReviewPolicyEngine.recordPromptShown(in: &agingSnap, appVersion: "1.2.0", now: baseNow)
        #expect(agingSnap.promptHistoryDates.count == 3)
        #expect(agingSnap.lastPromptedAppVersion == "1.2.0")
        #expect(agingSnap.pendingTriggerReason == nil)
    }

    @Test func writeReviewURLValidatesDigitsAndBuildsOfficialAppleDeepLink() {
        let valid = InAppReviewPolicyEngine.writeReviewURL(appStoreID: " 6740000001 ")
        #expect(valid?.absoluteString == "https://apps.apple.com/app/id6740000001?action=write-review")
        #expect(InAppReviewPolicyEngine.writeReviewURL(appStoreID: nil) == nil)
        #expect(InAppReviewPolicyEngine.writeReviewURL(appStoreID: "") == nil)
        #expect(InAppReviewPolicyEngine.writeReviewURL(appStoreID: "abc123456") == nil)
        #expect(InAppReviewPolicyEngine.writeReviewURL(appStoreID: "123") == nil)
    }

    @Test func remoteConfigDecodesPartialPayloadsSafely() throws {
        let json = Data(#"{"min_days_between_prompts": 5, "app_store_id": "6741234567"}"#.utf8)
        let decoded = try JSONDecoder().decode(InAppReviewRemoteConfig.self, from: json)
        #expect(decoded.minDaysBetweenPrompts == 14) // Clamped to Apple HIG minimum floor
        #expect(decoded.maxPromptsPerYear == 3)
        #expect(decoded.minCompletedArticles == 2)
        #expect(decoded.appStoreID == "6741234567")
    }
}
