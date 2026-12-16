import Foundation

/// A single timestamped speech-to-text segment returned by ReaderPod's Cloud STT endpoint
/// (`/v1/reader-audio/audio/transcribe` -> Fish Audio `transcribe-2-pro`).
public struct CloudSTTSegment: Codable, Equatable, Sendable {
    public let startMS: Int
    public let endMS: Int
    public let text: String
    public let speaker: String?

    public init(startMS: Int, endMS: Int, text: String, speaker: String? = nil) {
        let clampedStart = max(0, startMS)
        self.startMS = clampedStart
        self.endMS = max(clampedStart, endMS)
        self.text = text
        self.speaker = speaker
    }

    private enum CodingKeys: String, CodingKey {
        case startMS = "start_ms"
        case endMS = "end_ms"
        case text
        case speaker
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let start = try container.decode(Int.self, forKey: .startMS)
        let end = try container.decode(Int.self, forKey: .endMS)
        let value = try container.decode(String.self, forKey: .text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard start >= 0, end >= start, !value.isEmpty else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Invalid timed transcript row."
            ))
        }
        let label = try container.decodeIfPresent(String.self, forKey: .speaker)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.startMS = start
        self.endMS = end
        self.text = value
        self.speaker = (label?.isEmpty == false) ? label : nil
    }
}

/// Completed speech-to-text response from Cloud STT (via SSE `done` frame or JSON fallback).
public struct CloudSTTResult: Equatable, Sendable {
    public let text: String
    public let language: String?
    public let durationSeconds: Double?
    public let segments: [CloudSTTSegment]
    public let provider: String?
    public let model: String?

    public init(
        text: String,
        language: String?,
        durationSeconds: Double?,
        segments: [CloudSTTSegment],
        provider: String?,
        model: String?
    ) {
        self.text = text
        self.language = language
        self.durationSeconds = durationSeconds
        self.segments = segments
        self.provider = provider
        self.model = model
    }
}

/// Live transcription progress update delivered from SSE `status` and `heartbeat` frames.
public struct CloudSTTStatusUpdate: Equatable, Sendable {
    public let stage: String
    public let message: String
    public let elapsedSeconds: Double?

    public init(stage: String, message: String, elapsedSeconds: Double? = nil) {
        self.stage = stage
        self.message = message
        self.elapsedSeconds = elapsedSeconds
    }
}

/// Structured, typed error outcomes from `CloudSTTClient`.
public enum CloudSTTError: Error, Equatable, Sendable {
    case authRequired
    case audioTooLong
    case requestTooLarge
    case invalidAudio
    case serverError(Int, String?)
    case networkFailed
    case emptyTranscript
    case refreshTranscript
    case refreshInventory
    case cancelled
}

/// Single-source-of-truth Speech-to-Text streaming client for ReaderPod iOS/iPadOS.
///
/// Consumes `POST /v1/reader-audio/audio/transcribe` over `ResilientHTTPClient.bytes(for:)`
/// using `SSEEventParser` so both Server-Sent Events (`status`, `heartbeat`, `segment`, `done`,
/// `error`) and legacy synchronous JSON responses work seamlessly with strict Swift 6 concurrency.
public enum CloudSTTClient {
    /// The server verifies the binding again before reusing or starting
    /// work. An audio URL on its own is never sufficient authority.
    public struct Subject: Hashable, Sendable {
        let itemID: UUID
        let articleID: UUID
        let version: Int
        public init(itemID: UUID, articleID: UUID, version: Int) {
            self.itemID = itemID
            self.articleID = articleID
            self.version = version
        }
    }

    private struct TranscribeRequestBody: Encodable {
        let model_key: String?
        let model_revision: String?
        let library_item_id: String
        let article_id: String
        let content_version: Int
        let audio_url: String
        let language: String?
        let verbatim: Bool
        let keyterms: [String]?
    }

    private struct ErrorBodyDTO: Decodable {
        let code: String?
        let message: String?
    }

