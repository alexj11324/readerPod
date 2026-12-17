import Foundation

/// Only a positively verified server receipt permits destructive local account cleanup.
public struct VerifiedAccountErasureReceipt: Sendable {
    public let receiptID: UUID
    public let appleTokenRevoked: Bool
    public let appleManualRevocationRequired: Bool

    public enum ValidationError: Error {
        case unconfirmedCompletion
    }

    private struct WireReceipt: Decodable {
        let receipt_id: UUID
        let erasure_request_id: UUID
        let status: String
        let clerk_deleted: Bool
        let r2_verified_empty: Bool
        let apple_token_revoked: Bool
        let apple_manual_revocation_required: Bool
        let completed_at: String
    }

    public static func validate(statusCode: Int, body: Data) throws -> Self {
        guard statusCode == 200,
              let wire = try? JSONDecoder().decode(WireReceipt.self, from: body),
              wire.status == "completed",
              wire.clerk_deleted, wire.r2_verified_empty,
              !(wire.apple_token_revoked && wire.apple_manual_revocation_required) else {
            throw ValidationError.unconfirmedCompletion
        }
        let date = ISO8601DateFormatter()
        date.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if date.date(from: wire.completed_at) == nil {
            date.formatOptions = [.withInternetDateTime]
            guard date.date(from: wire.completed_at) != nil else {
                throw ValidationError.unconfirmedCompletion
            }
        }
        return Self(
            receiptID: wire.receipt_id,
            appleTokenRevoked: wire.apple_token_revoked,
            appleManualRevocationRequired: wire.apple_manual_revocation_required
        )
    }
}
