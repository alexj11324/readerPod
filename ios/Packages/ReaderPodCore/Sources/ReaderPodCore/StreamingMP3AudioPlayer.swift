import AudioToolbox
@preconcurrency import AVFoundation
import Foundation
import os

public enum StreamingMP3Error: Error, Sendable {
    case audioFileStreamOpenFailed(OSStatus)
    case parseFailed(OSStatus)
    case converterCreationFailed
    case invalidHTTPResponse
    case httpStatus(Int)
    case rejectedResponseHeader(String)
    case emptyAudioStream
    case engineStartFailed(String)
}

/// User-facing playback failure and whether repeating the same request can help.
public enum AudioPlaybackFailure: Error, Equatable, Sendable {
    case retryable(String)
    case admission(EdgeQuotaError)
    case unavailable(String)
    case signInRequired(reauthenticate: Bool)
    case membershipChecking
    case membershipCheckUnavailable
    case voiceRequestDeclined

    public var signInAction: Bool? {
        if case .signInRequired(let reauthenticate) = self { return reauthenticate }
        return nil
    }

    public var needsMembershipRefresh: Bool {
        self == .membershipCheckUnavailable || self == .membershipChecking
    }

    /// Presentation only: server-side admission remains the authority.
    public static func localAdmission(requiredTier: SubscriptionTier, hasAccess: Bool,
                                      signedIn: Bool, confirmedFree: Bool,
                                      verifiedPaidTier: SubscriptionTier?, verificationUnavailable: Bool) -> Self? {
        guard !hasAccess else { return nil }
        guard signedIn else { return .signInRequired(reauthenticate: false) }
        let current: QuotaEffectiveTier?
        if confirmedFree { current = .free }
        else if verifiedPaidTier == .plus && requiredTier == .pro { current = .plus }
        else { current = nil }
        guard let current else {
            return verificationUnavailable ? .membershipCheckUnavailable : .membershipChecking
        }
        return .admission(.tierRequired(requiredTier: requiredTier, currentTier: current,
            code: requiredTier == .pro ? "FRONTIER_TTS_REQUIRES_PRO" : "STANDARD_TTS_REQUIRES_PLUS",
            serverMessage: nil))
    }

    public static var sessionVerificationFailed: Self {
        .retryable(String(localized: "Session verification unavailable", bundle: .module))
    }

    /// 401 requires an actual authentication action; 403 (including UNKNOWN_SKU)
    /// is a refusal, never proof of expiration. 402 is only a generic refusal
    /// after the shared audio-admission parser has found no recognized payload.
    public static func httpRefusal(statusCode: Int) -> Self? {
        switch statusCode {
        case 401: return .signInRequired(reauthenticate: true)
        case 402, 403: return .voiceRequestDeclined
        default: return nil
        }
    }

    public var canRetry: Bool {
        switch self {
        case .retryable, .membershipChecking, .membershipCheckUnavailable, .admission(.membershipUnavailable):
            return true
        case .unavailable, .signInRequired, .voiceRequestDeclined, .admission:
            return false
        }
    }

    /// No guessed checkout: show only an explicit, higher paid tier for a
    /// known effective account tier. A trial may continue with a paid Pro plan.
    public var preferredUpgradeTier: SubscriptionTier? {
        switch self {
        case .admission(.tierRequired(let required, let current, _, _)):
            return Self.higherPaidTier(required, than: current)
        case .admission(.quotaExceeded(let current, let recommended, _, _, _, _)):
            return Self.higherPaidTier(recommended, than: current)
        default:
            return nil
        }
    }

    private static func higherPaidTier(_ target: SubscriptionTier?, than current: QuotaEffectiveTier?) -> SubscriptionTier? {
        guard let target, target != .free, let current else { return nil }
        switch current {
        case .free: return target
        case .trial, .plus: return target == .pro ? target : nil
        case .pro: return nil
        }
    }

    public var isFrontierAllowanceExhausted: Bool {
        if case .admission(.quotaExceeded(let current, _, _, _, "FRONTIER_TTS_DURATION_EXCEEDED", _)) = self {
            return current == .trial || current == .pro
        }
        return false
    }

