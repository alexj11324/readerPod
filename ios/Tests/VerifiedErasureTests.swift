import Foundation
import Testing
@testable import ReaderPod

@Suite("Verified erasure status and device binding")
struct VerifiedErasureTests {
    private let job = UUID()

    private func data(_ state: String, _ apple: String, ticket: Bool = false) throws -> Data {
        var value: [String: Any] = [
            "job_id": job.uuidString, "policy": "readerpod-erasure-v1",
            "status": state, "apple_revocation": apple
        ]
        if ticket {
            value["receipt_token"] = String(repeating: "x", count: 64)
            value["estimated_completion_at"] = 1_900_000_000
        }
        return try JSONSerialization.data(withJSONObject: value)
    }

    @Test("202 admits a pending request, never deletion")
    func admission() throws {
        let pending = try data("pending", "pending", ticket: true)
        #expect(try ErasureResponse.validated(pending, statusCode: 202, expectedJob: nil).status == .pending)
        for invalid in [Data(), try data("completed", "revoked", ticket: true), try data("pending", "pending")] {
            #expect(throws: (any Error).self) {
                _ = try ErasureResponse.validated(invalid, statusCode: 202, expectedJob: nil)
            }
        }
    }

    @Test("Only the accepted job with coherent provider evidence can finish")
    func receipt() throws {
        for (status, apple) in [("completed", "revoked"), ("completed", "not_applicable"),
                                ("apple_manual_step_required", "manual_required")] {
            let body = try data(status, apple)
            #expect(try ErasureResponse.validated(body, statusCode: 200, expectedJob: job).status.rawValue == status)
            #expect(throws: (any Error).self) {
                _ = try ErasureResponse.validated(body, statusCode: 200, expectedJob: UUID())
            }
        }
        for invalid in [try data("completed", "pending"), try data("completed", "manual_required"),
                        try data("apple_manual_step_required", "revoked"), try data("completed", "revoked", ticket: true)] {
            #expect(throws: (any Error).self) {
                _ = try ErasureResponse.validated(invalid, statusCode: 200, expectedJob: job)
            }
        }
    }

    @Test("Verified server deletion does not imply local erasure, and pending cannot confirm either")
    func confirmationMessage() throws {
        typealias State = ErasureResponse.State
        #expect(State.pending.confirmationMessage(deviceCleanup: .notFullyVerified) == nil)
        let signed = try #require(State.completed.confirmationMessage(deviceCleanup: .notFullyVerified))
        #expect(signed.contains("confirmed your account deletion"))
        #expect(signed.contains("was not verified"))
        #expect(!signed.contains("account and data were deleted"))
        #expect(!signed.contains("Remove ReaderPod’s Apple access"))
        let signedOut = try #require(State.completed.confirmationMessage(deviceCleanup: .notAttempted))
        #expect(signedOut.contains("did not clear files"))
        let manual = try #require(State.manual.confirmationMessage(deviceCleanup: .interrupted))
        #expect(manual.contains("confirmed your account deletion"))
        #expect(manual.contains("did not finish"))
        #expect(manual.contains("Remove ReaderPod’s Apple access"))
        #expect(manual.contains("subscription must be canceled separately"))
    }

    @Test("A ticket cannot be reused for a different account or endpoint")
    func binding() throws {
        let endpoint = try #require(URL(string: "https://reader.invalid/v1/sync/account/erasure-requests"))
        let ticket = ErasureTicket(
            job: job, capability: "", estimatedCompletion: Date(),
            binding: ErasureTicket.binding(endpoint: endpoint, subject: "test-owner"), endpoint: endpoint
        )
        #expect(ticket.matches(endpoint: endpoint, subject: "test-owner"))
        #expect(ticket.matches(endpoint: endpoint, subject: nil))
        #expect(!ticket.matches(endpoint: endpoint, subject: "different-owner"))
        #expect(!ticket.matches(endpoint: endpoint.appendingPathComponent("other"), subject: "test-owner"))
    }

    @MainActor @Test("A guest opening Account twice never requests device-wide receipt access")
    func guestIsNotARecoveryRequest() async {
        var reads = 0
        for _ in 0..<2 {
            let result = await ErasureReceiptLookup.inspect(
                subject: nil, lockedOwner: nil, requested: false, protectedDataAvailable: { true }
            ) {
                reads += 1
                throw ErasureTicketStore.Failure.unavailable
            }
            guard case .guest = result else { Issue.record("An unrelated guest must stay a guest"); return }
            #expect(result.explanation == nil)
        }
        #expect(reads == 0)
    }

    @MainActor @Test("An absent receipt, a protected device and a storage error are different states")
    func accessStates() async {
        var reads = 0
        let absent = await ErasureReceiptLookup.inspect(
            subject: nil, lockedOwner: nil, requested: true, protectedDataAvailable: { true }
        ) { reads += 1; return nil }
        guard case .absent = absent else { Issue.record("No receipt must be an ordinary empty state"); return }
        let protected = await ErasureReceiptLookup.inspect(
            subject: "local-fixture", lockedOwner: nil, requested: false, protectedDataAvailable: { false }
        ) { reads += 1; return nil }
        guard case .protectedData = protected else { Issue.record("Device lock was missed"); return }
        #expect(reads == 1)
        let failed = await ErasureReceiptLookup.inspect(
            subject: "local-fixture", lockedOwner: nil, requested: false, protectedDataAvailable: { true }
        ) { throw ErasureTicketStore.Failure.unavailable }
        guard case .unavailable = failed else { Issue.record("Storage failure cannot mean no ticket"); return }
        #expect(failed.explanation != protected.explanation)
        let multiple = await ErasureReceiptLookup.inspect(
            subject: nil, lockedOwner: nil, requested: true, protectedDataAvailable: { true }
        ) { throw ErasureTicketStore.Failure.ambiguous }
        guard case .ambiguous = multiple else { Issue.record("Never guess the owner"); return }
    }

    @MainActor @Test("Apple lock checks only the same owner's receipt and respects a device lock during lookup")
    func limitedReceiptRecovery() async throws {
        let endpoint = try #require(URL(string: "https://reader.invalid/v1/sync/account/erasure-requests"))
        let fixture = ErasureTicket(
            job: UUID(), capability: "fixture", estimatedCompletion: Date(),
            binding: ErasureTicket.binding(endpoint: endpoint, subject: "first"), endpoint: endpoint
        )
        let pending = await ErasureReceiptLookup.inspect(
            subject: nil, lockedOwner: fixture.binding, requested: false, protectedDataAvailable: { true }
        ) { fixture }
        guard case let .pending(found) = pending else { Issue.record("Receipt recovery was lost"); return }
        #expect(found.job == fixture.job)
        let other = await ErasureReceiptLookup.inspect(
            subject: "other", lockedOwner: nil, requested: false, protectedDataAvailable: { true }
        ) { fixture }
        guard case .unavailable = other else { Issue.record("A different owner cannot see this receipt"); return }
        var unlocked = true
        let raced = await ErasureReceiptLookup.inspect(
            subject: "first", lockedOwner: nil, requested: false, protectedDataAvailable: { unlocked }
        ) { unlocked = false; return fixture }
        guard case .protectedData = raced else { Issue.record("Do not show receipt after device locks"); return }
    }

    @MainActor @Test("Account exposes deletion only for a signed owner, never on guest entry or a storage error")
    func accountEntry() async {
        let guest = await ErasureReceiptLookup.inspect(
            subject: nil, lockedOwner: nil, requested: false, protectedDataAvailable: { true }
        ) { Issue.record("Guest entry must not read the keychain"); return nil }
        guard case .inspectSaved = guest.accountAction(isSignedIn: false) else {
            Issue.record("Guest entry must be an explicit recovery option"); return
        }
        let signed = await ErasureReceiptLookup.inspect(
            subject: "owner-A", lockedOwner: nil, requested: false, protectedDataAvailable: { true }
        ) { nil }
        guard case .requestDeletion = signed.accountAction(isSignedIn: true) else {
            Issue.record("A verified signed owner must be able to start deletion in Account"); return
        }
        guard case .noSaved = signed.accountAction(isSignedIn: false) else {
            Issue.record("Signing out must remove destructive admission"); return
        }
        for state in [ErasureReceiptLookup.protectedData, .unavailable, .ambiguous] {
            guard case .blocked(let reason) = state.accountAction(isSignedIn: true) else {
                Issue.record("Failed access cannot imply absence or authorize a new request"); return
            }
            #expect(!reason.isEmpty)
        }
    }

    @MainActor @Test("Restored pending state stays job-bound until server confirmation, including the Apple manual step")
    func signedOwnerReceiptLifecycle() async throws {
        let endpoint = try #require(URL(string: "https://reader.invalid/v1/sync/account/erasure-requests"))
        let admission = try ErasureResponse.validated(
            data("pending", "pending", ticket: true), statusCode: 202, expectedJob: nil
        )
        let receipt = try #require(admission.receipt)
        let estimate = try #require(admission.estimate)
        let initial = ErasureTicket(
            job: admission.jobID, capability: receipt,
            estimatedCompletion: Date(timeIntervalSince1970: TimeInterval(estimate)),
            binding: ErasureTicket.binding(endpoint: endpoint, subject: "owner-A"), endpoint: endpoint
        )
        let persisted = try JSONEncoder().encode(initial)
        let reopened = await ErasureReceiptLookup.inspect(
            subject: "owner-A", lockedOwner: nil, requested: false, protectedDataAvailable: { true }
        ) { try JSONDecoder().decode(ErasureTicket.self, from: persisted) }
        guard case let .pending(ticket) = reopened.accountAction(isSignedIn: true) else {
            Issue.record("Opening Account again must restore the pending job instead of a delete button"); return
        }
        #expect(ticket.job == job)
        #expect(ticket.estimatedCompletion == initial.estimatedCompletion)
        let wrong = await ErasureReceiptLookup.inspect(
            subject: "owner-B", lockedOwner: nil, requested: false, protectedDataAvailable: { true }
        ) { ticket }
        guard case .blocked = wrong.accountAction(isSignedIn: true) else {
            Issue.record("A different account cannot see a deletion receipt"); return
        }
        let status = try ErasureResponse.validated(data("pending", "pending"), statusCode: 200, expectedJob: ticket.job)
        #expect(status.status == .pending)
        let completed = try ErasureResponse.validated(data("completed", "revoked"), statusCode: 200, expectedJob: ticket.job)
        #expect(completed.status == .completed)
        #expect(completed.apple == .revoked)
        let manual = try ErasureResponse.validated(
            data("apple_manual_step_required", "manual_required"), statusCode: 200, expectedJob: ticket.job
        )
        #expect(manual.status == .manual)
        #expect(manual.apple == .manual)
        #expect(throws: (any Error).self) {
            _ = try ErasureResponse.validated(data("completed", "pending"), statusCode: 200, expectedJob: ticket.job)
        }
        #expect(throws: (any Error).self) {
            _ = try ErasureResponse.validated(data("completed", "revoked"), statusCode: 200, expectedJob: UUID())
        }
    }
}


