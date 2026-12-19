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
        let rawStart = try container.decodeIfPresent(Int.self, forKey: .startMS) ?? 0
        let rawEnd = try container.decodeIfPresent(Int.self, forKey: .endMS) ?? rawStart
        let rawText = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        let rawSpeaker = try container.decodeIfPresent(String.self, forKey: .speaker)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clampedStart = max(0, rawStart)
        self.startMS = clampedStart
        self.endMS = max(clampedStart, rawEnd)
        self.text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.speaker = (rawSpeaker?.isEmpty == false) ? rawSpeaker : nil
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
    case cancelled
}

/// Single-source-of-truth Speech-to-Text streaming client for ReaderPod iOS/iPadOS.
///
/// Consumes `POST /v1/reader-audio/audio/transcribe` over `ResilientHTTPClient.bytes(for:)`
/// using `SSEEventParser` so both Server-Sent Events (`status`, `heartbeat`, `segment`, `done`,
/// `error`) and legacy synchronous JSON responses work seamlessly with strict Swift 6 concurrency.
public enum CloudSTTClient {
    private struct TranscribeRequestBody: Encodable {
        let audio_url: String
        let language: String?
        let verbatim: Bool
        let keyterms: [String]?
    }

    private struct ErrorBodyDTO: Decodable {
        let code: String?
        let message: String?
    }

    private struct DoneOrJSONResponseDTO: Decodable {
        let provider: String?
        let model: String?
        let text: String?
        let language: String?
        let duration_seconds: Double?
        let segments: [CloudSTTSegment]?
    }

    private struct SSEEnvelopeDTO: Decodable {
        let type: String?
        let stage: String?
        let message: String?
        let elapsed_seconds: Double?
        let code: String?
        let segment: CloudSTTSegment?
        // Fields present on `done`
        let provider: String?
        let model: String?
        let text: String?
        let language: String?
        let duration_seconds: Double?
        let segments: [CloudSTTSegment]?
    }

    /// Streams a transcription request to the Cloud STT endpoint and delivers live status and
    /// progressive transcript segments on `@MainActor`.
    public static func transcribeStream(
        endpointURL: URL,
        audioURL: URL,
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
        if let token = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let trimmedLang = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLang = (trimmedLang?.isEmpty == false) ? trimmedLang : nil
        let bodyPayload = TranscribeRequestBody(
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
        var doneResult: CloudSTTResult? = nil
        var lastStage = "transcribing"
        var lastMessage = String(localized: "Transcribing audio…", bundle: .module, comment: "Live progress message while transcribing audio")
        let decoder = JSONDecoder()

        func processEvent(_ event: SSEEvent) async -> CloudSTTError? {
            let trimmedData = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedData.isEmpty, trimmedData != "[DONE]",
                  let data = trimmedData.data(using: .utf8),
                  let envelope = try? decoder.decode(SSEEnvelopeDTO.self, from: data) else {
                return nil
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
                if let seg = envelope.segment, !seg.text.isEmpty {
                    streamedSegments.append(seg)
                    if let onSegment {
                        await onSegment(seg)
                    }
                }
                return nil

            case "done":
                let rawSegments = (envelope.segments ?? []).filter { !$0.text.isEmpty }
                let resolvedSegments = rawSegments.isEmpty ? streamedSegments : rawSegments
                if streamedSegments.isEmpty, !resolvedSegments.isEmpty, let onSegment {
                    for seg in resolvedSegments {
                        await onSegment(seg)
                    }
                }
                let rawText = (envelope.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedText = rawText.isEmpty
                    ? resolvedSegments.map(\.text).joined(separator: " ")
                    : rawText
                let resolvedLang = envelope.language?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                doneResult = CloudSTTResult(
                    text: resolvedText,
                    language: (resolvedLang?.isEmpty == false) ? resolvedLang : nil,
                    durationSeconds: envelope.duration_seconds,
                    segments: resolvedSegments,
                    provider: envelope.provider,
                    model: envelope.model
                )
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

        if !streamedSegments.isEmpty {
            let combinedText = streamedSegments.map(\.text).joined(separator: " ")
            return .success(
                CloudSTTResult(
                    text: combinedText,
                    language: nil,
                    durationSeconds: nil,
                    segments: streamedSegments,
                    provider: nil,
                    model: nil
                )
            )
        }

        return .failure(.emptyTranscript)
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

        guard let decoded = try? JSONDecoder().decode(DoneOrJSONResponseDTO.self, from: buffer) else {
            return .failure(.serverError(statusCode, String(localized: "Invalid transcription JSON response.", bundle: .module, comment: "Error message when transcription response JSON is invalid")))
        }

        let cleanedSegments = (decoded.segments ?? []).filter { !$0.text.isEmpty }
        if let onSegment {
            for seg in cleanedSegments {
                await onSegment(seg)
            }
        }

        let rawText = (decoded.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedText = rawText.isEmpty
            ? cleanedSegments.map(\.text).joined(separator: " ")
            : rawText
        guard !cleanedSegments.isEmpty || !resolvedText.isEmpty else {
            return .failure(.emptyTranscript)
        }

        let resolvedLang = decoded.language?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(
            CloudSTTResult(
                text: resolvedText,
                language: (resolvedLang?.isEmpty == false) ? resolvedLang : nil,
                durationSeconds: decoded.duration_seconds,
                segments: cleanedSegments,
                provider: decoded.provider,
                model: decoded.model
            )
        )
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
