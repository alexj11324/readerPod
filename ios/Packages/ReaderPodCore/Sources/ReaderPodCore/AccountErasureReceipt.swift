import Foundation

// MARK: - Strict Account Erasure Receipt Validator (Issue #336 / #456)

public enum AccountErasureReceiptValidationError: Error, Equatable, Sendable {
    case nonSuccessStatus(Int)
    case undecodablePayload
    case incompleteStatus(String?)
    case missingReceiptID
    case clerkDeletionNotConfirmed
    case storageNotVerifiedEmpty
    case unboundCompletion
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
        let erasure_request_id: UUID?
        let completed_at: String?
        let status: String?
        let clerk_deleted: Bool?
        let r2_verified_empty: Bool?
        let apple_token_revoked: Bool?
        let apple_manual_revocation_required: Bool?
    }

    public static func decodeAndValidate(
        from data: Data,
        statusCode: Int,
        expectedRequestID: UUID? = nil
    ) throws -> VerifiedAccountErasureReceipt {
        guard statusCode == 200 else {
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
        if let expectedRequestID {
            let clock = ISO8601DateFormatter()
            clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let completedAt = raw.completed_at ?? ""
            let timestampValid = clock.date(from: completedAt) != nil
            clock.formatOptions = [.withInternetDateTime]
            guard UUID(uuidString: receiptID) != nil,
                  raw.erasure_request_id == expectedRequestID,
                  timestampValid || clock.date(from: completedAt) != nil else {
                throw AccountErasureReceiptValidationError.unboundCompletion
            }
        }
        let appleRevoked = raw.apple_token_revoked == true
        let manualRequired = raw.apple_manual_revocation_required ?? !appleRevoked
        return VerifiedAccountErasureReceipt(
            receiptID: receiptID,
            clerkDeleted: true,
            r2VerifiedEmpty: true,
            appleTokenRevoked: appleRevoked,
            appleManualRevocationRequired: manualRequired
        )
    }
}
