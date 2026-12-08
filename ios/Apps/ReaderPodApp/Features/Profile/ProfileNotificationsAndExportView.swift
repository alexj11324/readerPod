import ClerkKit
import ReaderPodCore
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 06E · Customize Settings & Notifications Flow (`33:1971`–`33:2682`)

struct CustomizeSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @AppStorage("readerpod.customize.startTab") private var startTabRaw: String = PrimaryDestination.queue.rawValue
    @AppStorage("readerpod.customize.keepScreenAwake") private var keepScreenAwake: Bool = false
    @AppStorage("readerpod.customize.ttsAutoDetect") private var ttsAutoDetectLanguage: Bool = true
    @AppStorage("readerpod.customize.headphoneDouble") private var doubleSqueezeAction: String = "Highlight text"
    @AppStorage("readerpod.customize.headphoneTriple") private var tripleSqueezeAction: String = "Jump back"

    private let startTabOptions: [PrimaryDestination] = [.queue, .inbox, .discover]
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
                Toggle("Keep screen awake", isOn: $keepScreenAwake)
                    .onChange(of: keepScreenAwake) { _, newValue in
                        UIApplication.shared.isIdleTimerDisabled = newValue
                    }
            }

            // 4. Text to Speech
            Section("Text to Speech") {
                Toggle("Auto-detect language", isOn: $ttsAutoDetectLanguage)

                NavigationLink("Voice & Playback Speed") {
                    LanguageAudioSettingsView(store: store)
                }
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
        }
    }
}

// MARK: - 06E · Notifications Overview (`33:2381`)