    /// Decode legacy JSON and the typed SSE terminal identically, before any
    /// terminal callbacks. Plain text has no invented point at the start.
    private struct Completion: Decodable {
        let result: CloudSTTResult

        private enum CodingKeys: String, CodingKey {
            case provider, model, text, language, segments
            case duration = "duration_seconds"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let duration = try fields.decodeIfPresent(Double.self, forKey: .duration)
            var maximum = Int.max
            if let duration {
                // The server rounds sample boundaries once to the nearest millisecond.
                let milliseconds = (duration * 1000).rounded(.toNearestOrEven)
                guard duration >= 0, milliseconds.isFinite, milliseconds < Double(Int.max) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .duration, in: fields, debugDescription: "Invalid audio duration."
                    )
                }
                maximum = Int(milliseconds)
            }
            // An absent array is valid for a legacy text-only response. A
            // malformed array or explicit null is not an untimed transcript.
            let rows = fields.contains(.segments)
                ? try fields.decode([CloudSTTSegment].self, forKey: .segments)
                : []
            var previousStart = 0
            for row in rows {
                // Simultaneous speakers and zero-length word cues are legal.
                guard row.startMS >= previousStart, row.endMS <= maximum else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .segments, in: fields, debugDescription: "Invalid transcript timeline."
                    )
                }
                previousStart = row.startMS
            }
            let text = try fields.decodeIfPresent(String.self, forKey: .text)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let language = try fields.decodeIfPresent(String.self, forKey: .language)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            result = CloudSTTResult(
                text: text.isEmpty ? rows.map(\.text).joined(separator: " ") : text,
                language: (language?.isEmpty == false) ? language : nil,
                durationSeconds: duration,
                segments: rows,
                provider: try fields.decodeIfPresent(String.self, forKey: .provider),
                model: try fields.decodeIfPresent(String.self, forKey: .model)
            )
        }
    }

    private struct SSEEnvelopeDTO: Decodable {
        let type: String?
        let stage: String?
        let message: String?
        let elapsed_seconds: Double?
        let code: String?
        let segment: CloudSTTSegment?
        let index: Int?
        let total: Int?
    }

    /// Streams a transcription request to the Cloud STT endpoint and delivers live status and
    /// progressive transcript segments on `@MainActor`.
    public static func transcribeStream(
        endpointURL: URL,
        audioURL: URL,
        subject: Subject,
        model: SpeechModelSelection? = nil,
        language: String? = nil,
        verbatim: Bool = false,
        keyterms: [String]? = nil,
        bearerToken: String? = nil,
        httpClient: ResilientHTTPClient = .shared,
        onStatus: (@MainActor @Sendable (CloudSTTStatusUpdate) -> Void)? = nil,
        onSegment: (@MainActor @Sendable (CloudSTTSegment) -> Void)? = nil
    ) async -> Result<CloudSTTResult, CloudSTTError> {
        if Task.isCancelled {
            return .failure(.cancelled)
        }

        var request = URLRequest(
            url: endpointURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 600
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        guard let token = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty, subject.version > 0 else { return .failure(.authRequired) }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        if let model, model.operation != .stt || model.voiceID != nil { return .failure(.invalidAudio) }
        let trimmedLang = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLang = (trimmedLang?.isEmpty == false) ? trimmedLang : nil
        let bodyPayload = TranscribeRequestBody(
            model_key: model?.key, model_revision: model?.revision,
            library_item_id: subject.itemID.uuidString.lowercased(),
            article_id: subject.articleID.uuidString.lowercased(),
            content_version: subject.version,
            audio_url: audioURL.absoluteString,
            language: normalizedLang,
            verbatim: verbatim,
            keyterms: (keyterms?.isEmpty == false) ? keyterms : nil
        )
        do {
            request.httpBody = try JSONEncoder().encode(bodyPayload)
        } catch {
            return .failure(.invalidAudio)
        }

        let asyncBytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (asyncBytes, response) = try await httpClient.bytes(for: request)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch let urlError as URLError where urlError.code == .cancelled {
            return .failure(.cancelled)
        } catch {
            return Task.isCancelled ? .failure(.cancelled) : .failure(.networkFailed)
        }

        if Task.isCancelled {
            return .failure(.cancelled)
        }

        guard let http = response as? HTTPURLResponse else {
            return .failure(.networkFailed)
        }

        if http.statusCode == 401 || http.statusCode == 403 {
            return .failure(.authRequired)
        }

        if !(200...299).contains(http.statusCode) {
            let errorData = await readBoundedData(from: asyncBytes, maxBytes: 64 * 1024)
            let decodedErr = try? JSONDecoder().decode(ErrorBodyDTO.self, from: errorData)
            let fallbackText = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let message = decodedErr?.message ?? ((fallbackText?.isEmpty == false) ? fallbackText : nil)
            return .failure(mapErrorCode(decodedErr?.code, statusCode: http.statusCode, message: message))
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("text/event-stream") {
            return await consumeSSEStream(
                asyncBytes: asyncBytes,
                onStatus: onStatus,
                onSegment: onSegment
            )
        }

        return await consumeJSONFallback(
            asyncBytes: asyncBytes,
            statusCode: http.statusCode,
            onSegment: onSegment
        )
    }

    private static func consumeSSEStream(
        asyncBytes: URLSession.AsyncBytes,
        onStatus: (@MainActor @Sendable (CloudSTTStatusUpdate) -> Void)?,
        onSegment: (@MainActor @Sendable (CloudSTTSegment) -> Void)?
    ) async -> Result<CloudSTTResult, CloudSTTError> {
        var parser = SSEEventParser()
        var streamedSegments: [CloudSTTSegment] = []
        var expectedCount: Int?
        var doneResult: CloudSTTResult? = nil
        var lastStage = "transcribing"
        var lastMessage = "Transcribing with Fish Audio…"
        let decoder = JSONDecoder()

        func processEvent(_ event: SSEEvent) async -> CloudSTTError? {
            let trimmedData = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedData.isEmpty, trimmedData != "[DONE]" else { return nil }
            // Only the typed terminal event attests a finished transcript. Neither
            // draft segments, stream EOF nor an upstream [DONE] marker does.
            guard doneResult == nil,
                  let data = trimmedData.data(using: .utf8),
                  let envelope = try? decoder.decode(SSEEnvelopeDTO.self, from: data) else {
                return .networkFailed
            }

            let kind = (envelope.type ?? event.effectiveEventName).lowercased()
            switch kind {
            case "status":
                let stage = envelope.stage?.trimmingCharacters(in: .whitespacesAndNewlines)
                let message = envelope.message?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let stage, !stage.isEmpty { lastStage = stage }
                if let message, !message.isEmpty { lastMessage = message }
                if let onStatus {
                    let update = CloudSTTStatusUpdate(
                        stage: lastStage,
                        message: lastMessage,
                        elapsedSeconds: envelope.elapsed_seconds
                    )
                    await onStatus(update)
                }
                return nil

            case "heartbeat":
                let stage = (envelope.stage?.trimmingCharacters(in: .whitespacesAndNewlines))
                    .flatMap { $0.isEmpty ? nil : $0 } ?? lastStage
                let message = (envelope.message?.trimmingCharacters(in: .whitespacesAndNewlines))
                    .flatMap { $0.isEmpty ? nil : $0 } ?? lastMessage
                if let onStatus {
                    let update = CloudSTTStatusUpdate(
                        stage: stage,
                        message: message,
                        elapsedSeconds: envelope.elapsed_seconds
                    )
                    await onStatus(update)
                }
                return nil

            case "segment":
                guard let segment = envelope.segment,
                      segment.startMS >= (streamedSegments.last?.startMS ?? 0),
                      envelope.index == nil || envelope.index == streamedSegments.count else {
                    return .networkFailed
                }
                if let total = envelope.total {
                    guard total > streamedSegments.count,
                          expectedCount == nil || expectedCount == total else {
                        return .networkFailed
                    }
                    expectedCount = total
                }
                if let expectedCount, streamedSegments.count >= expectedCount {
                    return .networkFailed
                }
                streamedSegments.append(segment)
                if let onSegment {
                    await onSegment(segment)
                }
                return nil

            case "done":
                // ReaderPod sends the complete sequence in done. A mismatch
                // must not promote draft callbacks into persisted anchors.
                guard let result = try? decoder.decode(Completion.self, from: data).result,
                      expectedCount == nil || expectedCount == result.segments.count,
                      streamedSegments.isEmpty || result.segments == streamedSegments else {
                    return .networkFailed
                }
                if streamedSegments.isEmpty, let onSegment {
                    for segment in result.segments {
                        await onSegment(segment)
                    }
                }
                doneResult = result
                return nil

            case "error":
                return mapErrorCode(envelope.code, statusCode: 502, message: envelope.message)

            default:
                return nil
            }
        }

        do {
            for try await byte in asyncBytes {
                if Task.isCancelled {
                    return .failure(.cancelled)
                }
                if let event = parser.feed(byte) {
                    if let err = await processEvent(event) {
                        return .failure(err)
                    }
                }
            }
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch let urlError as URLError where urlError.code == .cancelled {
            return .failure(.cancelled)
        } catch {
            return Task.isCancelled ? .failure(.cancelled) : .failure(.networkFailed)
        }

        for trailing in parser.finish() {
            if let err = await processEvent(trailing) {
                return .failure(err)
            }
        }

        if let doneResult {
            if doneResult.segments.isEmpty && doneResult.text.isEmpty {
                return .failure(.emptyTranscript)
            }
            return .success(doneResult)
        }

        return .failure(Task.isCancelled ? .cancelled : .networkFailed)
    }

    private static func consumeJSONFallback(
        asyncBytes: URLSession.AsyncBytes,
        statusCode: Int,
        onSegment: (@MainActor @Sendable (CloudSTTSegment) -> Void)?
    ) async -> Result<CloudSTTResult, CloudSTTError> {
        var buffer = Data()
        do {
            for try await byte in asyncBytes {
                if Task.isCancelled {
                    return .failure(.cancelled)
                }
                buffer.append(byte)
            }
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch let urlError as URLError where urlError.code == .cancelled {
            return .failure(.cancelled)
        } catch {
            return Task.isCancelled ? .failure(.cancelled) : .failure(.networkFailed)
        }

        guard let result = try? JSONDecoder().decode(Completion.self, from: buffer).result else {
            return .failure(.serverError(statusCode, "Invalid transcription JSON response."))
        }
        guard !result.segments.isEmpty || !result.text.isEmpty else {
            return .failure(.emptyTranscript)
        }
        if let onSegment {
            for segment in result.segments {
                await onSegment(segment)
            }
        }
        return .success(result)
    }

    private static func readBoundedData(
        from asyncBytes: URLSession.AsyncBytes,
        maxBytes: Int
    ) async -> Data {
        var data = Data()
        do {
            for try await byte in asyncBytes {
                if data.count >= maxBytes { break }
                data.append(byte)
            }
        } catch {
            return data
        }
        return data
    }

    internal static func mapErrorCode(
        _ rawCode: String?,
        statusCode: Int,
        message: String?
    ) -> CloudSTTError {
        if statusCode == 401 || statusCode == 403 {
            return .authRequired
        }
        let normalizedCode = rawCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch normalizedCode {
        case "transcript_changed": return .refreshInventory
        case "transcript_exists", "transcript_pending", "transcript_processing", "transcript_unverified",
             "transcript_unavailable": return .refreshTranscript
        case "audio_too_long":
            return .audioTooLong
        case "request_too_large":
            return .requestTooLarge
        case "audio_too_short", "invalid_audio":
            return .invalidAudio
        case "unauthorized", "auth_required":
            return .authRequired
        default:
            break
        }
        if statusCode == 413 {
            return .requestTooLarge
        }
        if statusCode == 415 {
            return .invalidAudio
        }
        return .serverError(statusCode, message)
    }
}
