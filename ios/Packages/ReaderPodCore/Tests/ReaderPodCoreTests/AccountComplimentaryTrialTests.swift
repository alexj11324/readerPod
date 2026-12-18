import Foundation
import Testing
@testable import ReaderPodCore

struct AccountComplimentaryTrialTests {
    let day: TimeInterval = 86_400
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var end: Date { start.addingTimeInterval(7 * day) }

    func receipt(_ remaining: Int) -> UserQuotaStatusDTO {
        .init(tier: .trial, paidTier: .free, trialActive: true, trialStartedAt: start,
              trialExpiresAt: end, trialDaysRemaining: remaining)
    }

    @Test func devicesDisplayTheSameAuthoritativeWindowAndItDoesNotRestart() {
        var first = AccountComplimentaryTrial<String>()
        first.switchAccount(to: "owner")
        #expect(first.daysRemaining(for: "owner", at: start) == 0)
        #expect(!first.confirmsFree(for: "owner", at: start))
        first.apply(receipt(7), for: "owner")
        #expect(first.daysRemaining(for: "owner", at: start) == 7)
        #expect(first.end(for: "owner", at: start) == end)

        var reinstalled = AccountComplimentaryTrial<String>()
        reinstalled.switchAccount(to: "owner")
        let finalDay = end.addingTimeInterval(-60 * 60)
        reinstalled.apply(receipt(1), for: "owner")
        #expect(first.daysRemaining(for: "owner", at: finalDay) == 1)
        #expect(reinstalled.daysRemaining(for: "owner", at: finalDay) == 1)
        #expect(reinstalled.end(for: "owner", at: finalDay) == end)
        #expect(reinstalled.daysRemaining(for: "owner", at: end) == 0)
        #expect(reinstalled.confirmsFree(for: "owner", at: end))
    }

    @Test func switchingOwnerOrSessionRejectsStaleAndAnonymousTrialState() {
        var state = AccountComplimentaryTrial<String>()
        state.switchAccount(to: "production:one")
        state.apply(receipt(7), for: "production:one")
        state.switchAccount(to: "sandbox:one")
        state.apply(receipt(7), for: "production:one")
        #expect(state.daysRemaining(for: "sandbox:one", at: start) == 0)
        #expect(state.end(for: "production:one", at: start) == nil)
        state.switchAccount(to: nil)
        #expect(state.daysRemaining(for: nil, at: start) == 0)
    }

    @Test func anOutageNeverMintsOrExtendsATrialAndPaidRenewalIsNotATrialDeadline() {
        var state = AccountComplimentaryTrial<String>()
        state.switchAccount(to: "a")
        state.apply(nil, for: "a")
        #expect(state.isUnavailable)
        #expect(!state.confirmsFree(for: "a", at: start))
        #expect(state.daysRemaining(for: "a", at: start) == 0)
        state.apply(.init(tier: .trial, paidTier: .free, trialActive: true, trialDaysRemaining: 7), for: "a")
        #expect(state.isUnavailable)
        #expect(state.daysRemaining(for: "a", at: start) == 0)
        state.apply(receipt(1), for: "a")
        state.apply(nil, for: "a")
        #expect(state.daysRemaining(for: "a", at: end.addingTimeInterval(-15)) == 1)
        #expect(state.daysRemaining(for: "a", at: end) == 0)
        state.apply(.init(tier: .pro, paidTier: .pro, trialActive: false, trialStartedAt: start, trialExpiresAt: end), for: "a")
        #expect(!state.isUnavailable)
        #expect(state.end(for: "a", at: start) == nil)
        #expect(!state.confirmsFree(for: "a", at: start))
        state.apply(.init(tier: .free, paidTier: .free, trialActive: false), for: "a")
        #expect(state.confirmsFree(for: "a", at: start))
    }
}
