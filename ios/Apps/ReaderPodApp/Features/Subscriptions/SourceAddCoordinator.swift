import Foundation
import Observation
import ReaderPodCore

/// Single shared coordinator governing the unified Add Sources modal flow across Inbox,
/// Following (`SubscriptionsView`), empty states, and Gmail session-expired banners (Issue #48).
///
/// Guarantees:
/// - Hosted ONCE at `ReaderPodApp`'s root sheet level (`RootSheet.addSources`) — zero duplicate
///   menus, zero local sheet state machines, and zero stacked sheet-on-sheet presentations.
/// - Re-invoking `presentAddSources(...)` while already open updates the active tab/submode in place.
/// - Emits structured non-PII source-add telemetry lifecycle hooks.
@Observable
@MainActor
public final class SourceAddCoordinator {
    public private(set) var stateMachine = SourceAddStateMachine()
    public var lastAddedBanner: String? = nil

    public init() {}

    public var activeRoute: SourceAddRoute? {
        stateMachine.activeRoute
    }

    public var activeEntryPoint: SourceAddEntryPoint? {
        stateMachine.activeEntryPoint
    }

    public var isPresenting: Bool {
        stateMachine.isPresenting
    }

    public var presentationRevision: Int {
        stateMachine.presentationRevision
    }

    public func presentAddSources(
        tab: SourceAddTab = .feedsAndWriters,
        newsletterSubmode: SourceAddNewsletterSubmode = .gmail,
        openGmailManagement: Bool = false,
        from entryPoint: SourceAddEntryPoint
    ) {
        let gmailEnabled = LiveServicesManager.isFeatureEnabled(.gmailNewsletterSyncEnabled)
        let resolvedSubmode: SourceAddNewsletterSubmode = gmailEnabled ? newsletterSubmode : .forwarding
        let resolvedOpenGmailManagement = gmailEnabled && openGmailManagement
        stateMachine.presentAddSources(
            tab: tab,
            newsletterSubmode: resolvedSubmode,
            openGmailManagement: resolvedOpenGmailManagement,
            from: entryPoint
        )
    }

    public func presentGmailConnectionManagement(from entryPoint: SourceAddEntryPoint) {
        guard LiveServicesManager.isFeatureEnabled(.gmailNewsletterSyncEnabled) else {
            stateMachine.presentAddSources(
                tab: .newsletters,
                newsletterSubmode: .forwarding,
                openGmailManagement: false,
                from: entryPoint
            )
            return
        }
        let health: GmailConnectionStateKind = switch IntegrationsService.gmailConnectionHealth {
        case .disconnected: .disconnected
        case .connected: .connected
        case .sessionExpired: .sessionExpired
        }
        stateMachine.presentGmailManagement(health: health, from: entryPoint)
    }

    public func dismiss() {
        stateMachine.dismiss()
    }

    /// Records a newly added source and surfaces non-PII confirmation copy to the caller.
    public func notifySourceAdded(title: String, kind: FollowedSourceKind) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch kind {
        case .writer:
            lastAddedBanner = "Following \(trimmed)"
        case .feed:
            lastAddedBanner = "Subscribed to \(trimmed)"
        case .newsletter:
            lastAddedBanner = "Added newsletter \(trimmed)"
        }
    }
}

// MARK: - Authoritative Newsletter Forwarding Alias Helper (Never Fabricates `reader-*`)

enum AddSourcesForwardingAliasValidator {
    /// Accepts only server-provisioned `rp-*@<domain>` forwarding aliases matching the backend
    /// local-part grammar (`^rp-[a-z0-9][a-z0-9_-]{1,60}$`).
    /// Rejects legacy locally-fabricated `reader-*` addresses, blank strings, and malformed addresses.
    nonisolated static func sanitizedAuthoritativeAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              trimmed.count <= 254,
              let atIndex = trimmed.firstIndex(of: "@"),
              trimmed.lastIndex(of: "@") == atIndex else {
            return nil
        }
        let localPart = String(trimmed[..<atIndex])
        let domain = String(trimmed[trimmed.index(after: atIndex)...])
        guard localPart.wholeMatch(of: /^rp-[a-z0-9][a-z0-9_-]{1,60}$/) != nil,
              !domain.isEmpty,
              domain.contains("."),
              !domain.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "\\" }) else {
            return nil
        }
        return trimmed
    }
}

enum AddSourcesForwardingAliasResult: Sendable, Equatable {
    case active(String)
    case disabled
    case signedOut
    case failed(String)
}

enum AddSourcesForwardingAliasClient {
    private struct AliasResponse: Decodable, Sendable {
        let address: String?
        let aliasEmail: String?
        let status: String?

        enum CodingKeys: String, CodingKey {
            case address
            case aliasEmail = "alias_email"
            case status
        }
    }

    /// Fetches the authenticated user's authoritative `rp-*@mail.getreaderpod.app` alias from
    /// `GET /v1/extended/newsletters/alias` via `ResilientHTTPClient`.
    static func fetchActiveAlias() async -> AddSourcesForwardingAliasResult {
        let isSignedIn = await MainActor.run { LiveServicesManager.isSignedIn }
        guard isSignedIn else { return .signedOut }

        let bearerToken: String
        do {
            guard let rawToken = try await ClerkAuthTokenProvider().bearerToken() else {
                return .signedOut
            }
            let cleaned = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return .signedOut }
            bearerToken = cleaned
        } catch is CancellationError {
            return .failed("")
        } catch {
            return .failed("Couldn't verify your session right now. Try again in a moment.")
        }

        let base = LiveServicesManager.apiBaseURL
        let versionedBase = base.path.contains("/v1") ? base : base.appendingPathComponent("v1")
        let endpoint = versionedBase
            .appendingPathComponent("extended")
            .appendingPathComponent("newsletters")
            .appendingPathComponent("alias")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await ResilientHTTPClient.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed("Couldn't load your ReaderPod email right now.")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return .signedOut
            }
            guard (200...299).contains(http.statusCode) else {
                return .failed("Couldn't load your ReaderPod email right now. Try again in a moment.")
            }
            let decoded = try JSONDecoder().decode(AliasResponse.self, from: data)
            if decoded.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "disabled" {
                UserDefaults.standard.removeObject(forKey: "readerpod.forwarding.inboxAlias")
                UserDefaults.standard.removeObject(forKey: "readerpod.forwarding.inboxAliasOwnerID")
                return .disabled
            }
            guard let validAddress = AddSourcesForwardingAliasValidator.sanitizedAuthoritativeAddress(
                decoded.address ?? decoded.aliasEmail
            ) else {
                return .failed("Couldn't verify your ReaderPod forwarding address.")
            }
            if let ownerID = await MainActor.run(body: { LiveServicesManager.currentUserID }), !ownerID.isEmpty {
                UserDefaults.standard.set(validAddress, forKey: "readerpod.forwarding.inboxAlias")
                UserDefaults.standard.set(ownerID, forKey: "readerpod.forwarding.inboxAliasOwnerID")
            }
            return .active(validAddress)
        } catch is CancellationError {
            return .failed("")
        } catch {
            return .failed("Couldn't reach ReaderPod right now. Check your connection and try again.")
        }
    }
}
