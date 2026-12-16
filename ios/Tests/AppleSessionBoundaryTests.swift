import AuthenticationServices
import Foundation
import Testing
@testable import ReaderPod

@MainActor
@Suite("Apple-origin session boundaries")
struct AppleSessionBoundaryTests {
    private typealias Gate = AppleSessionBoundary
    private typealias Scope = Gate.Scope

    private let original = Scope(owner: "digest-A", session: "session-A", appleID: "provider-A")
    private let next = Scope(owner: "digest-A", session: "session-B", appleID: "provider-A")
    private let other = Scope(owner: "digest-B", session: "session-C", appleID: "provider-B")
    private let suite = "app.readerpod.boundary.tests." + UUID().uuidString

    @Test("Only a reliable revoked result is conclusive")
    func state() {
        #expect(Gate.didRevoke(.revoked, error: nil))
        #expect(!Gate.didRevoke(.revoked, error: URLError(.timedOut)))
        for state in [ASAuthorizationAppleIDProvider.CredentialState.notFound, .authorized, .transferred] {
            #expect(!Gate.didRevoke(state, error: nil))
        }
    }

    @Test("Only one explicit verified Apple identity qualifies")
    func provider() {
        #expect(Scope.uniqueAppleID([("oauth_google", "g"), ("oauth_apple", "a")]) == "a")
        #expect(Scope.uniqueAppleID([("apple", "a"), ("oauth_apple", "b")]) == nil)
        #expect(Scope.uniqueAppleID([("apple", " ")]) == nil)
        #expect(Scope.uniqueAppleID([("oauth_google", "apple")]) == nil)
    }

