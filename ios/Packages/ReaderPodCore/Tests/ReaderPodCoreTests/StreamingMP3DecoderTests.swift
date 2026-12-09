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
}