@MainActor @Test func authenticatedErasureHoldMeansNoJobAndNotAnExpiredSession() throws {
    let url = try #require(URL(string: "https://fixture.invalid/v1/sync/account/erasure-requests"))
    let body = Data(#"{"error_code":"account_erasure_unavailable","message":"Account deletion is currently unavailable."}"#.utf8)
    let exact = try #require(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: [
        "Vary": "Authorization", "Cache-Control": "private, no-store"
    ]))
    let unknown = try #require(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: [
        "Cache-Control": "private, no-store"
    ]))
    #expect(ErasureTransport.confirmsNoErasureStarted(body, response: exact, expectedJob: nil))
    #expect(!ErasureTransport.confirmsNoErasureStarted(body, response: exact, expectedJob: UUID()))
    #expect(!ErasureTransport.confirmsNoErasureStarted(Data("{}".utf8), response: exact, expectedJob: nil))
    #expect(!ErasureTransport.confirmsNoErasureStarted(body, response: unknown, expectedJob: nil))
    let presentation = LiveServicesManager.classifyAccountMutationError(
        LiveServicesManager.AccountDeletionError.erasureDidNotStart, defaultTitle: "Deletion Not Confirmed"
    )
    #expect(presentation.title == "Deletion Unavailable")
    #expect(presentation.message.contains("did not start"))
    #expect(presentation.recovery == .retry)
}
