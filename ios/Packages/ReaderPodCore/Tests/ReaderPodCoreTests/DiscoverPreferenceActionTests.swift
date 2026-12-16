import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Discover command receipts")
struct DiscoverPreferenceActionTests {
    typealias Action = DiscoverPreferenceAction
    typealias Version = DiscoverPreferenceVersion
    let url = "https://journal-000.example.org/article"
    let empty = "00000000-0000-0000-0000-000000000000"
    let fresh = "00000000-0000-4000-8000-000000000010"
    typealias JSON = [String: Any]

    private func version() throws -> Version {
        try #require(Version.verified(Data("""
        {"policy":"owner-preferences-v1","reset_epoch":"\(empty)","revision":0}
        """.utf8)))
    }

    private func receipt(_ a: Action, overriding values: JSON = [:]) throws -> Data {
        let first = a.intent == .resetDismissals ? fresh : empty
        let reply: JSON = [
            "policy":"owner-preferences-v1","outcome":"applied","command_id":a.id.uuidString.lowercased(),
            "applied_revision":a.expected.revision + 1,"current_revision":a.expected.revision + 1,
            "applied_reset_epoch":first,"current_reset_epoch":first
        ]
        return try JSONSerialization.data(withJSONObject: reply.merging(values) { _, replacement in replacement })
    }

    @Test func strictHideUndoAndResetOnOneLease() throws {
        let base = try version()
        let hide = try #require(Action.hide(canonicalURL: url, expected: base))
        let wire = try #require(JSONSerialization.jsonObject(with: hide.body) as? JSON)
        #expect(Set(wire.keys) == ["command_id", "expected_reset_epoch", "expected_revision", "command"])
        #expect(wire["command_id"] as? String == hide.id.uuidString.lowercased())
        let payload = try #require(wire["command"] as? [String:String])
        #expect(payload == ["action":"hide","url_sha256":hide.urlDigest!])
        #expect(!String(decoding:hide.body, as:UTF8.self).contains(url))
        #expect(hide.undo(at: base) == nil)
        guard case .committed(let next) = hide.verify(try receipt(hide)) else { Issue.record("Hide refused"); return }
        let undo = try #require(hide.undo(at: next))
        let undoEnvelope = try #require(JSONSerialization.jsonObject(with:undo.body) as? JSON)
        let undoPayload = try #require(undoEnvelope["command"] as? [String:String])
        #expect(undoPayload["hide_command_id"] == hide.id.uuidString.lowercased())
        #expect(undoPayload["action"] == "undo_hide")
        #expect(undoPayload["url_sha256"] == payload["url_sha256"])
        guard case .committed(let confirmed) = undo.verify(try receipt(undo)) else { Issue.record("Undo refused"); return }
        let reset = try #require(Action.resetDismissals(expected: confirmed))
        let resetEnvelope = try #require(JSONSerialization.jsonObject(with:reset.body) as? JSON)
        #expect(resetEnvelope["command"] as? [String:String] == ["action":"reset", "scope":"dismissals"])
        guard case .committed(let restored) = reset.verify(try receipt(reset)) else { Issue.record("Reset refused"); return }
        #expect(restored.revision == 3)
        #expect(hide.undo(at: restored) == nil)
        let replay = try receipt(hide, overriding:["outcome":"replayed","current_revision":3,"current_reset_epoch":fresh])
        #expect(hide.verify(replay) == .superseded)
    }

    @Test func malformedMixedOrLegacyRepliesCannotConfirmAnything() throws {
        let base = try version()
        let hide = try #require(Action.hide(canonicalURL: url, expected: base))
        for tamper: JSON in [
            ["command_id":UUID().uuidString],["outcome":"pending"],["policy":"legacy"],
            ["applied_revision":0],["current_revision":0],["current_revision":true],
            ["applied_reset_epoch":fresh],["current_reset_epoch":fresh],["current_reset_epoch":NSNull()]
        ] {
            let wire = try receipt(hide, overriding:tamper)
            #expect(hide.verify(wire) == nil)
        }
        let raw = Data(#"{"applied":true,"target_type":"article"}"#.utf8)
        #expect(Version.verified(raw) == nil)
        #expect(hide.verify(raw) == nil)
        let reset = try #require(Action.resetDismissals(expected:base))
        let unchanged = try receipt(reset, overriding:["applied_reset_epoch":empty,"current_reset_epoch":empty])
        #expect(reset.verify(unchanged) == nil)
    }

    @Test func neverNormalizesTargetOrPromotesAuthorSourceAndAmbiguousURL() {
        #expect(Action.canonicalDigest(url + "?page=1") != Action.canonicalDigest(url + "?page=2"))
        #expect(Action.canonicalDigest(url + "/Case") != Action.canonicalDigest(url + "/case"))
        for value in ["", "readerpod://open", "host.example", "a writer", "https://user@site.test/x", url + " "] {
            #expect(Action.canonicalDigest(value) == nil)
        }
    }
}
