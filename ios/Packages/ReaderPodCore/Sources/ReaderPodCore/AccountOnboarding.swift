import Foundation

/// Account onboarding is a cloud preference, independent of billing and installation.
public struct AccountOnboarding<Account: Equatable & Sendable>: Sendable {
    public enum Route: Equatable, Sendable {
        case signedOut, checking, required, completed, offlineCompleted, saving, lookupUnavailable, saveUnavailable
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
            guard state == .checking || state == .lookupUnavailable || state == .offlineCompleted else { return false }
            if state != .offlineCompleted { state = .checking }
        }
        return true
    }

    public mutating func receive(required: Bool?, for account: Account, completing: Bool, offlineReceipt: Bool = false) {
        guard owner == account, completing ? state == .saving : (state == .checking || state == .offlineCompleted) else { return }
        if required == nil, !completing, offlineReceipt {
            state = .offlineCompleted
            return
        }
        switch required {
        case false: state = .completed
        case true where !completing: state = .required
        default: state = completing ? .saveUnavailable : .lookupUnavailable
        }
    }
}


/// A previous cloud completion is only useful for offline reading in the same still-valid session.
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
