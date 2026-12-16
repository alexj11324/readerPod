import ClerkKit
import ReaderPodCore
import ReaderPodShaders
import RevenueCat
import StoreKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 06A · Account Settings (`34:2050`–`34:2561`)

struct AccountSettingsView: View {
    private enum AccountRetryTarget: Equatable { case requestEmailChange(String), verifyEmail, deleteAccount }
    private enum AccountInfoAlert: Identifiable {
        case invalidEmail
        case actionError(AccountErrorPresentation, retryTarget: AccountRetryTarget)
        case message(title: String, message: String)
        var id: String {
            switch self {
            case .invalidEmail: "invalidEmail"
            case .actionError(let p, _): "err-\(p.title)-\(p.message)"
            case .message(let title, let message): "msg-\(title)-\(message)"
            }
        }
        var title: String {
            switch self {
            case .invalidEmail: "Invalid Email Address"
            case .actionError(let p, _): p.title
            case .message(let title, _): title
            }
        }
        var message: String {
            switch self {
            case .invalidEmail: "Enter a valid email address."
            case .actionError(let p, _): p.message
            case .message(_, let message): message
            }
        }
    }

    private enum AccountConfirmation: String, Identifiable {
        case signOut
        case deleteAccount

        var id: String { rawValue }
        var title: String { self == .signOut ? "Sign Out?" : "Delete Account?" }
        var message: String {
            switch self {
            case .signOut:
                "Your saved items stay on this device, hidden until you sign in again. Guest saves remain separate."
            case .deleteAccount:
                "This permanently deletes your ReaderPod account and data. Deleting your account does not cancel an active App Store subscription. This action cannot be undone."
            }
        }
    }

    @Bindable var store: ReaderPodAppStore
    @Binding var userEmail: String
    let onAccountClosed: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    @State private var isPresentingChangeEmailAlert: Bool = false
    @State private var pendingEmailInput: String = ""
    @State private var isPresentingVerifyEmailAlert: Bool = false
    @State private var pendingEmailAddress: EmailAddress? = nil
    @State private var pendingEmailTarget: String = ""
    @State private var emailVerificationCode: String = ""
    @State private var isSendingEmailCode: Bool = false
    @State private var isVerifyingEmailCode: Bool = false
    @State private var isDeletingAccount: Bool = false
    @State private var receiptLookup: ErasureReceiptLookup = .checking
    @State private var deletionOwner: String?
    @State private var isSigningOut: Bool = false
    @State private var isPresentingExportSheet: Bool = false
    @State private var activeInfoAlert: AccountInfoAlert? = nil
    @State private var activeConfirmation: AccountConfirmation? = nil

    private var isPresentingInfoAlert: Binding<Bool> {
        Binding(get: { activeInfoAlert != nil }, set: { if !$0 { activeInfoAlert = nil } })
    }

    private var isPresentingConfirmation: Binding<Bool> {
        Binding(get: { activeConfirmation != nil }, set: { if !$0 { activeConfirmation = nil } })
    }

    private var isSignedIn: Bool { store.isAuthenticated && LiveServicesManager.isSignedIn }

    private var displayedEmail: String {
        guard isSignedIn else { return "Not signed in" }
        if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !liveEmail.isEmpty {
            return liveEmail
        }
        let stored = userEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? "Signed in" : stored
    }

    private var authProviderCaption: String? {
        guard isSignedIn else { return nil }
        guard LiveServicesManager.currentUserID != nil, let user = Clerk.shared.user else {
            return nil
        }
        let accounts = user.verifiedExternalAccounts.isEmpty
            ? user.externalAccounts
            : user.verifiedExternalAccounts
        let providers = accounts.map { $0.provider.lowercased() }
        if providers.contains(where: { $0.contains("apple") }) {
            return "Signed in with Apple"
        }
        if providers.contains(where: { $0.contains("google") }) {
            return "Signed in with Google"
        }
        if user.primaryEmailAddress != nil || !user.emailAddresses.isEmpty {
            return "Signed in with Email"
        }
        return nil
    }

    private var monogramInitials: String? {
        guard isSignedIn else { return nil }
        let localPart = displayedEmail.split(separator: "@").first.map(String.init) ?? displayedEmail
        let tokens = localPart
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if tokens.count >= 2,
           let first = tokens[0].first,
           let second = tokens[1].first
        {
            return "\(first)\(second)".uppercased()
        }
        if let first = localPart.first(where: { $0.isLetter || $0.isNumber }) {
            return String(first).uppercased()
        }
        return nil
    }

