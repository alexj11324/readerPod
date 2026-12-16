import AuthenticationServices
import SwiftUI

/// Outside the sheet/cover stack: a revoked lease must not leave an older
/// reader, editor or share sheet visible. Never erase data to sign out.
struct AppleSessionGate: ViewModifier {
    let store: ReaderPodAppStore
    @Environment(\.scenePhase) private var scenePhase
    private var boundary: AppleSessionBoundary { .shared }

    func body(content: Content) -> some View {
        Group {
            if boundary.locked {
                AppleSessionRecovery(store: store).id(boundary.lockedOwner)
            } else {
                content
            }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await LiveServicesManager.checkAppleAuthorization(store: store) }
        }
        .onReceive(NotificationCenter.default.publisher(for: ASAuthorizationAppleIDProvider.credentialRevokedNotification)) { _ in
            Task { await LiveServicesManager.checkAppleAuthorization(store: store) }
        }
    }
}

/// Recovery can show a result only for the exact request bound to this lock.
/// It never signs in a replacement owner, clears the lock or deletes device data.
struct LockedErasureStatus {
    let ticket: ErasureTicket
    private(set) var state: ErasureResponse.State?
    private(set) var verificationFailed = false
    var confirmed: Bool { state == .completed || state == .manual }

    init?(_ ticket: ErasureTicket, owner: String?) {
        guard let owner, ticket.matches(endpoint: ticket.endpoint, subject: nil, lockedOwner: owner) else { return nil }
        self.ticket = ticket
    }

    mutating func receive(_ next: ErasureResponse.State?, for request: ErasureTicket, owner: String?) {
        guard !confirmed, owner == ticket.binding, request.binding == ticket.binding,
              request.job == ticket.job, request.endpoint == ticket.endpoint,
              request.capability == ticket.capability else { return }
        verificationFailed = next == nil
        if let next { state = next }
    }
}

private struct AppleSessionRecovery: View {
    let store: ReaderPodAppStore
    @State private var signingIn = false
    @State private var wrongAccount = false
    @State private var deletion: LockedErasureStatus?
    @State private var loading = true
    @State private var storageNotice: String?
    @State private var checking = false
    private var boundary: AppleSessionBoundary { .shared }

    var body: some View {
        ContentUnavailableView {
            if deletion?.confirmed == true {
                Label("Account Deleted", systemImage: "checkmark.circle")
            } else if deletion != nil {
                Label("Deletion Requested", systemImage: "clock")
            } else {
                Label("Library Locked", systemImage: "lock")
            }
        } description: {
            if let deletion {
                if deletion.confirmed {
                    Text("ReaderPod confirmed deletion on the server. Data on this device remains locked. App Store subscriptions aren’t canceled automatically.")
                    if deletion.state == .manual {
                        Text("Remove ReaderPod in Settings → Apple Account → Sign in with Apple.")
                    }
                } else if deletion.verificationFailed {
                    Text("ReaderPod couldn’t verify deletion. Your data stays locked. Try again or contact support.")
                } else if deletion.state == .pending {
                    Text("Your deletion request is still in progress. No sign-in is required to check it again.")
                } else {
                    Text("You can check the status of your deletion request on this device without signing in.")
                }
            } else if let storageNotice {
                Text(storageNotice)
            } else if !loading {
                Text("Apple sign-in access was revoked. Sign in to the same ReaderPod account to return to your library. Your local data hasn’t been erased.")
            }
        } actions: {
            VStack(spacing: 12) {
                if loading {
                    ProgressView("Checking This Device")
                } else if let deletion {
                    if !deletion.confirmed {
                        Button("Check Deletion Status") { check(deletion.ticket) }
                            .disabled(boundary.endingSession || checking)
                        if checking { ProgressView("Checking Status") }
                    } else if let subscriptions = URL(string: "https://apps.apple.com/account/subscriptions") {
                        Link("Manage Subscriptions", destination: subscriptions)
                    }
                } else if storageNotice != nil {
                    Button("Try Again") { Task { await loadReceipt() } }
                } else {
                    Button("Sign In Again") { signingIn = true }
                        .disabled(boundary.endingSession)
                    if wrongAccount {
                        Text("This session doesn’t match your library. Try signing in again with the original account.")
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            if let support = URL(string: "https://getreaderpod.app/support") {
                Link("ReaderPod Support", destination: support)
            }
        }
        .task { await loadReceipt() }
        .sheet(isPresented: $signingIn) {
            SignInSheet(store: store, reauthenticate: true) {
                guard LiveServicesManager.recoverVerifiedSession() else {
                    wrongAccount = true
                    return
                }
                store.reconcileAuthenticationState()
            }
        }
    }

    private func loadReceipt() async {
        guard let owner = boundary.lockedOwner, deletion == nil else { return }
        loading = true
        defer { loading = false }
        let result = await ErasureReceiptLookup.current()
        guard owner == boundary.lockedOwner, !Task.isCancelled else { return }
        storageNotice = result.explanation
        if case let .pending(ticket) = result {
            deletion = LockedErasureStatus(ticket, owner: owner)
            if deletion == nil { storageNotice = ErasureReceiptLookup.unavailable.explanation }
        }
    }

    private func check(_ receipt: ErasureTicket) {
        guard receipt.binding == boundary.lockedOwner, !checking else { return }
        checking = true
        Task {
            defer { checking = false }
            let result = try? await LiveServicesManager.checkAccountErasure(receipt)
            deletion?.receive(result, for: receipt, owner: boundary.lockedOwner)
        }
    }
}
