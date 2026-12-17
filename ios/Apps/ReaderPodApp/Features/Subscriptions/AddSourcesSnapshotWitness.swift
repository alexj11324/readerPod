#if DEBUG && targetEnvironment(simulator)
import Darwin
import Foundation

/// Payload-free liveness witness for existing synthetic XCTest routes. No normal or Release runtime.
@MainActor
enum AddSourcesSnapshotWitness {
    private static let prefix: String? = {
        let process = ProcessInfo.processInfo
        guard let raw = process.environment["READERPOD_TEST_ADD_SOURCES_HEARTBEAT"],
              let id = UUID(uuidString: raw),
              let screen = process.arguments.firstIndex(of: "--acceptance-screen"),
              screen + 1 < process.arguments.count,
              ["add_sources", "inbox"].contains(process.arguments[screen + 1]) else { return nil }
        return "app.readerpod.test.addsources." + id.uuidString.lowercased()
    }()
    private static var started = false

    static func signal(_ event: String) {
        guard let prefix else { return }
        _ = (prefix + "." + event).withCString { notify_post($0) }
    }

    static func startRootHeartbeat() {
        guard prefix != nil, !started else { return }
        started = true
        signal("root-appeared")
        Task { @MainActor in
            for _ in 0..<100 {
                guard !Task.isCancelled else { return }
                signal("main-beat")
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
            }
        }
    }
}
#endif
