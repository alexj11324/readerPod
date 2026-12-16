import Foundation
import Testing
@testable import ReaderPod

@Suite("Translation receipts")
struct TranslationDeliveryTests {
    private func delivery() throws -> TranslationDelivery {
        try #require(TranslationDelivery(batch: [("a", "First"),("b", "Second")], language: "es"))
    }
    private let first = Data(#"{"type":"block","locator_id":"a","translated_text":"Primero"}"#.utf8)
    private let last = Data(#"{"type":"block","locator_id":"b","translated_text":"Segundo"}"#.utf8)
    private let done = Data(#"{"type":"done","validated_count":2}"#.utf8)

    @Test("A normal stream cannot be complete before the final receipt")
    func terminal() throws {
        var ledger = try delivery()
        #expect(ledger.ingest(first, eventName: nil) == .preview("a", "Primero"))
        #expect(!ledger.isComplete)
        #expect(ledger.ingest(last, eventName: nil) == .preview("b", "Segundo"))
        #expect(!ledger.isComplete)
        #expect(ledger.ingest(done, eventName: nil) == .commit(["a": "Primero", "b": "Segundo"]))
        #expect(ledger.isComplete)
    }

    @Test("A subset, duplicate, foreign locator, terminal upstream error or wrong count is not success")
    func incomplete() throws {
        for invalid in [
            done, first,
            Data(#"{"type":"block","locator_id":"c","translated_text":"unexpected"}"#.utf8),
            Data(#"{"type":"delta","locator_id":"x","translated_text":"unexpected"}"#.utf8),
            Data(#"{"type":"error","code":"TRANSLATION_INCOMPLETE"}"#.utf8),
            Data(#"{"type":"done","validated_count":1}"#.utf8), Data("invalid".utf8)
        ] {
            var ledger = try delivery()
            _ = ledger.ingest(first, eventName: nil)
            #expect(ledger.ingest(invalid, eventName: nil) == .failed)
            #expect(!ledger.isComplete)
            #expect(ledger.accepted == ["a"])
            #expect(ledger.ingest(done, eventName: nil) == .failed)
        }
        #expect(TranslationDelivery(batch: [("a", "1"), ("a", "2")], language: "es") == nil)
    }

    @Test("Truncated full output never commits, and partial receipts commit only verified locators")
    func truncated() throws {
        let partial = Data(#"{"type":"error","code":"TRANSLATION_INCOMPLETE","status":"partial_failed","failed_locator_ids":["b"],"validated_count":1}"#.utf8)
        for terminal in [partial, Data(#"{"type":"error","code":"TRANSLATION_UPSTREAM_ERROR"}"#.utf8),
                         Data(#"{"type":"done","validated_count":2,"failed_locator_ids":["b"]}"#.utf8)] {
            var ledger = try delivery()
            #expect(ledger.ingest(first, eventName: nil) == .preview("a", "Primero"))
            #expect(ledger.ingest(last, eventName: nil) == .preview("b", "Segundo"))
            let result = ledger.ingest(terminal, eventName: nil)
            if terminal == partial {
                #expect(result == .commit(["a": "Primero"]))
            } else {
                #expect(result == .failed)
            }
            #expect(!ledger.isComplete && ledger.failed)
        }
        var interrupted = try delivery()
        let provisional = Data(#"{"type":"delta","locator_id":"a","translated_text":"Pri"}"#.utf8)
        #expect(interrupted.ingest(provisional, eventName: nil) == .preview("a", "Pri"))
        #expect(interrupted.accepted.isEmpty)
        #expect(interrupted.ingest(partial, eventName: nil) == .failed)
    }

    @Test("JSON verifies language, expected set and missing-only fallback")
    func fallback() throws {
        let ledger = try delivery()
        let one = #"{"locator_id":"a","translated_text":"Primero"}"#
        let two = #"{"locator_id":"b","translated_text":"NO_TRANSLATION_NEEDED"}"#
        let extra = #"{"locator_id":"c","translated_text":"foreign"}"#
        func decode(_ blocks: [String], _ extraFields: String = "", language: String = "es") -> ([(String, String)], Bool) {
            let payload = #"{"target_lang":"\#(language)","validated_count":\#(blocks.count),"blocks":[\#(blocks.joined(separator: ","))]\#(extraFields)}"#
            return ledger.decodeJSON(Data(payload.utf8))
        }
        #expect(decode([one,two]).1)
        #expect(decode([one,two]).0.last?.1 == "Second")
        #expect(!decode([one]).1 && decode([one]).0.isEmpty)
        let partial = decode([one], #","status":"partial_failed","failed_locator_ids":["b"]"#)
        #expect(partial.0.count == 1 && !partial.1)
        #expect(decode([one,one]).0.isEmpty)
        #expect(decode([extra,two]).0.isEmpty)
        #expect(decode([one,two], language: "en").0.isEmpty)
        #expect(decode([one], #","failed_locator_ids":["a"]"#).0.isEmpty)
    }
}
