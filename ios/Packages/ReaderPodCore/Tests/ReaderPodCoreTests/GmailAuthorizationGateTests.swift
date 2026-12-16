import Foundation
import Testing
@testable import ReaderPodCore

@MainActor
@Suite("Only an active, exact Google newsletter sign-in may accept its callback")
struct GmailAuthorizationGateTests {
    private let scope = LibraryScope.account("synthetic-a")
    private let epoch = UUID()
    private let nonce = "rp_gmail_abcdefabcdefabcdefabcdefabcdefab"
    private let now = ContinuousClock.now

    private var challenge: String {
        "https://accounts.google.com/o/oauth2/v2/auth?response_type=code&state=" + nonce
    }
    private var grant: String {
        "readerpod://oauth/gmail?state=" + nonce + "&access_token=synthetic&refresh_token=fixture&expires_in=3600"
    }

    private func begin(_ gate: GmailAuthorizationGate) throws -> UUID {
        let id = gate.begin(owner: scope, epoch: epoch, now: now)
        let url = try #require(URL(string: challenge))
        #expect(gate.prepare(id, authorizationURL: url, owner: scope, epoch: epoch, now: now))
        return id
    }

    @Test func noActiveFlowAndRetiredProvidersNeverReachStorageOrNetworking() throws {
        let gate = GmailAuthorizationGate()
        let valid = try #require(URL(string: grant))
        #expect(gate.receive(valid, from: .browser, owner: scope, epoch: epoch) == nil)
        let id = try begin(gate)
        #expect(gate.useBrowser(id, owner: scope, epoch: epoch))
        var writes = 0, lookups = 0
        let invalid = [
            "readerpod://notion", "readerpod://kindle", "readerpod://oauth",
            "readerpod://screen/notion_sync", "readerpod://debug/kindle_sync",
            "readerpod://oauth/notion", "readerpod://oauth/kindle", "readerpod://oauth/gmail/other",
            "readerpod://oauth/gmail/", "https://oauth/gmail", "readerpod://oauth:443/gmail"
        ].map { grant.replacingOccurrences(of: "readerpod://oauth/gmail", with: $0) } + [
            grant + "&provider=notion", grant + "&provider=kindle", grant + "&state=" + nonce,
            grant + "&access_token=other", grant + "&error=declined", grant + "#extra",
            grant.replacingOccurrences(of: nonce, with: "wrong"),
            grant.replacingOccurrences(of: "3600", with: "inf"),
            grant.replacingOccurrences(of: "access_token", with: "code")
        ]
        for raw in invalid {
            let url = try #require(URL(string: raw))
            #expect(ShareHandoff(url: url) == nil)
            if let receipt = gate.receive(url, from: .browser, owner: scope, epoch: epoch),
               case .connected = receipt.receipt {
                writes += 1
                lookups += 1
            }
        }
        #expect(writes == 0 && lookups == 0)
        let accepted = try #require(gate.receive(valid, from: .browser, owner: scope, epoch: epoch))
        guard case .connected(let token) = accepted.receipt else {
            Issue.record("Exact Safari return was not honored")
            return
        }
        #expect(token.expiresIn == 3600 && token.refreshToken == "fixture")
        #expect(gate.receive(valid, from: .browser, owner: scope, epoch: epoch) == nil)
        #expect(!gate.useBrowser(id, owner: scope, epoch: epoch))
    }

    @Test func callbackUsesOnlyItsOwnLiveSessionAndOwner() throws {
        let gate = GmailAuthorizationGate()
        let id = try begin(gate)
        let url = try #require(URL(string: grant))
        #expect(gate.receive(url, from: .browser, owner: scope, epoch: epoch) == nil)
        #expect(gate.receive(url, from: .system(UUID()), owner: scope, epoch: epoch) == nil)
        #expect(gate.receive(url, from: .system(id), owner: .device, epoch: epoch) == nil)
        #expect(gate.receive(url, from: .system(id), owner: .account("synthetic-b"), epoch: epoch) == nil)
        #expect(gate.receive(url, from: .system(id), owner: scope, epoch: UUID()) == nil)
        #expect(gate.receive(url, from: .system(id), owner: scope, epoch: epoch,
                             now: now.advanced(by: .seconds(601))) == nil)
        let accepted = try #require(gate.receive(url, from: .system(id), owner: scope, epoch: epoch))
        #expect(accepted.operation == id)
        #expect(gate.receive(url, from: .system(id), owner: scope, epoch: epoch) == nil)
        let replacement = try begin(gate)
        #expect(!gate.isCurrent(id, owner: scope, epoch: epoch))
        #expect(gate.receive(url, from: .system(id), owner: scope, epoch: epoch) == nil)
        gate.cancel(replacement)
        #expect(gate.receive(url, from: .system(replacement), owner: scope, epoch: epoch) == nil)
    }

    @Test func cannotCreateAChallengeFromAnUnknownDestinationOrMissingState() throws {
        let gate = GmailAuthorizationGate()
        let invalid = [challenge.replacingOccurrences(of: "accounts.google.com", with: "invalid.example"),
                       challenge.replacingOccurrences(of: nonce, with: ""),
                       challenge + "&state=duplicate",
                       challenge.replacingOccurrences(of: "https://", with: "http://")]
        for raw in invalid {
            let id = gate.begin(owner: scope, epoch: epoch)
            let url = try #require(URL(string: raw))
            #expect(!gate.prepare(id, authorizationURL: url, owner: scope, epoch: epoch))
            #expect(!gate.useBrowser(id, owner: scope, epoch: epoch))
        }
        let id = try begin(gate)
        let denied = try #require(URL(string: "readerpod://oauth/gmail?state=" + nonce + "&error=denied"))
        let result = try #require(gate.receive(denied, from: .system(id), owner: scope, epoch: epoch))
        guard case .denied = result.receipt else { Issue.record("Rejection became a grant"); return }
        let url = try #require(URL(string: grant))
        #expect(gate.receive(url, from: .system(id), owner: scope, epoch: epoch) == nil)
    }
}