    private var frontierAllowanceMessage: String? {
        switch self {
        case .admission(.quotaExceeded(.trial, _, _, _, "FRONTIER_TTS_DURATION_EXCEEDED", _)):
            return String(localized: "Trial Frontier allowance reached", bundle: .module)
        case .admission(.quotaExceeded(.pro, _, _, _, "FRONTIER_TTS_DURATION_EXCEEDED", _)):
            return String(localized: "Monthly Frontier allowance reached", bundle: .module)
        case .admission(.quotaExceeded(_, _, _, _, "FRONTIER_TTS_DURATION_EXCEEDED", _)):
            return String(localized: "Usage limit reached", bundle: .module)
        default: return nil
        }
    }

    public var message: String {
        if let frontierAllowanceMessage { return frontierAllowanceMessage }
        switch self {
        case .retryable(let message), .unavailable(let message): return message
        case .signInRequired: return String(localized: "Sign In Required", bundle: .module)
        case .membershipChecking: return String(localized: "Checking membership", bundle: .module)
        case .membershipCheckUnavailable: return String(localized: "Membership check unavailable", bundle: .module)
        case .voiceRequestDeclined: return String(localized: "Voice request declined", bundle: .module)
        case .admission(.tierRequired(.pro, let currentTier, _, _)):
            if currentTier == .free {
                return String(
                    localized: "Frontier AI voices require ReaderPod Pro. Upgrade to Plus for unlimited Standard AI voices, or Pro for Frontier AI voices.",
                    bundle: .module,
                    comment: "Audio playback error when a Free user requests a Pro-only Frontier voice"
                )
            }
            return String(
                localized: "This voice requires ReaderPod Pro. Upgrade to Pro or choose a Standard AI voice.",
                bundle: .module,
                comment: "Audio playback error when a Plus user requests a Pro-only voice"
            )
        case .admission(let error): return error.userMessage
        }
    }

    public var compactMessage: String {
        if let frontierAllowanceMessage { return frontierAllowanceMessage }
        switch self {
        case .signInRequired, .membershipChecking, .membershipCheckUnavailable, .voiceRequestDeclined: return message
        case .retryable:
            return String(localized: "Couldn't play · Tap to retry", bundle: .module, comment: "Compact audio playback retry prompt")
        case .unavailable:
            return String(localized: "No compatible voice available", bundle: .module, comment: "Compact audio playback error when no voice is available")
        case .admission(.tierRequired(.pro, _, _, _)):
            return String(localized: "ReaderPod Pro required", bundle: .module, comment: "Compact audio playback error when Pro is required")
        case .admission(.tierRequired):
            return String(localized: "Voice plan required", bundle: .module, comment: "Compact audio playback error when a paid voice plan is required")
        case .admission(.quotaExceeded(_, _, _, _, "DAILY_QUOTA_EXCEEDED", _)):
            return String(localized: "Daily allowance reached", bundle: .module, comment: "Compact audio playback error when daily quota is exhausted")
        case .admission(.quotaExceeded):
            return String(localized: "Usage limit reached", bundle: .module, comment: "Compact audio playback error when usage limit is exhausted")
        case .admission(.rateLimited):
            return String(localized: "Audio temporarily limited", bundle: .module, comment: "Compact audio playback error when rate limited")
        case .admission(.membershipUnavailable):
            return String(localized: "Membership check unavailable", bundle: .module, comment: "Compact audio playback error when membership verification is temporarily unavailable")
        }
    }
}

/// Incremental CoreAudio (`AudioFileStream` + `AVAudioConverter`) MP3 decoder.
///
/// Accepts arbitrary incoming byte chunks from an HTTP stream (`Transfer-Encoding: chunked`)
/// and yields decoded Float32 PCM `AVAudioPCMBuffer` instances progressively as packets arrive,
/// without waiting for `Content-Length` or EOF.
public final class StreamingMP3Decoder {
    private struct ParsedPacket {
        let data: Data
        let framesInPacket: UInt32
    }

    private var streamID: AudioFileStreamID?
    private var sourceASBD: AudioStreamBasicDescription?
    private var compressedFormat: AVAudioFormat?
    public private(set) var outputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var pendingPackets: [ParsedPacket] = []
    public private(set) var decodedFrameCount: AVAudioFramePosition = 0
    private var isClosed: Bool = false

    public var decodedDurationSeconds: TimeInterval {
        guard let sampleRate = outputFormat?.sampleRate, sampleRate > 0 else { return 0 }
        return Double(decodedFrameCount) / sampleRate
    }

