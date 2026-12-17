import Foundation
import XCTest
@testable import ReaderPodCore

final class VerifiedAccountErasureReceiptTests: XCTestCase {
    private var complete: [String: Any] {
        [
            "receipt_id": "12345678-1234-1234-1234-123456789abc",
            "erasure_request_id": "22345678-1234-1234-1234-123456789abc",
            "status": "completed",
            "clerk_deleted": true,
            "r2_verified_empty": true,
            "apple_token_revoked": false,
            "apple_manual_revocation_required": true,
            "completed_at": "2026-12-17T02:48:01.083Z"
        ]
    }

    func testCompleteReceiptSeparatesManualAppleInstructionsFromRevocation() throws {
        let receipt = try VerifiedAccountErasureReceipt.validate(
            statusCode: 200, body: JSONSerialization.data(withJSONObject: complete)
        )
        XCTAssertEqual(receipt.receiptID.uuidString.lowercased(), complete["receipt_id"] as? String)
        XCTAssertFalse(receipt.appleTokenRevoked)
        XCTAssertTrue(receipt.appleManualRevocationRequired)

        var revoked = complete
        revoked["apple_token_revoked"] = true
        revoked["apple_manual_revocation_required"] = false
        XCTAssertTrue(try VerifiedAccountErasureReceipt.validate(
            statusCode: 200, body: JSONSerialization.data(withJSONObject: revoked)
        ).appleTokenRevoked)
    }

    func testInvalidPartialAndNonAuthoritativeResponsesNeverConfirmDeletion() throws {
        for code in [201, 202, 204, 401, 403, 404, 409, 502, 503] {
            XCTAssertThrowsError(try VerifiedAccountErasureReceipt.validate(
                statusCode: code, body: JSONSerialization.data(withJSONObject: complete)
            ))
        }
        for body in [Data(), Data("not JSON".utf8), Data("{}".utf8)] {
            XCTAssertThrowsError(try VerifiedAccountErasureReceipt.validate(statusCode: 200, body: body))
        }
        let changes: [(String, Any?)] = [
            ("status", "pending"), ("status", "failed"), ("receipt_id", nil),
            ("receipt_id", "not-a-uuid"), ("erasure_request_id", nil),
            ("clerk_deleted", false), ("r2_verified_empty", false),
            ("completed_at", "invalid"), ("apple_token_revoked", true)
        ]
        for (key, value) in changes {
            var invalid = complete
            invalid[key] = value
            XCTAssertThrowsError(try VerifiedAccountErasureReceipt.validate(
                statusCode: 200, body: JSONSerialization.data(withJSONObject: invalid)
            ), key)
        }
    }
}
