import Foundation
import ReaderPodCore

/// A capability and short-lived projection of **confirmed** changes, not
/// another preference database. Old ownerless local dismissals cannot be
/// attributed, promoted to a mute, or deleted here.
struct DiscoverHiddenItems {
    typealias Action = DiscoverPreferenceAction
    typealias Version = DiscoverPreferenceVersion

    struct Write: Equatable, Identifiable {
        let session: DiscoverSignalSession
        let command: Action
        var id: UUID { command.id }
    }

    private(set) var session: DiscoverSignalSession?
    private(set) var version: Version?
    private(set) var pending: UUID?
    private(set) var confirmed: [String: UUID] = [:]
    private(set) var uncertain: Write?
    private(set) var lastHidden: Write?
    private(set) var message: String?

    func contains(_ url: String) -> Bool {
        guard !confirmed.isEmpty, let digest = Action.canonicalDigest(url) else { return false }
        return confirmed[digest] != nil
    }

    mutating func replacePublishedWindow(preceding: [String: UUID]) {
        // Any Hide acknowledged while *this* request was in flight comes
        // after its snapshot. A fresh signed Home owns all earlier commands.
        for (hash, id) in preceding where confirmed[hash] == id { confirmed[hash] = nil }
    }

    mutating func check(_ scope: DiscoverSignalSession) -> UUID? {
        guard scope.ownerID?.isEmpty == false, pending == nil, session != scope else { return nil }
        let conflict = session == nil ? message : nil
        self = Self()
        message = conflict
        session = scope
        let request = UUID()
        pending = request
        return request
    }

    mutating func checked(_ result: Version?, request: UUID, session expected: DiscoverSignalSession) {
        guard session == expected, request == pending else { return }
        pending = nil
        version = result
    }

    func makeWrite(_ operation: (Version) -> Action?) -> Write? {
        guard let version, let session, uncertain == nil, pending == nil,
              let command = operation(version) else { return nil }
        return Write(session: session, command: command)
    }

    func undo(_ original: Write) -> Write? {
        guard original == lastHidden else { return nil }
        return makeWrite { original.command.undo(at: $0) }
    }

    mutating func dismissStatus(_ current: String) {
        if current == message && uncertain == nil { message = nil }
    }

    mutating func dismiss(_ original: Write) {
        if original == lastHidden { lastHidden = nil }
    }

    mutating func begin(_ write: Write) -> Bool {
        guard session == write.session, version == write.command.expected, pending == nil,
              uncertain == nil || uncertain == write else { return false }
        if case .undoHide(let key) = write.command.intent,
           lastHidden?.id != key && uncertain != write { return false }
        pending = write.id
        lastHidden = nil
        message = nil
        return true
    }

    enum FollowUp { case none, reload, reconcile }

    mutating func finish(_ result: DiscoverCommandReply, write: Write) -> FollowUp {
        guard pending == write.id, session == write.session else { return .none }
        pending = nil
        uncertain = nil
        switch result {
        case .committed(let next):
            version = next
            switch write.command.intent {
            case .hide:
                if let digest = write.command.urlDigest { confirmed[digest] = write.id }
                lastHidden = write
                return .none
            case .undoHide:
                if let digest = write.command.urlDigest { confirmed[digest] = nil }
                return .reload
            case .resetDismissals:
                confirmed.removeAll()
                message = "Hidden items reset. Your library and reading history are unchanged."
                return .reload
            }
        case .conflict:
            version = nil
            session = nil
            confirmed.removeAll()
            message = "Your hidden items changed. Check the refreshed list before making another change."
            return .reconcile
        case .unknown, .unsupported:
            // Only the capability read can say the feature is unavailable.
            // A write might already have committed before an intermediary
            // failed. Keep the exact command until the same lease reconciles.
            uncertain = write
            message = "We couldn’t confirm this change. Retrying sends the same request."
            return .none
        case .expired, .denied, .cancelled, .available:
            self = Self()
            return .none
        }
    }
}

enum DiscoverCommandReply: Equatable, Sendable {
    case available(DiscoverPreferenceVersion), committed(DiscoverPreferenceVersion)
    case unsupported, conflict, expired, denied, cancelled, unknown