    public init() throws {
        var openedID: AudioFileStreamID?
        let clientData = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioFileStreamOpen(
            clientData,
            { clientData, audioFileStream, propertyID, _ in
                let decoder = Unmanaged<StreamingMP3Decoder>.fromOpaque(clientData).takeUnretainedValue()
                decoder.handlePropertyChange(streamID: audioFileStream, propertyID: propertyID)
            },
            { clientData, numberBytes, numberPackets, inputData, packetDescriptions in
                let decoder = Unmanaged<StreamingMP3Decoder>.fromOpaque(clientData).takeUnretainedValue()
                decoder.handlePackets(
                    numberBytes: numberBytes,
                    numberPackets: numberPackets,
                    inputData: inputData,
                    packetDescriptions: packetDescriptions
                )
            },
            kAudioFileMP3Type,
            &openedID
        )
        guard status == noErr, let openedID else {
            throw StreamingMP3Error.audioFileStreamOpenFailed(status)
        }
        self.streamID = openedID
    }

    deinit {
        close()
    }

    public func close() {
        guard !isClosed else { return }
        isClosed = true
        if let id = streamID {
            AudioFileStreamClose(id)
            streamID = nil
        }
        pendingPackets.removeAll(keepingCapacity: false)
    }

    /// Feeds raw MP3 bytes into `AudioFileStreamParseBytes` and returns any newly decoded PCM buffers.
    public func feed(_ chunk: Data) throws -> [AVAudioPCMBuffer] {
        guard !isClosed, let streamID, !chunk.isEmpty else { return [] }
        let status: OSStatus = chunk.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return noErr }
            return AudioFileStreamParseBytes(
                streamID,
                UInt32(chunk.count),
                baseAddress,
                AudioFileStreamParseFlags(rawValue: 0)
            )
        }
        guard status == noErr else {
            throw StreamingMP3Error.parseFailed(status)
        }
        return try drainPendingPackets(flushAtEnd: false)
    }

    /// Flushes any remaining buffered packets and decoder delay frames at end-of-stream.
    public func finish() throws -> [AVAudioPCMBuffer] {
        guard !isClosed else { return [] }
        let buffers = try drainPendingPackets(flushAtEnd: true)
        close()
        return buffers
    }

    private func handlePropertyChange(streamID: AudioFileStreamID, propertyID: AudioFileStreamPropertyID) {
        guard propertyID == kAudioFileStreamProperty_DataFormat else { return }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioFileStreamGetProperty(streamID, kAudioFileStreamProperty_DataFormat, &size, &asbd)
        guard status == noErr, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 else { return }

        guard let inFormat = AVAudioFormat(streamDescription: &asbd),
              let outFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: asbd.mSampleRate,
                  channels: asbd.mChannelsPerFrame,
                  interleaved: false
              ),
              let newConverter = AVAudioConverter(from: inFormat, to: outFormat) else {
            return
        }
        sourceASBD = asbd
        compressedFormat = inFormat
        outputFormat = outFormat
        converter = newConverter
    }

    private func handlePackets(
        numberBytes: UInt32,
        numberPackets: UInt32,
        inputData: UnsafeRawPointer,
        packetDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard numberPackets > 0, numberBytes > 0 else { return }
        if let packetDescriptions {
            for i in 0..<Int(numberPackets) {
                let desc = packetDescriptions[i]
                let start = Int(desc.mStartOffset)
                let size = Int(desc.mDataByteSize)
                guard start >= 0, size > 0, start + size <= Int(numberBytes) else { continue }
                let packetData = Data(bytes: inputData.advanced(by: start), count: size)
                pendingPackets.append(
                    ParsedPacket(data: packetData, framesInPacket: desc.mVariableFramesInPacket)
                )
            }
        } else {
            let bytesPerPacket = Int(numberBytes) / Int(numberPackets)
            guard bytesPerPacket > 0 else { return }
            for i in 0..<Int(numberPackets) {
                let start = i * bytesPerPacket
                let packetData = Data(bytes: inputData.advanced(by: start), count: bytesPerPacket)
                pendingPackets.append(ParsedPacket(data: packetData, framesInPacket: 0))
            }
        }
    }

    private func drainPendingPackets(flushAtEnd: Bool) throws -> [AVAudioPCMBuffer] {
        guard let converter, let compressedFormat, let outputFormat else {
            return []
        }

        var outputBuffers: [AVAudioPCMBuffer] = []
        let framesPerPacket = max(Int(sourceASBD?.mFramesPerPacket ?? 1152), 1152)
        let batchSize = 8

        while !pendingPackets.isEmpty {
            let count = min(batchSize, pendingPackets.count)
            let slice = Array(pendingPackets.prefix(count))
            pendingPackets.removeFirst(count)

            let maxPacketBytes = slice.map(\.data.count).max() ?? 0
            let totalBytes = slice.reduce(0) { $0 + $1.data.count }
            guard maxPacketBytes > 0, totalBytes > 0 else { continue }

            let compressedBuffer = AVAudioCompressedBuffer(
                format: compressedFormat,
                packetCapacity: AVAudioPacketCount(slice.count),
                maximumPacketSize: maxPacketBytes
            )
            let destRaw = compressedBuffer.data
            guard let destDescs = compressedBuffer.packetDescriptions else { continue }
            var byteOffset = 0
            for (idx, packet) in slice.enumerated() {
                packet.data.withUnsafeBytes { src in
                    if let base = src.baseAddress {
                        destRaw.advanced(by: byteOffset).copyMemory(from: base, byteCount: packet.data.count)
                    }
                }
                destDescs[idx] = AudioStreamPacketDescription(
                    mStartOffset: Int64(byteOffset),
                    mVariableFramesInPacket: packet.framesInPacket,
                    mDataByteSize: UInt32(packet.data.count)
                )
                byteOffset += packet.data.count
            }
            compressedBuffer.packetCount = AVAudioPacketCount(slice.count)
            compressedBuffer.byteLength = UInt32(totalBytes)

            let outCapacity = AVAudioFrameCount(max(4096, slice.count * framesPerPacket + 2048))
            guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outCapacity) else {
                continue
            }

            var provided = false
            var convertError: NSError?
            let status = converter.convert(to: pcmBuffer, error: &convertError) { _, outStatus in
                if !provided {
                    provided = true
                    outStatus.pointee = .haveData
                    return compressedBuffer
                }
                outStatus.pointee = .noDataNow
                return nil
            }
            if status == .error {
                // Reset converter cleanly if a single corrupted frame appears so subsequent frames survive
                converter.reset()
                continue
            }
            if pcmBuffer.frameLength > 0 {
                decodedFrameCount += AVAudioFramePosition(pcmBuffer.frameLength)
                outputBuffers.append(pcmBuffer)
            }
        }

        if flushAtEnd {
            let flushCapacity = AVAudioFrameCount(max(4096, framesPerPacket * 4))
            if let tailBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: flushCapacity) {
                var convertError: NSError?
                let status = converter.convert(to: tailBuffer, error: &convertError) { _, outStatus in
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if status != .error && tailBuffer.frameLength > 0 {
                    decodedFrameCount += AVAudioFramePosition(tailBuffer.frameLength)
                    outputBuffers.append(tailBuffer)
                }
            }
        }

        return outputBuffers
    }
}