struct NotificationsOverviewView: View {
    @Bindable var store: ReaderPodAppStore
    @AppStorage("readerpod.customize.pushEnabled") private var pushNotificationsEnabled: Bool = false
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var notificationAlertMessage: String? = nil

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(
                    get: { pushNotificationsEnabled },
                    set: { newValue in
                        setPushNotifications(enabled: newValue)
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Push Notifications")
                            .font(.body)
                            .foregroundStyle(.primary)
                        Text(pushNotificationsEnabled ? "Enabled" : "Disabled")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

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
        .task {
            await refreshNotificationStatus()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task { await refreshNotificationStatus() }
            }
        }
        .alert("Notifications Disabled in Settings", isPresented: Binding(
            get: { notificationAlertMessage != nil },
            set: { if !$0 { notificationAlertMessage = nil } }
        )) {
            Button("Open Settings") {
                if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                    openURL(settingsURL)
                }
            }
            Button("Cancel", role: .cancel) { notificationAlertMessage = nil }
        } message: {
            Text(notificationAlertMessage ?? "")
        }
    }

    @MainActor
    private func refreshNotificationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            if UserDefaults.standard.object(forKey: "readerpod.customize.pushEnabled") == nil {
                pushNotificationsEnabled = true
            }
        case .denied, .notDetermined:
            pushNotificationsEnabled = false
        @unknown default:
            pushNotificationsEnabled = false
        }
    }

    private func setPushNotifications(enabled: Bool) {
        if !enabled {
            pushNotificationsEnabled = false
            return
        }
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .denied:
                pushNotificationsEnabled = false
                notificationAlertMessage = "Enable notifications for ReaderPod in iOS Settings to receive alerts when writers publish."
            case .notDetermined:
                do {
                    let granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
                    pushNotificationsEnabled = granted
                    if !granted {
                        notificationAlertMessage = "Notifications were not granted. You can enable them anytime in iOS Settings."
                    }
                } catch {
                    pushNotificationsEnabled = false
                    notificationAlertMessage = error.localizedDescription
                }
            default:
                pushNotificationsEnabled = true
            }
        }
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
        let siteDomain: String
        let category: FeedCategory
        var isEnabled: Bool
    }

    @Environment(\.openURL) private var openURL
    @State private var selectedCategory: FeedCategory? = nil
    @State private var searchText: String = ""
    @State private var toastMessage: String? = nil
    @State private var enabledByFeedID: [String: Bool] = [:]
    @State private var notificationAlertMessage: String? = nil

    private static func notificationStorageKey(siteDomain: String, title: String) -> String {
        let normalizedDomain = AuthorDirectory.normalizedDomain(from: siteDomain)
        let domainKey = normalizedDomain.isEmpty
            ? title.lowercased().replacingOccurrences(of: " ", with: "-")
            : normalizedDomain
        return "readerpod.notifications.feed.\(domainKey)"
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
            let storageKey = Self.notificationStorageKey(siteDomain: sub.siteDomain, title: sub.title)
            let isEnabled = enabledByFeedID[sub.id]
                ?? UserDefaults.standard.bool(forKey: storageKey)
            return FollowedWriterNotification(
                id: sub.id,
                name: sub.title,
                subtitle: subtitle,
                siteDomain: sub.siteDomain,
                category: category,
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

    private static func bundledBrandAsset(for domain: String) -> String? {
        let lower = domain.lowercased()
        if lower.contains("substack") { return "BrandSubstack" }
        if lower.contains("wsj.com") { return "BrandWSJ" }
        if lower.contains("economist.com") { return "BrandEconomist" }
        if lower.contains("nytimes.com") { return "BrandNYT" }
        if lower.contains("newyorker.com") { return "BrandNewYorker" }
        if lower.contains("theatlantic.com") { return "BrandAtlantic" }
        if lower.contains("bloomberg.com") { return "BrandBloomberg" }
        if lower.contains("youtube.com") || lower.contains("youtu.be") { return "BrandYouTube" }
        if lower.contains("x.com") || lower.contains("twitter.com") { return "BrandX" }
        if lower.contains("wordpress.com") { return "BrandWordPress" }
        return nil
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
                                        .frame(minHeight: 44)
                                        .background(
                                            isActive ? Color.primary : Color(.secondarySystemGroupedBackground),
                                            in: Capsule()
                                        )
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }

                    // Followed writer rows (real bundled Brand assets or SourceFaviconView — zero fake monogram squares)
                    if filteredWriters.isEmpty {
                        ContentUnavailableView(
                            writers.isEmpty ? "No Followed Writers" : "No Matching Writers",
                            systemImage: writers.isEmpty ? "bell.slash" : "magnifyingglass",
                            description: Text(
                                writers.isEmpty
                                    ? "Follow writers or subscribe to RSS feeds to manage per-writer alerts."
                                    : "Try a different search term or category filter."
                            )
                        )
                        .padding(.top, 48)
                        .padding(.horizontal, 24)
                    } else {
                        VStack(spacing: 18) {
                            ForEach(filteredWriters) { writer in
                                HStack(spacing: 14) {
                                    if let brandAsset = Self.bundledBrandAsset(for: writer.siteDomain) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .fill(Color.white)
                                            Image(brandAsset)
                                                .resizable()
                                                .scaledToFit()
                                                .padding(6)
                                        }
                                        .frame(width: 44, height: 44)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                                        )
                                        .accessibilityHidden(true)
                                    } else {
                                        SourceFaviconView(
                                            domain: writer.siteDomain,
                                            fallbackTitle: writer.name,
                                            size: 44,
                                            cornerRadius: 10
                                        )
                                    }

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
                                        toggleWriterNotification(for: writer)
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
                }
                .padding(.top, 12)
                .padding(.bottom, 108)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())

            // Bottom toast + Search Following pill
            VStack(spacing: 10) {
                if let toastMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                        Text(toastMessage)
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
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
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, searchText.isEmpty ? 16 : 4)
                .frame(height: 46)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .navigationTitle("Following Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            for sub in store.subscriptions {
                let key = Self.notificationStorageKey(siteDomain: sub.siteDomain, title: sub.title)
                enabledByFeedID[sub.id] = UserDefaults.standard.bool(forKey: key)
            }
        }
        .alert("Notifications Disabled in Settings", isPresented: Binding(
            get: { notificationAlertMessage != nil },
            set: { if !$0 { notificationAlertMessage = nil } }
        )) {
            Button("Open Settings") {
                if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                    openURL(settingsURL)
                }
            }
            Button("Cancel", role: .cancel) { notificationAlertMessage = nil }
        } message: {
            Text(notificationAlertMessage ?? "")
        }
    }

    private func toggleWriterNotification(for writer: FollowedWriterNotification) {
        let id = writer.id
        let key = Self.notificationStorageKey(siteDomain: writer.siteDomain, title: writer.name)
        let current = enabledByFeedID[id] ?? UserDefaults.standard.bool(forKey: key)
        if current {
            enabledByFeedID[id] = false
            UserDefaults.standard.set(false, forKey: key)
            showToast("Notifications turned off")
            return
        }

        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .denied:
                notificationAlertMessage = "Enable notifications for ReaderPod in iOS Settings to receive alerts when writers publish."
            case .notDetermined:
                do {
                    let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                    if granted {
                        enabledByFeedID[id] = true
                        UserDefaults.standard.set(true, forKey: key)
                        showToast("Notifications turned on")
                    } else {
                        notificationAlertMessage = "Notifications were not granted. You can enable them anytime in iOS Settings."
                    }
                } catch {
                    notificationAlertMessage = error.localizedDescription
                }
            default:
                enabledByFeedID[id] = true
                UserDefaults.standard.set(true, forKey: key)
                showToast("Notifications turned on")
            }
        }
    }

    private func showToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = message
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

