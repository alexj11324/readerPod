import CryptoKit
import Foundation
import ReaderPodCore
import Security
import UIKit

struct ErasureResponse: Decodable, Sendable {
    enum State: String, Decodable, Sendable {
        case pending, completed
        case manual = "apple_manual_step_required"

        enum DeviceCleanup {
            case notAttempted, notFullyVerified, interrupted
        }

        func confirmationMessage(deviceCleanup: DeviceCleanup) -> String? {
            guard self != .pending else { return nil }
            var message = "ReaderPod confirmed your account deletion."
            switch deviceCleanup {
            case .notAttempted:
                message += " This check did not clear files on this device."
            case .notFullyVerified:
                message += " Complete cleanup on this device was not verified."
            case .interrupted:
                message += " Cleanup on this device did not finish."
            }
            if self == .manual {
                message += " Remove ReaderPod’s Apple access in Settings › your name › Sign in with Apple › ReaderPod."
            }
            return message + " Any App Store subscription must be canceled separately."
        }
    }

    enum Apple: String, Decodable, Sendable {
        case pending, revoked
        case notApplicable = "not_applicable"
        case manual = "manual_required"
    }

    static let supportedPolicy = "readerpod-erasure-v1"
    let policy: String
    let jobID: UUID
    let status: State
    let apple: Apple
    let receipt: String?
    let estimate: Int?

    private enum CodingKeys: String, CodingKey {
        case policy, status
        case jobID = "job_id"
        case apple = "apple_revocation"
        case receipt = "receipt_token"
        case estimate = "estimated_completion_at"
    }

    enum ValidationError: Error { case unverified }

    static func validated(_ body: Data, statusCode: Int, expectedJob: UUID?) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: body)
        guard value.policy == supportedPolicy else { throw ValidationError.unverified }
        if let expectedJob {
            guard statusCode == 200, value.jobID == expectedJob, value.receipt == nil else {
                throw ValidationError.unverified
            }
        } else {
            guard statusCode == 202, value.status == .pending,
                  let capability = value.receipt, (43...128).contains(capability.utf8.count),
                  capability.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
                  let estimate = value.estimate, estimate > 0 else {
                throw ValidationError.unverified
            }
        }
        switch (value.status, value.apple) {
        case (.pending, _), (.completed, .notApplicable), (.completed, .revoked), (.manual, .manual):
            return value
        default:
            throw ValidationError.unverified
        }
    }
}

struct ErasureTicket: Codable, Sendable {
    let job: UUID
    let capability: String
    let estimatedCompletion: Date
    let binding: String
    let endpoint: URL

    static func binding(endpoint: URL, subject: String) -> String {
        let value = Data((endpoint.absoluteString + "\n" + subject).utf8)
        return Data(SHA256.hash(data: value)).base64EncodedString()
    }

    /// A lock is neither a new login nor permission to enumerate device accounts.
    /// Never weaken an invalid or ambiguous lock to a signed-out wildcard query.
    static func lookupBinding(endpoint: URL, subject: String?, lockedOwner: String?) throws -> String? {
        if let lockedOwner {
            guard subject == nil, let digest = Data(base64Encoded: lockedOwner), digest.count == 32,
                  digest.base64EncodedString() == lockedOwner else { throw ErasureTicketStore.Failure.unavailable }
            return lockedOwner
        }
        guard let subject else { return nil } // Signed out, no Apple lock. Only a unique receipt may be used.
        guard !subject.isEmpty else { throw ErasureTicketStore.Failure.unavailable }
        return binding(endpoint: endpoint, subject: subject)
    }

    func matches(endpoint: URL, subject: String?, lockedOwner: String? = nil) -> Bool {
        guard self.endpoint == endpoint else { return false }
        do {
            let expected = try Self.lookupBinding(endpoint: endpoint, subject: subject, lockedOwner: lockedOwner)
            return expected == nil || expected == binding
        } catch {
            return false
        }
    }
}

/// Browsing Account as a guest isn't a request to look for another user's receipt.
/// A signed-out user can explicitly recover a unique device receipt. Authenticated
/// and locked sessions always retain their existing owner-specific binding.
enum ErasureReceiptLookup: Sendable {
    case checking
    case guest
    case absent
    case pending(ErasureTicket)
    case protectedData
    case ambiguous
    case unavailable

    var explanation: String? {
        switch self {
        case .protectedData:
            return "Unlock this device and try again to check your deletion request."
        case .ambiguous:
            return "There’s more than one saved request. Sign in with the account you want to check."
        case .unavailable:
            return "ReaderPod couldn’t read the saved deletion status. Try again or contact support."
        default:
            return nil
        }
    }

    @MainActor static func current(requested: Bool = false) async -> Self {
        await inspect(
            subject: LiveServicesManager.currentUserID,
            lockedOwner: AppleSessionBoundary.shared.lockedOwner,
            requested: requested,
            protectedDataAvailable: { UIApplication.shared.isProtectedDataAvailable },
            read: { try await LiveServicesManager.pendingErasure() }
        )
    }