/// Native iOS/macOS real-time HTTP streaming MP3 player backed by `AudioFileStream` + `AVAudioConverter`
/// + `AVAudioEngine` (`AVAudioPlayerNode` -> `AVAudioUnitTimePitch` -> `mainMixerNode`).
///
/// Plays chunked `audio/mpeg` streams progressively via `ResilientHTTPClient.shared.bytes(for:)` as soon
/// as the first MP3 packets arrive, while supporting glitch-free live playback rate changes (`0.8x–2.0x`),
/// pause/resume, intra-block seeking on completed data, and background R2/in-memory capture.
@MainActor
public final class StreamingMP3AudioPlayer {
    public private(set) var isPlaying: Bool = false
    public private(set) var isStreaming: Bool = false
    public private(set) var decodedDuration: TimeInterval = 0
    public private(set) var accumulatedData: Data = Data()

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private var attachedNodes = false
    private var configuredFormat: AVAudioFormat?

    private var sessionID = UUID()
    private var streamTask: Task<Void, Never>?
    private var pendingBuffers = 0
    private var streamFinished = false
    private var hasStartedPlayback = false
    private var isPausedForUnderrun = false
    private var currentRate: Double = 1.0
    private var baseOffsetSeconds: TimeInterval = 0
    private var pausedElapsedSeconds: TimeInterval = 0
    private var playbackTimelineZeroSampleTime: AVAudioFramePosition = 0
    private var hasPlaybackTimelineZero = false
    private var lastWarmPausedSampleTime: AVAudioFramePosition = 0
    private var onCompleteHandler: ((Data, TimeInterval) -> Void)?

    public init() {}

