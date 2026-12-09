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
        stateMachine.presentAddSources(
            tab: tab,
            newsletterSubmode: newsletterSubmode,
            openGmailManagement: openGmailManagement,
            from: entryPoint
        )
    }

    public func presentGmailConnectionManagement(from entryPoint: SourceAddEntryPoint) {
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
