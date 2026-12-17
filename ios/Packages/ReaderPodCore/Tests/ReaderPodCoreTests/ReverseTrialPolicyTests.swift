import Foundation
import ReaderPodCore
import Testing

struct ReverseTrialPolicyTests {
    private let baseNow = Date(timeIntervalSince1970: 1_797_500_000)

    @Test func unauthenticatedUserDoesNotActivateTrial() {
        var state = ReverseTrialStoreState()
        let result = ReverseTrialPolicyEngine.reconcile(
            state: &state,
            accountKey: nil,
            isAuthenticated: false,
            isPaidSubscriber: false,
            isFeatureEnabled: true,
            config: .default,
            now: baseNow
        )

        #expect(result == .notSignedIn)
        #expect(state.recordsByAccount.isEmpty)
    }

    @Test func signInSilentlyActivatesSevenDayTrialAndExpiresCleanlyWithoutRegranting() {
        var state = ReverseTrialStoreState()
        let accountKey = ReverseTrialPolicyEngine.normalizedAccountKey(
            userID: "user_google_123",
            email: "reader@gmail.com"
        )

        // Day 0: first sign-in silently activates 7-day trial
        let first = ReverseTrialPolicyEngine.reconcile(
            state: &state,
            accountKey: accountKey,
            isAuthenticated: true,
            isPaidSubscriber: false,
            isFeatureEnabled: true,
            config: .default,
            now: baseNow
        )
        #expect(first.isActive == true)
        #expect(first.daysRemaining == 7)
        #expect(first.newlyActivated == true)

        // Day 4: still active, 3 days left, not newly activated
        let day4 = baseNow.addingTimeInterval(4 * 86_400)
        let mid = ReverseTrialPolicyEngine.reconcile(
            state: &state,
            accountKey: accountKey,
            isAuthenticated: true,
            isPaidSubscriber: false,
            isFeatureEnabled: true,
            config: .default,
            now: day4
        )
        #expect(mid.isActive == true)
        #expect(mid.daysRemaining == 3)
        #expect(mid.newlyActivated == false)

        // Day 7 + 1s: silently stops and never re-grants even on subsequent sign-ins
        let day7Expired = baseNow.addingTimeInterval(7 * 86_400 + 1)
        let expired = ReverseTrialPolicyEngine.reconcile(
            state: &state,
            accountKey: accountKey,
            isAuthenticated: true,
            isPaidSubscriber: false,
            isFeatureEnabled: true,
            config: .default,
            now: day7Expired
        )
        #expect(expired.isActive == false)
        #expect(expired.daysRemaining == 0)
        if case .expired(let endedAt) = expired {
            #expect(endedAt == baseNow.addingTimeInterval(7 * 86_400))
        } else {
            Issue.record("Expected .expired after 7 days")
        }
    }

    @Test func paidSubscriberSupersedesTrialAndRemoteKillSwitchBlocksNewActivations() {
        var state = ReverseTrialStoreState()

        // Remote kill-switch OFF blocks fresh trial grant
        let disabled = ReverseTrialPolicyEngine.reconcile(
            state: &state,
            accountKey: "uid:new_user",
            isAuthenticated: true,
            isPaidSubscriber: false,
            isFeatureEnabled: false,
            config: .default,
            now: baseNow
        )
        #expect(disabled == .disabled)
        #expect(state.recordsByAccount.isEmpty)

        // Paid subscriber always evaluates as paidSubscriptionActive
        let paid = ReverseTrialPolicyEngine.reconcile(
            state: &state,
            accountKey: "uid:paid_user",
            isAuthenticated: true,
            isPaidSubscriber: true,
            isFeatureEnabled: true,
            config: .default,
            now: baseNow
        )
        #expect(paid == .paidSubscriptionActive)
    }

    @Test func remotePayloadDecodesAndClampsSafeBounds() throws {
        let json = #"{"trial_days": 14, "require_authenticated_account": true, "frontier_tts_trial_char_limit": 120000}"#
        let decoded = try JSONDecoder().decode(ReverseTrialRemoteConfig.self, from: Data(json.utf8))
        #expect(decoded.trialDays == 14)
        #expect(decoded.requireAuthenticatedAccount == true)
        #expect(decoded.frontierTTSTrialCharLimit == 120_000)

        let extremeJSON = #"{"trial_days": 365, "frontier_tts_trial_char_limit": -5}"#
        let clamped = try JSONDecoder().decode(ReverseTrialRemoteConfig.self, from: Data(extremeJSON.utf8))
        #expect(clamped.trialDays == 30)
        #expect(clamped.frontierTTSTrialCharLimit == 0)
    }

    @Test func storeCapsPersistedAccountRecordsForUserDefaultsBudget() {
        var state = ReverseTrialStoreState()
        for i in 0..<12 {
            let started = baseNow.addingTimeInterval(TimeInterval(i) * 3_600)
            state.upsert(
                ReverseTrialRecord(
                    accountKey: "uid:u\(i)",
                    startedAt: started,
                    expiresAt: started.addingTimeInterval(7 * 86_400),
                    trialDaysGranted: 7
                )
            )
        }
        #expect(state.recordsByAccount.count == ReverseTrialStoreState.maxStoredAccounts)
        #expect(state.recordsByAccount["uid:u11"] != nil)
        #expect(state.recordsByAccount["uid:u0"] == nil)
    }
}