    @MainActor static func inspect(
        subject: String?, lockedOwner: String?, requested: Bool,
        protectedDataAvailable: @MainActor () -> Bool,
        read: @MainActor () async throws -> ErasureTicket?
    ) async -> Self {
        if subject == nil && lockedOwner == nil && !requested { return .guest }
        guard protectedDataAvailable() else { return .protectedData }
        do {
            guard let receipt = try await read() else {
                return protectedDataAvailable() ? .absent : .protectedData
            }
            guard protectedDataAvailable() else { return .protectedData }
            // The store verifies the configured endpoint. Confirm this is still
            // the binding requested before the suspension point as well.
            if let expected = try ErasureTicket.lookupBinding(
                endpoint: receipt.endpoint, subject: subject, lockedOwner: lockedOwner
            ), receipt.binding != expected { return .unavailable }
            return .pending(receipt)
        } catch ErasureTicketStore.Failure.ambiguous {
            return .ambiguous
        } catch {
            // Missing entitlements, service failures and invalid data are not proof
            // that the device is locked or that no deletion was ever requested.
            return protectedDataAvailable() ? .unavailable : .protectedData
        }
    }
}

/// Device-only, not a login credential. Never store these grants in UserDefaults, URLs or logs.
actor ErasureTicketStore {
    static let shared = ErasureTicketStore()
    private var base: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.readerpod.account.erasure.v1"
        ]
    }

    enum Failure: Error { case unavailable, ambiguous }

    func read(endpoint: URL, subject: String?, lockedOwner: String? = nil) throws -> ErasureTicket? {
        var query = base
        if let account = try ErasureTicket.lookupBinding(endpoint: endpoint, subject: subject, lockedOwner: lockedOwner) {
            query[kSecAttrAccount as String] = account
        } else {
            // Password data cannot be requested with kSecMatchLimitAll. Enumerate only
            // attributes first and never guess an owner on a shared device.
            var lookup = base
            lookup[kSecMatchLimit as String] = kSecMatchLimitAll
            lookup[kSecReturnAttributes as String] = true
            var found: CFTypeRef?
            let status = SecItemCopyMatching(lookup as CFDictionary, &found)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let items = found as? [[String: Any]] else {
                throw Failure.unavailable
            }
            if items.count > 1 { throw Failure.ambiguous }
            guard let account = items.first?[kSecAttrAccount as String] as? String else {
                throw Failure.unavailable
            }
            query[kSecAttrAccount as String] = account
        }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let code = SecItemCopyMatching(query as CFDictionary, &result)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let data = result as? Data else { throw Failure.unavailable }
        let ticket = try JSONDecoder().decode(ErasureTicket.self, from: data)
        guard ticket.matches(endpoint: endpoint, subject: subject, lockedOwner: lockedOwner),
              query[kSecAttrAccount as String] as? String == ticket.binding else {
            throw Failure.unavailable
        }
        return ticket
    }

    func save(_ ticket: ErasureTicket) throws {
        var query = base
        query[kSecAttrAccount as String] = ticket.binding
        var item = query
        let value = try JSONEncoder().encode(ticket)
        item[kSecValueData as String] = value
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let code = SecItemAdd(item as CFDictionary, nil)
        if code == errSecDuplicateItem {
            let attributes: [String: Any] = [kSecValueData as String: value]
            guard SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecSuccess else {
                throw Failure.unavailable
            }
        } else if code != errSecSuccess {
            throw Failure.unavailable
        }
    }

    func forget(_ ticket: ErasureTicket) throws {
        var query = base
        query[kSecAttrAccount as String] = ticket.binding
        let code = SecItemDelete(query as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { throw Failure.unavailable }
    }
}

enum ErasureTransport {
    private static let transport = ResilientHTTPClient(transport: ReaderPodURLSessions.api)

    static func send(_ request: URLRequest, expectedJob: UUID?) async throws -> ErasureResponse {
        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            throw LiveServicesManager.AccountDeletionError.serverErasureFailed(statusCode: nil)
        }
        if confirmsNoErasureStarted(data, response: http, expectedJob: expectedJob) {
            throw LiveServicesManager.AccountDeletionError.erasureDidNotStart
        }
        if expectedJob == nil && (http.statusCode == 401 || http.statusCode == 403) {
            throw LiveServicesManager.AccountDeletionError.missingAuthToken
        }
        do {
            return try ErasureResponse.validated(data, statusCode: http.statusCode, expectedJob: expectedJob)
        } catch {
            throw LiveServicesManager.AccountDeletionError.serverErasureFailed(statusCode: http.statusCode)
        }
    }

    static func confirmsNoErasureStarted(_ data: Data, response: HTTPURLResponse, expectedJob: UUID?) -> Bool {
        struct Hold: Decodable {
            let errorCode: String
            enum CodingKeys: String, CodingKey { case errorCode = "error_code" }
        }
        func parts(_ header: String) -> Set<String> {
            Set((response.value(forHTTPHeaderField: header) ?? "").split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            })
        }
        let controls = parts("Cache-Control")
        guard response.statusCode == 503, expectedJob == nil, data.count <= 1_024,
              controls.contains("private"), controls.contains("no-store"), !controls.contains("public"),
              parts("Vary").contains("authorization"),
              let hold = try? JSONDecoder().decode(Hold.self, from: data) else { return false }
        return hold.errorCode == "account_erasure_unavailable"
    }

}
