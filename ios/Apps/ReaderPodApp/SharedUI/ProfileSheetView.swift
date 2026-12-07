import ReaderPodCore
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
                            SubscriptionStatusView(store: store)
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
                        HStack {
                            ProfileSettingsRow(
                                icon: "paperplane.fill",
                                iconColor: Color(red: 0.22, green: 0.80, blue: 0.40),
                                title: "Send feedback"
                            )
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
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

                    ShareLink(item: URL(string: "https://readerpod.app")!) {
                        ProfileSettingsRow(
                            icon: "gift.fill",
                            iconColor: Color(red: 0.92, green: 0.28, blue: 0.38),
                            title: "Share ReaderPod"
                        )
                    }
                    .buttonStyle(.plain)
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
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .background(Color(.tertiarySystemFill), in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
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
                    .foregroundStyle(Color(red: 0.06, green: 0.06, blue: 0.08))
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .center)
        .background(Color(red: 0.055, green: 0.055, blue: 0.065))
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

// MARK: - 06B · Subscription Status (`33:1848`)

struct SubscriptionStatusView: View {
    @Bindable var store: ReaderPodAppStore

    var body: some View {
        List {
            Section("Subscription Status") {
                Text(store.isProEntitled ? "Current Plan: Premium" : "Current Plan: Free")
                    .font(.body)
                    .foregroundStyle(.primary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Subscription")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Shared Profile Primitives

private struct ReadingStatCard: View {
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

private struct ProfileSettingsRow: View {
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
    @State private var isPresentingCheckEmailAlert: Bool = false
    @State private var sentMagicLinkEmail: String = ""
    @State private var isPresentingExportSheet: Bool = false
    @State private var isPresentingDeleteAlert: Bool = false
    @State private var isPresentingSignOutAlert: Bool = false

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

                Button("Change email") {
                    pendingEmailInput = ""
                    isPresentingChangeEmailAlert = true
                }
                .foregroundStyle(Color.accentColor)
            }

            Section {
                Button("Export data") {
                    isPresentingExportSheet = true
                }
                .foregroundStyle(Color.accentColor)
            } footer: {
                Text("Export your library, highlights, notes, and subscriptions as JSON or Markdown.")
            }

            Section {
                Button(role: .destructive) {
                    isPresentingDeleteAlert = true
                } label: {
                    Label("Delete account", systemImage: "trash")
                        .foregroundStyle(.red)
                }
            } footer: {
                Text("Warning: Deleting your account will permanently delete all your content and data. This action cannot be undone.")
            }

            Section {
                Button("Sign Out") {
                    isPresentingSignOutAlert = true
                }
                .foregroundStyle(Color.accentColor)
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
            Button("Email me a magic link") {
                let trimmed = pendingEmailInput.trimmingCharacters(in: .whitespacesAndNewlines)
                if isValidEmailAddress(trimmed) {
                    userEmail = trimmed
                    sentMagicLinkEmail = trimmed
                    isPresentingCheckEmailAlert = true
                } else {
                    isPresentingInvalidEmailAlert = true
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("We'll send you a magic sign-in link to confirm your email")
        }
        .alert("Invalid Email Address", isPresented: $isPresentingInvalidEmailAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Please enter a valid email address such as name@example.com.")
        }
        .alert("Next, check your email", isPresented: $isPresentingCheckEmailAlert) {
            Button("Okay", role: .cancel) {}
        } message: {
            Text("To confirm your email, tap the link in the email we sent to \(sentMagicLinkEmail)")
        }
        .alert("Are you sure you want to delete your account?", isPresented: $isPresentingDeleteAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                store.deleteAccountAndWipeLocalData()
                Task {
                    await store.signOut()
                    onAccountClosed()
                }
            }
        } message: {
            Text("This action cannot be undone")
        }
        .alert("Sign out of ReaderPod?", isPresented: $isPresentingSignOutAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Sign Out", role: .destructive) {
                Task {
                    await store.signOut()
                    onAccountClosed()
                }
            }
        } message: {
            Text("You can sign back in anytime to access your library and highlights.")
        }
    }
}

private func isValidEmailAddress(_ raw: String) -> Bool {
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

// MARK: - 06C · Connections, Import a library & API and CLI (`33:422`–`33:1163`)

struct ConnectionsSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @AppStorage("readerpod.connections.gmailConnected") private var isGmailConnected: Bool = false
    @State private var copiedSaveAddress: Bool = false
    @State private var copiedSubsAddress: Bool = false
    @State private var isPresentingInboxForwardingInfo: Bool = false

    private var addressPrefix: String {
        let raw = store.newsletterForwardingAddress
        if let atIndex = raw.firstIndex(of: "@") {
            return String(raw[..<atIndex])
        }
        return "reader-a7f2"
    }

    private var saveQueueAddress: String {
        "\(addressPrefix)@save.readerpod.app"
    }

    private var inboxSubsAddress: String {
        "\(addressPrefix)@subs.readerpod.app"
    }

    private let highlightProviders: [String] = [
        "Notion",
        "Obsidian",
        "Readwise",
        "Roam Research",
        "Logseq"
    ]

    var body: some View {
        List {
            // Section 1: Queue
            Section("Queue") {
                NavigationLink("Import a library") {
                    ImportLibraryView(store: store)
                }
            }

            Section {
                CopyableAddressRow(
                    address: saveQueueAddress,
                    isCopied: copiedSaveAddress
                ) {
                    UIPasteboard.general.string = saveQueueAddress
                    copiedSaveAddress = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        copiedSaveAddress = false
                    }
                }
            } footer: {
                Text("Forward individual newsletters to this address to save them to your Queue.")
            }

            // Section 2: Inbox
            Section {
                NavigationLink {
                    GmailConnectionDetailView(isConnected: $isGmailConnected)
                } label: {
                    HStack {
                        Text("Connect Gmail")
                            .foregroundStyle(.primary)
                        Spacer()
                        if isGmailConnected {
                            Text("Connected")
                                .font(.body)
                                .foregroundStyle(.green)
                        }
                    }
                }
            } header: {
                Text("Inbox")
            } footer: {
                Text("Recommended way to sync newsletters.")
            }

            Section {
                CopyableAddressRow(
                    address: inboxSubsAddress,
                    isCopied: copiedSubsAddress
                ) {
                    UIPasteboard.general.string = inboxSubsAddress
                    copiedSubsAddress = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        copiedSubsAddress = false
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("As an alternative to connecting Gmail, you can forward newsletters to this address to sync them to your Inbox.")
                    Button("Learn More") {
                        isPresentingInboxForwardingInfo = true
                    }
                    .font(.footnote.weight(.medium))
                }
            }

            // Section 3: Send to Kindle
            Section("Send to Kindle") {
                NavigationLink("Send to Kindle") {
                    SendToKindleDetailView(store: store)
                }
            }

            // Section 4: Sync Highlights Out (5 NavigationLink rows)
            Section("Sync Highlights Out") {
                ForEach(highlightProviders, id: \.self) { provider in
                    NavigationLink(provider) {
                        HighlightSyncProviderView(providerName: provider)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(12)
        .navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Newsletter Forwarding", isPresented: $isPresentingInboxForwardingInfo) {
            Button("Copy Address") {
                UIPasteboard.general.string = inboxSubsAddress
            }
            Button("Done", role: .cancel) {}
        } message: {
            Text("Set up an auto-forwarding rule in your email client to send newsletters to \(inboxSubsAddress). ReaderPod will parse new issues and deliver them directly to your Inbox.")
        }
    }
}

private struct CopyableAddressRow: View {
    let address: String
    let isCopied: Bool
    let onCopy: () -> Void

    var body: some View {
        Button(action: onCopy) {
            HStack(spacing: 10) {
                Text(address)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.subheadline)
                    .foregroundStyle(isCopied ? .green : .secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy \(address)")
    }
}

private struct GmailConnectionDetailView: View {
    @Binding var isConnected: Bool

    var body: some View {
        List {
            Section {
                HStack {
                    Text("Status")
                    Spacer()
                    Text(isConnected ? "Connected" : "Not Connected")
                        .foregroundStyle(isConnected ? .green : .secondary)
                }

                Button(isConnected ? "Disconnect Gmail" : "Connect Gmail", role: isConnected ? .destructive : nil) {
                    isConnected.toggle()
                }
            } footer: {
                Text("ReaderPod scans only newsletter senders you approve and delivers new issues straight to your Inbox.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Connect Gmail")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SendToKindleDetailView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.openURL) private var openURL
    @State private var draftKindleEmail: String = ""
    @State private var savedConfirmation: Bool = false
    @State private var copiedSender: Bool = false
    @State private var mailUnavailableAlert: Bool = false

    private var trimmedDraft: String {
        draftKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isDraftValid: Bool {
        isValidEmailAddress(trimmedDraft)
    }

    private var activeKindleEmail: String {
        let saved = store.userKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        if isValidEmailAddress(saved) { return saved }
        return isDraftValid ? trimmedDraft : ""
    }

    private var latestQueueArticle: LibraryItemViewModel? {
        store.items
            .filter { $0.state == .queue }
            .sorted { $0.queueOrder < $1.queueOrder }
            .first ?? store.items.first
    }

    private func formattedArticlePayload(for item: LibraryItemViewModel) -> String {
        var lines: [String] = [item.title]
        if !item.authors.isEmpty {
            lines.append("By \(item.authors.joined(separator: ", "))")
        }
        if !item.canonicalURL.isEmpty {
            lines.append(item.canonicalURL)
        }
        lines.append("")
        let bodyBlocks = item.blocks.map(\.plainText).filter { !$0.isEmpty }
        if !bodyBlocks.isEmpty {
            let joined = bodyBlocks.joined(separator: "\n\n")
            // Keep mailto body within practical URL length bounds while preserving real article text.
            lines.append(String(joined.prefix(6000)))
        } else if !item.summary.isEmpty {
            lines.append(item.summary)
        }
        return lines.joined(separator: "\n")
    }

    private func kindleMailtoURL(for item: LibraryItemViewModel, recipient: String) -> URL? {
        guard !recipient.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = recipient
        components.queryItems = [
            URLQueryItem(name: "subject", value: item.title),
            URLQueryItem(name: "body", value: formattedArticlePayload(for: item))
        ]
        return components.url
    }

    var body: some View {
        List {
            Section {
                TextField("yourname@kindle.com", text: $draftKindleEmail)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if !trimmedDraft.isEmpty && !isDraftValid {
                    Text("Enter a valid Kindle email address (for example, yourname@kindle.com).")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button(savedConfirmation ? "Saved" : "Save Kindle Email") {
                    store.userKindleEmail = trimmedDraft
                    savedConfirmation = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        savedConfirmation = false
                    }
                }
                .disabled(!isDraftValid)
            } header: {
                Text("Kindle Email Address")
            } footer: {
                Text("Add \(store.kindleDeliveryEmail) to your Amazon Approved Personal Document E-mail List to send long-form articles to Kindle.")
            }

            Section("Approved Sender Address") {
                CopyableAddressRow(
                    address: store.kindleDeliveryEmail,
                    isCopied: copiedSender
                ) {
                    UIPasteboard.general.string = store.kindleDeliveryEmail
                    copiedSender = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        copiedSender = false
                    }
                }
            }

            Section {
                if let article = latestQueueArticle {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(article.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text(article.authorsDisplay)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 2)

                    Button {
                        if let mailURL = kindleMailtoURL(for: article, recipient: activeKindleEmail) {
                            openURL(mailURL) { accepted in
                                if !accepted {
                                    mailUnavailableAlert = true
                                }
                            }
                        }
                    } label: {
                        Label("Send Latest Queue Article to Kindle", systemImage: "paperplane.fill")
                    }
                    .disabled(activeKindleEmail.isEmpty)

                    ShareLink(
                        item: formattedArticlePayload(for: article),
                        subject: Text(article.title),
                        message: Text(article.canonicalURL)
                    ) {
                        Label("Share to Kindle App or Mail", systemImage: "square.and.arrow.up")
                    }
                } else {
                    Text("Save an article to your Queue to send it to Kindle.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Send Now")
            } footer: {
                if activeKindleEmail.isEmpty {
                    Text("Save your @kindle.com address above to enable one-tap email handoff, or use Share to send directly to the Kindle app.")
                } else {
                    Text("Opens a pre-filled email to \(activeKindleEmail) with the article title, URL, and text, or lets you hand off directly via the iOS Share Sheet.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Send to Kindle")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            draftKindleEmail = store.userKindleEmail
        }
        .alert("Mail App Unavailable", isPresented: $mailUnavailableAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Apple Mail is not configured on this device. Use \"Share to Kindle App or Mail\" to hand off the article directly.")
        }
    }
}

private struct HighlightSyncProviderView: View {
    let providerName: String
    @State private var isEnabled: Bool

    private static func storageKey(for providerName: String) -> String {
        let slug = providerName.lowercased().replacingOccurrences(of: " ", with: "_")
        return "readerpod.connections.highlightSync.\(slug)"
    }

    init(providerName: String) {
        self.providerName = providerName
        let saved = UserDefaults.standard.bool(forKey: Self.storageKey(for: providerName))
        _isEnabled = State(initialValue: saved)
    }

    var body: some View {
        List {
            Section {
                Toggle("Sync highlights to \(providerName)", isOn: $isEnabled)
            } footer: {
                Text("Automatically export new highlights, notes, and article metadata to \(providerName).")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(providerName)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: isEnabled) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: Self.storageKey(for: providerName))
        }
    }
}

// MARK: - 06C · Import a library (`33:777`, pushed 4-card email-CSV guide)

struct ImportLibraryView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var emailRequested: Bool = false
    @State private var isPresentingFileImporter: Bool = false
    @State private var importAlertTitle: String = ""
    @State private var importAlertMessage: String = ""
    @State private var isPresentingImportAlert: Bool = false

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                // Intro card
                Text("Import a library from Pocket, Instapaper, Readwise, Kindle My Clippings.txt, or local files. Choose a file directly on this device or follow the email guide below.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                    .background(
                        Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )

                // Direct native file picker CTA
                Button {
                    isPresentingFileImporter = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "doc.badge.plus")
                            .font(.body.weight(.semibold))
                        Text("Choose File (Kindle Clippings, CSV, HTML, PDF, EPUB)")
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .opacity(0.8)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 15)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)

                // Step 1 card
                VStack(alignment: .leading, spacing: 0) {
                    ImportStepCardHeader(number: "1", title: "We'll email you instructions")
                    Divider()
                        .padding(.vertical, 12)
                    Button {
                        emailRequested = true
                    } label: {
                        Text(emailRequested ? "Instructions emailed ✓" : "Request email")
                            .font(.body)
                            .foregroundStyle(emailRequested ? .green : Color.accentColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
                .padding(18)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )

                // Step 2 card
                VStack(alignment: .leading, spacing: 0) {
                    ImportStepCardHeader(number: "2", title: "Reply to the email with your CSV")
                    Divider()
                        .padding(.vertical, 12)
                    Text("Reply to the email and attach the CSV containing the library you want to import.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .padding(18)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )

                // Step 3 card
                VStack(alignment: .leading, spacing: 0) {
                    ImportStepCardHeader(number: "3", title: "Wait for import to complete")
                    Divider()
                        .padding(.vertical, 12)
                    VStack(alignment: .leading, spacing: 14) {
                        Text("We'll send you a push notification when your import starts and ends. Libraries typically import within an hour.")
                        Text("Note: Only the first 500 items will be imported to your Queue. The remainder will be imported to your Archive.")
                    }
                    .font(.body)
                    .foregroundStyle(.secondary)
                }
                .padding(18)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Import a library")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $isPresentingFileImporter,
            allowedContentTypes: FileImportService.supportedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do {
                    let entries = try FileImportService.importFile(at: url)
                    let summary = store.importParsedEntries(entries)
                    importAlertTitle = "Import Complete"
                    importAlertMessage = "Imported \(summary.itemsAdded) items and \(summary.highlightsAdded) highlights into your Queue"
                    isPresentingImportAlert = true
                } catch {
                    importAlertTitle = "Import Failed"
                    importAlertMessage = error.localizedDescription
                    isPresentingImportAlert = true
                }
            case .failure(let error):
                importAlertTitle = "Import Failed"
                importAlertMessage = error.localizedDescription
                isPresentingImportAlert = true
            }
        }
        .alert(importAlertTitle, isPresented: $isPresentingImportAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importAlertMessage)
        }
    }
}

private struct ImportStepCardHeader: View {
    let number: String
    let title: String

    var body: some View {
        HStack(spacing: 10) {
            Text(number)
                .font(.caption.weight(.bold))
                .foregroundStyle(Color(.systemBackground))
                .frame(width: 22, height: 22)
                .background(Color.primary, in: Circle())

            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
        }
    }
}

// MARK: - 06C · API and CLI (`33:956`, `33:1016`, `33:1090`, `33:1163`)

struct APIAndCLISettingsView: View {
    @AppStorage("readerpod.api.token") private var storedToken: String = ""
    @State private var isTokenVisible: Bool = true
    @State private var copiedToken: Bool = false
    @State private var copiedCLI: Bool = false
    @State private var isConfirmingRegenerate: Bool = false

    private let cliInstallCommand = "curl -fsSL https://cli.readerpod.app/install.sh | sh"

    private var maskedToken: String {
        "rp_••••••••••••••••••••••••••••"
    }

    var body: some View {
        List {
            // Section 1: API Token
            if storedToken.isEmpty {
                Section {
                    Button("Generate Token") {
                        storedToken = Self.makeToken()
                        isTokenVisible = true
                    }
                    .foregroundStyle(Color.accentColor)
                } header: {
                    Text("API Token")
                } footer: {
                    Text("Personal token for the ReaderPod Public API")
                }
            } else {
                Section {
                    Button {
                        UIPasteboard.general.string = storedToken
                        copiedToken = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            copiedToken = false
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Text(isTokenVisible ? storedToken : maskedToken)
                                .font(.callout.monospaced())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 8)
                            Image(systemName: copiedToken ? "checkmark" : "doc.on.doc")
                                .font(.subheadline)
                                .foregroundStyle(copiedToken ? .green : .secondary)
                        }
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("API Token")
                } footer: {
                    Text("Personal token for the ReaderPod Public API")
                }

                Section {
                    Button(isTokenVisible ? "Hide Token" : "Show Token") {
                        isTokenVisible.toggle()
                    }
                    .foregroundStyle(Color.accentColor)

                    Button("Regenerate Token") {
                        isConfirmingRegenerate = true
                    }
                    .foregroundStyle(Color.accentColor)
                }
            }

            Section {
                Link(destination: URL(string: "https://docs.readerpod.app/api")!) {
                    HStack {
                        Text("Docs")
                            .foregroundStyle(Color.accentColor)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }

            // Section 2: CLI
            Section("CLI") {
                Text("Install macOS / Linux:")
                    .font(.body)
                    .foregroundStyle(.secondary)

                Button {
                    UIPasteboard.general.string = cliInstallCommand
                    copiedCLI = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        copiedCLI = false
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text(cliInstallCommand)
                            .font(.callout.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        Image(systemName: copiedCLI ? "checkmark" : "doc.on.doc")
                            .font(.subheadline)
                            .foregroundStyle(copiedCLI ? .green : .secondary)
                    }
                }
                .buttonStyle(.plain)
            }

            Section {
                Link(destination: URL(string: "https://docs.readerpod.app/cli")!) {
                    HStack {
                        Text("Docs")
                            .foregroundStyle(Color.accentColor)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
            } footer: {
                Text("CLI and interactive TUI for ReaderPod. Designed for humans and agents. Works with Claude Code, Codex, and other agents.")
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(12)
        .navigationTitle("API and CLI")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Regenerate API Token?",
            isPresented: $isConfirmingRegenerate,
            titleVisibility: .visible
        ) {
            Button("Regenerate Token", role: .destructive) {
                storedToken = Self.makeToken()
                isTokenVisible = true
                copiedToken = false
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your previous token will stop working immediately for all API and CLI clients.")
        }
    }

    private static func makeToken() -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(28)
        return "rp_\(hex)"
    }
}

// MARK: - 13 · Language & Audio Settings

struct LanguageAudioSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @AppStorage("readerpod.reader.defaultMode") private var defaultReaderModeRaw: String = ReaderLanguageMode.original.rawValue
    @AppStorage("readerpod.audio.voice") private var selectedVoice: String = "Elena (Natural)"
    @State private var selectedPlaybackRate: Double = 1.0

    private let availableVoices: [String] = [
        "Elena (Natural)",
        "Marcus (Editorial)",
        "Sora (Bilingual)",
        "Clara (Warm)"
    ]

    private let speedPresets: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        List {
            Section("Reading Language") {
                Picker("Preferred Reading Language", selection: $store.languagePreferences.preferredReadLanguage) {
                    ForEach(SupportedLanguage.allCases) { lang in
                        Text(cleanLanguageName(lang)).tag(lang)
                    }
                }

                Picker("Default Reader Mode", selection: $defaultReaderModeRaw) {
                    ForEach(ReaderLanguageMode.allCases) { mode in
                        Text(mode.fullLabel).tag(mode.rawValue)
                    }
                }

                Toggle("Auto-Translate Foreign Articles", isOn: $store.languagePreferences.autoTranslateArticles)
                Toggle("Translate Discover Titles", isOn: $store.languagePreferences.translateDiscoverCards)
            }

            Section("Audio Language & Voice") {
                Toggle("Audio Follows Reading Language", isOn: $store.languagePreferences.ttsFollowsReadingLanguage)

                if !store.languagePreferences.ttsFollowsReadingLanguage {
                    Picker("Audio Language", selection: $store.languagePreferences.preferredAudioLanguage) {
                        ForEach(SupportedLanguage.allCases) { lang in
                            Text(cleanLanguageName(lang)).tag(lang)
                        }
                    }
                }

                Picker("Narrator Voice", selection: $selectedVoice) {
                    ForEach(availableVoices, id: \.self) { voice in
                        Text(voice).tag(voice)
                    }
                }
            }

            Section("Playback Speed") {
                Picker("Default Speed", selection: $selectedPlaybackRate) {
                    ForEach(speedPresets, id: \.self) { rate in
                        Text(formatPlaybackSpeed(rate)).tag(rate)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Language & Audio")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            selectedPlaybackRate = store.audioPlayer.playbackRate
        }
        .onChange(of: selectedPlaybackRate) { _, newValue in
            if store.audioPlayer.playbackRate != newValue {
                store.audioPlayer.setPlaybackRate(newValue)
            }
        }
    }

    private func cleanLanguageName(_ language: SupportedLanguage) -> String {
        switch language {
        case .zhHans: return "简体中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .es: return "Español"
        case .fr: return "Français"
        }
    }
}

private func formatPlaybackSpeed(_ rate: Double) -> String {
    rate.formatted(.number.precision(.fractionLength(0...2))) + "x"
}

// MARK: - 06D · App Appearance & App Icon Picker (`34:396`–`34:1375`)

struct AppAppearanceSettingsView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.colorScheme) private var systemColorScheme

    @AppStorage("readerpod.appearance.appTheme") private var selectedThemeMode: String = "system"
    @AppStorage("readerpod.appearance.lightInterfaceColor") private var lightInterfaceColor: String = "white"
    @AppStorage("readerpod.appearance.darkInterfaceColor") private var darkInterfaceColor: String = "carbon"
    @AppStorage("readerpod.appearance.appIcon") private var selectedAppIcon: String = "classic"
    private static let readerThemeDefaultsKey = "readerpod.appearance.readerTheme"

    private struct InterfaceSwatch: Identifiable {
        let id: String
        let label: String
        let fill: Color
        let textColor: Color
        let readerTheme: ReaderTheme
    }

    private struct AppIconChoice: Identifiable {
        let id: String
        let alternateIconName: String?
        let style: IconVisualStyle
    }

    fileprivate enum IconVisualStyle {
        case classicDark
        case midnightStars
        case lightMinimal
        case auroraPastel
        case cobaltIndigo
    }

    private let lightSwatches: [InterfaceSwatch] = [
        InterfaceSwatch(id: "white", label: "White", fill: Color.white, textColor: Color(red: 0.12, green: 0.12, blue: 0.14), readerTheme: .light),
        InterfaceSwatch(id: "sepia", label: "Sepia", fill: Color(red: 0.92, green: 0.88, blue: 0.81), textColor: Color(red: 0.22, green: 0.17, blue: 0.12), readerTheme: .sepia),
        InterfaceSwatch(id: "dawn", label: "Dawn", fill: Color(red: 0.95, green: 0.92, blue: 0.89), textColor: Color(red: 0.20, green: 0.16, blue: 0.14), readerTheme: .dawn),
        InterfaceSwatch(id: "paper", label: "Paper", fill: Color(red: 0.88, green: 0.88, blue: 0.89), textColor: Color(red: 0.14, green: 0.14, blue: 0.16), readerTheme: .paper)
    ]

    private let darkSwatches: [InterfaceSwatch] = [
        InterfaceSwatch(id: "carbon", label: "Carbon", fill: Color(red: 0.15, green: 0.15, blue: 0.16), textColor: .white, readerTheme: .carbon),
        InterfaceSwatch(id: "black", label: "Black", fill: Color(red: 0.05, green: 0.05, blue: 0.06), textColor: .white, readerTheme: .pureBlack),
        InterfaceSwatch(id: "winter", label: "Winter", fill: Color(red: 0.14, green: 0.16, blue: 0.22), textColor: .white, readerTheme: .winter),
        InterfaceSwatch(id: "forest", label: "Forest", fill: Color(red: 0.13, green: 0.15, blue: 0.13), textColor: .white, readerTheme: .forest)
    ]

    private let appIcons: [AppIconChoice] = [
        AppIconChoice(id: "classic", alternateIconName: nil, style: .classicDark),
        AppIconChoice(id: "midnight", alternateIconName: "AppIconMidnight", style: .midnightStars),
        AppIconChoice(id: "light", alternateIconName: "AppIconLight", style: .lightMinimal),
        AppIconChoice(id: "aurora", alternateIconName: "AppIconAurora", style: .auroraPastel),
        AppIconChoice(id: "cobalt", alternateIconName: "AppIconCobalt", style: .cobaltIndigo)
    ]

    private var isEffectiveDark: Bool {
        switch selectedThemeMode {
        case "dark": return true
        case "light": return false
        default: return systemColorScheme == .dark
        }
    }

    private var activeSwatches: [InterfaceSwatch] {
        isEffectiveDark ? darkSwatches : lightSwatches
    }

    private var activeInterfaceColorID: String {
        isEffectiveDark ? darkInterfaceColor : lightInterfaceColor
    }

    private var forcedColorScheme: ColorScheme? {
        switch selectedThemeMode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // Top: 3-column Ag mini-page visual preview cards
                HStack(spacing: 12) {
                    ThemeModePreviewCard(
                        title: "System",
                        mode: .system,
                        isSelected: selectedThemeMode == "system"
                    ) {
                        selectedThemeMode = "system"
                        setReaderTheme(.matchSystem)
                    }

                    ThemeModePreviewCard(
                        title: "Light",
                        mode: .light,
                        isSelected: selectedThemeMode == "light"
                    ) {
                        selectedThemeMode = "light"
                        applyCurrentSwatchTheme()
                    }

                    ThemeModePreviewCard(
                        title: "Dark",
                        mode: .dark,
                        isSelected: selectedThemeMode == "dark"
                    ) {
                        selectedThemeMode = "dark"
                        applyCurrentSwatchTheme()
                    }
                }
                .padding(16)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                )

                // Middle: Dynamic 4-pill Interface Color bar
                VStack(alignment: .leading, spacing: 10) {
                    Text("Interface Color")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)

                    HStack(spacing: 8) {
                        ForEach(activeSwatches) { swatch in
                            let isSelected = activeInterfaceColorID == swatch.id
                            Button {
                                if isEffectiveDark {
                                    darkInterfaceColor = swatch.id
                                } else {
                                    lightInterfaceColor = swatch.id
                                }
                                setReaderTheme(swatch.readerTheme)
                            } label: {
                                Text(swatch.label)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(swatch.textColor)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(swatch.fill)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(
                                                isSelected ? Color.blue : Color.primary.opacity(0.08),
                                                lineWidth: isSelected ? 2 : 0.75
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(12)
                    .background(
                        Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
                }

                // Bottom: 3-column 5-icon visual App Icon grid
                VStack(alignment: .leading, spacing: 10) {
                    Text("App Icon")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)

                    let columns = [
                        GridItem(.flexible(), spacing: 18),
                        GridItem(.flexible(), spacing: 18),
                        GridItem(.flexible(), spacing: 18)
                    ]

                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(appIcons) { icon in
                            let isSelected = selectedAppIcon == icon.id
                            Button {
                                selectedAppIcon = icon.id
                                applyAlternateAppIcon(icon.alternateIconName)
                            } label: {
                                AppIconTilePreview(style: icon.style, isSelected: isSelected)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(icon.id.capitalized) App Icon")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(20)
                    .background(
                        Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(forcedColorScheme)
    }

    private func setReaderTheme(_ theme: ReaderTheme) {
        store.appearance.theme = theme
        UserDefaults.standard.set(theme.rawValue, forKey: Self.readerThemeDefaultsKey)
    }

    private func applyCurrentSwatchTheme() {
        if let match = activeSwatches.first(where: { $0.id == activeInterfaceColorID }) {
            setReaderTheme(match.readerTheme)
        }
    }

    private func applyAlternateAppIcon(_ alternateName: String?) {
        guard UIApplication.shared.supportsAlternateIcons else { return }
        guard UIApplication.shared.alternateIconName != alternateName else { return }
        UIApplication.shared.setAlternateIconName(alternateName) { _ in }
    }
}

private struct ThemeModePreviewCard: View {
    enum Mode {
        case system
        case light
        case dark
    }

    let title: String
    let mode: Mode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    switch mode {
                    case .light:
                        miniPageContent(isDark: false)
                    case .dark:
                        miniPageContent(isDark: true)
                    case .system:
                        ZStack {
                            miniPageContent(isDark: false)
                            miniPageContent(isDark: true)
                                .mask(DiagonalBottomRightTriangle())
                        }
                    }
                }
                .frame(height: 128)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isSelected ? Color.blue : Color.primary.opacity(0.10),
                            lineWidth: isSelected ? 2 : 1
                        )
                )

                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
            }
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
    }

    private func miniPageContent(isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Ag")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(isDark ? Color.white.opacity(0.92) : Color(red: 0.12, green: 0.12, blue: 0.14))
                .padding(.bottom, 2)

            Capsule()
                .fill(isDark ? Color.white.opacity(0.70) : Color.black.opacity(0.75))
                .frame(width: 48, height: 3.5)

            Capsule()
                .fill(isDark ? Color.white.opacity(0.35) : Color.black.opacity(0.45))
                .frame(maxWidth: .infinity)
                .frame(height: 3.5)

            Capsule()
                .fill(isDark ? Color.white.opacity(0.35) : Color.black.opacity(0.45))
                .frame(maxWidth: .infinity)
                .frame(height: 3.5)

            Capsule()
                .fill(isDark ? Color.white.opacity(0.25) : Color.black.opacity(0.30))
                .frame(width: 56, height: 3.5)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(isDark ? Color(red: 0.21, green: 0.21, blue: 0.22) : Color(red: 0.97, green: 0.97, blue: 0.98))
    }
}

private struct DiagonalBottomRightTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct AppIconTilePreview: View {
    let style: AppAppearanceSettingsView.IconVisualStyle
    let isSelected: Bool

    var body: some View {
        ZStack {
            iconBackground
            emblemMark
        }
        .frame(width: 72, height: 72)
        .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
        .shadow(color: Color.black.opacity(0.16), radius: 8, x: 0, y: 4)
        .overlay(
            RoundedRectangle(cornerRadius: 17, style: .continuous)
                .strokeBorder(isSelected ? Color.blue : Color.primary.opacity(0.06), lineWidth: isSelected ? 2.5 : 0.75)
        )
    }

    @ViewBuilder
    private var iconBackground: some View {
        switch style {
        case .classicDark:
            ZStack(alignment: .bottom) {
                Color(red: 0.04, green: 0.04, blue: 0.05)
                VStack(spacing: 3) {
                    ForEach(0..<6, id: \.self) { _ in
                        Rectangle()
                            .fill(Color(red: 0.12, green: 0.42, blue: 0.72).opacity(0.32))
                            .frame(height: 1.5)
                    }
                }
                .padding(.bottom, 6)
            }
        case .midnightStars:
            ZStack {
                Color(red: 0.15, green: 0.16, blue: 0.28)
                Circle().fill(Color.white.opacity(0.45)).frame(width: 2.5, height: 2.5).offset(x: -22, y: -18)
                Circle().fill(Color.white.opacity(0.35)).frame(width: 2, height: 2).offset(x: 20, y: -22)
                Circle().fill(Color.white.opacity(0.30)).frame(width: 2, height: 2).offset(x: 24, y: 8)
                Circle().fill(Color.white.opacity(0.35)).frame(width: 2, height: 2).offset(x: -24, y: 14)
            }
        case .lightMinimal:
            Color(red: 0.97, green: 0.97, blue: 0.98)
        case .auroraPastel:
            LinearGradient(
                colors: [
                    Color(red: 0.46, green: 0.74, blue: 0.94),
                    Color(red: 0.62, green: 0.85, blue: 0.76),
                    Color(red: 0.86, green: 0.88, blue: 0.62)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .cobaltIndigo:
            LinearGradient(
                colors: [
                    Color(red: 0.44, green: 0.45, blue: 0.90),
                    Color(red: 0.28, green: 0.27, blue: 0.68)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private var emblemMark: some View {
        let fg: Color = (style == .lightMinimal) ? Color(red: 0.08, green: 0.08, blue: 0.10) : .white
        return ZStack {
            Path { path in
                path.move(to: CGPoint(x: 20, y: 48))
                path.addLine(to: CGPoint(x: 26, y: 26))
                path.addLine(to: CGPoint(x: 36, y: 38))
                path.addLine(to: CGPoint(x: 46, y: 26))
                path.addLine(to: CGPoint(x: 52, y: 48))
            }
            .stroke(fg, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))

            ForEach(
                [
                    CGPoint(x: 20, y: 48),
                    CGPoint(x: 26, y: 26),
                    CGPoint(x: 36, y: 38),
                    CGPoint(x: 46, y: 26),
                    CGPoint(x: 52, y: 48)
                ],
                id: \.x
            ) { pt in
                Circle()
                    .fill(fg)
                    .frame(width: 6.5, height: 6.5)
                    .position(pt)
            }
        }
        .frame(width: 72, height: 72)
    }
}

// MARK: - 06E · Customize Settings & Notifications Flow (`33:1971`–`33:2682`)

struct CustomizeSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @AppStorage("readerpod.customize.startTab") private var startTabRaw: String = PrimaryDestination.queue.rawValue
    @AppStorage("readerpod.customize.showLengthIn") private var showLengthIn: String = "Reading time"
    @AppStorage("readerpod.customize.keepScreenAwake") private var keepScreenAwake: Bool = false
    @AppStorage("readerpod.customize.ttsAutoDetect") private var ttsAutoDetectLanguage: Bool = true
    @AppStorage("readerpod.customize.ttsVoice") private var ttsVoice: String = "Yichen · Chinese"
    @AppStorage("readerpod.customize.headphoneDouble") private var doubleSqueezeAction: String = "Highlight text"
    @AppStorage("readerpod.customize.headphoneTriple") private var tripleSqueezeAction: String = "Jump back"
    @State private var selectedPlaybackRate: Double = 1.0

    private let startTabOptions: [PrimaryDestination] = [.queue, .inbox, .discover]
    private let lengthOptions: [String] = ["Reading time", "Word count"]
    private let voiceOptions: [String] = [
        "Yichen · Chinese",
        "Elena · English",
        "Marcus · Editorial",
        "Sora · Bilingual"
    ]
    private let speedPresets: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]
    private let headphoneActions: [String] = [
        "Highlight text",
        "Jump back",
        "Jump forward",
        "Play / Pause",
        "None"
    ]

    var body: some View {
        List {
            // 1. Navigation
            Section("Navigation") {
                Picker("Start tab", selection: $startTabRaw) {
                    ForEach(startTabOptions) { tab in
                        Text(tab.title).tag(tab.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: startTabRaw) { _, newValue in
                    if let destination = PrimaryDestination(rawValue: newValue) {
                        store.selectedPrimaryTab = destination
                    }
                }
            }

            // 2. Alerts
            Section("Alerts") {
                NavigationLink("Push notifications") {
                    NotificationsOverviewView(store: store)
                }
            }

            // 3. Reading Options
            Section("Reading Options") {
                Picker("Show length in", selection: $showLengthIn) {
                    ForEach(lengthOptions, id: \.self) { option in
                        Text(option).tag(option)
                    }
                }
                .pickerStyle(.menu)

                Toggle("Keep screen awake", isOn: $keepScreenAwake)
                    .onChange(of: keepScreenAwake) { _, newValue in
                        UIApplication.shared.isIdleTimerDisabled = newValue
                    }
            }

            // 4. Text to Speech
            Section("Text to Speech") {
                Toggle("Auto-detect language", isOn: $ttsAutoDetectLanguage)

                Picker("Voice", selection: $ttsVoice) {
                    ForEach(voiceOptions, id: \.self) { voice in
                        Text(voice).tag(voice)
                    }
                }
                .pickerStyle(.menu)

                Picker("Speed", selection: $selectedPlaybackRate) {
                    ForEach(speedPresets, id: \.self) { rate in
                        Text(formatPlaybackSpeed(rate)).tag(rate)
                    }
                }
                .pickerStyle(.menu)
            }

            // 5. Headphone Gestures
            Section("Headphone Gestures") {
                Picker("Double Squeeze", selection: $doubleSqueezeAction) {
                    ForEach(headphoneActions, id: \.self) { action in
                        Text(action).tag(action)
                    }
                }
                .pickerStyle(.menu)

                Picker("Triple Squeeze", selection: $tripleSqueezeAction) {
                    ForEach(headphoneActions, id: \.self) { action in
                        Text(action).tag(action)
                    }
                }
                .pickerStyle(.menu)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Customize")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
            selectedPlaybackRate = store.audioPlayer.playbackRate
        }
        .onChange(of: selectedPlaybackRate) { _, newValue in
            if store.audioPlayer.playbackRate != newValue {
                store.audioPlayer.setPlaybackRate(newValue)
            }
        }
    }
}

// MARK: - 06E · Notifications Overview (`33:2381`)

struct NotificationsOverviewView: View {
    @Bindable var store: ReaderPodAppStore
    @AppStorage("readerpod.customize.pushEnabled") private var pushNotificationsEnabled: Bool = true

    var body: some View {
        List {
            Section {
                Button {
                    pushNotificationsEnabled.toggle()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Push Notifications")
                                .font(.body)
                                .foregroundStyle(.primary)
                            Text(pushNotificationsEnabled ? "Enabled" : "Disabled")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: pushNotificationsEnabled ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(pushNotificationsEnabled ? .green : .secondary)
                    }
                }
                .buttonStyle(.plain)

                NavigationLink {
                    WriterNotificationsListView(store: store)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("New post from writers")
                            .font(.body)
                            .foregroundStyle(.primary)
                        Text("Get notifications from any specific writer")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 06E · Writer Notifications List (`33:2410`, `33:2478`, `33:2545`)

struct WriterNotificationsListView: View {
    @Bindable var store: ReaderPodAppStore

    private enum FeedCategory: String, CaseIterable, Identifiable {
        case newsletters = "Newsletters"
        case writerFeeds = "Writer Feeds"
        case rssFeeds = "RSS Feeds"

        var id: String { rawValue }
    }

    private struct FollowedWriterNotification: Identifiable {
        let id: String
        let name: String
        let subtitle: String
        let category: FeedCategory
        let avatarColor: Color
        let initials: String
        var isEnabled: Bool
    }

    @State private var selectedCategory: FeedCategory? = nil
    @State private var searchText: String = ""
    @State private var toastMessage: String? = nil
    @State private var enabledByFeedID: [String: Bool] = [:]

    private static func notificationStorageKey(for feedID: String) -> String {
        "readerpod.notifications.feed.\(feedID)"
    }

    private var writers: [FollowedWriterNotification] {
        store.subscriptions.map { sub in
            let category = Self.classifyCategory(for: sub)
            let subtitle: String = {
                switch category {
                case .newsletters: return "Newsletter · \(sub.siteDomain)"
                case .writerFeeds: return "Writer Feed · \(sub.siteDomain)"
                case .rssFeeds: return "RSS Feed · \(sub.siteDomain)"
                }
            }()
            let isEnabled = enabledByFeedID[sub.id]
                ?? UserDefaults.standard.bool(forKey: Self.notificationStorageKey(for: sub.id))
            return FollowedWriterNotification(
                id: sub.id,
                name: sub.title,
                subtitle: subtitle,
                category: category,
                avatarColor: Self.avatarColor(for: sub.id),
                initials: Self.initials(for: sub.title),
                isEnabled: isEnabled
            )
        }
    }

    private static func classifyCategory(for sub: FeedSubscriptionItem) -> FeedCategory {
        let lowerURL = sub.feedURL.lowercased()
        let lowerDomain = sub.siteDomain.lowercased()
        if lowerURL.contains("newsletter") || lowerDomain.contains("substack") || lowerDomain.contains("stratechery") {
            return .newsletters
        }
        if lowerURL.contains("rss") || lowerURL.contains("atom") || lowerURL.contains("feed") {
            return .rssFeeds
        }
        return .writerFeeds
    }

    private static func avatarColor(for id: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.16, green: 0.16, blue: 0.18),
            Color(red: 0.85, green: 0.65, blue: 0.16),
            Color(red: 0.28, green: 0.52, blue: 0.82),
            Color(red: 0.42, green: 0.58, blue: 0.46),
            Color(red: 0.62, green: 0.36, blue: 0.66)
        ]
        let hash = id.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }

    private static func initials(for title: String) -> String {
        let words = title
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .prefix(2)
        let joined = words.compactMap { $0.first.map(String.init) }.joined().uppercased()
        return joined.isEmpty ? "RP" : joined
    }

    private var filteredWriters: [FollowedWriterNotification] {
        writers.filter { writer in
            let matchesCategory = selectedCategory == nil || writer.category == selectedCategory
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchesSearch = query.isEmpty
                || writer.name.localizedCaseInsensitiveContains(query)
                || writer.subtitle.localizedCaseInsensitiveContains(query)
            return matchesCategory && matchesSearch
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Top filter pills
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(FeedCategory.allCases) { category in
                                let isActive = selectedCategory == category
                                Button {
                                    selectedCategory = isActive ? nil : category
                                } label: {
                                    Text(category.rawValue)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(isActive ? Color(.systemBackground) : .primary)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 9)
                                        .background(
                                            isActive ? Color.primary : Color(.secondarySystemGroupedBackground),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }

                    // Followed writer rows
                    VStack(spacing: 18) {
                        ForEach(filteredWriters) { writer in
                            HStack(spacing: 14) {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(writer.avatarColor)
                                    .frame(width: 44, height: 44)
                                    .overlay(
                                        Text(writer.initials)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white.opacity(0.92))
                                    )

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(writer.name)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(writer.subtitle)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                Button {
                                    toggleWriterNotification(id: writer.id)
                                } label: {
                                    Image(systemName: writer.isEnabled ? "bell.fill" : "bell")
                                        .font(.body)
                                        .foregroundStyle(writer.isEnabled ? .primary : .secondary)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(writer.isEnabled ? "Disable notifications for \(writer.name)" : "Enable notifications for \(writer.name)")
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }
                .padding(.top, 12)
                .padding(.bottom, 108)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())

            // Bottom toast + floating Search Following pill
            VStack(spacing: 10) {
                if let toastMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                        Text(toastMessage)
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(red: 0.12, green: 0.12, blue: 0.14), in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("Search Following", text: $searchText)
                        .font(.body)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .padding(.horizontal, 16)
                .frame(height: 46)
                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            for sub in store.subscriptions {
                enabledByFeedID[sub.id] = UserDefaults.standard.bool(forKey: Self.notificationStorageKey(for: sub.id))
            }
        }
    }

    private func toggleWriterNotification(id: String) {
        let key = Self.notificationStorageKey(for: id)
        let current = enabledByFeedID[id] ?? UserDefaults.standard.bool(forKey: key)
        let enabled = !current
        enabledByFeedID[id] = enabled
        UserDefaults.standard.set(enabled, forKey: key)
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = enabled ? "Notifications turned on" : "Notifications turned off"
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeInOut(duration: 0.2)) {
                toastMessage = nil
            }
        }
    }
}

// MARK: - Send Feedback Sheet

private struct SendFeedbackSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var feedbackText: String = ""
    @State private var sent: Bool = false

    var body: some View {
        NavigationStack {
            Form {
                if sent {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Thank you for your feedback", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .foregroundStyle(.green)
                            Text("We read every message and use it to make ReaderPod better.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                } else {
                    Section("Tell us what's on your mind") {
                        TextEditor(text: $feedbackText)
                            .frame(minHeight: 130)
                    }

                    Section {
                        Button("Send Feedback") {
                            sent = true
                        }
                        .disabled(feedbackText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationTitle("Send Feedback")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(sent ? "Done" : "Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Data Portability Export Preview Sheet (JSON / Markdown)

private struct PersonalDataExportSheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedFormat: Int = 0
    @State private var copied: Bool = false

    private var exportText: String {
        selectedFormat == 0
            ? store.exportPersonalDataJSON()
            : store.exportPersonalDataMarkdown()
    }

    private var formatLabel: String {
        selectedFormat == 0 ? "JSON" : "Markdown"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("Export Format", selection: $selectedFormat) {
                    Text("JSON").tag(0)
                    Text("Markdown").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)

                ScrollView {
                    Text(exportText)
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .textSelection(.enabled)
                }
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)

                HStack(spacing: 12) {
                    Button {
                        UIPasteboard.general.string = exportText
                        copied = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Copied \(formatLabel)" : "Copy \(formatLabel)", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    ShareLink(item: exportText) {
                        Label("Share \(formatLabel)", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            .padding(.top, 12)
            .navigationTitle("Export My Data")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }
}

#Preview {
    ProfileSheetView(store: ReaderPodAppStore.previewStore())
}
