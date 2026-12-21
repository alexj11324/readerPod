import AVFoundation
import Foundation
import Testing
@testable import ReaderPodCore

@Suite("StreamingMP3Decoder incremental HTTP stream tests")
struct StreamingMP3DecoderTests {
    /// Generates N valid silent CBR MPEG-1 Layer III frames (44.1 kHz, 128 kbps, mono, 417 bytes/frame).
    private static func makeValidCBRMP3(frameCount: Int) -> Data {
        let frameSize = 417
        var data = Data(capacity: frameCount * frameSize)
        var frame = Data(count: frameSize)
        frame[0] = 0xFF
        frame[1] = 0xFB
        frame[2] = 0x90 // 128 kbps, 44.1 kHz, padding = 0
        frame[3] = 0xC4 // mono
        for _ in 0..<frameCount {
            data.append(frame)
        }
        return data
    }

    @Test("Decodes incremental MP3 byte chunks progressively BEFORE EOF")
    func decodesProgressivelyBeforeFinish() throws {
        let mp3 = Self.makeValidCBRMP3(frameCount: 24)
        let decoder = try StreamingMP3Decoder()
        defer { decoder.close() }

        var buffersEmittedBeforeEOF = 0
        var totalFramesBeforeEOF: AVAudioFramePosition = 0

        let chunkSize = 512
        var offset = 0
        while offset < mp3.count {
            let end = min(offset + chunkSize, mp3.count)
            let chunk = mp3.subdata(in: offset..<end)
            let pcmBuffers = try decoder.feed(chunk)
            if !pcmBuffers.isEmpty {
                buffersEmittedBeforeEOF += pcmBuffers.count
                totalFramesBeforeEOF += pcmBuffers.reduce(0) { $0 + AVAudioFramePosition($1.frameLength) }
            }
            offset = end
        }

        let tailBuffers = try decoder.finish()
        let totalFrames = totalFramesBeforeEOF + tailBuffers.reduce(0) { $0 + AVAudioFramePosition($1.frameLength) }

        #expect(decoder.outputFormat != nil)
        #expect(decoder.outputFormat?.sampleRate == 44_100)
        #expect(decoder.outputFormat?.channelCount == 1)
        #expect(buffersEmittedBeforeEOF >= 2, "Expected progressive PCM buffers BEFORE finish() / EOF")
        #expect(totalFrames > 15_000, "Expected decoded PCM frames for ~0.62s of MP3 audio")
        #expect(decoder.decodedDurationSeconds > 0.35)
    }

    @Test("Handles small 128-byte network fragments split across MP3 frame boundaries")
    func handlesArbitraryFragmentBoundaries() throws {
        let mp3 = Self.makeValidCBRMP3(frameCount: 16)
        let decoder = try StreamingMP3Decoder()
        defer { decoder.close() }

        var offset = 0
        var totalBuffers = 0
        while offset < mp3.count {
            let end = min(offset + 128, mp3.count)
            let pcm = try decoder.feed(mp3.subdata(in: offset..<end))
            totalBuffers += pcm.count
            offset = end
        }
        totalBuffers += try decoder.finish().count

        #expect(totalBuffers > 0)
        #expect(decoder.decodedFrameCount > 10_000)
    }

    /// Generates N valid silent CBR MPEG-2 Layer III frames (24 kHz, 48 kbps, mono, 144 bytes/frame — Microsoft Edge Neural format).
    private static func makeValid24kHzEdgeMP3(frameCount: Int) -> Data {
        // MPEG-2 (version bits 10), Layer III (01), no CRC (1) -> 0xFF, 0xF3
        // Bitrate index 6 (48 kbps for MPEG-2 Layer III = 0110), sample rate index 1 (24 kHz = 01), padding = 0 -> 0x64
        // Mono (11) -> 0xC0
        // Frame size = floor(72 * 48000 / 24000) = 144 bytes, 576 PCM samples/frame (24 ms/frame)
        let frameSize = 144
        var data = Data(capacity: frameCount * frameSize)
        var frame = Data(count: frameSize)
        frame[0] = 0xFF
        frame[1] = 0xF3
        frame[2] = 0x64
        frame[3] = 0xC0
        for _ in 0..<frameCount {
            data.append(frame)
        }
        return data
    }

