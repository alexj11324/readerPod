import Foundation

// MARK: - Strict Account Erasure Receipt Validator (Issue #336 / #456)

public enum AccountErasureReceiptValidationError: Error, Equatable, Sendable {
    case nonSuccessStatus(Int)
    case undecodablePayload
    case incompleteStatus(String?)
    case missingReceiptID
    case clerkDeletionNotConfirmed
    case storageNotVerifiedEmpty
    case invalidAppleRevocationStatus
}

/// Verified server completion proof for permanent account erasure.
///
/// Fail-closed contract: the client MUST NEVER fabricate completion on an undecodable 2xx
/// response or treat partial/unverified deletion flags as success.
public struct VerifiedAccountErasureReceipt: Equatable, Sendable {
    public let receiptID: String
    public let clerkDeleted: Bool
    public let r2VerifiedEmpty: Bool
    public let appleTokenRevoked: Bool
    public let appleManualRevocationRequired: Bool

    private struct RawDTO: Decodable {
        let receipt_id: String?
        let status: String?
        let clerk_deleted: Bool?
        let r2_verified_empty: Bool?
        let apple_token_revoked: Bool?
        let apple_manual_revocation_required: Bool?
    }

    public static func hasAppleLink(verifiedProviders: [String], linkedProviders: [String]) -> Bool {
        (verifiedProviders + linkedProviders).contains {
            let provider = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return provider == "apple" || provider == "oauth_apple"
        }
    }

    public static func decodeAndValidate(
        from data: Data,
        statusCode: Int
    ) throws -> VerifiedAccountErasureReceipt {
        guard (200...299).contains(statusCode) else {
            throw AccountErasureReceiptValidationError.nonSuccessStatus(statusCode)
        }
        guard !data.isEmpty,
              let raw = try? JSONDecoder().decode(RawDTO.self, from: data) else {
            throw AccountErasureReceiptValidationError.undecodablePayload
        }
        guard raw.status == "completed" else {
            throw AccountErasureReceiptValidationError.incompleteStatus(raw.status)
        }
        guard let receiptID = raw.receipt_id?.trimmingCharacters(in: .whitespacesAndNewlines),
              !receiptID.isEmpty else {
            throw AccountErasureReceiptValidationError.missingReceiptID
        }
        guard raw.clerk_deleted == true else {
            throw AccountErasureReceiptValidationError.clerkDeletionNotConfirmed
        }
        guard raw.r2_verified_empty == true else {
            throw AccountErasureReceiptValidationError.storageNotVerifiedEmpty
        }
        guard let appleRevoked = raw.apple_token_revoked,
              let manualRequired = raw.apple_manual_revocation_required,
              appleRevoked != manualRequired else {
            throw AccountErasureReceiptValidationError.invalidAppleRevocationStatus
        }
        return VerifiedAccountErasureReceipt(
            receiptID: receiptID,
            clerkDeleted: true,
            r2VerifiedEmpty: true,
            appleTokenRevoked: appleRevoked,
            appleManualRevocationRequired: manualRequired
        )
    }
}
