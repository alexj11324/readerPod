import ReaderPodCore
import SwiftUI
import UIKit

/// Mobbin Matter & Figma 12 · Profile + sub-screens:
/// - 06A Account Settings (Change Email, Export My Data, Sign Out, Delete Account)
/// - 06C Connections (Gmail Sync, Forwarding Address, Sync Highlights Out, 3-Step CSV Import, API & CLI Tokens)
/// - 13 Language & Audio Settings
/// - 06D App Appearance & App Icon Picker
/// - 06E Customize (Start Tab, Notifications, Keep Screen Awake)
public struct ProfileSheetView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss

    @AppStorage("readerpod.account.email") private var userEmail: String = "alex@readerpod.app"
    @State private var isPresentingFeedbackSheet: Bool = false

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            List {
                // Sleek Black PRO Card
                Section {
                    proMembershipCard
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowBackground(Color.clear)
                }

                // Side-by-side Reading Stats cards
                Section {
                    HStack(spacing: 12) {
                        ReadingStatCard(
                            title: "Today",
                            value: "18 min",
                            icon: "book.fill",
                            tint: Color.blue
                        )
                        ReadingStatCard(
                            title: "This Week",
                            value: "2h 14m",
                            icon: "flame.fill",
                            tint: Color.orange
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)
                }

                // Core Settings Group
                Section {
                    NavigationLink {
                        AccountSettingsView(store: store, userEmail: $userEmail) {
                            dismiss()
                        }
                    } label: {
                        ProfileSettingsRow(
                            icon: "person.fill",
                            iconColor: Color.blue,
                            title: "Account",
                            subtitle: userEmail
                        )
                    }

                    NavigationLink {
                        ConnectionsSettingsView(store: store)
                    } label: {
                        ProfileSettingsRow(
                            icon: "link",
                            iconColor: Color.indigo,
                            title: "Connections"
                        )
                    }

                    NavigationLink {
                        LanguageAudioSettingsView(store: store)
                    } label: {
                        ProfileSettingsRow(
                            icon: "globe",
                            iconColor: Color.teal,
                            title: "Language & Audio"
                        )
                    }
                }

                // Personalization Group
                Section {
                    NavigationLink {
                        AppAppearanceSettingsView(store: store)
                    } label: {
                        ProfileSettingsRow(
                            icon: "paintbrush.fill",
                            iconColor: Color.pink,
                            title: "Appearance"
                        )
                    }

                    NavigationLink {
                        CustomizeSettingsView(store: store)
                    } label: {
                        ProfileSettingsRow(
                            icon: "slider.horizontal.3",
                            iconColor: Color.green,
                            title: "Customize"
                        )
                    }
                }

                // Feedback Group
                Section {
                    Button {
                        isPresentingFeedbackSheet = true
                    } label: {
                        ProfileSettingsRow(
                            icon: "envelope.fill",
                            iconColor: Color.orange,
                            title: "Send feedback"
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
                    }
                    .accessibilityLabel("Close")
                }
            }
            .sheet(isPresented: $isPresentingFeedbackSheet) {
                SendFeedbackSheet()
            }
        }
    }

    private var proMembershipCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("PRO")
                            .font(.caption2.weight(.heavy))
                            .tracking(1.0)
                            .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.68))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(Color(red: 1.0, green: 0.42, blue: 0.68).opacity(0.14))
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color(red: 1.0, green: 0.42, blue: 0.68).opacity(0.70), lineWidth: 1)
                            )

                        if store.isProEntitled {
                            Text("Active")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color(red: 0.56, green: 0.90, blue: 0.66))
                        }
                    }

                    Text(store.isProEntitled ? "ReaderPod Pro Active" : "Remove all limits")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)

                    Text("Unlimited translation, audio & Co-Reader")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.70))
                }

                Spacer(minLength: 12)
            }

            Button {
                dismiss()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(160))
                    store.isPresentingProPaywall = true
                }
            } label: {
                Text(store.isProEntitled ? "Manage Plan" : "Go Pro")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(red: 0.06, green: 0.06, blue: 0.08))
                    .padding(.horizontal, 20)
                    .frame(height: 38)
                    .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ZStack {
                Color(red: 0.07, green: 0.07, blue: 0.09)
                RadialGradient(
                    colors: [
                        Color(red: 0.58, green: 0.24, blue: 0.88).opacity(0.32),
                        Color.clear
                    ],
                    center: .topTrailing,
                    startRadius: 10,
                    endRadius: 220
                )
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }
}

