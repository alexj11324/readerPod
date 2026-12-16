import Foundation

/// A local description, not a credential. Only the server can confirm availability.
public struct SpeechModel: Codable, Hashable, Identifiable, Sendable {
    public enum Operation: String, Codable, Hashable, Sendable { case tts, stt }
    public enum Readiness: String, Codable, Hashable, Sendable {
        case notDeployed = "not_deployed"
        case unverified, unavailable, ready
    }
    public struct Voice: Codable, Hashable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let language: String
    }

    public var id: String { key }
    public let key: String
    public let provider: String
    public let modelID: String
    public let revision: String
    public let operation: Operation
    public let displayName: String
    public let languages: [String]
    public let voices: [Voice]
    public let readiness: Readiness
    public let canPreview: Bool
    public let canRoute: Bool
    public let releaseDefault: Bool

    fileprivate func matches(_ pin: Self) -> Bool {
        key == pin.key && provider == pin.provider && modelID == pin.modelID
            && revision == pin.revision && operation == pin.operation
            && displayName == pin.displayName && languages == pin.languages
            && voices == pin.voices && !releaseDefault
            && (readiness == .ready ? canRoute : !canPreview && !canRoute)
            && (operation == .tts || !canPreview)
    }
}

/// An explicit user choice. A server-side owner, grant and health check are still required.
public struct SpeechModelSelection: Hashable, Sendable, Encodable {
    public let key: String
    public let revision: String
    public let operation: SpeechModel.Operation
    public let language: String
    public let voiceID: String?

    enum CodingKeys: String, CodingKey {
        case key = "model_key"
        case revision = "model_revision"
        case operation, language
        case voiceID = "voice_id"
    }

    fileprivate init(model: SpeechModel, language: String, voiceID: String?) {
        self.key = model.key
        self.revision = model.revision
        self.operation = model.operation
        self.language = language
        self.voiceID = voiceID
    }
}

public struct SpeechModelRegistry: Hashable, Sendable {
    struct Wire: Decodable, Sendable {
        let schemaVersion: Int
        let models: [SpeechModel]
    }

    public enum ValidationError: Error, Sendable { case unsupportedRegistry }

    private let rows: [SpeechModel]
    private let expiresAt: ContinuousClock.Instant?

    public static let fallback = SpeechModelRegistry(rows: pins, expiresAt: nil)

    /// Never retain a last-known-ready route after the check expires or the device wakes.
    public var models: [SpeechModel] { models(at: ContinuousClock().now) }

    func models(at now: ContinuousClock.Instant) -> [SpeechModel] {
        guard let expiresAt, now < expiresAt else { return Self.pins }
        return rows
    }

    static func reconcile(_ wire: Wire, requestedAt: ContinuousClock.Instant) throws -> Self {
        let pins = Self.pins
        guard wire.schemaVersion == 1, wire.models.count == pins.count else {
            throw ValidationError.unsupportedRegistry
        }
        var verified = [SpeechModel]()
        for pin in pins {
            let matches = wire.models.filter { $0.key == pin.key }
            guard matches.count == 1, let row = matches.first, row.matches(pin) else {
                throw ValidationError.unsupportedRegistry
            }
            verified.append(row)
        }
        return Self(rows: verified, expiresAt: requestedAt.advanced(by: .seconds(60)))
    }

    /// Never change the active job, silently change the language, or substitute a speaker.
    public func selection(
        key: String,
        operation: SpeechModel.Operation,
        language: String,
        voiceID: String?,
        isBusy: Bool
    ) -> SpeechModelSelection? {
        guard !isBusy,
              let model = models.first(where: { $0.key == key }),
              model.operation == operation,
              model.readiness == .ready,
              model.canRoute,
              model.languages.contains(language)
        else { return nil }
        switch operation {
        case .tts:
            guard let voiceID,
                  model.voices.contains(where: { $0.id == voiceID && $0.language == language })
            else { return nil }
        case .stt:
            guard voiceID == nil else { return nil }
        }
        return SpeechModelSelection(model: model, language: language, voiceID: voiceID)
    }