    public var currentTime: TimeInterval {
        if !isPlaying || isPausedForUnderrun {
            return pausedElapsedSeconds
        }
        guard hasStartedPlayback,
              let playerTime = currentValidPlayerTime() else {
            return baseOffsetSeconds
        }
        if !hasPlaybackTimelineZero {
            playbackTimelineZeroSampleTime = playerTime.sampleTime
            hasPlaybackTimelineZero = true
        }
        return Self.resolvedAudioTimelinePosition(
            baseOffsetSeconds: baseOffsetSeconds,
            sampleTime: playerTime.sampleTime,
            timelineZeroSampleTime: playbackTimelineZeroSampleTime,
            sampleRate: playerTime.sampleRate,
            decodedDuration: decodedDuration
        )
    }

    nonisolated internal static func resolvedAudioTimelinePosition(
        baseOffsetSeconds: TimeInterval,
        sampleTime: AVAudioFramePosition,
        timelineZeroSampleTime: AVAudioFramePosition,
        sampleRate: Double,
        decodedDuration: TimeInterval
    ) -> TimeInterval {
        guard sampleRate > 0 else { return max(0, baseOffsetSeconds) }
        let streamSampleTime = max(0, sampleTime - timelineZeroSampleTime)
        let elapsed = max(0, baseOffsetSeconds) + Double(streamSampleTime) / sampleRate
        if decodedDuration > 0 {
            return min(max(0, elapsed), decodedDuration)
        }
        return max(0, elapsed)
    }

    public func setRate(_ rate: Double) {
        let clamped = min(max(rate, 0.5), 2.5)
        currentRate = clamped
        timePitch.rate = Float(clamped)
    }

    public func pause() {
        guard isPlaying else { return }
        if !isPausedForUnderrun {
            pausedElapsedSeconds = currentTime
            playerNode.pause()
        }
        isPausedForUnderrun = false
        isPlaying = false
    }

    public func resume() {
        guard !isPlaying, hasStartedPlayback else { return }
        do {
            if !engine.isRunning {
                try engine.start()
            }
            timePitch.rate = Float(currentRate)
            if pendingBuffers > 0 {
                isPausedForUnderrun = false
                playerNode.play()
                rebasePlaybackTimelineZero(baseOffset: pausedElapsedSeconds)
                isPlaying = true
            } else if isStreaming {
                isPausedForUnderrun = true
                isPlaying = true
            } else {
                isPlaying = false
            }
        } catch {
            isPlaying = false
        }
    }

    public func stop() {
        stop(shuttingDownEngine: true, clearingScheduledAudio: true)
    }

    public func stopForNewPlayback() {
        // Keep a warm engine across back-to-back paragraph playback; redundant node/engine
        // resets synchronously wait on CoreAudio worker threads when the previous stream already drained.
        let shouldClearScheduledAudio = isPlaying || isStreaming || hasStartedPlayback || pendingBuffers > 0
        stop(shuttingDownEngine: false, clearingScheduledAudio: shouldClearScheduledAudio)
    }

    private func stop(shuttingDownEngine: Bool, clearingScheduledAudio: Bool) {
        sessionID = UUID()
        streamTask?.cancel()
        streamTask = nil
        onCompleteHandler = nil
        pendingBuffers = 0
        streamFinished = false
        hasStartedPlayback = false
        isPausedForUnderrun = false
        isPlaying = false
        isStreaming = false
        baseOffsetSeconds = 0
        pausedElapsedSeconds = 0
        decodedDuration = 0
        accumulatedData = Data()
        playbackTimelineZeroSampleTime = 0
        hasPlaybackTimelineZero = false
        if clearingScheduledAudio, attachedNodes {
            lastWarmPausedSampleTime = 0
            playerNode.stop()
            playerNode.reset()
        }
        if shuttingDownEngine, engine.isRunning {
            lastWarmPausedSampleTime = 0
            engine.stop()
        }
    }

