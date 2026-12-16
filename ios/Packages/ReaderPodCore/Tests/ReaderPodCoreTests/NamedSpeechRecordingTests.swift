import AVFoundation
import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Private TTS recording receipts")
struct NamedSpeechRecordingTests {
    // 320 ms mono MP3 of digital silence encoded by FFmpeg at the two native rates.
    // No real reader text, model, URL, network request or audio output.
    private let fixtures: [(String, Double, String)] = [
        ("runpod_ming3_05_named", 44_100, "//sQxAADwAABpAAAACAAADSAAAAETEFNRTMuMTAwVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFX/+xLEKYPAAAGkAAAAIAAANIAAAARVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFX/+xDEU4PAAAGkAAAAIAAANIAAAARVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMuMTAwVf/7EsR9A8AAAaQAAAAgAAA0gAAABFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMuMTAwVf/7EMSnA8AAAaQAAAAgAAA0gAAABFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVMQU1FMy4xMDBV//sSxNCDwAABpAAAACAAADSAAAAEVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVMQU1FMy4xMDBV//sQxNYDwAABpAAAACAAADSAAAAEVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFX/+xLE1YPAAAGkAAAAIAAANIAAAARVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFX/+xDE1gPAAAGkAAAAIAAANIAAAARVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVf/7EsTVg8AAAaQAAAAgAAA0gAAABFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVf/7EMTWA8AAAaQAAAAgAAA0gAAABFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//sSxNWDwAABpAAAACAAADSAAAAEVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//sQxNYDwAABpAAAACAAADSAAAAEVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVX/+xLE1YPAAAGkAAAAIAAANIAAAARVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVU="),
        ("runpod_qwen3_17_customvoice", 24_000, "//NExAAAAANIAAAAAExBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExFMAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKYAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVTEFNRTMu//NExKwAAANIAAAAADEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//NExKwAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//NExKwAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"),
    ]

    private func payload(_ pin: SpeechModel, handle: String, voice: SpeechModel.Voice) -> [String: Any] {
        let segments: [[String: Any]] = [0, 1].map { index in
            let anchor = "p\(index)"
            return [
                "segment_index": index, "duration_ms": 320, "status": "ready", "audio_format": "mp3",
                "locator_ids": [anchor],
                "signed_audio_url": "https://example.invalid/do-not-retain",
                "timestamp_cues": [["locator_id": anchor, "start_ms": 0, "end_ms": 320]],
            ]
        }
        return [
            "id": "track", "article_id": "article", "content_version": 2, "audio_mode": "original",
            "language": voice.language, "voice_id": voice.id, "provider_name": handle,
            "visibility_zone": "private", "status": "ready", "total_segments": 2, "ready_segments": 2,
            "total_duration_ms": 640, "cache_hit": false, "segments": segments,
            "provider": "runpod", "operation": "tts", "model_key": pin.key, "model": pin.modelID,
            "model_revision": pin.revision, "routed_via": "runpod_serverless",
        ]
    }

    private func decode(_ fields: [String: Any]) throws -> AudioTrackMetadata {
        let bytes = try JSONSerialization.data(withJSONObject: fields)
        return try JSONDecoder().decode(AudioTrackMetadata.self, from: bytes)
    }

    @Test func everyNamedReceiptUsesOneOrderedTimelineAndDoesNotRetainLinks() throws {
        let models = SpeechModelRegistry.fallback.models.filter { $0.operation == .tts }
        #expect(models.count == fixtures.count)
        for (model, fixture) in zip(models, fixtures) {
            for voice in model.voices {
                var raw = payload(model, handle: fixture.0, voice: voice)
                let item = try decode(raw)
                #expect(item.modelKey == model.key)
                #expect(item.modelRevision == model.revision)
                #expect(item.voiceID == voice.id)
                #expect(item.language == voice.language)
                #expect(item.locatorID(atOffsetMS: 319) == "p0")
                #expect(item.locatorID(atOffsetMS: 320) == "p1")
                #expect(item.timestamps.map(\.endMS) == [320, 640])
                let stored = try JSONEncoder().encode(item)
                #expect(!String(decoding: stored, as: UTF8.self).contains("do-not-retain"))
                let restored = try JSONDecoder().decode(AudioTrackMetadata.self, from: stored)
                #expect(item == restored)
                raw["timestamp_cues"] = [
                    ["locator_id": "p0", "start_ms": 0, "end_ms": 320],
                    ["locator_id": "p1", "start_ms": 320, "end_ms": 640],
                ]
                let withGlobalCues = try decode(raw)
                #expect(withGlobalCues.timestamps == item.timestamps)
            }
        }
    }

    @Test func refusedMetadataCannotMasqueradeAsTheExplicitSelection() throws {
        let pin = try #require(SpeechModelRegistry.fallback.models.first)
        let voice = try #require(pin.voices.first)
        let raw = payload(pin, handle: fixtures[0].0, voice: voice)
        for (key, value) in [
            ("model_key", "not-this-model"), ("model_revision", "stale"), ("model", "no"),
            ("voice_id", "unknown"), ("language", "und"), ("provider_name", fixtures[1].0),
            ("provider", "other"), ("operation", "stt"), ("routed_via", "none"), ("visibility_zone", "public"),
        ] {
            var altered = raw
            altered[key] = value
            #expect(throws: DecodingError.self) { try decode(altered) }
        }
        for key in ["model_key", "model_revision", "segments", "provider_name"] {
            var incomplete = raw
            incomplete.removeValue(forKey: key)
            #expect(throws: DecodingError.self) { try decode(incomplete) }
        }
        var wrongCodec = raw
        var segments = try #require(raw["segments"] as? [[String: Any]])
        segments[0]["audio_format"] = "aac"
        wrongCodec["segments"] = segments
        #expect(throws: DecodingError.self) { try decode(wrongCodec) }
        var staleTimeline = raw
        staleTimeline["timestamp_cues"] = [["locator_id": "p1", "start_ms": 0, "end_ms": 320]]
        #expect(throws: DecodingError.self) { try decode(staleTimeline) }
    }

    @Test func oldTopLevelCuesRemainReadable() throws {
        let bytes = Data(#"{"id":"old","article_id":"a","content_version":1,"provider_name":"fish_audio","visibility_zone":"private","segments":[],"audio_mode":"original","language":"en","voice_id":"legacy","status":"ready","total_segments":1,"ready_segments":1,"total_duration_ms":80,"cache_hit":true,"timestamp_cues":[{"locator_id":"old","start_ms":0,"end_ms":80}]}"#.utf8)
        let item = try JSONDecoder().decode(AudioTrackMetadata.self, from: bytes)
        #expect(item.modelKey == nil)
        #expect(item.locatorID(atOffsetMS: 20) == "old")
    }

    @Test func playerDecodesEachSilentFixtureWithoutStartingTheSpeaker() throws {
        for (_, rate, payload) in fixtures {
            let decoder = try StreamingMP3Decoder()
            defer { decoder.close() }
            let data = try #require(Data(base64Encoded: payload))
            var buffers = try decoder.feed(data)
            buffers.append(contentsOf: try decoder.finish())
            #expect(!buffers.isEmpty)
            let format = try #require(decoder.outputFormat)
            #expect(format.sampleRate == rate)
            #expect(format.channelCount == 1)
            #expect(decoder.decodedFrameCount > 0)
            #expect(decoder.decodedDurationSeconds > 0.18)
            #expect(decoder.decodedDurationSeconds < 0.50)
        }
    }
}