    @Test("Network cuts preserve every decoded sample and the final paragraph duration",
          arguments: [31, 48], [24_000, 44_100])
    func fragmentedParagraphPlayback(frameCount: Int, sampleRate: Int) throws {
        let mp3 = sampleRate == 24_000
            ? Self.makeValid24kHzEdgeMP3(frameCount: frameCount)
            : Self.makeValidCBRMP3(frameCount: frameCount)
        let frameBytes = mp3.count / frameCount
        let expected = frameCount * (sampleRate == 24_000 ? 576 : 1152)

        // The player batches network bytes before decoding, but the last batch can be a single byte.
        for width in [frameBytes - 1, frameBytes + 1, 1024, 4096, mp3.count - 1, mp3.count] {
            let decoder = try StreamingMP3Decoder()
            var samples = 0
            for start in stride(from: 0, to: mp3.count, by: width) {
                let end = min(start + width, mp3.count)
                if end == mp3.count && start > 0 {
                    #expect(samples > 0, "No audio before the last fragment at width \(width)")
                }
                let buffers = try decoder.feed(mp3.subdata(in: start..<end))
                samples += buffers.reduce(0) { $0 + Int($1.frameLength) }
            }
            samples += try decoder.finish().reduce(0) { $0 + Int($1.frameLength) }
            #expect(samples == expected, "Fragment width \(width)")
            #expect(decoder.decodedDurationSeconds == Double(expected) / Double(sampleRate), "Fragment width \(width)")
        }
    }

    @Test("A warm audio clock starts each paragraph at its own seek offset", arguments: [24_000, 44_100, 48_000])
    func warmParagraphClock(sampleRate: Int64) {
        let checkpoints: [(offset: Double, frames: Int64, elapsed: Double)] = [
            (0, -1, 0), (0, 0, 0), (0, sampleRate / 2, 0.5),
            (1.25, 0, 1.25), (1.25, sampleRate / 2, 1.75), (1.25, sampleRate, 2)
        ]
        // A drained paragraph leaves the player's sample clock running (f42a525).
        for origin in [0, 1, 12_053, 3600 * sampleRate + 117] {
            for point in checkpoints {
                let elapsed = StreamingMP3AudioPlayer.resolvedAudioTimelinePosition(
                    baseOffsetSeconds: point.offset, sampleTime: origin + point.frames,
                    timelineZeroSampleTime: origin, sampleRate: Double(sampleRate), decodedDuration: 2
                )
                #expect(elapsed == point.elapsed, "Clock origin \(origin), offset \(point.offset), frames \(point.frames)")
            }
        }
    }

    @Test("Decodes 24 kHz MPEG-2 Layer III (Edge Neural format) with accurate PCM duration")
    func decodes24kHzEdgeNeuralMP3Accurately() throws {
        let frameCount = 50 // 50 * 576 = 28,800 samples = 1.20s at 24 kHz
        let mp3 = Self.makeValid24kHzEdgeMP3(frameCount: frameCount)
        let decoder = try StreamingMP3Decoder()
        defer { decoder.close() }

        var buffers = try decoder.feed(mp3)
        buffers.append(contentsOf: try decoder.finish())

        let format = try #require(decoder.outputFormat)
        #expect(format.sampleRate == 24_000)
        #expect(format.channelCount == 1)
        let expectedDuration = Double(decoder.decodedFrameCount) / 24_000.0
        #expect(abs(decoder.decodedDurationSeconds - expectedDuration) < 0.0001)
        #expect(decoder.decodedDurationSeconds > 1.0)
        #expect(decoder.decodedDurationSeconds < 1.4)
    }