    /// Streams `audio/mpeg` bytes over HTTP via `ResilientHTTPClient.shared.bytes(for:)` and begins
    /// playback as soon as the first MP3 packets decode.
    public func playStream(
        request: URLRequest,
        rate: Double,
        httpClient: ResilientHTTPClient = .shared,
        onHeaderValidation: (@MainActor (HTTPURLResponse) -> String?)? = nil,
        canContinue: (@MainActor () -> Bool)? = nil,
        onFirstAudio: (@MainActor () -> Void)? = nil,
        onDecodedDurationFinalized: (@MainActor (TimeInterval) -> Void)? = nil,
        onComplete: (@MainActor (Data, TimeInterval) -> Void)? = nil,
        onError: (@MainActor (Error) -> Void)? = nil
    ) {
        stopForNewPlayback()
        let activeSession = UUID()
        sessionID = activeSession
        currentRate = min(max(rate, 0.5), 2.5)
        isStreaming = true
        onCompleteHandler = onComplete

        streamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (bytes, response) = try await httpClient.bytes(for: request)
                guard !Task.isCancelled, self.sessionID == activeSession else { return }
                guard canContinue?() != false else {
                    self.stopForNewPlayback()
                    throw CancellationError()
                }
                guard let http = response as? HTTPURLResponse else {
                    throw StreamingMP3Error.invalidHTTPResponse
                }
                if let rejectionReason = onHeaderValidation?(http) {
                    throw StreamingMP3Error.rejectedResponseHeader(rejectionReason)
                }
                guard (200...299).contains(http.statusCode) else {
                    // Use the one shared admission decoder before the opaque
                    // 402 fallback. The 4KiB streaming error-body bound remains.
                    if [402, 429, 503].contains(http.statusCode) {
                        let limit = 4_096
                        var body: Data?
                        if http.mimeType == "application/json" {
                            var bounded = Data()
                            for try await byte in bytes.prefix(limit + 1) {
                                bounded.append(byte)
                            }
                            if bounded.count <= limit { body = bounded }
                        }
                        if let quotaError = EdgeQuotaError.parseAudioAdmission(response: http, data: body) {
                            if case .membershipUnavailable = quotaError,
                               !EdgeQuotaError.hasMembershipUnavailableHeader(http) {
                                httpClient.revertCircuitBreakerFailure(for: request.url)
                            }
                            throw quotaError
                        }
                    }
                    if let refusal = AudioPlaybackFailure.httpRefusal(statusCode: http.statusCode) {
                        throw refusal
                    }
                    throw StreamingMP3Error.httpStatus(http.statusCode)
                }

                let decoder = try StreamingMP3Decoder()
                defer { decoder.close() }

                var pendingBytes: [UInt8] = []
                pendingBytes.reserveCapacity(4096)
                var receivedTotalBytes = 0
                var firedFirstAudio = false

                @MainActor
                func processChunk(_ chunk: Data) throws {
                    guard self.sessionID == activeSession else { return }
                    guard canContinue?() != false else {
                        self.stopForNewPlayback()
                        throw CancellationError()
                    }
                    self.accumulatedData.append(chunk)
                    let buffers = try decoder.feed(chunk)
                    if let format = decoder.outputFormat, !buffers.isEmpty {
                        try self.ensureEngineConfigured(for: format)
                        self.decodedDuration = decoder.decodedDurationSeconds
                        for pcm in buffers {
                            self.schedule(pcmBuffer: pcm, session: activeSession)
                        }
                        if !firedFirstAudio {
                            firedFirstAudio = true
                            self.hasStartedPlayback = true
                            self.isPlaying = true
                            self.isPausedForUnderrun = false
                            self.timePitch.rate = Float(self.currentRate)
                            self.playerNode.play()
                            self.rebasePlaybackTimelineZero(baseOffset: 0)
                            onFirstAudio?()
                        } else if self.isPausedForUnderrun && self.isPlaying {
                            self.isPausedForUnderrun = false
                            self.timePitch.rate = Float(self.currentRate)
                            self.playerNode.play()
                            self.rebasePlaybackTimelineZero(baseOffset: self.pausedElapsedSeconds)
                        }
                    }
                }

                for try await byte in bytes {
                    if Task.isCancelled || self.sessionID != activeSession { return }
                    pendingBytes.append(byte)
                    receivedTotalBytes += 1
                    // Use a smaller initial threshold (~1024 bytes ≈ 2-3 MP3 frames) for lowest TTFA,
                    // then 4096-byte batches for efficient steady-state decoding.
                    let flushThreshold = firedFirstAudio ? 4096 : 1024
                    if pendingBytes.count >= flushThreshold {
                        let chunk = Data(pendingBytes)
                        pendingBytes.removeAll(keepingCapacity: true)
                        try processChunk(chunk)
                    }
                }

                guard !Task.isCancelled, self.sessionID == activeSession else { return }
                guard canContinue?() != false else {
                    self.stopForNewPlayback()
                    throw CancellationError()
                }
                if !pendingBytes.isEmpty {
                    let tail = Data(pendingBytes)
                    pendingBytes.removeAll(keepingCapacity: false)
                    try processChunk(tail)
                }

                let finalBuffers = try decoder.finish()
                if let format = decoder.outputFormat, !finalBuffers.isEmpty {
                    try self.ensureEngineConfigured(for: format)
                    self.decodedDuration = decoder.decodedDurationSeconds
                    for pcm in finalBuffers {
                        self.schedule(pcmBuffer: pcm, session: activeSession)
                    }
                    if !firedFirstAudio {
                        firedFirstAudio = true
                        self.hasStartedPlayback = true
                        self.isPlaying = true
                        self.isPausedForUnderrun = false
                        self.timePitch.rate = Float(self.currentRate)
                        self.playerNode.play()
                        self.rebasePlaybackTimelineZero(baseOffset: 0)
                        onFirstAudio?()
                    } else if self.isPausedForUnderrun && self.isPlaying {
                        self.isPausedForUnderrun = false
                        self.timePitch.rate = Float(self.currentRate)
                        self.playerNode.play()
                        self.rebasePlaybackTimelineZero(baseOffset: self.pausedElapsedSeconds)
                    }
                }

                guard receivedTotalBytes > 256, firedFirstAudio else {
                    throw StreamingMP3Error.emptyAudioStream
                }

                self.isStreaming = false
                self.streamFinished = true
                self.decodedDuration = max(self.decodedDuration, decoder.decodedDurationSeconds)
                onDecodedDurationFinalized?(self.decodedDuration)
                self.finishIfDrained(session: activeSession)
            } catch is CancellationError {
                // Expected cancellation on stop/skip/voice switch
            } catch let urlError as URLError where urlError.code == .cancelled {
                // Expected cancellation
            } catch {
                guard !Task.isCancelled, self.sessionID == activeSession else { return }
                guard canContinue?() != false else {
                    self.stopForNewPlayback()
                    return
                }
                self.isStreaming = false
                self.isPlaying = false
                self.hasStartedPlayback = false
                self.onCompleteHandler = nil
                onError?(error)
            }
        }
    }

    /// Plays already-buffered MP3 bytes (e.g. from prefetch cache or intra-paragraph seek) using the
    /// same `AVAudioEngine` + `AVAudioUnitTimePitch` pipeline.
    public func playData(
        _ data: Data,
        rate: Double,
        startOffset: TimeInterval = 0,
        onComplete: (@MainActor (Data, TimeInterval) -> Void)? = nil,
        onError: (@MainActor (Error) -> Void)? = nil
    ) {
        stopForNewPlayback()
        let activeSession = UUID()
        sessionID = activeSession
        currentRate = min(max(rate, 0.5), 2.5)
        accumulatedData = data
        onCompleteHandler = onComplete

        do {
            let decoder = try StreamingMP3Decoder()
            defer { decoder.close() }

            var allBuffers = try decoder.feed(data)
            allBuffers.append(contentsOf: try decoder.finish())

            guard let format = decoder.outputFormat, !allBuffers.isEmpty else {
                throw StreamingMP3Error.emptyAudioStream
            }

            try ensureEngineConfigured(for: format)
            decodedDuration = decoder.decodedDurationSeconds

            let sampleRate = format.sampleRate
            let clampedOffset = min(max(0, startOffset), max(decodedDuration - 0.05, 0))
            let framesToSkip = AVAudioFramePosition(clampedOffset * sampleRate)

            var cursor: AVAudioFramePosition = 0
            var scheduledAny = false
            for buffer in allBuffers {
                let len = AVAudioFramePosition(buffer.frameLength)
                let bufferEnd = cursor + len
                defer { cursor = bufferEnd }
                if bufferEnd <= framesToSkip { continue }
                if cursor < framesToSkip {
                    let trimFrames = AVAudioFrameCount(framesToSkip - cursor)
                    if let sliced = Self.sliceBuffer(buffer, startingAt: trimFrames) {
                        schedule(pcmBuffer: sliced, session: activeSession)
                        scheduledAny = true
                    }
                } else {
                    schedule(pcmBuffer: buffer, session: activeSession)
                    scheduledAny = true
                }
            }

            guard scheduledAny else {
                throw StreamingMP3Error.emptyAudioStream
            }

            hasStartedPlayback = true
            isPlaying = true
            isPausedForUnderrun = false
            streamFinished = true
            timePitch.rate = Float(currentRate)
            playerNode.play()
            rebasePlaybackTimelineZero(baseOffset: clampedOffset)
        } catch {
            guard sessionID == activeSession else { return }
            isPlaying = false
            isPausedForUnderrun = false
            hasStartedPlayback = false
            onCompleteHandler = nil
            onError?(error)
        }
    }

    private func currentValidPlayerTime() -> AVAudioTime? {
        guard let nodeTime = playerNode.lastRenderTime,
              nodeTime.isSampleTimeValid || nodeTime.isHostTimeValid else {
            return nil
        }
        guard let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.isSampleTimeValid,
              playerTime.sampleRate > 0 else {
            return nil
        }
        return playerTime
    }

    private func rebasePlaybackTimelineZero(baseOffset: TimeInterval) {
        let clampedBase = max(0, baseOffset)
        baseOffsetSeconds = clampedBase
        pausedElapsedSeconds = clampedBase
        if let playerTime = currentValidPlayerTime() {
            playbackTimelineZeroSampleTime = playerTime.sampleTime
            hasPlaybackTimelineZero = true
        } else if lastWarmPausedSampleTime > 0 {
            // Resuming a warm node that was paused rather than reset: capture sampleTime lazily
            // on the first valid render cycle so we never subtract 0 from a prior block's sampleTime.
            playbackTimelineZeroSampleTime = lastWarmPausedSampleTime
            hasPlaybackTimelineZero = false
        } else {
            playbackTimelineZeroSampleTime = 0
            hasPlaybackTimelineZero = true
        }
    }

    private func ensureEngineConfigured(for format: AVAudioFormat) throws {
        let needsReconnect: Bool = {
            guard let configuredFormat else { return true }
            return abs(configuredFormat.sampleRate - format.sampleRate) > 1.0
                || configuredFormat.channelCount != format.channelCount
        }()

        if !attachedNodes {
            engine.attach(playerNode)
            engine.attach(timePitch)
            attachedNodes = true
        }

        if needsReconnect {
            if engine.isRunning {
                playerNode.stop()
                engine.stop()
            }
            engine.disconnectNodeOutput(playerNode)
            engine.disconnectNodeOutput(timePitch)
            engine.connect(playerNode, to: timePitch, format: format)
            engine.connect(timePitch, to: engine.mainMixerNode, format: format)
            configuredFormat = format
        }

        if !engine.isRunning {
            engine.prepare()
            do {
                try engine.start()
            } catch {
                throw StreamingMP3Error.engineStartFailed(error.localizedDescription)
            }
        }
    }

    private func schedule(pcmBuffer: AVAudioPCMBuffer, session: UUID) {
        pendingBuffers += 1
        playerNode.scheduleBuffer(pcmBuffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.sessionID == session else { return }
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
                if self.pendingBuffers == 0 && self.isStreaming && self.isPlaying && !self.isPausedForUnderrun {
                    self.pausedElapsedSeconds = self.currentTime
                    self.playerNode.pause()
                    self.isPausedForUnderrun = true
                }
                self.finishIfDrained(session: session)
            }
        }
    }

    private func finishIfDrained(session: UUID) {
        guard sessionID == session, streamFinished, pendingBuffers == 0 else { return }
        let completedData = accumulatedData
        let completedDuration = decodedDuration
        let handler = onCompleteHandler
        onCompleteHandler = nil
        if attachedNodes {
            lastWarmPausedSampleTime = currentValidPlayerTime()?.sampleTime ?? lastWarmPausedSampleTime
            playerNode.pause()
        }
        isPausedForUnderrun = false
        isPlaying = false
        hasStartedPlayback = false
        pausedElapsedSeconds = completedDuration
        handler?(completedData, completedDuration)
    }

    private static func sliceBuffer(
        _ buffer: AVAudioPCMBuffer,
        startingAt frameOffset: AVAudioFrameCount
    ) -> AVAudioPCMBuffer? {
        guard frameOffset < buffer.frameLength else { return nil }
        let remaining = buffer.frameLength - frameOffset
        guard let sliced = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: remaining),
              let srcChannels = buffer.floatChannelData,
              let dstChannels = sliced.floatChannelData else {
            return nil
        }
        sliced.frameLength = remaining
        let channelCount = Int(buffer.format.channelCount)
        let offset = Int(frameOffset)
        let byteCount = Int(remaining) * MemoryLayout<Float>.size
        for ch in 0..<channelCount {
            dstChannels[ch].update(from: srcChannels[ch].advanced(by: offset), count: Int(remaining))
            _ = byteCount
        }
        return sliced
    }
}