struct SendFeedbackSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var feedbackText: String = ""
    @State private var isPresentingMailUnavailableAlert: Bool = false

    private var trimmedFeedback: String {
        feedbackText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var feedbackMailtoURL: URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "support@getreaderpod.app"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "ReaderPod iOS Feedback"),
            URLQueryItem(name: "body", value: trimmedFeedback)
        ]
        return components.url
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Tell us what's on your mind") {
                    ZStack(alignment: .topLeading) {
                        if feedbackText.isEmpty {
                            Text("Share bug reports, feature ideas, or reading experience notes...")
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $feedbackText)
                            .frame(minHeight: 130)
                    }
                }

                Section {
                    Button("Send Feedback") {
                        guard let mailURL = feedbackMailtoURL else {
                            isPresentingMailUnavailableAlert = true
                            return
                        }
                        openURL(mailURL) { accepted in
                            if accepted {
                                dismiss()
                            } else {
                                isPresentingMailUnavailableAlert = true
                            }
                        }
                    }
                    .disabled(trimmedFeedback.isEmpty)
                } footer: {
                    Text("Opens your Mail app addressed to support@getreaderpod.app.")
                }
            }
            .navigationTitle("Send Feedback")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { dismiss() }
                }
            }
            .alert("Mail Unavailable", isPresented: $isPresentingMailUnavailableAlert) {
                Button("Copy Feedback") {
                    UIPasteboard.general.string = trimmedFeedback
                }
                Button("OK", role: .cancel) {}
            } message: {
                Text("No Mail app is configured on this device. Copy your message and email it to support@getreaderpod.app.")
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Data Portability Export Preview Sheet (JSON / Markdown)

struct PersonalDataExportSheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedFormat: Int = 0
    @State private var copied: Bool = false
    @State private var exportAlertMessage: String? = nil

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
                        guard !exportText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            exportAlertMessage = "There is no library data to copy yet."
                            return
                        }
                        UIPasteboard.general.string = exportText
                        copied = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Copied \(formatLabel)" : "Copy \(formatLabel)", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(Color(.secondarySystemFill), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    ShareLink(item: exportText) {
                        Label("Share \(formatLabel)", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(Color.primary, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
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
            .alert("Export Notice", isPresented: Binding(
                get: { exportAlertMessage != nil },
                set: { if !$0 { exportAlertMessage = nil } }
            )) {
                Button("OK", role: .cancel) { exportAlertMessage = nil }
            } message: {
                Text(exportAlertMessage ?? "")
            }
        }
        .presentationDetents([.large])
    }
}

#Preview {
    ProfileSheetView(store: ReaderPodAppStore.previewStore())
}
