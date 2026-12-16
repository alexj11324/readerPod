import CryptoKit
import Foundation

/// The commands-v1 authority is separate from ranking signals. Neither an alert,
/// a successful GET, nor a 200 from the legacy endpoint is proof of a write.
public struct DiscoverPreferenceVersion: Equatable, Sendable {
    fileprivate static let policy = "owner-preferences-v1"
    public let epoch: UUID
    public let revision: Int

    fileprivate init(epoch: UUID, revision: Int) {
        self.epoch = epoch
        self.revision = revision
    }

    public static func verified(_ data: Data) -> Self? {
        struct Version: Decodable {
            let policy: String
            let reset_epoch: UUID
            let revision: Int
        }
        guard data.count <= 4096, let value = try? JSONDecoder().decode(Version.self, from: data),
              value.policy == policy, value.revision >= 0, value.revision < Int.max else { return nil }
        return Self(epoch: value.reset_epoch, revision: value.revision)
    }
}

public struct DiscoverPreferenceAction: Sendable, Equatable {
    public typealias Version = DiscoverPreferenceVersion
    public enum Outcome: Sendable, Equatable {
        case committed(Version)
        /// Own command was accepted, but a later edit is already authoritative.
        case superseded
    }
    public enum Intent: Equatable, Sendable {
        case hide
        case undoHide(UUID)
        case resetDismissals
    }

    public let id: UUID
    public let intent: Intent
    public let expected: Version
    public let urlDigest: String?
    public let body: Data

    public static func canonicalDigest(_ url: String) -> String? {
        guard !url.isEmpty, url.utf8.count <= 8192,
              let parts = URLComponents(string: url),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              url.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            return nil
        }
        // Exact catalog UTF-8 bytes. A projection's looser story key must never
        // become an alias for a command on another URL or article.
        return SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func hide(canonicalURL: String, expected: Version) -> Self? {
        guard let digest = canonicalDigest(canonicalURL) else { return nil }
        return Self(.hide, expected: expected, digest: digest)
    }

    public static func resetDismissals(expected: Version) -> Self? {
        Self(.resetDismissals, expected: expected, digest: nil)
    }

    public func undo(at current: Version) -> Self? {
        guard case .hide = intent, current.epoch == expected.epoch,
              current.revision > expected.revision, let urlDigest else { return nil }
        return Self(.undoHide(id), expected: current, digest: urlDigest)
    }

    private init?(_ intent: Intent, expected: Version, digest: String?) {
        struct Command: Encodable {
            let action: String
            var url_sha256: String?
            var hide_command_id: String?
            var scope: String?
        }
        struct Envelope: Encodable {
            let command_id: String
            let expected_revision: Int
            let expected_reset_epoch: String
            let command: Command
        }

        guard expected.revision < Int.max else { return nil }
        let command: Command
        switch intent {
        case .hide:
            command = Command(action: "hide", url_sha256: digest)
        case .undoHide(let original):
            command = Command(action: "undo_hide", url_sha256: digest, hide_command_id: original.uuidString.lowercased())
        case .resetDismissals:
            command = Command(action: "reset", scope: "dismissals")
        }
        let key = UUID()
        let value = Envelope(command_id: key.uuidString.lowercased(), expected_revision: expected.revision,
                             expected_reset_epoch: expected.epoch.uuidString.lowercased(), command: command)
        guard let body = try? JSONEncoder().encode(value) else { return nil }
        id = key
        self.intent = intent
        self.expected = expected
        urlDigest = digest
        self.body = body
    }

    public func verify(_ data: Data) -> Outcome? {
        struct Receipt: Decodable {
            let policy, outcome: String
            let command_id, applied_reset_epoch, current_reset_epoch: UUID
            let applied_revision, current_revision: Int
        }
        guard data.count <= 4096, let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.policy == Version.policy, receipt.command_id == id,
              receipt.outcome == "applied" || receipt.outcome == "replayed",
              receipt.applied_revision == expected.revision + 1,
              (intent == .resetDismissals) == (receipt.applied_reset_epoch != expected.epoch),
              receipt.current_revision >= receipt.applied_revision else { return nil }
        guard receipt.current_revision == receipt.applied_revision else { return .superseded }
        guard receipt.current_reset_epoch == receipt.applied_reset_epoch else { return nil }
        return .committed(Version(epoch: receipt.current_reset_epoch, revision: receipt.current_revision))
    }
}
