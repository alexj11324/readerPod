import Foundation

/// Read-only projection of the existing account quota ledger. Never grants or renews a trial.
public struct AccountComplimentaryTrial<Account: Equatable & Sendable>: Sendable {
    public private(set) var account: Account?
    public private(set) var isUnavailable = false
    private var receipt: UserQuotaStatusDTO?

    public init() {}

    public mutating func switchAccount(to next: Account?) {
        guard account != next else { return }
        account = next
        receipt = nil
        isUnavailable = false
    }

    public mutating func apply(_ snapshot: UserQuotaStatusDTO?, for owner: Account) {
        guard owner == account else { return }
        guard let snapshot else {
            // An outage never invents a trial, resets its end, or invalidates a known active window.
            isUnavailable = true
            return
        }
        if snapshot.tier == .trial || snapshot.trialActive {
            guard snapshot.tier == .trial, snapshot.trialActive,
                  let start = snapshot.trialStartedAt, let end = snapshot.trialExpiresAt,
                  start < end, snapshot.trialDaysRemaining > 0 else {
                receipt = nil
                isUnavailable = true
                return
            }
        }
        receipt = snapshot
        isUnavailable = false
    }

    public func end(for owner: Account?, at now: Date) -> Date? {
        guard owner != nil, owner == account, let receipt, receipt.trialActive,
              let start = receipt.trialStartedAt, let end = receipt.trialExpiresAt,
              start <= now, now < end else { return nil }
        return end
    }

    public func daysRemaining(for owner: Account?, at now: Date) -> Int {
        guard let end = end(for: owner, at: now), let receipt else { return 0 }
        return min(receipt.trialDaysRemaining, Int(ceil(end.timeIntervalSince(now) / 86_400)))
    }

    public func confirmsFree(for owner: Account?, at now: Date) -> Bool {
        guard owner != nil, owner == account, !isUnavailable, let receipt else { return false }
        return receipt.tier == .free || (receipt.trialActive && (receipt.trialExpiresAt ?? .distantFuture) <= now)
    }
}