// MARK: - Shared Profile Primitives

private struct ReadingStatCard: View {
    let title: String
    let value: String
    let icon: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Text(value)
                .font(.title2.weight(.bold).monospacedDigit())
                .foregroundStyle(.primary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(iconColor)
                    .frame(width: 28, height: 28)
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
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 06A · Account Settings

private struct AccountSettingsView: View {
    @Bindable var store: ReaderPodAppStore
    @Binding var userEmail: String
    let onAccountClosed: () -> Void

    @State private var isPresentingChangeEmail: Bool = false
    @State private var isPresentingExportSheet: Bool = false
    @State private var isPresentingDeleteAccountSheet: Bool = false
    @State private var isPresentingSignOutConfirm: Bool = false

    var body: some View {
        List {
            Section("Email") {
                Button {
                    isPresentingChangeEmail = true
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Change Email")
                                .foregroundStyle(.primary)
                            Text(userEmail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
            }

            Section("Your Data") {
                Button {
                    isPresentingExportSheet = true
                } label: {
                    Label("Export My Data", systemImage: "square.and.arrow.up")
                }
            }

            Section {
                Button {
                    isPresentingSignOutConfirm = true
                } label: {
                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        .foregroundStyle(.primary)
                }

                Button(role: .destructive) {
                    isPresentingDeleteAccountSheet = true
                } label: {
                    Label("Delete Account", systemImage: "trash")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isPresentingChangeEmail) {
            ChangeEmailSheet(currentEmail: $userEmail)
        }
        .sheet(isPresented: $isPresentingExportSheet) {
            PersonalDataExportSheet(store: store)
        }
        .sheet(isPresented: $isPresentingDeleteAccountSheet) {
            DeleteAccountConfirmationSheet(store: store) {
                onAccountClosed()
            }
        }
        .confirmationDialog(
            "Sign out of ReaderPod?",
            isPresented: $isPresentingSignOutConfirm,
            titleVisibility: .visible
        ) {
            Button("Sign Out", role: .destructive) {
                store.isAuthenticated = false
                onAccountClosed()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can sign back in anytime to access your library and highlights.")
        }
    }
}

private struct ChangeEmailSheet: View {
    @Binding var currentEmail: String
    @Environment(\.dismiss) private var dismiss

    @State private var newEmail: String = ""
    @State private var confirmationSent: Bool = false

    private var isValidEmail: Bool {
        let trimmed = newEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains("@") && trimmed.contains(".") && trimmed != currentEmail
    }

    var body: some View {
        NavigationStack {
            Form {
                if confirmationSent {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Email Updated", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .foregroundStyle(.green)
                            Text("Your account email has been updated to \(currentEmail).")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                } else {
                    Section("Current Email") {
                        Text(currentEmail)
                            .foregroundStyle(.secondary)
                    }

                    Section("New Email Address") {
                        TextField("name@example.com", text: $newEmail)
                            .textContentType(.emailAddress)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section {
                        Button("Update Email") {
                            currentEmail = newEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                            confirmationSent = true
                        }
                        .disabled(!isValidEmail)
                    }
                }
            }
            .navigationTitle("Change Email")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(confirmationSent ? "Done" : "Cancel") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - 06C · Connections, Import & API Tokens

private struct ConnectionsSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @AppStorage("readerpod.connections.gmailConnected") private var isGmailConnected: Bool = false
    @AppStorage("readerpod.connections.syncReadwise") private var syncReadwise: Bool = false
    @AppStorage("readerpod.connections.syncNotion") private var syncNotion: Bool = false
    @AppStorage("readerpod.connections.syncObsidian") private var syncObsidian: Bool = false

    @State private var copiedAddress: Bool = false
    @State private var isPresentingCSVImportSheet: Bool = false
    @State private var isPresentingDocumentImportSheet: Bool = false
    @State private var isPresentingAPITokensSheet: Bool = false

    var body: some View {
        List {
            Section("Newsletters") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Gmail Newsletter Sync")
                            .font(.body)
                        Text(isGmailConnected ? "Connected · Syncing newsletters automatically" : "Automatically bring newsletters into your Inbox")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(isGmailConnected ? "Disconnect" : "Connect") {
                        isGmailConnected.toggle()
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.bordered)
                    .tint(isGmailConnected ? .secondary : .primary)
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Forwarding Address")
                            .font(.body)
                        Spacer()
                        if copiedAddress {
                            Text("Copied")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                        }
                    }

                    Text(store.newsletterForwardingAddress)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = store.newsletterForwardingAddress
                            copiedAddress = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(2))
                                copiedAddress = false
                            }
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)

                        Button {
                            store.rotateNewsletterAddress()
                        } label: {
                            Label("New Address", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.vertical, 4)
            }

            Section("Sync Highlights Out") {
                Toggle("Readwise", isOn: $syncReadwise)
                Toggle("Notion", isOn: $syncNotion)
                Toggle("Obsidian", isOn: $syncObsidian)
            }

            Section("Import a Library") {
                Button {
                    isPresentingCSVImportSheet = true
                } label: {
                    Label("Import from Pocket, Instapaper, or CSV", systemImage: "square.and.arrow.down")
                }

                Button {
                    isPresentingDocumentImportSheet = true
                } label: {
                    Label("Import EPUB or PDF", systemImage: "doc.badge.plus")
                }
            }

            Section("Developer & Automation") {
                Button {
                    isPresentingAPITokensSheet = true
                } label: {
                    Label("API & CLI Tokens", systemImage: "key.fill")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isPresentingCSVImportSheet) {
            ImportLibraryGuideSheet(store: store)
        }
        .sheet(isPresented: $isPresentingDocumentImportSheet) {
            PersonalDocumentImportSheet(store: store)
        }
        .sheet(isPresented: $isPresentingAPITokensSheet) {
            APITokensSheet()
        }
    }
}

private struct ImportLibraryGuideSheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var didQueueImport: Bool = false

    var body: some View {
        NavigationStack {
            List {
                Section("3-Step CSV Import") {
                    ImportStepRow(number: "1", title: "Export your existing library", detail: "Download a CSV or HTML export file from Pocket, Instapaper, or Readwise Reader.")
                    ImportStepRow(number: "2", title: "Select your export file", detail: "ReaderPod reads article links, tags, and favorites without modifying your original list.")
                    ImportStepRow(number: "3", title: "Read in your Queue", detail: "Imported articles appear in your Queue ready for offline reading and translation.")
                }

                Section {
                    Button {
                        _ = store.saveURL("https://www.paulgraham.com/read.html", tags: ["imported"])
                        didQueueImport = true
                    } label: {
                        Label(didQueueImport ? "Sample CSV Imported" : "Choose CSV File to Import", systemImage: didQueueImport ? "checkmark.circle.fill" : "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Import a Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct ImportStepRow: View {
    let number: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Color.accentColor, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct APITokensSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var token: String = "rp_live_9f4c2a8e1b7d3048a2c5f91e"
    @State private var isRevealed: Bool = false
    @State private var copied: Bool = false

    private var maskedToken: String {
        "rp_live_••••••••••••••••••••••••"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Personal Access Token") {
                    Text(isRevealed ? token : maskedToken)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)

                    HStack(spacing: 12) {
                        Button(isRevealed ? "Hide" : "Reveal") {
                            isRevealed.toggle()
                        }
                        .buttonStyle(.bordered)

                        Button(copied ? "Copied" : "Copy") {
                            UIPasteboard.general.string = token
                            copied = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(2))
                                copied = false
                            }
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Regenerate") {
                            let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24)
                            token = "rp_live_\(suffix)"
                            copied = false
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Section {
                    Text("Use your personal token to save links and export highlights from the ReaderPod CLI or automation shortcuts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("API & CLI Tokens")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - 13 · Language & Audio Settings

private struct LanguageAudioSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @AppStorage("readerpod.reader.defaultMode") private var defaultReaderModeRaw: String = ReaderLanguageMode.original.rawValue
    @AppStorage("readerpod.audio.voice") private var selectedVoice: String = "Elena (Natural)"

    private let availableVoices: [String] = [
        "Elena (Natural)",
        "Marcus (Editorial)",
        "Sora (Bilingual)",
        "Clara (Warm)"
    ]

    private let speedPresets: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]

    private var defaultReaderMode: Binding<ReaderLanguageMode> {
        Binding(
            get: { ReaderLanguageMode(rawValue: defaultReaderModeRaw) ?? .original },
            set: { defaultReaderModeRaw = $0.rawValue }
        )
    }

    var body: some View {
        List {
            Section("Reading Language") {
                Picker("Preferred Reading Language", selection: $store.languagePreferences.preferredReadLanguage) {
                    ForEach(SupportedLanguage.allCases) { lang in
                        Text(cleanLanguageName(lang)).tag(lang)
                    }
                }

                Picker("Default Reader Mode", selection: defaultReaderMode) {
                    ForEach(ReaderLanguageMode.allCases) { mode in
                        Text(mode.fullLabel).tag(mode)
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
                Picker("Default Speed", selection: Binding(
                    get: { store.audioPlayer.playbackRate },
                    set: { store.audioPlayer.setPlaybackRate($0) }
                )) {
                    ForEach(speedPresets, id: \.self) { rate in
                        Text(String(format: "%.2gx", rate)).tag(rate)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Language & Audio")
        .navigationBarTitleDisplayMode(.inline)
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

// MARK: - 06D · App Appearance & App Icon Picker

private struct AppAppearanceSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @AppStorage("readerpod.appearance.appTheme") private var selectedAppTheme: String = "system"
    @AppStorage("readerpod.appearance.appIcon") private var selectedAppIcon: String = "classic"

    private let appThemes: [(id: String, title: String, subtitle: String, swatch: Color, accent: Color)] = [
        ("system", "Match System", "Follows your iPhone appearance", Color(.systemGray5), Color.primary),
        ("light_white", "Light White", "Crisp editorial paper", Color.white, Color.black),
        ("dark_carbon", "Dark Carbon", "Soft low-glare charcoal", Color(red: 0.11, green: 0.11, blue: 0.13), Color.white),
        ("dark_winter", "Dark Winter", "Deep midnight slate", Color(red: 0.08, green: 0.11, blue: 0.17), Color(red: 0.72, green: 0.84, blue: 1.0))
    ]

    private let appIcons: [(id: String, title: String, background: Color, symbol: Color)] = [
        ("classic", "Classic", Color.white, Color.black),
        ("midnight", "Midnight", Color(red: 0.08, green: 0.08, blue: 0.11), Color.white),
        ("editorial", "Editorial", Color(red: 0.94, green: 0.90, blue: 0.83), Color(red: 0.22, green: 0.17, blue: 0.12)),
        ("obsidian_pro", "Obsidian Pro", Color(red: 0.15, green: 0.10, blue: 0.24), Color(red: 0.96, green: 0.45, blue: 0.72))
    ]

    var body: some View {
        List {
            Section("App Theme") {
                ForEach(appThemes, id: \.id) { theme in
                    Button {
                        selectedAppTheme = theme.id
                        switch theme.id {
                        case "light_white":
                            store.appearance.theme = .light
                        case "dark_carbon":
                            store.appearance.theme = .dark
                        case "dark_winter":
                            store.appearance.theme = .pureBlack
                        default:
                            break
                        }
                    } label: {
                        HStack(spacing: 12) {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(theme.swatch)
                                .frame(width: 34, height: 34)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1)
                                )

                            VStack(alignment: .leading, spacing: 2) {
                                Text(theme.title)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text(theme.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if selectedAppTheme == theme.id {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            Section("App Icon") {
                ForEach(appIcons, id: \.id) { icon in
                    Button {
                        selectedAppIcon = icon.id
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(icon.background)
                                    .frame(width: 40, height: 40)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1)
                                    )
                                Image(systemName: "square.3.layers.3d.top.filled")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(icon.symbol)
                            }

                            Text(icon.title)
                                .font(.body)
                                .foregroundStyle(.primary)

                            Spacer()

                            if selectedAppIcon == icon.id {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 06E · Customize Settings

private struct CustomizeSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @AppStorage("readerpod.customize.startTab") private var startTabRaw: String = PrimaryDestination.queue.rawValue
    @AppStorage("readerpod.customize.pushEnabled") private var pushNotificationsEnabled: Bool = true
    @AppStorage("readerpod.customize.dailyDigest") private var dailyDigestEnabled: Bool = true
    @AppStorage("readerpod.customize.writerNotifs") private var writerNotificationsEnabled: Bool = true
    @AppStorage("readerpod.customize.keepScreenAwake") private var keepScreenAwake: Bool = false

    private let startTabOptions: [PrimaryDestination] = [.discover, .inbox, .queue]

    var body: some View {
        List {
            Section("Start Tab") {
                Picker("Open ReaderPod To", selection: $startTabRaw) {
                    ForEach(startTabOptions) { tab in
                        Text(tab.title).tag(tab.rawValue)
                    }
                }
                .onChange(of: startTabRaw) { _, newValue in
                    if let destination = PrimaryDestination(rawValue: newValue) {
                        store.selectedPrimaryTab = destination
                    }
                }
            }

            Section("Notifications") {
                Toggle("Push Notifications", isOn: $pushNotificationsEnabled)
                Toggle("Daily Reading Digest", isOn: $dailyDigestEnabled)
                    .disabled(!pushNotificationsEnabled)
                Toggle("New Essays from Followed Writers", isOn: $writerNotificationsEnabled)
                    .disabled(!pushNotificationsEnabled)
            }

            Section("Reading") {
                Toggle("Keep Screen Awake While Reading", isOn: $keepScreenAwake)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Customize")
        .navigationBarTitleDisplayMode(.inline)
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

// MARK: - Clean Delete Account Confirmation Sheet

private struct DeleteAccountConfirmationSheet: View {
    @Bindable var store: ReaderPodAppStore
    let onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmationPhrase: String = ""

    private var canConfirm: Bool {
        confirmationPhrase.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "DELETE"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Delete Your Account", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundStyle(.red)
                        Text("This permanently deletes your saved articles, highlights, notes, subscriptions, and reading history from ReaderPod and this device. This action cannot be undone.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                Section("Type DELETE to Confirm") {
                    TextField("DELETE", text: $confirmationPhrase)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                }

                Section {
                    Button("Permanently Delete Account", role: .destructive) {
                        store.deleteAccountAndWipeLocalData()
                        dismiss()
                        onDeleted()
                    }
                    .disabled(!canConfirm)
                }
            }
            .navigationTitle("Delete Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Clean Personal EPUB / PDF Import Sheet

private struct PersonalDocumentImportSheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedKind: P1DocumentKind = .epub
    @State private var documentTitle: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Document Format") {
                    Picker("Format", selection: $selectedKind) {
                        ForEach(P1DocumentKind.allCases) { kind in
                            Label(kind.rawValue, systemImage: kind.systemImage).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(selectedKind.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Document Details") {
                    TextField(
                        selectedKind == .epub ? "Book title (e.g., The Art of Doing Science)" : "Paper title (e.g., Local-First Software)",
                        text: $documentTitle
                    )

                    Text("DRM-free EPUB and unlocked PDF files are kept strictly private to your library.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button {
                        let fallbackTitle = selectedKind == .epub
                            ? "Sample EPUB Essay Collection"
                            : "Sample Research Whitepaper (PDF)"
                        _ = store.importP1Document(
                            title: documentTitle.isEmpty ? fallbackTitle : documentTitle,
                            kind: selectedKind
                        )
                        dismiss()
                    } label: {
                        Label("Import \(selectedKind.rawValue) to Queue", systemImage: "arrow.down.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .navigationTitle("Import EPUB / PDF")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

#Preview {
    ProfileSheetView(store: ReaderPodAppStore.previewStore())
}