    @Test(
        "AVAudioPlayerNode + AVAudioUnitTimePitch timeline tracks audio-timeline seconds at all playback rates and rebases cleanly across pause/resume",
        arguments: [0.75, 1.0, 1.5, 2.0]
    )
    func audioEngineTimelineAcrossRatesAndPauseResume(rate: Double) throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        timePitch.rate = Float(rate)

        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        engine.attach(player)
        engine.attach(timePitch)
        engine.connect(player, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)

        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 2048)
        try engine.start()
        defer { engine.stop() }

        let totalDuration: TimeInterval = 8.0
        let totalFrames = AVAudioFrameCount(totalDuration * format.sampleRate)
        let sourceBuffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
        sourceBuffer.frameLength = totalFrames

        let outBuffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048))

        player.scheduleBuffer(sourceBuffer, completionCallbackType: .dataPlayedBack) { _ in }
        player.play()

        func readValidPlayerTime() -> AVAudioTime? {
            guard let nodeTime = player.lastRenderTime,
                  nodeTime.isSampleTimeValid || nodeTime.isHostTimeValid else {
                return nil
            }
            guard let pt = player.playerTime(forNodeTime: nodeTime),
                  pt.isSampleTimeValid,
                  pt.sampleRate > 0 else {
                return nil
            }
            return pt
        }

        var baseOffset: TimeInterval = 0
        var timelineZero: AVAudioFramePosition = readValidPlayerTime()?.sampleTime ?? 0

        // Render 6 cycles (~0.512s wall clock) and check audio-timeline scaling matches `rate`.
        let cyclesFirstHalf = 6
        for _ in 0..<cyclesFirstHalf {
            _ = try engine.renderOffline(2048, to: outBuffer)
        }
        let ptBeforePause = try #require(readValidPlayerTime())
        let posBeforePause = StreamingMP3AudioPlayer.resolvedAudioTimelinePosition(
            baseOffsetSeconds: baseOffset,
            sampleTime: ptBeforePause.sampleTime,
            timelineZeroSampleTime: timelineZero,
            sampleRate: ptBeforePause.sampleRate,
            decodedDuration: totalDuration
        )
        let wallFirstHalf = Double(cyclesFirstHalf * 2048) / format.sampleRate
        let expectedFirstHalf = wallFirstHalf * rate
        // Allow small AVAudioUnitTimePitch initial lookahead (~0.12s).
        #expect(abs(posBeforePause - expectedFirstHalf) < 0.15)

        // Pause for 8 render cycles (~0.68s wall clock), then resume and rebase timeline zero.
        player.pause()
        for _ in 0..<8 {
            _ = try engine.renderOffline(2048, to: outBuffer)
        }

        player.play()
        baseOffset = posBeforePause
        timelineZero = readValidPlayerTime()?.sampleTime ?? 0

        let cyclesSecondHalf = 5
        for _ in 0..<cyclesSecondHalf {
            _ = try engine.renderOffline(2048, to: outBuffer)
        }
        let ptAfterResume = try #require(readValidPlayerTime())
        let posAfterResume = StreamingMP3AudioPlayer.resolvedAudioTimelinePosition(
            baseOffsetSeconds: baseOffset,
            sampleTime: ptAfterResume.sampleTime,
            timelineZeroSampleTime: timelineZero,
            sampleRate: ptAfterResume.sampleRate,
            decodedDuration: totalDuration
        )
        let wallSecondHalf = Double(cyclesSecondHalf * 2048) / format.sampleRate
        let expectedAfterResume = posBeforePause + wallSecondHalf * rate
        #expect(abs(posAfterResume - expectedAfterResume) < 0.02)
    }
}

@Test("Incomplete audio estimates use measured media only for the same voice and language")
func spokenDurationEstimateKeepsVoiceAndLanguageSeparate() {
    var estimates = SpokenDurationEstimates()
    estimates.observe(baseline: 10, decoded: 6, voiceID: "cedar", language: "en")
    #expect(estimates.estimate(baseline: 20, voiceID: "cedar", language: "en") == 12)
    #expect(estimates.estimate(baseline: 20, voiceID: "elm", language: "en") == 20)
    #expect(estimates.estimate(baseline: 20, voiceID: "cedar", language: "zh") == 20)
    estimates.observe(baseline: 10, decoded: .infinity, voiceID: "cedar", language: "en")
    #expect(estimates.estimate(baseline: 20, voiceID: "cedar", language: "en") == 12)
}
