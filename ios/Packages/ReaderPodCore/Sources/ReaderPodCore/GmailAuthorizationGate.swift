import Foundation

/// Accept only callbacks from a live user-initiated connection. Nothing is
/// serialized: neither a cold launch nor a retired route can install an account.
@MainActor
public final class GmailAuthorizationGate {
    public enum ReturnPath: Equatable, Sendable {
        case system(UUID)
        case browser
    }

    public struct Tokens: Sendable {
        public let accessToken: String
        public let refreshToken: String?
        public let expiresIn: TimeInterval?
        public let accountEmail: String?
    }

    public enum Receipt: Sendable {
        case connected(Tokens)
        case denied
    }

    private struct Attempt {
        let id: UUID
        let owner: LibraryScope
        let epoch: UUID
        let deadline: ContinuousClock.Instant
        var returned = false
        var state: String?
        var browser = false
    }

    private var active: Attempt?

    public init() {}

    /// A new tap invalidates any earlier browser, UI task and late fetch.
    public func begin(
        owner: LibraryScope, epoch: UUID, now: ContinuousClock.Instant = .now
    ) -> UUID {
        let id = UUID()
        active = Attempt(id: id, owner: owner, epoch: epoch, deadline: now.advanced(by: .seconds(600)))
        return id
    }

    public func isCurrent(
        _ id: UUID, owner: LibraryScope, epoch: UUID, now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard let active else { return false }
        return !Task.isCancelled && active.id == id && active.owner == owner
            && active.epoch == epoch && now < active.deadline
    }

    /// Use the Worker-issued nonce. A callback never supplies its own expected state.
    public func prepare(
        _ id: UUID, authorizationURL: URL, owner: LibraryScope, epoch: UUID,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard isCurrent(id, owner: owner, epoch: epoch, now: now), active?.state == nil,
              let url = URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false),
              url.scheme == "https", url.host == "accounts.google.com", url.port == nil,
              url.user == nil, url.password == nil, url.fragment == nil,
              url.percentEncodedPath == "/o/oauth2/v2/auth",
              let query = url.queryItems, query.filter({ $0.name == "response_type" }).map(\.value) == ["code"],
              query.filter({ $0.name == "state" }).count == 1,
              let nonce = query.first(where: { $0.name == "state" })?.value,
              nonce.wholeMatch(of: #/rp_gmail_[0-9a-f]{32}/#) != nil else { return false }
        active?.state = nonce
        return true
    }

    /// Only the explicit Safari path can use the custom-scheme app delegate.
    /// ASWebAuthenticationSession has its own session-bound completion handler.
    public func useBrowser(
        _ id: UUID, owner: LibraryScope, epoch: UUID, now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard isCurrent(id, owner: owner, epoch: epoch, now: now),
              active?.state != nil, active?.returned == false, active?.browser == false else { return false }
        active?.browser = true
        return true
    }

    public func cancel(_ id: UUID) {
        if active?.id == id { active = nil }
    }

    public func receive(
        _ url: URL, from path: ReturnPath, owner: LibraryScope, epoch: UUID,
        now: ContinuousClock.Instant = .now
    ) -> (operation: UUID, receipt: Receipt)? {
        guard let pending = active, !pending.returned, let state = pending.state,
              isCurrent(pending.id, owner: owner, epoch: epoch, now: now),
              path == (pending.browser ? .browser : .system(pending.id)),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "readerpod", parts.percentEncodedHost == "oauth",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.percentEncodedPath == "/gmail", parts.fragment == nil,
              let parameters = parts.queryItems, Set(parameters.map(\.name)).count == parameters.count,
              parameters.first(where: { $0.name == "state" })?.value == state else { return nil }
        let keys = Set(parameters.map(\.name))
        func value(_ key: String) -> String? {
            guard let text = parameters.first(where: { $0.name == key })?.value,
                  !text.isEmpty, text.utf8.count <= 16384,
                  !text.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
                  !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return text
        }
        if keys == ["state", "error"], value("error") != nil {
            active?.returned = true
            return (pending.id, .denied)
        }
        guard keys.isSubset(of: ["state", "access_token", "refresh_token", "expires_in", "email"]),
              let token = value("access_token"),
              !keys.contains("refresh_token") || value("refresh_token") != nil,
              !keys.contains("email") || value("email") != nil else { return nil }
        var expires: TimeInterval?
        if keys.contains("expires_in") {
            guard let raw = value("expires_in"), let seconds = Int32(raw), seconds > 0 else { return nil }
            expires = TimeInterval(seconds)
        }
        active?.returned = true
        return (pending.id, .connected(Tokens(accessToken: token, refreshToken: value("refresh_token"),
                                              expiresIn: expires, accountEmail: value("email"))))
    }
}
