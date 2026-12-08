import ClerkKit
import ReaderPodCore
import RevenueCat
import StoreKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Mobbin Matter & Figma Profile + sub-screens:
/// - 06A Profile & Account (`34:1569`–`34:2561`)
/// - 06B Subscription Status (`33:1848`)
/// - 06C Connections, Import a library & API and CLI (`33:422`–`33:1163`)
/// - 06D Dark Mode, Interface Color & App Icon (`34:396`–`34:1375`)
/// - 06E Customize, Notifications Overview & Writer Notifications (`33:1971`–`33:2682`)
/// - 13 Language & Audio Settings
public struct ProfileSheetView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.requestReview) private var requestReview
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage("readerpod.account.email") private var userEmail: String = ""
    @State private var isPresentingFeedbackSheet: Bool = false
    @State private var isPresentingReviewAlert: Bool = false

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    private var displayedEmail: String {
        if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
           !liveEmail.isEmpty
        {
            return liveEmail
        }
        let stored = userEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? "Not signed in" : stored
    }

    private var todayReadMinutes: Int {
        let calendar = Calendar.current
        let total = store.items.reduce(0.0) { partial, item in
            guard calendar.isDateInToday(item.savedAt), item.progressRatio > 0 else { return partial }
            return partial + Double(item.estimatedMinutes) * item.progressRatio
        }
        return Int(total.rounded())
    }

    private var thisWeekReadMinutes: Int {
        let weekAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        let total = store.items.reduce(0.0) { partial, item in
            guard item.savedAt >= weekAgo, item.progressRatio > 0 else { return partial }
            return partial + Double(item.estimatedMinutes) * item.progressRatio
        }
        return max(todayReadMinutes, Int(total.rounded()))
    }

    public var body: some View {
        NavigationStack {
            List {
                // Free PRO upsell card (hidden when Pro is active per Figma 34:1672)
                if !store.isProEntitled {
                    Section {
                        proMembershipCard
                            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                }

                // Side-by-side Reading Stats cards (minimal: no icons, large number + baseline "min")
                Section {
                    HStack(spacing: 12) {
                        ReadingStatCard(
                            title: "Today",
                            minutes: todayReadMinutes
                        )
                        ReadingStatCard(
                            title: "This Week",
                            minutes: thisWeekReadMinutes
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)
                }

                // Group 1 (standalone card): Account
                Section {
                    NavigationLink {
                        AccountSettingsView(store: store, userEmail: $userEmail) {
                            dismiss()
                        }
                    } label: {
                        ProfileSettingsRow(
                            icon: "person.fill",
                            iconColor: Color(red: 0.28, green: 0.64, blue: 0.96),
                            title: "Account",
                            subtitle: displayedEmail
                        )
                    }
                }

                // Group 2 (unified card): [Pro when active], Connections, API and CLI, Appearance, Customize
                Section {
                    if store.isProEntitled {
                        NavigationLink {
                            SubscriptionStatusView(store: store) {
                                dismiss()
                                Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(160))
                                    store.isPresentingProPaywall = true
                                }
                            }
                        } label: {
                            ProfileSettingsRow(
                                icon: "checkmark.seal.fill",
                                iconColor: Color(red: 0.88, green: 0.34, blue: 0.68),
                                title: "Pro"
                            )
                        }
                    }

                    NavigationLink {
                        ConnectionsSettingsView(store: store)
                    } label: {
                        ProfileSettingsRow(
                            icon: "cable.connector",
                            iconColor: Color(red: 0.58, green: 0.28, blue: 0.88),
                            title: "Connections"
                        )
                    }

                    NavigationLink {
                        APIAndCLISettingsView()
                    } label: {
                        ProfileSettingsRow(
                            icon: "terminal.fill",
                            iconColor: Color(red: 0.16, green: 0.48, blue: 0.98),
                            title: "API and CLI"
                        )
                    }

                    NavigationLink {
                        AppAppearanceSettingsView(store: store)
                    } label: {
                        ProfileSettingsRow(
                            icon: "moon.stars.fill",
                            iconColor: Color(red: 0.34, green: 0.36, blue: 0.86),
                            title: "Appearance"
                        )
                    }

                    NavigationLink {
                        LanguageAudioSettingsView(store: store)
                    } label: {
                        ProfileSettingsRow(
                            icon: "globe",
                            iconColor: Color(red: 0.14, green: 0.66, blue: 0.72),
                            title: "Language & Audio"
                        )
                    }

                    NavigationLink {
                        CustomizeSettingsView(store: store)
                    } label: {
                        ProfileSettingsRow(
                            icon: "asterisk",
                            iconColor: Color(red: 0.86, green: 0.56, blue: 0.10),
                            title: "Customize"
                        )
                    }
                }

                // Group 3 (unified card): Send feedback, Leave a review, Share ReaderPod
                Section {
                    Button {
                        isPresentingFeedbackSheet = true
                    } label: {
                        ProfileSettingsRow(
                            icon: "paperplane.fill",
                            iconColor: Color(red: 0.22, green: 0.80, blue: 0.40),
                            title: "Send feedback"
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        isPresentingReviewAlert = true
                    } label: {
                        ProfileSettingsRow(
                            icon: "star.fill",
                            iconColor: Color(red: 0.92, green: 0.76, blue: 0.20),
                            title: "Leave a review"
                        )
                    }
                    .buttonStyle(.plain)

                    if let shareURL = URL(string: "https://getreaderpod.app") {
                        ShareLink(item: shareURL) {
                            ProfileSettingsRow(
                                icon: "gift.fill",
                                iconColor: Color(red: 0.92, green: 0.28, blue: 0.38),
                                title: "Share ReaderPod"
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Close")
                }
            }
            .onAppear {
                if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !liveEmail.isEmpty,
                   userEmail != liveEmail
                {
                    userEmail = liveEmail
                }
            }
            .sheet(isPresented: $isPresentingFeedbackSheet) {
                SendFeedbackSheet()
            }
            .alert("Enjoying ReaderPod?", isPresented: $isPresentingReviewAlert) {
                Button("Rate on App Store") {
                    requestReview()
                }
                Button("Not Now", role: .cancel) {}
            } message: {
                Text("Your review helps more readers discover ReaderPod.")
            }
        }
    }

    private var proMembershipCard: some View {
        VStack(alignment: .center, spacing: 12) {
            Text("PRO")
                .font(.caption.weight(.heavy))
                .tracking(1.0)
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.70, green: 0.40, blue: 0.90),
                                    Color(red: 0.94, green: 0.38, blue: 0.66)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.5
                        )
                )

            Text("Remove all limits")
                .font(.title2.weight(.bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)

            Text("One full-featured account, no limits")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.62))
                .multilineTextAlignment(.center)

            Button {
                dismiss()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(160))
                    store.isPresentingProPaywall = true
                }
            } label: {
                Text("Go Pro")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Color.primary, in: Capsule())
                    .environment(\.colorScheme, .dark)
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .center)
        .background(Color(red: 0.055, green: 0.055, blue: 0.065))
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.12) : Color.clear, lineWidth: 1)
        )
    }
}

