/// Account onboarding is a cloud preference, independent of billing and installation.
public struct AccountOnboarding<Account: Equatable & Sendable>: Sendable {
    public enum Route: Equatable, Sendable {
        case signedOut, checking, required, completed, saving, lookupUnavailable, saveUnavailable
    }

    public private(set) var owner: Account?
    private var state: Route = .signedOut
    public init() {}

    public func route(for liveOwner: Account?) -> Route {
        guard let liveOwner else { return .signedOut }
        return liveOwner == owner ? state : .checking
    }

    public mutating func select(_ account: Account?) {
        guard owner != account else { return }
        owner = account
        state = account == nil ? .signedOut : .checking
    }

    public mutating func begin(for account: Account, completing: Bool) -> Bool {
        guard owner == account else { return false }
        if completing {
            guard state == .required || state == .saveUnavailable else { return false }
            state = .saving
        } else {
            guard state == .checking || state == .lookupUnavailable else { return false }
            state = .checking
        }
        return true
    }

    public mutating func receive(required: Bool?, for account: Account, completing: Bool) {
        guard owner == account, state == (completing ? .saving : .checking) else { return }
        switch required {
        case false: state = .completed
        case true where !completing: state = .required
        default: state = completing ? .saveUnavailable : .lookupUnavailable
        }
    }
}