    // BEGIN GENERATED SPEECH CATALOGUE
    private static let pins: [SpeechModel] = [
        SpeechModel(
            key: "runpod.tts.ming-3.0-tts-0.5b", provider: "runpod",
            modelID: "inclusionAI/Ming-3.0-tts-0.5B",
            revision: "ffd36ab5764c39c7e5565dfed66a3aeeced58ab9",
            operation: .tts, displayName: "Ming-3.0-tts-0.5B",
            languages: ["en-US", "en-GB", "zh-CN"],
            voices: [
                .init(id: "US_Emma", name: "Emma", language: "en-US"),
                .init(id: "UK_Charlotte", name: "Charlotte", language: "en-GB"),
                .init(id: "UK_George", name: "George", language: "en-GB"),
                .init(id: "灵小柔", name: "灵小柔", language: "zh-CN"),
                .init(id: "灵楷", name: "灵楷", language: "zh-CN"),
            ],
            readiness: .unverified, canPreview: false,
            canRoute: false, releaseDefault: false
        ),
        SpeechModel(
            key: "runpod.tts.qwen3-tts-12hz-1.7b-customvoice", provider: "runpod",
            modelID: "Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice",
            revision: "0c0e3051f131929182e2c023b9537f8b1c68adfe",
            operation: .tts, displayName: "Qwen3-TTS-12Hz-1.7B-CustomVoice",
            languages: ["en-US", "zh-CN", "ja-JP", "ko-KR"],
            voices: [
                .init(id: "ryan", name: "Ryan", language: "en-US"),
                .init(id: "aiden", name: "Aiden", language: "en-US"),
                .init(id: "serena", name: "Serena", language: "zh-CN"),
                .init(id: "vivian", name: "Vivian", language: "zh-CN"),
                .init(id: "uncle_fu", name: "Uncle Fu", language: "zh-CN"),
                .init(id: "eric", name: "Eric · 四川话", language: "zh-CN"),
                .init(id: "dylan", name: "Dylan · 北京话", language: "zh-CN"),
                .init(id: "ono_anna", name: "Ono Anna", language: "ja-JP"),
                .init(id: "sohee", name: "Sohee", language: "ko-KR"),
            ],
            readiness: .unverified, canPreview: false,
            canRoute: false, releaseDefault: false
        ),
        SpeechModel(
            key: "runpod.stt.cohere-transcribe-2", provider: "runpod",
            modelID: "CohereLabs/cohere-transcribe-2.0-vllm",
            revision: "faabecdb2427a8a7d2ea1715927cb8cf8caf4f25",
            operation: .stt, displayName: "Cohere Transcribe 2",
            languages: ["en", "cmn", "mul", "und"],
            voices: [],
            readiness: .unverified, canPreview: false,
            canRoute: false, releaseDefault: false
        ),
        SpeechModel(
            key: "runpod.stt.sov-transcribe-1", provider: "runpod",
            modelID: "salesforce-sovereign-intelligence/SOV-Transcribe-1",
            revision: "505d8fae243924c0d8acdc622f7f0abab344eba3",
            operation: .stt, displayName: "SOV-Transcribe-1",
            languages: ["en"],
            voices: [],
            readiness: .unverified, canPreview: false,
            canRoute: false, releaseDefault: false
        ),
        SpeechModel(
            key: "runpod.stt.fun-asr-nano-2512", provider: "runpod",
            modelID: "FunAudioLLM/Fun-ASR-Nano-2512-vllm",
            revision: "a4362c943d48951f98ca2a62181cc028970270c5",
            operation: .stt, displayName: "Fun-ASR-Nano-2512-vllm",
            languages: ["cmn"],
            voices: [],
            readiness: .unverified, canPreview: false,
            canRoute: false, releaseDefault: false
        ),
    ]
    // END GENERATED SPEECH CATALOGUE
}

public extension ReaderPodAPIClient {
    /// Do not retain the previous registry on failure, sign-out or a change of account.
    func speechModels() async throws -> SpeechModelRegistry {
        let requestedAt = ContinuousClock().now
        let wire: SpeechModelRegistry.Wire = try await sendJSON(
            method: "GET", path: "/reader-audio/models",
            extraHeaders: ["Cache-Control": "no-store"], expectedStatuses: [200]
        )
        return try SpeechModelRegistry.reconcile(wire, requestedAt: requestedAt)
    }
}