    @Test("Do not probe linked accounts, stale login results, missing credentials or switched identities")
    func unrelated() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = Gate(defaults: defaults)
        var lookups = 0
        func check(_ scope: Scope?) async {
            await gate.recheck(current: { scope }, confirmedRevoked: { _ in
                lookups += 1
                return true
            }, invalidate: { _ in Issue.record("Unexpected invalidation") })
        }
        await check(original)
        gate.recordAppleSignIn(createdSession: next.session, current: original)
        await check(original)
        gate.recordAppleSignIn(createdSession: original.session, current: original)
        await check(next)
        await check(other)
        await check(nil)
        await check(Scope(owner: original.owner, session: original.session, appleID: nil))
        await check(Scope(owner: original.owner, session: original.session, appleID: "provider-B"))
        gate.forgetActiveOrigin()
        await check(original)
        #expect(lookups == 0)
        #expect(!gate.locked)
    }

    @Test("No action on inconclusive checks or an account change during verification")
    func stale() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = Gate(defaults: defaults)
        gate.recordAppleSignIn(createdSession: original.session, current: original)
        var current = original
        await gate.recheck(current: { current }, confirmedRevoked: { id in
            #expect(id == original.appleID)
            return false
        }, invalidate: { _ in Issue.record("Inconclusive result") })
        await gate.recheck(current: { current }, confirmedRevoked: { _ in
            current = other
            return true
        }, invalidate: { _ in Issue.record("Account changed") })
        #expect(!gate.locked)
    }

    @Test("Revoke once, mask immediately across launch, restore only a new same-owner login")
    func recovery() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = Gate(defaults: defaults)
        gate.recordAppleSignIn(createdSession: original.session, current: original)
        var actions = 0
        for _ in 0..<2 {
            await gate.recheck(current: { original }, confirmedRevoked: { $0 == original.appleID }) { scope in
                #expect(scope == original)
                #expect(gate.locked)
                #expect(!gate.recover(afterSignIn: next, erasure: .absent))
                actions += 1
            }
        }
        #expect(actions == 1)
        let saved = try #require(defaults.data(forKey: "readerpod.apple.origin.v1"))
        let json = String(decoding: saved, as: UTF8.self)
        #expect(!json.contains("provider-A"))
        #expect(!json.contains("session-A"))
        let restored = Gate(defaults: defaults)
        restored.forgetActiveOrigin()
        restored.recordAppleSignIn(createdSession: other.session, current: other)
        #expect(restored.lockedOwner == original.owner)
        #expect(!restored.recover(afterSignIn: nil, erasure: .absent))
        #expect(!restored.recover(afterSignIn: other, erasure: .absent))
        #expect(!restored.recover(afterSignIn: original, erasure: .absent))
        restored.recordAppleSignIn(createdSession: next.session, current: next)
        #expect(restored.locked) // Provider completion alone cannot bypass recovery.
        let receipt = ErasureTicket(
            job: UUID(), capability: "fixture", estimatedCompletion: .distantFuture, binding: original.owner,
            endpoint: try #require(URL(string: "https://readerpod.invalid/v1/erase"))
        )
        #expect(!restored.recover(afterSignIn: next, erasure: .pending(receipt), appleOrigin: true))
        #expect(!restored.recover(afterSignIn: next, erasure: .unavailable))
        #expect(!restored.recover(afterSignIn: next, erasure: .protectedData))
        #expect(restored.locked)
        #expect(restored.recover(afterSignIn: next, erasure: .absent, appleOrigin: true))
        #expect(!Gate(defaults: defaults).locked)
        await restored.recheck(current: { next }, confirmedRevoked: { _ in true }, invalidate: { _ in })
        #expect(restored.lockedOwner == original.owner) // Fresh Apple provenance retained.
    }

    @Test("A revoked session resolves only its device receipt, never another signed-out owner")
    func targetedTicket() throws {
        let endpoint = try #require(URL(string: "https://readerpod.invalid/v1/erase"))
        let a = ErasureTicket.binding(endpoint: endpoint, subject: "synthetic-first")
        let b = ErasureTicket.binding(endpoint: endpoint, subject: "synthetic-second")
        let ticket = ErasureTicket(
            job: UUID(), capability: "fixture", estimatedCompletion: .distantFuture, binding: a, endpoint: endpoint
        )
        let selected = try ErasureTicket.lookupBinding(endpoint: endpoint, subject: nil, lockedOwner: a)
        #expect(selected == a)
        #expect(ticket.matches(endpoint: endpoint, subject: nil, lockedOwner: a))
        #expect(!ticket.matches(endpoint: endpoint, subject: nil, lockedOwner: b))
        #expect(!ticket.matches(endpoint: endpoint, subject: "synthetic-first", lockedOwner: a))
        #expect(!ticket.matches(endpoint: endpoint.appendingPathComponent("other"), subject: nil, lockedOwner: a))
        #expect(ticket.matches(endpoint: endpoint, subject: "synthetic-first"))
        #expect(!ticket.matches(endpoint: endpoint, subject: "synthetic-second"))
        for ambiguous in ["", "invalid", Data(repeating: 0, count: 17).base64EncodedString()] {
            #expect(throws: ErasureTicketStore.Failure.self) {
                _ = try ErasureTicket.lookupBinding(endpoint: endpoint, subject: nil, lockedOwner: ambiguous)
            }
        }
    }

    @Test("Lock survives delayed server deletion, relaunch, stale callbacks and a failed status check")
    func delayedReceipt() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let endpoint = try #require(URL(string: "https://readerpod.invalid/v1/erase"))
        let owner = ErasureTicket.binding(endpoint: endpoint, subject: "synthetic-first")
        let lease = Scope(owner: owner, session: "synthetic-session", appleID: "synthetic-apple")
        let gate = Gate(defaults: defaults)
        gate.recordAppleSignIn(createdSession: lease.session, current: lease)
        await gate.recheck(current: { lease }, confirmedRevoked: { _ in true }, invalidate: { _ in })
        let restored = Gate(defaults: defaults)
        let ticket = ErasureTicket(
            job: UUID(), capability: "fixture", estimatedCompletion: .distantFuture, binding: owner, endpoint: endpoint
        )
        let stale = ErasureTicket(
            job: UUID(), capability: "superseded", estimatedCompletion: .distantFuture, binding: owner, endpoint: endpoint
        )
        #expect(LockedErasureStatus(ticket, owner: nil) == nil)
        #expect(LockedErasureStatus(ticket, owner: other.owner) == nil)
        for terminal in [ErasureResponse.State.completed, .manual] {
            var status = try #require(LockedErasureStatus(ticket, owner: restored.lockedOwner))
            status.receive(terminal, for: ticket, owner: nil)
            status.receive(terminal, for: stale, owner: restored.lockedOwner)
            #expect(status.state == nil)
            status.receive(.pending, for: ticket, owner: restored.lockedOwner)
            status.receive(nil, for: ticket, owner: restored.lockedOwner)
            #expect(!status.confirmed)
            #expect(status.verificationFailed)
            status.receive(terminal, for: ticket, owner: restored.lockedOwner)
            #expect(status.confirmed)
            #expect(!status.verificationFailed)
            status.receive(.pending, for: ticket, owner: restored.lockedOwner)
            #expect(status.state == terminal)
            #expect(restored.locked)
            #expect(Gate(defaults: defaults).lockedOwner == owner)
        }
    }
}
