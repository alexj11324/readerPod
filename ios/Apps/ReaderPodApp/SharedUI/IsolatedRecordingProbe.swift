#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import MediaToolbox
import Foundation
import Synchronization
import CryptoKit

/// Passive tap for two local QA phrases only. Does not record a microphone,
/// system audio, other sessions or a URL. No file work on the audio thread.
// Stream format stays on the tap. Blocking locks are unsafe in real-time audio.
// unchecked-sendable-justification: Single tap release-publishes immutable bytes to one acquire-reader.
private final class FixtureSamples: @unchecked Sendable {
    private let capacity = 12 * 1_024 * 1_024
    private let bytes: UnsafeMutableRawPointer
    private let used = Atomic<Int>(0)
    var format = AudioStreamBasicDescription()
    init() {
        bytes = .allocate(byteCount: capacity, alignment: 16)
        bytes.initializeMemory(as: UInt8.self, repeating: 0, count: capacity)
    }
    deinit { bytes.deallocate() }

    func append(_ chunk: AudioBuffer, frames: Int, start: Double) {
        let offset = used.load(ordering: .relaxed)
        let size = Int(chunk.mDataByteSize)
        guard frames > 0, size > 0, let source = chunk.mData, offset + 64 + size <= capacity else { return }
        let p = bytes.advanced(by: offset)
        p.storeBytes(of: start, as: Double.self)
        p.storeBytes(of: format.mSampleRate, toByteOffset: 8, as: Double.self)
        p.storeBytes(of: UInt64(frames), toByteOffset: 16, as: UInt64.self)
        p.storeBytes(of: UInt64(size), toByteOffset: 24, as: UInt64.self)
        p.storeBytes(of: UInt64(chunk.mNumberChannels), toByteOffset: 32, as: UInt64.self)
        p.storeBytes(of: UInt64(format.mFormatFlags), toByteOffset: 40, as: UInt64.self)
        p.storeBytes(of: UInt64(format.mBitsPerChannel), toByteOffset: 48, as: UInt64.self)
        p.storeBytes(of: mach_absolute_time(), toByteOffset: 56, as: UInt64.self)
        p.advanced(by: 64).copyMemory(from: source, byteCount: size)
        used.store(offset + 64 + size, ordering: .releasing)
    }

    func publish(_ destination: URL) {
        Task(priority: .utility) { [weak self] in
            var offset = 0
            for _ in 0..<240 {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                guard let self else { return }
                let end = self.used.load(ordering: .acquiring)
                guard end > offset else { continue }
                do { try Data(bytes: self.bytes, count: end).write(to: destination, options: .atomic) } catch { return }
                offset = end
            }
        }
    }
}

@MainActor
enum IsolatedRecordingProbe {
    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static let twoSpokenCues: (first: Data, second: Data)? = {
        let env = ProcessInfo.processInfo.environment
        guard let a = env["RP_QA_VTT_START"], let first = Data(base64Encoded: a),
              let b = env["RP_QA_VTT_MIDDLE"], let second = Data(base64Encoded: b),
              digest(first) == "20b71ee8ad5c995f76b0340a0e296f65ddec6ce28d5575fa952b78a217f1c6ca",
              digest(second) == "7e6c01f0e8eebf4c4fd5acab19164d8d9f8b117b03dfe9df92afd20625fb6dc1" else { return nil }
        return (first, second)
    }()

    static func attach(_ item: AVPlayerItem, local: URL) {
        guard twoSpokenCues != nil, local.isFileURL, local.lastPathComponent == "field-qa-spoken.wav",
              let content = try? Data(contentsOf: local), digest(content) == "9a9bd1ca0358a6b46b98ce5f1fb731d014c34bcabda73bf9ed12a84e7e3641a4" else { return }
        let samples = FixtureSamples()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(samples).toOpaque(),
            init: { _, info, storage in
                guard let info else { return }
                storage.pointee = Unmanaged<FixtureSamples>.fromOpaque(info).retain().toOpaque()
            },
            finalize: { tap in
                Unmanaged<FixtureSamples>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, stream in
                Unmanaged<FixtureSamples>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue().format = stream.pointee
            },
            unprepare: nil,
            process: { tap, requested, _, buffers, produced, flags in
                var interval = CMTimeRange.invalid
                guard MTAudioProcessingTapGetSourceAudio(tap, requested, buffers, flags, &interval, produced) == noErr,
                      buffers.pointee.mNumberBuffers > 0 else { return }
                let samples = Unmanaged<FixtureSamples>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                samples.append(buffers.pointee.mBuffers, frames: produced.pointee, start: interval.start.seconds)
            }
        )
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                          kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr,
              let tap else { return }
        let parameters = AVMutableAudioMixInputParameters()
        parameters.trackID = 1 // fixed PCM WAV single track, independently checked
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        item.audioMix = mix
        samples.publish(local.deletingLastPathComponent().appendingPathComponent("field-qa-postfx.dat"))
    }
}
#endif
