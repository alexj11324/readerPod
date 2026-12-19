import Foundation

/// Account onboarding is a cloud preference, independent of billing and installation.
public struct AccountOnboarding<Account: Equatable & Sendable>: Sendable {
    public enum Route: Equatable, Sendable {
        case signedOut, checking, required, completed, cachedCompleted, saving, lookupUnavailable, saveUnavailable
    }

    public private(set) var owner: Account?
    private var state: Route = .signedOut
    public init() {}

    public func route(for liveOwner: Account?) -> Route {
        guard let liveOwner else { return .signedOut }
        return liveOwner == owner ? state : .checking
    }

    public mutating func select(_ account: Account?, cachedCompletion: Bool = false) {
        guard owner != account else { return }
        owner = account
        state = account == nil ? .signedOut : (cachedCompletion ? .cachedCompleted : .checking)
    }

    public mutating func begin(for account: Account, completing: Bool) -> Bool {
        guard owner == account else { return false }
        if completing {
            guard state == .required || state == .saveUnavailable else { return false }
            state = .saving
        } else {
            guard state == .checking || state == .lookupUnavailable || state == .cachedCompleted else { return false }
            if state != .cachedCompleted { state = .checking }
        }
        return true
    }

    public mutating func receive(required: Bool?, for account: Account, completing: Bool, authorizationRejected: Bool = false) {
        guard owner == account, completing ? state == .saving : (state == .checking || state == .cachedCompleted) else { return }
        // A transient refresh failure cannot undo an already-confirmed preference.
        if required == nil, state == .cachedCompleted, !authorizationRejected { return }
        switch required {
        case false: state = .completed
        case true where !completing: state = .required
        default: state = completing ? .saveUnavailable : .lookupUnavailable
        }
    }
}


/// A previous cloud completion may open the app while the same still-valid session refreshes it.
/// This is neither a login token nor a billing entitlement.
public struct CloudOnboardingCompletion: Sendable {
    private static let key = "readerpod.lastCloudOnboardingCompletion.v1"
    private let identity: [String]
    public init(service: String, subject: String, session: String) {
        identity = [service, subject, session]
    }
    public func matches(in defaults: UserDefaults = .standard) -> Bool {
        defaults.stringArray(forKey: Self.key) == identity
    }
    public func save(in defaults: UserDefaults = .standard) {
        defaults.set(identity, forKey: Self.key)
    }
    public func revoke(in defaults: UserDefaults = .standard) {
        if matches(in: defaults) { Self.clear(in: defaults) }
    }
    public static func clear(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}
