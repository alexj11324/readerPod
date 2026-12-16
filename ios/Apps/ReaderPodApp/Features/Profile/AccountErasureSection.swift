import SwiftUI

struct AccountErasureSection: View {
    let lookup: ErasureReceiptLookup
    let inspectDevice: () -> Void
    let isSignedIn: Bool
    let isDeletingAccount: Bool
    let isSigningOut: Bool
    let requestConfirmation: () -> Void
    let checkErasure: (ErasureTicket) -> Void

    var body: some View {
        switch lookup.accountAction(isSignedIn: isSignedIn) {
        case .checking:
            Section { ProgressView("Checking This Device") }
        case .blocked(let notice):
            Section {
                Text(notice)
                Button("Try Again", action: inspectDevice)
                    .accessibilityIdentifier("account.retryDeletionStatus")
                    .disabled(isDeletingAccount || isSigningOut)
            } header: {
                Text("Account Deletion")
            }
        case .pending(let ticket):
            Section {
                Button {
                    checkErasure(ticket)
                } label: {
                    SettingsActionRow(
                        icon: "clock.arrow.circlepath",
                        title: isDeletingAccount ? "Checking Status…" : "Check Deletion Status",
                        isLoading: isDeletingAccount
                    )
                }
                .accessibilityIdentifier("account.checkDeletionStatus")
                .disabled(isDeletingAccount || isSigningOut)
                manageSubscriptions
            } header: {
                Text("Deletion Requested")
            } footer: {
                if ticket.estimatedCompletion > Date.now {
                    Text("Deletion hasn’t been confirmed yet. Estimated completion: \(ticket.estimatedCompletion.formatted(date: .abbreviated, time: .shortened)). Check here again for confirmation.")
                } else {
                    Text("Deletion is taking longer than estimated. Check the status again for confirmation.")
                }
            }
        case .inspectSaved:
            Section {
                Button("Check a Saved Deletion Request", action: inspectDevice)
                    .accessibilityIdentifier("account.checkStoredRequest")
                    .disabled(isDeletingAccount || isSigningOut)
            }
        case .noSaved:
            Section { Text("No saved deletion request was found on this device.") }
        case .requestDeletion:
            Section {
                Button(role: .destructive) {
                    requestConfirmation()
                } label: {
                    SettingsActionRow(
                        icon: "trash",
                        title: isDeletingAccount ? "Requesting Deletion…" : "Delete Account",
                        isLoading: isDeletingAccount,
                        isDestructive: true
                    )
                }
                .accessibilityIdentifier("account.deleteAccount")
                .disabled(isDeletingAccount || isSigningOut)
                manageSubscriptions
            } footer: {
                Text("Permanently delete your ReaderPod account and data. If you have a subscription, cancel it in the App Store to stop future charges. Deleting your account won’t cancel it.")
            }
        }
    }

    @ViewBuilder
    private var manageSubscriptions: some View {
        if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
            Link("Manage App Store Subscriptions", destination: url)
        }
    }

}

extension ErasureReceiptLookup {
    enum AccountAction {
        case checking, inspectSaved, noSaved, requestDeletion
        case pending(ErasureTicket)
        case blocked(String)
    }

    /// Account uses this exact projection. A missing receipt is not a storage error,
    /// and a pending one is never an invitation to initiate a second deletion.
    func accountAction(isSignedIn: Bool) -> AccountAction {
        switch self {
        case .checking:
            return .checking
        case .guest:
            // A stale guest result during an identity change cannot authorize a request.
            return isSignedIn ? .blocked("The signed-in account changed. Check this device again.") : .inspectSaved
        case .absent:
            return isSignedIn ? .requestDeletion : .noSaved
        case .pending(let ticket):
            return .pending(ticket)
        case .protectedData, .ambiguous, .unavailable:
            return .blocked(explanation ?? "The deletion status couldn’t be verified. Try again.")
        }
    }
}
