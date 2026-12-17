import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Account Erasure Receipt Fail-Closed Validation (#336 / #456)")
struct AccountErasureReceiptTests {
    @Test("Rejects undecodable, empty, or HTML 2xx responses without fabricating completion")
    func rejectsUndecodable2xxPayloads() {
        for payload in [Data(), Data("<html>OK</html>".utf8), Data("{}".utf8), Data("not-json".utf8)] {
            #expect(throws: AccountErasureReceiptValidationError.self) {
                _ = try VerifiedAccountErasureReceipt.decodeAndValidate(from: payload, statusCode: 200)
            }
        }
    }

    @Test("Rejects 200 payload missing receipt_id, completed status, clerk_deleted, or r2_verified_empty")
    func rejectsIncompleteOrUnverifiedFlags() {
        let missingReceipt = Data("""
        {"status":"completed","clerk_deleted":true,"r2_verified_empty":true}
        """.utf8)
        #expect(throws: AccountErasureReceiptValidationError.missingReceiptID) {
            _ = try VerifiedAccountErasureReceipt.decodeAndValidate(from: missingReceipt, statusCode: 200)
        }

        let pendingStatus = Data("""
        {"receipt_id":"rcpt-1","status":"pending","clerk_deleted":true,"r2_verified_empty":true}
        """.utf8)
        #expect(throws: AccountErasureReceiptValidationError.incompleteStatus("pending")) {
            _ = try VerifiedAccountErasureReceipt.decodeAndValidate(from: pendingStatus, statusCode: 200)
        }

        let clerkFalse = Data("""
        {"receipt_id":"rcpt-1","status":"completed","clerk_deleted":false,"r2_verified_empty":true}
        """.utf8)
        #expect(throws: AccountErasureReceiptValidationError.clerkDeletionNotConfirmed) {
            _ = try VerifiedAccountErasureReceipt.decodeAndValidate(from: clerkFalse, statusCode: 200)
        }

        let storageFalse = Data("""
        {"receipt_id":"rcpt-1","status":"completed","clerk_deleted":true,"r2_verified_empty":false}
        """.utf8)
        #expect(throws: AccountErasureReceiptValidationError.storageNotVerifiedEmpty) {
            _ = try VerifiedAccountErasureReceipt.decodeAndValidate(from: storageFalse, statusCode: 200)
        }
    }

    @Test("Accepts strictly verified 200 completion receipt with both positive proofs and receipt ID")
    func acceptsVerifiedCompletionReceipt() throws {
        let valid = Data("""
        {
          "receipt_id": "11111111-2222-3333-4444-555555555555",
          "status": "completed",
          "clerk_deleted": true,
          "r2_verified_empty": true,
          "apple_token_revoked": false,
          "apple_manual_revocation_required": true
        }
        """.utf8)
        let verified = try VerifiedAccountErasureReceipt.decodeAndValidate(from: valid, statusCode: 200)
        #expect(verified.receiptID == "11111111-2222-3333-4444-555555555555")
        #expect(verified.clerkDeleted == true)
        #expect(verified.r2VerifiedEmpty == true)
        #expect(verified.appleTokenRevoked == false)
        #expect(verified.appleManualRevocationRequired == true)
    }

    @Test("Apple linkage is recognized even alongside a different verified provider")
    func recognizesAppleLinkAcrossBothClerkCollections() {
        #expect(VerifiedAccountErasureReceipt.hasAppleLink(
            verifiedProviders: ["oauth_google"], linkedProviders: ["oauth_apple"]
        ))
        #expect(VerifiedAccountErasureReceipt.hasAppleLink(
            verifiedProviders: ["apple"], linkedProviders: []
        ))
        #expect(!VerifiedAccountErasureReceipt.hasAppleLink(
            verifiedProviders: ["oauth_google"], linkedProviders: ["custom_apple", "pineapple"]
        ))
    }

    @Test("Apple revocation is explicitly confirmed or manual guidance, never missing or contradictory")
    func requiresCoherentAppleRevocationStatus() throws {
        func payload(_ apple: String) -> Data {
            Data("""
            {"receipt_id":"rcpt-1","status":"completed","clerk_deleted":true,"r2_verified_empty":true\(apple)}
            """.utf8)
        }
        for flags in ["", #","apple_token_revoked":false"#, #","apple_token_revoked":true,"apple_manual_revocation_required":true"#,
                      #","apple_token_revoked":false,"apple_manual_revocation_required":false"#] {
            #expect(throws: AccountErasureReceiptValidationError.invalidAppleRevocationStatus) {
                _ = try VerifiedAccountErasureReceipt.decodeAndValidate(from: payload(flags), statusCode: 200)
            }
        }
        let revoked = try VerifiedAccountErasureReceipt.decodeAndValidate(
            from: payload(#","apple_token_revoked":true,"apple_manual_revocation_required":false"#), statusCode: 200
        )
        #expect(revoked.appleTokenRevoked)
        #expect(!revoked.appleManualRevocationRequired)
    }
}
