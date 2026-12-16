import Foundation
import Testing
@testable import ReaderPodCore

struct SpeechModelRegistryTests {
    private let fallback = SpeechModelRegistry.fallback

    private func simulated(
        _ model: SpeechModel,
        readiness: SpeechModel.Readiness = .ready,
        canRoute: Bool = true,
        revision: String? = nil,
        selectableDefault: Bool = false
    ) -> SpeechModel {
        SpeechModel(
            key: model.key, provider: model.provider, modelID: model.modelID,
            revision: revision ?? model.revision, operation: model.operation, displayName: model.displayName,
            languages: model.languages, voices: model.voices, readiness: readiness,
            canPreview: model.operation == .tts && canRoute,
            canRoute: canRoute, releaseDefault: selectableDefault
        )
    }

    private func resolved(_ models: [SpeechModel], version: Int = 1) throws -> SpeechModelRegistry {
        try SpeechModelRegistry.reconcile(
            .init(schemaVersion: version, models: models),
            requestedAt: ContinuousClock().now
        )
    }

    @Test func noRouteWhenUnknownOrNotDeployed() throws {
        #expect(fallback.models.count == 5)
        #expect(fallback.models.allSatisfy {
            !$0.canRoute && !$0.canPreview && !$0.releaseDefault && $0.readiness == .unverified
        })
        let expected = fallback.models.map { simulated($0, readiness: .notDeployed, canRoute: false) }
        let wireData = try JSONEncoder().encode(expected)
        let envelope = Data(#"{"schemaVersion":1,"models":"#.utf8) + wireData + Data("}".utf8)
        let wire = try JSONDecoder().decode(SpeechModelRegistry.Wire.self, from: envelope)
        let registry = try SpeechModelRegistry.reconcile(wire, requestedAt: ContinuousClock().now)
        #expect(registry.models == expected)
        let first = try #require(registry.models.first)
        #expect(registry.selection(key: first.key, operation: .tts, language: "en-US",
                                   voiceID: "US_Emma", isBusy: false) == nil)
    }

    @Test func refuseDriftOrFalseReady() throws {
        let pins = fallback.models
        let first = try #require(pins.first)
        #expect(throws: SpeechModelRegistry.ValidationError.self) { try resolved(pins, version: 2) }
        #expect(throws: SpeechModelRegistry.ValidationError.self) { try resolved(Array(pins.dropFirst())) }
        for bad in [
            simulated(first, revision: "not-a-pin"),
            simulated(first, selectableDefault: true),
            simulated(first, readiness: .unavailable),
            simulated(first, canRoute: false),
            try #require(pins.last),
        ] {
            #expect(throws: SpeechModelRegistry.ValidationError.self) {
                try resolved([bad] + Array(pins.dropFirst()))
            }
        }
    }

    @Test func chooseOnlyExactVoiceOperationAndLanguageWhenIdle() throws {
        let registry = try resolved(fallback.models.reversed().map { simulated($0) })
        let first = try #require(registry.models.first)
        #expect(first.key == "runpod.tts.ming-3.0-tts-0.5b")
        let selection = try #require(registry.selection(
            key: first.key, operation: .tts, language: "en-US", voiceID: "US_Emma", isBusy: false
        ))
        let data = try JSONEncoder().encode(selection)
        let fields = try JSONDecoder().decode([String: String].self, from: data)
        #expect(fields == [
            "model_key": first.key, "model_revision": first.revision, "operation": "tts",
            "language": "en-US", "voice_id": "US_Emma",
        ])
        #expect(registry.selection(key: first.key, operation: .tts, language: "en-US",
                                   voiceID: "US_Emma", isBusy: true) == nil)
        for voice in [nil, "ryan", "US_Emma ", "UK_George", "灵楷"] as [String?] {
            #expect(registry.selection(key: first.key, operation: .tts, language: "en-US",
                                       voiceID: voice, isBusy: false) == nil)
        }
        let stt = try #require(registry.models.first { $0.operation == .stt })
        #expect(registry.selection(key: stt.key, operation: .stt, language: "mul",
                                   voiceID: nil, isBusy: false) != nil)
        #expect(registry.selection(key: stt.key, operation: .stt, language: "mul",
                                   voiceID: "ryan", isBusy: false) == nil)
        #expect(registry.selection(key: stt.key, operation: .tts, language: "mul",
                                   voiceID: nil, isBusy: false) == nil)
        #expect(registry.models(at: ContinuousClock().now.advanced(by: .seconds(61))) == fallback.models)
    }
}
