import Foundation
import Testing
@testable import ReaderPodCore

private actor SafeDiagnosticCounter {
    private var count: Int = 0

    func increment() {
        count += 1
    }

    func value() -> Int {
        count
    }
}

// unchecked-sendable-justification: intentional test-only TSan negative probe fixture; never compiled into production targets.
private final class UnsynchronizedDiagnosticRaceBox: @unchecked Sendable {
    var value: Int = 0
}

/// Gate A (Issue #29): Apple Diagnostics positive controls and opt-in negative sanitizer probes.
///
/// - Normal CI & local runs execute ONLY the positive controls (must pass 100% under Swift 6 + TSan/ASan/UBSan).
/// - Negative probes are strictly opt-in via `READERPOD_DIAGNOSTIC_NEGATIVE_PROBE` and live exclusively inside
///   `ReaderPodCoreTests` (ZERO production target impact).
///   - `READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=tsan_race swift test --sanitize=thread --filter AppleDiagnosticsGateFixtureTests`
///   - `READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=asan_oob swift test --sanitize=address --filter AppleDiagnosticsGateFixtureTests`
@Suite("Apple Diagnostics Gate Fixtures (ReaderPodCore)")
struct AppleDiagnosticsGateFixtureTests {

    // MARK: - Positive Controls (Always Run & Pass)

    @Test("Positive Control [TSan]: actor-isolated concurrent mutations remain data-race-free")
    func actorIsolatedCounterIsRaceFreeUnderTSan() async {
        let counter = SafeDiagnosticCounter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    for _ in 0..<50 {
                        await counter.increment()
                    }
                }
            }
        }
        let finalValue = await counter.value()
        #expect(finalValue == 800)
    }

    @Test("Positive Control [ASan/UBSan]: Sendable value-type ContentBlock buffers round-trip cleanly")
    func valueTypeContentBlocksAreMemorySafeUnderASan() throws {
        let blocks = (0..<64).map { idx in
            ContentBlock(
                locatorID: "diag-p-\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "Deterministic diagnostic fixture paragraph \(idx)."
            )
        }
        let encoded = try JSONEncoder().encode(blocks)
        let decoded = try JSONDecoder().decode([ContentBlock].self, from: encoded)
        #expect(decoded == blocks)
        #expect(decoded.count == 64)
        #expect(decoded.first?.locatorID == "diag-p-0")
        #expect(decoded.last?.locatorID == "diag-p-63")
    }

    // MARK: - Opt-In Negative Sanitizer Probes (Proves Sanitizers Fail Non-Zero)

    @Test(
        "Negative Probe [TSan]: unsynchronized concurrent mutation triggers Thread Sanitizer failure",
        .enabled(if: ProcessInfo.processInfo.environment["READERPOD_DIAGNOSTIC_NEGATIVE_PROBE"] == "tsan_race")
    )
    func tsanDataRaceNegativeProbe() async {
        let box = UnsynchronizedDiagnosticRaceBox()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<5_000 {
                        box.value &+= 1
                    }
                }
            }
        }
        #expect(box.value > 0)
    }

    @Test(
        "Negative Probe [ASan]: heap out-of-bounds write triggers Address Sanitizer failure",
        .enabled(if: ProcessInfo.processInfo.environment["READERPOD_DIAGNOSTIC_NEGATIVE_PROBE"] == "asan_oob")
    )
    func asanHeapOverflowNegativeProbe() {
        let capacity = 4
        let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        pointer.initialize(repeating: 0x11, count: capacity)
        defer {
            pointer.deinitialize(count: capacity)
            pointer.deallocate()
        }
        // Intentional 1-byte out-of-bounds heap write when READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=asan_oob.
        pointer.advanced(by: capacity).pointee = 0xAA
        #expect(pointer.pointee == 0x11)
    }
}
