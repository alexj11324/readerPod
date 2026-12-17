#if DEBUG && targetEnvironment(simulator)
import Darwin
import Foundation

/// Payload-free liveness witness; only an explicit synthetic Simulator launch can send it.
@MainActor
enum AddSourcesSnapshotWitness {
    private struct Endpoint {
        let socket: Int32
        let port: UInt16
        let token: String
    }

    private static var endpoint: Endpoint? = {
        let process = ProcessInfo.processInfo
        guard let rawToken = process.environment["READERPOD_TEST_ADD_SOURCES_HEARTBEAT"],
              let token = UUID(uuidString: rawToken),
              let rawPort = process.environment["READERPOD_TEST_ADD_SOURCES_PORT"],
              let port = UInt16(rawPort), port > 0,
              let screen = process.arguments.firstIndex(of: "--acceptance-screen"),
              screen + 1 < process.arguments.count,
              ["add_sources", "inbox"].contains(process.arguments[screen + 1]) else { return nil }
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            _ = Darwin.close(descriptor)
            return nil
        }
        return Endpoint(socket: descriptor, port: port, token: token.uuidString)
    }()
    private static var started = false

    static func signal(_ event: String) {
        guard let endpoint else { return }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = endpoint.port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let packet = Data((endpoint.token + "|" + event).utf8)
        _ = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                packet.withUnsafeBytes { bytes in
                    Darwin.sendto(endpoint.socket, bytes.baseAddress, bytes.count, 0, destination,
                                  socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    static func startRootHeartbeat() {
        guard endpoint != nil, !started else { return }
        started = true
        signal("root-appeared")
        Task { @MainActor in
            defer {
                if let endpoint { _ = Darwin.close(endpoint.socket) }
                endpoint = nil
            }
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