    var body: some View {
        List {
            Section {
                identityHeader
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            Section {
                if isSignedIn {
                    Button {
                        pendingEmailInput = ""
                        isPresentingChangeEmailAlert = true
                    } label: {
                        SettingsActionRow(
                            icon: "envelope",
                            title: isSendingEmailCode
                                ? "Sending Verification Code…"
                                : (isVerifyingEmailCode ? "Verifying Email…" : "Change Email"),
                            isLoading: isSendingEmailCode || isVerifyingEmailCode
                        )
                    }
                    .disabled(isSendingEmailCode || isVerifyingEmailCode)
                }

                Button {
                    isPresentingExportSheet = true
                } label: {
                    SettingsActionRow(
                        icon: "square.and.arrow.up",
                        title: "Export Data"
                    )
                }
            } footer: {
                Text("Download a copy of your saved articles, highlights, and notes.")
            }

            if isSignedIn {
                Section {
                    Button {
                        activeConfirmation = .signOut
                    } label: {
                        SettingsActionRow(
                            icon: "rectangle.portrait.and.arrow.right",
                            title: isSigningOut ? "Signing Out…" : "Sign Out",
                            isLoading: isSigningOut,
                            isDestructive: false
                        )
                    }
                    .disabled(isSigningOut || isDeletingAccount)
                }
            } else {
                Section {
                    Button {
                        NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                    } label: {
                        SettingsActionRow(icon: "person.crop.circle.badge.plus", title: "Sign In")
                    }
                } footer: {
                    Text("Sign in to sync new saves and their highlights across devices. Device-only saves aren’t uploaded.")
                }
            }

            AccountErasureSection(
                lookup: receiptLookup,
                inspectDevice: { Task { await inspectReceipt(requested: true) } },
                isSignedIn: isSignedIn,
                isDeletingAccount: isDeletingAccount,
                isSigningOut: isSigningOut,
                requestConfirmation: beginDeletionConfirmation,
                checkErasure: checkErasure
            )
        }
        .task(id: LiveServicesManager.currentUserID) { await inspectReceipt(requested: false) }
        .listStyle(.insetGrouped)
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(isDeletingAccount || isSigningOut || isSendingEmailCode || isVerifyingEmailCode)
        .sheet(isPresented: $isPresentingExportSheet) {
            PersonalDataExportSheet(store: store)
        }
        .confirmationDialog(
            activeConfirmation?.title ?? "",
            isPresented: isPresentingConfirmation,
            titleVisibility: .visible,
            presenting: activeConfirmation
        ) { confirmation in
            switch confirmation {
            case .signOut:
                Button("Sign Out") {
                    guard !isSigningOut else { return }
                    isSigningOut = true
                    Task { @MainActor in
                        defer { isSigningOut = false }
                        await store.signOut()
                        onAccountClosed()
                    }
                }
            case .deleteAccount:
                Button("Delete Account", role: .destructive) {
                    deleteAccount()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            if confirmation == .signOut && store.hasPendingLibraryChanges {
                Text("Some changes haven’t synced. They’ll stay on this device and will be available when you sign back in to this account.")
            } else {
                Text(confirmation.message)
            }
        }
        .alert(
            activeInfoAlert?.title ?? "",
            isPresented: isPresentingInfoAlert,
            presenting: activeInfoAlert
        ) { alert in
            switch alert {
            case .invalidEmail:
                Button("Edit Email") { reopenChangeEmailAlert() }
                Button("Cancel", role: .cancel) {}
            case .actionError(let presentation, let target):
                switch presentation.recovery {
                case .signInAgain:
                    Button("Sign In Again") {
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(300))
                            NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil, userInfo: ["reauthenticate": true])
                        }
                    }
                case .editEmail:
                    Button("Edit Email") { reopenChangeEmailAlert() }
                case .resendCode:
                    Button("Send New Code") {
                        if !pendingEmailTarget.isEmpty { requestEmailChange(to: pendingEmailTarget) }
                    }
                case .retry:
                    Button("Retry") { retryAccountMutation(target) }
                }
                Button("Cancel", role: .cancel) {}
            case .message:
                Button("OK", role: .cancel) {}
            }
        } message: { Text($0.message) }
        .background(
            Color.clear.alert("Change Email", isPresented: $isPresentingChangeEmailAlert) {
                TextField("name@example.com", text: $pendingEmailInput)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Send Code") {
                    let trimmed = pendingEmailInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard isValidEmailAddress(trimmed) else {
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            activeInfoAlert = .invalidEmail
                        }
                        return
                    }
                    requestEmailChange(to: trimmed)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("We'll send a verification code to confirm your new email address.")
            }
        )
        .background(
            Color.clear.alert("Verify New Email", isPresented: $isPresentingVerifyEmailAlert) {
                TextField("6-digit code", text: $emailVerificationCode)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                Button("Verify") {
                    verifyPendingEmailChange()
                }
                .disabled(isVerifyingEmailCode)
                Button("Cancel", role: .cancel) {
                    emailVerificationCode = ""
                }
            } message: {
                Text("Enter the verification code sent to \(pendingEmailTarget).")
            }
        )
    }

    private var identityHeader: some View {
        let borderWidth = contrast == .increased
            ? DesignTokens.Border.highContrast
            : DesignTokens.Border.hairline

        return VStack(spacing: DesignTokens.Spacing.sm) {
            ZStack {
                Circle()
                    .fill(Color(.tertiarySystemFill))
                Circle()
                    .strokeBorder(
                        DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: contrast),
                        lineWidth: borderWidth
                    )
                if let initials = monogramInitials {
                    Text(initials)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                } else {
                    Image(systemName: "person")
                        .font(.title2.weight(.medium))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
            }
            .frame(width: 64, height: 64)
            .accessibilityHidden(true)

            VStack(spacing: DesignTokens.Spacing.xs) {
                Text(displayedEmail)
                    .font(DesignTokens.Typography.cardTitle)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                if let authProviderCaption {
                    Text(authProviderCaption)
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .accessibilityElement(children: .combine)
    }

    @MainActor
    private func waitForAlertTransitionIfNeeded(since startedAt: ContinuousClock.Instant) async {
        let elapsed = ContinuousClock.now - startedAt
        let minimumDelay: Duration = .milliseconds(350)
        if elapsed < minimumDelay {
            try? await Task.sleep(for: minimumDelay - elapsed)
        }
    }

    private func reopenChangeEmailAlert() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            isPresentingChangeEmailAlert = true
        }
    }

    private func retryAccountMutation(_ target: AccountRetryTarget) {
        switch target {
        case .requestEmailChange(let email): requestEmailChange(to: email)
        case .verifyEmail:
            emailVerificationCode = ""
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                if pendingEmailAddress != nil { isPresentingVerifyEmailAlert = true }
            }
        case .deleteAccount: beginDeletionConfirmation()
        }
    }

    private func requestEmailChange(to newEmail: String) {
        guard !isSendingEmailCode else { return }
        isSendingEmailCode = true
        let startedAt = ContinuousClock.now
        Task { @MainActor in
            defer { isSendingEmailCode = false }
            do {
                let created = try await LiveServicesManager.requestEmailChange(to: newEmail)
                pendingEmailAddress = created; pendingEmailTarget = newEmail; emailVerificationCode = ""
                await waitForAlertTransitionIfNeeded(since: startedAt)
                isPresentingVerifyEmailAlert = true
            } catch {
                await waitForAlertTransitionIfNeeded(since: startedAt)
                let presentation = LiveServicesManager.classifyAccountMutationError(error, defaultTitle: "Unable to Update Email")
                activeInfoAlert = .actionError(presentation, retryTarget: .requestEmailChange(newEmail))
            }
        }
    }

    private func verifyPendingEmailChange() {
        guard !isVerifyingEmailCode else { return }
        let code = emailVerificationCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = pendingEmailAddress, !code.isEmpty else {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                let p = AccountErrorPresentation(title: "Verification Required", message: "Please enter the verification code sent to your new email.", recovery: .retry)
                activeInfoAlert = .actionError(p, retryTarget: .verifyEmail)
            }
            return
        }
        isVerifyingEmailCode = true
        let startedAt = ContinuousClock.now
        Task { @MainActor in
            defer { isVerifyingEmailCode = false }
            do {
                try await LiveServicesManager.verifyEmailChange(code: code, emailAddress: target)
                userEmail = pendingEmailTarget; pendingEmailAddress = nil; emailVerificationCode = ""
                await waitForAlertTransitionIfNeeded(since: startedAt)
                activeInfoAlert = .message(title: "Email Verified", message: "Your email has been updated to \(pendingEmailTarget).")
            } catch {
                await waitForAlertTransitionIfNeeded(since: startedAt)
                let presentation = LiveServicesManager.classifyAccountMutationError(error, defaultTitle: "Verification Failed")
                activeInfoAlert = .actionError(presentation, retryTarget: .verifyEmail)
            }
        }
    }

    private func inspectReceipt(requested: Bool) async {
        let subject = LiveServicesManager.currentUserID
        let lockedOwner = AppleSessionBoundary.shared.lockedOwner
        receiptLookup = .checking
        let result = await ErasureReceiptLookup.current(requested: requested)
        guard !Task.isCancelled, subject == LiveServicesManager.currentUserID,
              lockedOwner == AppleSessionBoundary.shared.lockedOwner else { return }
        receiptLookup = result
    }

    private func beginDeletionConfirmation() {
        guard let owner = LiveServicesManager.currentUserID else { return }
        deletionOwner = owner
        activeConfirmation = .deleteAccount
    }

    private func deleteAccount() {
        guard !isDeletingAccount, let owner = deletionOwner,
              owner == LiveServicesManager.currentUserID else { return }
        deletionOwner = nil
        isDeletingAccount = true
        let startedAt = ContinuousClock.now
        Task { @MainActor in
            defer { isDeletingAccount = false }
            do {
                guard owner == LiveServicesManager.currentUserID else { return }
                receiptLookup = .pending(try await LiveServicesManager.requestAccountErasure())
            } catch {
                await waitForAlertTransitionIfNeeded(since: startedAt)
                let presentation = LiveServicesManager.classifyAccountMutationError(
                    error, defaultTitle: "Deletion Not Confirmed"
                )
                activeInfoAlert = .actionError(presentation, retryTarget: .deleteAccount)
            }
        }
    }

    private func checkErasure(_ ticket: ErasureTicket) {
        guard !isDeletingAccount, !isSigningOut else { return }
        isDeletingAccount = true
        Task { @MainActor in
            defer { isDeletingAccount = false }
            let requestSubject = LiveServicesManager.currentUserID
            let indicator = AppleSessionBoundary.shared.lockedOwner
            let result: ErasureResponse.State
            do {
                result = try await LiveServicesManager.checkAccountErasure(ticket)
            } catch {
                guard LiveServicesManager.currentUserID == requestSubject,
                      AppleSessionBoundary.shared.lockedOwner == indicator else { return }
                activeInfoAlert = .message(
                    title: "Unable to Confirm Deletion",
                    message: "Your request may still be processing. Check its status again in Account."
                )
                return
            }
            guard result != .pending else {
                activeInfoAlert = .message(
                    title: "Deletion in Progress",
                    message: "Your request is still being processed. Check back here for confirmation."
                )
                return
            }

            // Signed-out recovery is receipt-only. Preserve the local ticket if
            // the original signed owner’s cleanup fails so the status remains recoverable.
            let originalSubject = LiveServicesManager.currentUserID
            let cleanup: ErasureResponse.State.DeviceCleanup
            if let originalSubject {
                do {
                    let owner = try LiveServicesManager.localErasureOwner(ticket)
                    try store.deleteAccountAndWipeLocalData(owner: owner)
                    userEmail = ""
                    await store.signOut()
                    guard LiveServicesManager.currentUserID == nil else {
                        throw LiveServicesManager.AccountActionError.notSignedIn
                    }
                    cleanup = .notFullyVerified
                } catch {
                    if let current = LiveServicesManager.currentUserID, current != originalSubject { return }
                    showErasureConfirmation(result, cleanup: .interrupted)
                    return
                }
            } else {
                cleanup = .notAttempted
            }
            do {
                try await ErasureTicketStore.shared.forget(ticket)
                guard LiveServicesManager.currentUserID == nil else { return }
                receiptLookup = .guest
            } catch {
                // Keychain failure changes local receipt retention, not the verified server result.
                guard LiveServicesManager.currentUserID == nil else { return }
            }
            showErasureConfirmation(result, cleanup: cleanup)
        }
    }

    private func showErasureConfirmation(
        _ result: ErasureResponse.State,
        cleanup: ErasureResponse.State.DeviceCleanup
    ) {
        guard let message = result.confirmationMessage(deviceCleanup: cleanup) else { return }
        activeInfoAlert = .message(title: "ReaderPod Account Deleted", message: message)
    }
}

func isValidEmailAddress(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return false }
    let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty else { return false }
    let domain = parts[1]
    guard let dotIndex = domain.lastIndex(of: "."),
          dotIndex > domain.startIndex,
          domain.distance(from: domain.index(after: dotIndex), to: domain.endIndex) >= 2 else {
        return false
    }
    return true
}
