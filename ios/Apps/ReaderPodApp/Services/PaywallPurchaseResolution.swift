import Foundation

/// A purchase can finish after the scene returns or Clerk's session changes.
enum PaywallPurchaseResolution: Equatable {
    case changedAccount, pendingApproval, cancelled, active, unverified

    enum Observation {
        case approvalPending, cancelled, verifiedActive, notVerified
    }

    static func resolve<Lease: Equatable>(
        _ observation: Observation, started: Lease, current: Lease?
    ) -> Self {
        guard started == current else { return .changedAccount }
        switch observation {
        case .approvalPending: return .pendingApproval
        case .cancelled: return .cancelled
        case .verifiedActive: return .active
        case .notVerified: return .unverified
        }
    }
}