    static func decode(
        _ data: Data, response: HTTPURLResponse, command: DiscoverPreferenceAction?
    ) -> Self {
        switch response.statusCode {
        case 401: return .expired
        case 403: return .denied
        case 404, 405, 410: return command == nil ? .unsupported : .unknown
        case 503:
            guard command == nil else { return .unknown }
            struct Unavailable: Decodable { let code: String }
            guard data.count <= 4096, DiscoverPresentation.isPrivateNoStore(response),
                  let failure = try? JSONDecoder().decode(Unavailable.self, from: data),
                  failure.code == "preference_commands_unavailable" else { return .unknown }
            return .unsupported
        case 409:
            struct Conflict: Decodable { let detail: String?; let code: String? }
            guard command != nil, data.count <= 4096, DiscoverPresentation.isPrivateNoStore(response),
                  let problem = try? JSONDecoder().decode(Conflict.self, from: data),
                  let code = problem.detail ?? problem.code,
                  problem.code == nil || problem.code == code,
                  ["preference_epoch_changed", "preference_revision_changed", "preference_command_conflict",
                   "preference_undo_changed", "preference_target_unavailable"].contains(code) else { return .unknown }
            return .conflict
        case 200:
            guard DiscoverPresentation.isLiveHome(response) else { return .unknown }
            if let command {
                switch command.verify(data) {
                case .committed(let version): return .committed(version)
                case .superseded: return .conflict
                case nil: return .unknown
                }
            }
            guard let proof = DiscoverPreferenceVersion.verified(data) else { return .unknown }
            return .available(proof)
        default: return .unknown
        }
    }
}

@MainActor
extension ReaderPodAppStore {
    private func replyForHiddenItems(
        _ command: DiscoverPreferenceAction?, session: DiscoverSignalSession
    ) async -> DiscoverCommandReply {
        let current: @MainActor @Sendable () -> DiscoverSignalSession? = { [weak self] in
            self?.discoverSignalSession
        }
        return await LiveDiscoverService.shared.preferenceCommand(
            command, expected: session, current: current
        )
    }

    private func permissionsChanged(_ result: DiscoverCommandReply) -> Bool {
        guard result == .expired || result == .denied else { return false }
        forgetRestrictedDiscover(expired: result == .expired)
        return true
    }

    /// GET once for the authenticated lease, after a verified Home, not one
    /// request per cell. No positive capability, no Hide/Undo/Reset controls.
    func checkHiddenItemSupport() {
        guard discoverAvailability != .signInRequired, discoverAvailability != .accessRestricted,
              let session = discoverSignalSession, let id = discoverHidden.check(session) else { return }
        discoverCommandTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let result = await self.replyForHiddenItems(nil, session: session)
            guard !Task.isCancelled, self.discoverSignalSession == session,
                  self.discoverHidden.pending == id, !self.permissionsChanged(result) else { return }
            if case .available(let proof) = result {
                self.discoverHidden.checked(proof, request: id, session: session)
            } else {
                self.discoverHidden.checked(nil, request: id, session: session)
            }
        }
    }

    func hideAction(for card: DiscoverCardItem) -> DiscoverHiddenItems.Write? {
        guard discoverSignalSession == discoverHidden.session else { return nil }
        return discoverHidden.makeWrite { .hide(canonicalURL: card.canonicalURL, expected: $0) }
    }

    func sendHiddenItemChange(_ write: DiscoverHiddenItems.Write) {
        guard discoverSignalSession == write.session, discoverHidden.begin(write) else { return }
        discoverCommandTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let result = await self.replyForHiddenItems(write.command, session: write.session)
            guard !Task.isCancelled, self.discoverSignalSession == write.session,
                  self.discoverHidden.pending == write.id, !self.permissionsChanged(result) else { return }
            switch self.discoverHidden.finish(result, write: write) {
            case .reconcile, .reload:
                await self.fetchDiscoverFromCloud(forceRefresh: true)
            case .none: break
            }
        }
    }
}