// MARK: - 06B · Subscription Status (`33:1848`)

struct SubscriptionStatusView: View {
    @Bindable var store: ReaderPodAppStore
    var onRequestProPaywall: (() -> Void)? = nil
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    @State private var planLabel: String = ""
    @State private var renewalDetail: String? = nil
    @State private var isLoadingStatus: Bool = true
    @State private var isRestoring: Bool = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var isPresentingAlert: Bool = false

    private var effectivePlanLabel: String {
        if !planLabel.isEmpty { return planLabel }
        return store.isProEntitled ? "ReaderPod Pro" : "Free Plan"
    }

    var body: some View {
        List {
            Section("Subscription Status") {
                HStack {
                    Text("Current Plan")
                        .foregroundStyle(.primary)
                    Spacer()
                    if isLoadingStatus {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(effectivePlanLabel)
                            .foregroundStyle(.secondary)
                    }
                }

                if let renewalDetail {
                    HStack {
                        Text("Status")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(renewalDetail)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                if store.isProEntitled {
                    Button("Manage Subscription in App Store") {
                        if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
                            openURL(url)
                        }
                    }
                } else {
                    Button("View ReaderPod Pro Plans") {
                        if let onRequestProPaywall {
                            onRequestProPaywall()
                        } else {
                            dismiss()
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(160))
                                store.isPresentingProPaywall = true
                            }
                        }
                    }
                }

                Button(isRestoring ? "Restoring…" : "Restore Purchases") {
                    restorePurchases()
                }
                .disabled(isRestoring)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Subscription")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await refreshEntitlementDetails()
        }
        .alert(alertTitle, isPresented: $isPresentingAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
    }

    @MainActor
    private func refreshEntitlementDetails() async {
        defer { isLoadingStatus = false }
        LiveServicesManager.configureIfNeeded()
        guard Purchases.isConfigured else {
            planLabel = store.isProEntitled ? "ReaderPod Pro" : "Free Plan"
            renewalDetail = nil
            return
        }

        do {
            let info = try await Purchases.shared.customerInfo()
            if let activeEntitlement = info.entitlements.active.values.first {
                store.isProEntitled = true
                if activeEntitlement.periodType == .trial {
                    planLabel = "ReaderPod Pro (Trial)"
                } else {
                    planLabel = "ReaderPod Pro"
                }

                if let expDate = activeEntitlement.expirationDate {
                    let formatted = expDate.formatted(date: .abbreviated, time: .omitted)
                    renewalDetail = activeEntitlement.willRenew ? "Renews \(formatted)" : "Ends \(formatted)"
                } else {
                    renewalDetail = "Active"
                }
            } else {
                store.isProEntitled = false
                planLabel = "Free Plan"
                renewalDetail = nil
            }
        } catch {
            planLabel = store.isProEntitled ? "ReaderPod Pro" : "Free Plan"
            renewalDetail = nil
        }
    }

    private func restorePurchases() {
        guard !isRestoring else { return }
        isRestoring = true
        Task { @MainActor in
            defer { isRestoring = false }
            do {
                let restored = try await LiveServicesManager.restoreProPurchases()
                if restored {
                    store.isProEntitled = true
                    await refreshEntitlementDetails()
                    alertTitle = "Purchases Restored"
                    alertMessage = "Your ReaderPod Pro subscription is now active."
                } else {
                    alertTitle = "No Active Subscription"
                    alertMessage = "We didn't find an active ReaderPod Pro subscription for this App Store account."
                }
                isPresentingAlert = true
            } catch {
                alertTitle = "Restore Failed"
                alertMessage = error.localizedDescription
                isPresentingAlert = true
            }
        }
    }
}

// MARK: - Shared Profile Primitives

struct ReadingStatCard: View {
    let title: String
    let minutes: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(minutes)")
                    .font(.system(size: 32, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                Text("min")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

struct ProfileSettingsRow: View {
    let icon: String
    let iconColor: Color
    let title: String
    var subtitle: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(iconColor)
                    .frame(width: 30, height: 30)
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 06A · Account Settings (`34:2050`–`34:2561`)

struct AccountSettingsView: View {
    @Bindable var store: ReaderPodAppStore
    @Binding var userEmail: String
    let onAccountClosed: () -> Void

    @State private var isPresentingChangeEmailAlert: Bool = false
    @State private var pendingEmailInput: String = ""
    @State private var isPresentingInvalidEmailAlert: Bool = false
    @State private var isPresentingVerifyEmailAlert: Bool = false
    @State private var pendingEmailAddress: EmailAddress? = nil
    @State private var pendingEmailTarget: String = ""
    @State private var emailVerificationCode: String = ""
    @State private var isSendingEmailCode: Bool = false
    @State private var isVerifyingEmailCode: Bool = false
    @State private var isDeletingAccount: Bool = false
    @State private var isSigningOut: Bool = false
    @State private var accountAlertTitle: String = ""
    @State private var accountAlertMessage: String = ""
    @State private var isPresentingAccountAlert: Bool = false
    @State private var isPresentingExportSheet: Bool = false
    @State private var isPresentingDeleteAlert: Bool = false
    @State private var isPresentingSignOutAlert: Bool = false

    private var isSignedIn: Bool {
        if LiveServicesManager.currentUserID != nil {
            return true
        }
        return store.isAuthenticated && !userEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayedEmail: String {
        if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
           !liveEmail.isEmpty
        {
            return liveEmail
        }
        let stored = userEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? "Not signed in" : stored
    }

    var body: some View {
        List {
            Section("Account Email") {
                Text(displayedEmail)
                    .font(.body)
                    .foregroundStyle(displayedEmail == "Not signed in" ? .secondary : .primary)

                Button(isSendingEmailCode ? "Sending verification code…" : (isVerifyingEmailCode ? "Verifying email…" : "Change email")) {
                    pendingEmailInput = ""
                    isPresentingChangeEmailAlert = true
                }
                .foregroundStyle(isSignedIn ? Color.accentColor : Color.secondary)
                .disabled(isSendingEmailCode || isVerifyingEmailCode || !isSignedIn)
            }

            Section {
                Button("Export data") {
                    isPresentingExportSheet = true
                }
                .foregroundStyle(Color.accentColor)
            } footer: {
                Text("Export your library, highlights, notes, and subscriptions as JSON or Markdown.")
            }

            if isSignedIn {
                Section {
                    Button(role: .destructive) {
                        isPresentingDeleteAlert = true
                    } label: {
                        Label(isDeletingAccount ? "Deleting account…" : "Delete account", systemImage: "trash")
                            .foregroundStyle(.red)
                    }
                    .disabled(isDeletingAccount)
                } footer: {
                    Text("Warning: Deleting your account will permanently delete all your content and data. This action cannot be undone.")
                }

                Section {
                    Button(isSigningOut ? "Signing out…" : "Sign Out") {
                        isPresentingSignOutAlert = true
                    }
                    .foregroundStyle(Color.accentColor)
                    .disabled(isSigningOut)
                }
            } else {
                Section {
                    Button("Sign In") {
                        onAccountClosed()
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(160))
                            store.replayOnboarding()
                        }
                    }
                    .foregroundStyle(Color.accentColor)
                } footer: {
                    Text("Sign in to sync your library, manage your email, or delete your account.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isPresentingExportSheet) {
            PersonalDataExportSheet(store: store)
        }
        .alert("Enter your new email", isPresented: $isPresentingChangeEmailAlert) {
            TextField("name@example.com", text: $pendingEmailInput)
                .textContentType(.emailAddress)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Send Verification Code") {
                let trimmed = pendingEmailInput.trimmingCharacters(in: .whitespacesAndNewlines)
                guard isValidEmailAddress(trimmed) else {
                    isPresentingInvalidEmailAlert = true
                    return
                }
                requestEmailChange(to: trimmed)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("We'll send a verification code to confirm your new email address.")
        }
        .alert("Invalid Email Address", isPresented: $isPresentingInvalidEmailAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Please enter a valid email address such as name@example.com.")
        }
        .alert("Verify New Email", isPresented: $isPresentingVerifyEmailAlert) {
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
        .alert(accountAlertTitle, isPresented: $isPresentingAccountAlert) {
            if accountAlertTitle == "Verification Failed" && pendingEmailAddress != nil {
                Button("Try Again") {
                    emailVerificationCode = ""
                    isPresentingVerifyEmailAlert = true
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(accountAlertMessage)
        }
        .alert("Are you sure you want to delete your account?", isPresented: $isPresentingDeleteAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                deleteAccount()
            }
        } message: {
            Text("This action cannot be undone")
        }
        .alert("Sign out of ReaderPod?", isPresented: $isPresentingSignOutAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Sign Out", role: .destructive) {
                guard !isSigningOut else { return }
                isSigningOut = true
                Task { @MainActor in
                    defer { isSigningOut = false }
                    await store.signOut()
                    onAccountClosed()
                }
            }
        } message: {
            Text("You can sign back in anytime to access your library and highlights.")
        }
    }

    private func requestEmailChange(to newEmail: String) {
        guard !isSendingEmailCode else { return }
        isSendingEmailCode = true
        Task { @MainActor in
            defer { isSendingEmailCode = false }
            do {
                let created = try await LiveServicesManager.requestEmailChange(to: newEmail)
                pendingEmailAddress = created
                pendingEmailTarget = newEmail
                emailVerificationCode = ""
                isPresentingVerifyEmailAlert = true
            } catch {
                accountAlertTitle = "Unable to Update Email"
                accountAlertMessage = error.localizedDescription
                isPresentingAccountAlert = true
            }
        }
    }

    private func verifyPendingEmailChange() {
        guard !isVerifyingEmailCode else { return }
        let code = emailVerificationCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = pendingEmailAddress, !code.isEmpty else {
            accountAlertTitle = "Verification Required"
            accountAlertMessage = "Please enter the verification code sent to your new email."
            isPresentingAccountAlert = true
            return
        }
        isVerifyingEmailCode = true
        Task { @MainActor in
            defer { isVerifyingEmailCode = false }
            do {
                try await LiveServicesManager.verifyEmailChange(code: code, emailAddress: target)
                userEmail = pendingEmailTarget
                pendingEmailAddress = nil
                emailVerificationCode = ""
                accountAlertTitle = "Email Verified"
                accountAlertMessage = "\(pendingEmailTarget) has been added and verified on your account."
                isPresentingAccountAlert = true
            } catch {
                accountAlertTitle = "Verification Failed"
                accountAlertMessage = error.localizedDescription
                isPresentingAccountAlert = true
            }
        }
    }

    private func deleteAccount() {
        guard !isDeletingAccount else { return }
        isDeletingAccount = true
        Task { @MainActor in
            defer { isDeletingAccount = false }
            do {
                try await LiveServicesManager.deleteCurrentAccount()
                store.deleteAccountAndWipeLocalData()
                await store.signOut()
                onAccountClosed()
            } catch {
                accountAlertTitle = "Account Deletion Failed"
                accountAlertMessage = error.localizedDescription
                isPresentingAccountAlert = true
            }
        }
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

