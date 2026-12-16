import AuthenticationServices
import CryptoKit
import Foundation
import Observation

/// Only sessions created by our native Apple flow are eligible. A linked
/// Apple account on an OTP/Google login is not evidence of Apple sign-in.
@MainActor @Observable
final class AppleSessionBoundary {
    static let shared = AppleSessionBoundary(defaults: .standard)

    struct Scope: Equatable {
        let owner: String // ErasureTicket.binding(endpoint:subject:), not an email
        let session: String
        let appleID: String?

        static func uniqueAppleID(_ accounts: [(provider: String, id: String)]) -> String? {
            let apple = accounts.filter { $0.provider == "oauth_apple" || $0.provider == "apple" }
            guard apple.count == 1, let id = apple.first?.id, !id.isEmpty,
                  id == id.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            return id
        }

        fileprivate var fingerprint: String {
            Self.digest(owner + "\n" + session)
        }

        fileprivate var provider: String? { appleID.map(Self.digest) }

        private static func digest(_ value: String) -> String {
            Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
        }
    }

    // No Apple identifier, Clerk session ID, token, or receipt is serialized.
    private struct Binding: Codable, Equatable {
        let owner: String
        let fingerprint: String
        let provider: String?
        var revoked = false
    }

    private let defaults: UserDefaults
    private let key = "readerpod.apple.origin.v1"
    private var binding: Binding?
    private(set) var endingSession = false
    var locked: Bool { binding?.revoked == true }
    var lockedOwner: String? { locked ? binding?.owner : nil }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        binding = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Binding.self, from: $0) }
    }

    private func save(_ value: Binding?) {
        binding = value
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    func recordAppleSignIn(createdSession: String?, current: Scope?) {
        guard !locked, let current, !current.session.isEmpty, !current.owner.isEmpty,
              createdSession == current.session else { return }
        save(Binding(owner: current.owner, fingerprint: current.fingerprint, provider: current.provider))
    }

    private func allowRecovery(_ current: Scope) -> Bool {
        guard let binding, binding.revoked else { return true }
        return !endingSession && binding.owner == current.owner && !current.session.isEmpty
            && binding.fingerprint != current.fingerprint
    }

    /// Called only from the explicit recovery sign-in completion, never a notification.
    func recover(afterSignIn current: Scope?, erasure: ErasureReceiptLookup, appleOrigin: Bool = false) -> Bool {
        guard locked, case .absent = erasure, let current, allowRecovery(current) else { return false }
        if appleOrigin {
            save(Binding(owner: current.owner, fingerprint: current.fingerprint, provider: current.provider))
        } else {
            save(nil) // a new OTP/Google lease has no Apple provenance
        }
        return true
    }

    func forgetActiveOrigin() {
        if !locked { save(nil) }
    }

    /// Notification is only a signal to check. Re-read the exact credential
    /// and lease after the asynchronous lookup, before taking any action.
    func recheck(
        current: @MainActor () -> Scope?,
        confirmedRevoked: @MainActor (String) async -> Bool,
        invalidate: @MainActor (Scope) async -> Void
    ) async {
        guard var origin = binding, !origin.revoked, let scope = current(),
              scope.fingerprint == origin.fingerprint, let id = scope.appleID,
              origin.provider == nil || origin.provider == scope.provider,
              await confirmedRevoked(id), binding == origin, current() == scope else { return }
        origin.revoked = true
        endingSession = true
        save(origin)
        defer { endingSession = false }
        await invalidate(scope)
    }

    nonisolated static func didRevoke(_ state: ASAuthorizationAppleIDProvider.CredentialState, error: Error?) -> Bool {
        error == nil && state == .revoked
    }

    static func isRevoked(_ id: String) async -> Bool {
        await withCheckedContinuation { continuation in
            ASAuthorizationAppleIDProvider().getCredentialState(forUserID: id) { state, error in
                // Missing, transferred, unknown and transient failure are not revocation.
                continuation.resume(returning: Self.didRevoke(state, error: error))
            }
        }
    }
}
