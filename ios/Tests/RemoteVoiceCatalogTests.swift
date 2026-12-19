import Foundation
@testable import ReaderPod
import XCTest

@MainActor
final class RemoteVoiceCatalogTests: XCTestCase {
    func testUnavailableCatalogAtFirstLoadKeepsBundledStandardVoices() async throws {
        let catalog = RemoteVoiceCatalog()
        let offline = catalog.voices(forLanguageCode: "en", provider: .edgeTTS)
        XCTAssertFalse(offline.isEmpty)
        try catalog.acceptCatalog(
            response(state: "unavailable", defaultID: "partner", voices: [("partner", "fish_audio")]),
            forLanguageCode: "en"
        )
        XCTAssertEqual(catalog.voices(forLanguageCode: "en", provider: .edgeTTS), offline)
        XCTAssertEqual(catalog.voices(forLanguageCode: "en", provider: .fishAudio).map(\.id), ["partner"])
        XCTAssertTrue(catalog.failedLanguages.contains("en"))
    }

    func testChosenStandardVoiceSurvivesPartialResponseAndCompleteCanReplaceIt() async throws {
        let catalog = RemoteVoiceCatalog()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let preferences = try JSONEncoder().encode(["synthetic-account": ["en": "standard-one"]])
        try catalog.acceptCatalog(
            response(state: "complete", defaultID: "standard-two",
                     voices: [("standard-one", "edge_tts"), ("standard-two", "edge_tts"), ("first-pro", "fish_audio")]),
            forLanguageCode: "en"
        )
        XCTAssertEqual(catalog.standardVoice(forLanguageCode: "en")?.id, "standard-two")

        for incompleteStatus in [nil, "unavailable"] {
            try catalog.acceptCatalog(
                response(state: incompleteStatus, defaultID: "first-pro", voices: [("first-pro", "fish_audio")]),
                forLanguageCode: "en"
            )
            XCTAssertEqual(catalog.standardVoice(forLanguageCode: "en")?.id, "standard-two")
            let selection = TTSVoiceCatalog.playbackVoice(
                forLanguageCode: "en", accountID: "synthetic-account", frontierAllowed: false,
                prefersFrontierByDefault: false, explicitPreferences: preferences, defaults: defaults, catalog: catalog
            )
            XCTAssertEqual(try selection.get().id, "standard-one")
        }

        try catalog.acceptCatalog(
            response(state: "complete", defaultID: "fresh",
                     voices: [("fresh", "edge_tts"), ("first-pro", "fish_audio"), ("second-pro", "fish_audio")]),
            forLanguageCode: "en"
        )
        XCTAssertFalse(catalog.failedLanguages.contains("en"))
        XCTAssertEqual(catalog.voices(forLanguageCode: "en", provider: .edgeTTS).map(\.id), ["fresh"])
        let proSelection = TTSVoiceCatalog.playbackVoice(
            forLanguageCode: "en", accountID: "synthetic-account", frontierAllowed: true,
            prefersFrontierByDefault: true, defaults: defaults, catalog: catalog
        )
        XCTAssertEqual(try proSelection.get().id, "first-pro")
        let ordinarySelection = TTSVoiceCatalog.playbackVoice(
            forLanguageCode: "en", accountID: "synthetic-account", frontierAllowed: false,
            prefersFrontierByDefault: false, defaults: defaults, catalog: catalog
        )
        XCTAssertEqual(try ordinarySelection.get().id, "fresh")
    }

    func testOnlyTheExactLanguageCanAcceptACompleteEmptyCatalog() async throws {
        let catalog = RemoteVoiceCatalog()
        XCTAssertThrowsError(try catalog.acceptCatalog(response(language: "fr", state: "complete", voices: []),
                                                       forLanguageCode: "en"))
        XCTAssertNotNil(catalog.standardVoice(forLanguageCode: "en"))

        try catalog.acceptCatalog(response(state: "complete", voices: []), forLanguageCode: "en")
        XCTAssertTrue(catalog.voices(forLanguageCode: "en").isEmpty)
        XCTAssertNil(catalog.standardVoice(forLanguageCode: "en"))
        XCTAssertFalse(catalog.failedLanguages.contains("en"))
        XCTAssertNotNil(catalog.standardVoice(forLanguageCode: "fr"))
        XCTAssertEqual(TTSVoiceCatalog.normalizedLanguageCode("zh-yue-HK"), "yue")
    }

    private func response(
        language: String = "en", state: String?, defaultID: String? = nil, voices: [(id: String, provider: String)]
    ) throws -> Data {
        let rows: [[String: Any]] = voices.map { row in
            [
                "id": row.id, "display_name": row.id, "provider": row.provider, "provider_voice_id": row.id,
                "language_codes": [language], "language_tag": "Test", "subtitle": "Test",
                "primary_rgb": [0.5, 0.5, 0.5], "secondary_rgb": [0.5, 0.5, 0.5], "accent_rgb": [0.5, 0.5, 0.5]
            ]
        }
        var body: [String: Any] = ["language": language, "voices": rows]
        if let state { body["edge_catalog"] = state }
        if let defaultID { body["default_voice_id"] = defaultID }
        return try JSONSerialization.data(withJSONObject: body)
    }
}
