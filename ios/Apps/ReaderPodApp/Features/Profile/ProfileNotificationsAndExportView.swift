import OSLog
import ReaderPodCore
import SwiftUI
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Shared Editorial Settings Primitives

private struct SettingsRowIcon: View {
    let systemName: String
    var body: some View {
        Image(systemName: systemName).font(.body).foregroundStyle(DesignTokens.Colors.textPrimary).frame(width: 24, alignment: .center).accessibilityHidden(true)
    }
}

private struct SettingsIconLabel: View {
    let icon: String
    private let titleText: Text
    private let subtitleText: Text?
    init(icon: String, title: LocalizedStringKey, subtitle: LocalizedStringKey? = nil) {
        self.icon = icon; self.titleText = Text(title); self.subtitleText = subtitle.map { Text($0) }
    }
    init(icon: String, verbatimTitle: String) {
        self.icon = icon; self.titleText = Text(verbatim: verbatimTitle); self.subtitleText = nil
    }
    var body: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            SettingsRowIcon(systemName: icon)
            VStack(alignment: .leading, spacing: 2) {
                titleText.font(DesignTokens.Typography.body).foregroundStyle(DesignTokens.Colors.textPrimary)
                if let subtitleText { subtitleText.font(DesignTokens.Typography.caption).foregroundStyle(DesignTokens.Colors.textSecondary).lineLimit(1) }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct EditorialFilterPill: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Button(action: action) {
            Text(title).font(DesignTokens.Typography.subheadlineMedium)
                .foregroundStyle(isSelected ? DesignTokens.Colors.systemBackground : DesignTokens.Colors.textPrimary)
                .padding(.horizontal, DesignTokens.Spacing.lg).frame(minHeight: 36)
                .background(isSelected ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.groupedSurface, in: Capsule())
                .overlay(Capsule().strokeBorder(isSelected ? Color.clear : DesignTokens.Colors.hairlineBorder(for: colorScheme), lineWidth: DesignTokens.Border.hairline))
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SheetCloseButton: View {
    var accessibilityLabel: String = String(localized: "Close")
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "xmark").font(.body.weight(.semibold)) }
            .accessibilityLabel(accessibilityLabel)
    }
}

private extension View {
    func notificationsDisabledAlert(message: Binding<String?>, openURL: OpenURLAction) -> some View {
        alert("Notifications Are Off", isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })) {
            Button("Open Settings") {
                if let settingsURL = URL(string: UIApplication.openSettingsURLString) { openURL(settingsURL) }
            }
            Button("Not Now", role: .cancel) { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}

// MARK: - 06E · Customize Settings & Notifications Flow (`33:1971`–`33:2682`)

struct CustomizeSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @AppStorage("readerpod.customize.startTab") private var startTabRaw: String = PrimaryDestination.queue.rawValue
    @AppStorage("readerpod.customize.keepScreenAwake") private var keepScreenAwake: Bool = false

    private let startTabOptions: [PrimaryDestination] = [.queue, .inbox, .discover]

    var body: some View {
        List {
            Section {
                Picker(selection: $startTabRaw) {
                    ForEach(startTabOptions) { tab in
                        Text(tab.title).tag(tab.rawValue)
                    }
                } label: {
                    SettingsIconLabel(icon: "house", title: "Open To")
                }
                .pickerStyle(.menu)
                .tint(DesignTokens.Colors.textSecondary)
                .accessibilityIdentifier("settings.customize.startTab")

                Toggle(isOn: $keepScreenAwake) {
                    SettingsIconLabel(icon: "sun.max", title: "Keep Screen Awake")
                }
                .onChange(of: keepScreenAwake) { _, newValue in
                    UIApplication.shared.isIdleTimerDisabled = newValue && store.activeReaderDepth > 0
                }
                .accessibilityIdentifier("settings.customize.keepAwake")
            } footer: {
                Text("Keep Screen Awake prevents your screen from dimming while reading.")
            }

            SpotlightPrivacySettingsSection(store: store)
        }
        .listStyle(.insetGrouped)
        .navigationTitle("General")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = keepScreenAwake && store.activeReaderDepth > 0
        }
    }
}

struct HeadphoneGesturesSettingsView: View {
    static let defaultActions: [String] = ["Highlight", "Skip Back", "Skip Forward", "Play/Pause", "Off"]

    @AppStorage("readerpod.customize.headphoneDouble") private var storedDoubleAction: String = "Highlight"
    @AppStorage("readerpod.customize.headphoneTriple") private var storedTripleAction: String = "Skip Back"

    private let externalDoubleAction: Binding<String>?
    private let externalTripleAction: Binding<String>?
    private let headphoneActions: [String]
    private let onPreferenceChanged: (() -> Void)?

    init(onPreferenceChanged: (() -> Void)? = nil) {
        self.externalDoubleAction = nil; self.externalTripleAction = nil
        self.headphoneActions = Self.defaultActions; self.onPreferenceChanged = onPreferenceChanged
    }

    init(
        doubleSqueezeAction: Binding<String>,
        tripleSqueezeAction: Binding<String>,
        headphoneActions: [String] = HeadphoneGesturesSettingsView.defaultActions,
        onPreferenceChanged: (() -> Void)? = nil
    ) {
        self.externalDoubleAction = doubleSqueezeAction; self.externalTripleAction = tripleSqueezeAction
        self.headphoneActions = headphoneActions; self.onPreferenceChanged = onPreferenceChanged
    }

    private var doubleActionBinding: Binding<String> { externalDoubleAction ?? $storedDoubleAction }
    private var tripleActionBinding: Binding<String> { externalTripleAction ?? $storedTripleAction }

    var body: some View {
        List {
            Section {
                Picker(selection: doubleActionBinding) {
                    ForEach(headphoneActions, id: \.self) { Text(Self.localizedActionLabel(for: $0)).tag($0) }
                } label: { SettingsIconLabel(icon: "2.circle", title: "Double Press") }
                .pickerStyle(.menu)
                .tint(DesignTokens.Colors.textSecondary)
                .accessibilityIdentifier("settings.audio.headphoneDouble")

                Picker(selection: tripleActionBinding) {
                    ForEach(headphoneActions, id: \.self) { Text(Self.localizedActionLabel(for: $0)).tag($0) }
                } label: { SettingsIconLabel(icon: "3.circle", title: "Triple Press") }
                .pickerStyle(.menu)
                .tint(DesignTokens.Colors.textSecondary)
                .accessibilityIdentifier("settings.audio.headphoneTriple")
            } header: { Text("Press Controls") } footer: {
                Text("Control playback and highlights with your headphones while listening.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Headphone Controls")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            migrateLegacyActionIfNeeded(doubleActionBinding)
            migrateLegacyActionIfNeeded(tripleActionBinding)
        }
        .onChange(of: doubleActionBinding.wrappedValue) { _, _ in onPreferenceChanged?() }
        .onChange(of: tripleActionBinding.wrappedValue) { _, _ in onPreferenceChanged?() }
    }

    private func migrateLegacyActionIfNeeded(_ binding: Binding<String>) {
        let mapped: String? = switch binding.wrappedValue {
        case "Highlight text": "Highlight"
        case "Jump back": "Skip Back"
        case "Jump forward": "Skip Forward"
        case "Play / Pause": "Play/Pause"
        case "None": "Off"
        default: nil
        }
        if let mapped, headphoneActions.contains(mapped) {
            binding.wrappedValue = mapped
        }
    }

    private static func localizedActionLabel(for action: String) -> String {
        switch action {
        case "Highlight": String(localized: "Highlight")
        case "Skip Back": String(localized: "Skip Back")
        case "Skip Forward": String(localized: "Skip Forward")
        case "Play/Pause": String(localized: "Play/Pause")
        case "Off": String(localized: "Off")
        default: action
        }
    }
}

// MARK: - Local Daily Reading Reminder Scheduler

@MainActor
enum ReaderPodDailyReminderScheduler {
    static let identifier = "readerpod.daily.reading.reminder"
    static let hourKey = "readerpod.notifications.reminderHour"
    static let minuteKey = "readerpod.notifications.reminderMinute"
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "DailyReminder")

    static func rescheduleIfEnabled(store: ReaderPodAppStore) async {
        guard UserDefaults.standard.bool(forKey: "readerpod.customize.pushEnabled") else { return }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional || status == .ephemeral else { return }
        await schedule(store: store)
    }

    static func schedule(store: ReaderPodAppStore, hour: Int? = nil, minute: Int? = nil) async {
        let defaults = UserDefaults.standard
        let resolvedHour = min(max(hour ?? (defaults.object(forKey: hourKey) != nil ? defaults.integer(forKey: hourKey) : 9), 0), 23)
        let resolvedMinute = min(max(minute ?? (defaults.object(forKey: minuteKey) != nil ? defaults.integer(forKey: minuteKey) : 0), 0), 59)

        let content = UNMutableNotificationContent()
        content.title = String(localized: "Daily Reading Digest")
        content.body = reminderBody(for: store)
        content.sound = .default

        var comps = DateComponents(); comps.hour = resolvedHour; comps.minute = resolvedMinute
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: true))
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        do { try await center.add(request) } catch { logger.error("Failed to schedule daily reading reminder: \(error.localizedDescription, privacy: .public)") }
    }

    static func cancel() { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier]) }

    private static func reminderBody(for store: ReaderPodAppStore) -> String {
        let unreadQueue = store.items.filter { $0.state == .queue && $0.progressRatio < 0.95 }.count
        let unreadInbox = store.items.filter { $0.state == .inbox && $0.progressRatio < 0.95 }.count
        let priorityWriters = store.subscriptions.filter {
            UserDefaults.standard.bool(forKey: WriterNotificationsListView.notificationStorageKey(feedURL: $0.feedURL, siteDomain: $0.siteDomain, title: $0.title))
        }
        let writerSummary: String? = priorityWriters.first.map { first in
            let extra = priorityWriters.count - 1
            return extra > 0 ? String(localized: "\(first.title) and \(extra) more") : first.title
        }
        if unreadQueue > 0 && unreadInbox > 0 {
            return writerSummary.map { String(localized: "You have \(unreadQueue) queued and \(unreadInbox) feed articles waiting — including updates from \($0).") }
                ?? String(localized: "You have \(unreadQueue) queued and \(unreadInbox) feed articles waiting.")
        }
        if unreadQueue > 0 {
            return writerSummary.map { String(localized: "You have \(unreadQueue) unread articles waiting in your Queue — including updates from \($0).") }
                ?? String(localized: "You have \(unreadQueue) unread articles waiting in your Queue.")
        }
        if unreadInbox > 0 {
            return writerSummary.map { String(localized: "You have \(unreadInbox) new issues waiting in your Feeds — including updates from \($0).") }
                ?? String(localized: "You have \(unreadInbox) new issues waiting in your Feeds.")
        }
        if let writerSummary { return String(localized: "Check in for new reading from \(writerSummary) and your Queue.") }
        return String(localized: "Take a calm moment to catch up on your Queue and Feeds.")
    }

    static var notificationsDeniedMessage: String { String(localized: "Enable notifications for ReaderPod in iOS Settings to receive your daily reading reminder.") }
    static var notificationsNotGrantedMessage: String { String(localized: "Notifications were not granted. You can enable them anytime in iOS Settings.") }
    static var notificationsErrorMessage: String { String(localized: "Enable notifications for ReaderPod in iOS Settings to receive reading reminders.") }
}

// MARK: - 06E · Notifications Overview (`33:2381`)

struct NotificationsOverviewView: View {
    @Bindable var store: ReaderPodAppStore
    @AppStorage("readerpod.customize.pushEnabled") private var pushNotificationsEnabled: Bool = false
    @AppStorage(ReaderPodDailyReminderScheduler.hourKey) private var reminderHour: Int = 9
    @AppStorage(ReaderPodDailyReminderScheduler.minuteKey) private var reminderMinute: Int = 0
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var notificationAlertMessage: String? = nil

    private var reminderTimeBinding: Binding<Date> {
        Binding(
            get: { Calendar.current.date(bySettingHour: reminderHour, minute: reminderMinute, second: 0, of: Date()) ?? Date() },
            set: { newDate in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: newDate)
                reminderHour = comps.hour ?? 9
                reminderMinute = comps.minute ?? 0
            }
        )
    }

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(get: { pushNotificationsEnabled }, set: { setPushNotifications(enabled: $0) })) {
                    SettingsIconLabel(icon: "bell.badge", title: "Daily Reading Reminder", subtitle: "Unread Queue & Feeds digest")
                }
                .accessibilityIdentifier("settings.notifications.master")

                if pushNotificationsEnabled {
                    DatePicker(selection: reminderTimeBinding, displayedComponents: .hourAndMinute) {
                        SettingsIconLabel(icon: "clock", title: "Reminder Time")
                    }
                    .accessibilityIdentifier("settings.notifications.reminderTime")
                }
            } footer: {
                Text("Schedules a repeating local notification on this device reminding you about unread Queue and Feeds articles.")
            }

            Section {
                NavigationLink { WriterNotificationsListView(store: store) } label: {
                    SettingsIconLabel(icon: "person.2", title: "Writers & Feeds", subtitle: "Prioritize writers in your daily digest")
                }
                .disabled(!pushNotificationsEnabled)
                .opacity(pushNotificationsEnabled ? 1.0 : 0.48)
                .accessibilityIdentifier("settings.notifications.writers")
            } footer: {
                Text(
                    pushNotificationsEnabled
                        ? String(localized: "Choose writers, newsletters, or feeds to prioritize in your local daily reading reminder. Real-time server push alerts aren't active yet.")
                        : String(localized: "Turn on Daily Reading Reminder above to schedule local reminders and prioritize favorite writers.")
                )
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refreshNotificationStatus() }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active { Task { await refreshNotificationStatus() } }
        }
        .onChange(of: reminderHour * 60 + reminderMinute) { _, _ in
            guard pushNotificationsEnabled else { return }
            Task { @MainActor in await ReaderPodDailyReminderScheduler.schedule(store: store, hour: reminderHour, minute: reminderMinute) }
        }
        .notificationsDisabledAlert(message: $notificationAlertMessage, openURL: openURL)
    }

    @MainActor
    private func refreshNotificationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            if UserDefaults.standard.object(forKey: "readerpod.customize.pushEnabled") == nil { pushNotificationsEnabled = true }
            if pushNotificationsEnabled {
                await ReaderPodDailyReminderScheduler.schedule(store: store, hour: reminderHour, minute: reminderMinute)
            } else {
                ReaderPodDailyReminderScheduler.cancel()
            }
        default:
            pushNotificationsEnabled = false
            ReaderPodDailyReminderScheduler.cancel()
        }
    }

    private func setPushNotifications(enabled: Bool) {
        guard enabled else {
            pushNotificationsEnabled = false
            ReaderPodDailyReminderScheduler.cancel()
            return
        }
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            switch (await center.notificationSettings()).authorizationStatus {
            case .denied:
                pushNotificationsEnabled = false; ReaderPodDailyReminderScheduler.cancel()
                notificationAlertMessage = ReaderPodDailyReminderScheduler.notificationsDeniedMessage
            case .notDetermined:
                do {
                    let granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
                    pushNotificationsEnabled = granted
                    if granted {
                        await ReaderPodDailyReminderScheduler.schedule(store: store, hour: reminderHour, minute: reminderMinute)
                    } else {
                        ReaderPodDailyReminderScheduler.cancel()
                        notificationAlertMessage = ReaderPodDailyReminderScheduler.notificationsNotGrantedMessage
                    }
                } catch {
                    pushNotificationsEnabled = false; ReaderPodDailyReminderScheduler.cancel()
                    notificationAlertMessage = ReaderPodDailyReminderScheduler.notificationsErrorMessage
                }
            default:
                pushNotificationsEnabled = true
                await ReaderPodDailyReminderScheduler.schedule(store: store, hour: reminderHour, minute: reminderMinute)
            }
        }
    }
}

// MARK: - 06E · Writer Notifications List (`33:2410`, `33:2478`, `33:2545`)

struct WriterNotificationsListView: View {
    @Bindable var store: ReaderPodAppStore

    private enum FeedCategory: String, CaseIterable, Identifiable {
        case newsletters = "Newsletters", writers = "Writers", feeds = "Feeds"
        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .newsletters: String(localized: "Newsletters")
            case .writers: String(localized: "Writers")
            case .feeds: String(localized: "Feeds")
            }
        }
    }

    private struct FollowedWriterNotification: Identifiable {
        let id: String
        let name: String
        let subtitle: String
        let feedURL: String
        let siteDomain: String
        let authorID: String?
        let authorAvatarURL: String?
        let category: FeedCategory
        var isEnabled: Bool
    }

    @Environment(\.openURL) private var openURL
    @State private var selectedCategory: FeedCategory? = nil
    @State private var searchText: String = ""
    @State private var enabledByFeedID: [String: Bool] = [:]
    @State private var notificationAlertMessage: String? = nil

    static func notificationStorageKey(feedURL: String, siteDomain: String, title: String) -> String {
        var cleanFeed = feedURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleanFeed.hasPrefix("https://") { cleanFeed.removeFirst(8) }
        else if cleanFeed.hasPrefix("http://") { cleanFeed.removeFirst(7) }
        while cleanFeed.hasSuffix("/") { cleanFeed.removeLast() }
        if !cleanFeed.isEmpty { return "readerpod.notifications.feed.\(cleanFeed)" }
        let normalizedDomain = AuthorDirectory.normalizedDomain(from: siteDomain)
        let slug = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: " ", with: "-")
        let fallback = normalizedDomain.isEmpty ? slug : "\(normalizedDomain).\(slug)"
        return "readerpod.notifications.feed.\(fallback)"
    }

    private var writers: [FollowedWriterNotification] {
        store.subscriptions.map { sub in
            let category = Self.classifyCategory(for: sub)
            let subtitle = "\(sub.sourceKind.singularLabel) · \(sub.siteDomain)"
            let storageKey = Self.notificationStorageKey(feedURL: sub.feedURL, siteDomain: sub.siteDomain, title: sub.title)
            let isEnabled = enabledByFeedID[sub.id] ?? UserDefaults.standard.bool(forKey: storageKey)
            return FollowedWriterNotification(
                id: sub.id, name: sub.title, subtitle: subtitle, feedURL: sub.feedURL,
                siteDomain: sub.siteDomain, authorID: sub.authorID, authorAvatarURL: sub.authorAvatarURL,
                category: category, isEnabled: isEnabled
            )
        }
    }

    private static func classifyCategory(for sub: FeedSubscriptionItem) -> FeedCategory {
        switch sub.sourceKind {
        case .newsletter: return .newsletters
        case .writer: return .writers
        case .feed: return .feeds
        }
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
        Group {
            if writers.isEmpty {
                emptyStateView(
                    icon: "bell.slash",
                    title: "No Subscriptions Yet",
                    message: "Follow writers or subscribe to feeds to prioritize them in your daily reading reminder."
                )
            } else {
                List {
                    if filteredWriters.isEmpty {
                        Section {
                            VStack(spacing: DesignTokens.Spacing.sm) {
                                Image(systemName: "magnifyingglass").font(.title3).foregroundStyle(DesignTokens.Colors.textSecondary)
                                Text("No Matching Subscriptions").font(DesignTokens.Typography.cardTitle).foregroundStyle(DesignTokens.Colors.textPrimary)
                                Text("Try a different search term or category filter.")
                                    .font(DesignTokens.Typography.footnote)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, DesignTokens.Spacing.xxl)
                        }
                    } else {
                        Section {
                            ForEach(filteredWriters) { writer in
                                HStack(spacing: DesignTokens.Spacing.md) {
                                    switch writer.category {
                                    case .writers:
                                        AuthorPortraitAvatarView(authorName: writer.name, domain: writer.siteDomain, avatarURL: writer.authorAvatarURL.flatMap(URL.init(string:)), authorID: writer.authorID, size: 40, cornerRadius: 20, isCircular: true)
                                    case .newsletters:
                                        NewsletterSenderBadgeView(senderName: writer.name, domain: writer.siteDomain, size: 40, cornerRadius: 10)
                                    case .feeds:
                                        SourceFaviconView(domain: writer.siteDomain, fallbackTitle: writer.name, size: 40, cornerRadius: 10, preferSiteIconOnly: true)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(writer.name).font(DesignTokens.Typography.body.weight(.medium)).foregroundStyle(DesignTokens.Colors.textPrimary).lineLimit(1)
                                        Text(writer.subtitle).font(DesignTokens.Typography.caption).foregroundStyle(DesignTokens.Colors.textSecondary).lineLimit(1)
                                    }
                                    Spacer(minLength: DesignTokens.Spacing.sm)
                                    Toggle(writer.name, isOn: Binding(get: { writer.isEnabled }, set: { _ in toggleWriterNotification(for: writer) }))
                                        .labelsHidden()
                                        .accessibilityLabel(writer.isEnabled ? String(localized: "Disable daily digest priority for \(writer.name)") : String(localized: "Enable daily digest priority for \(writer.name)"))
                                }
                                .padding(.vertical, 2)
                            }
                        } header: {
                            Text("Following")
                        } footer: {
                            Text("Selected writers and feeds are prioritized in your local daily reading reminder. Real-time server push alerts aren't active yet.")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .safeAreaInset(edge: .top, spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            ForEach(FeedCategory.allCases) { category in
                                let isActive = selectedCategory == category
                                EditorialFilterPill(title: category.displayName, isSelected: isActive) {
                                    selectedCategory = isActive ? nil : category
                                }
                            }
                        }
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .padding(.vertical, DesignTokens.Spacing.xs)
                    }
                    .background(Color(.systemGroupedBackground))
                }
                .searchable(text: $searchText, prompt: "Search Following")
            }
        }
        .navigationTitle("Writers & Feeds")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            for sub in store.subscriptions {
                let key = Self.notificationStorageKey(feedURL: sub.feedURL, siteDomain: sub.siteDomain, title: sub.title)
                enabledByFeedID[sub.id] = UserDefaults.standard.bool(forKey: key)
            }
        }
        .notificationsDisabledAlert(message: $notificationAlertMessage, openURL: openURL)
    }

    private func emptyStateView(icon: String, title: LocalizedStringKey, message: LocalizedStringKey) -> some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            ZStack {
                Circle().fill(Color(.tertiarySystemFill)).frame(width: 56, height: 56)
                Image(systemName: icon).font(.title3.weight(.medium)).foregroundStyle(DesignTokens.Colors.textSecondary)
            }
            .accessibilityHidden(true)
            Text(title).font(DesignTokens.Typography.cardTitle).foregroundStyle(DesignTokens.Colors.textPrimary)
            Text(message)
                .font(DesignTokens.Typography.subheadline)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, DesignTokens.Spacing.xxl)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    private func toggleWriterNotification(for writer: FollowedWriterNotification) {
        let id = writer.id
        let key = Self.notificationStorageKey(feedURL: writer.feedURL, siteDomain: writer.siteDomain, title: writer.name)
        let current = enabledByFeedID[id] ?? UserDefaults.standard.bool(forKey: key)
        if current {
            enabledByFeedID[id] = false
            UserDefaults.standard.set(false, forKey: key)
            if UserDefaults.standard.bool(forKey: "readerpod.customize.pushEnabled") {
                Task { @MainActor in await ReaderPodDailyReminderScheduler.schedule(store: store) }
            }
            return
        }

        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .denied: notificationAlertMessage = ReaderPodDailyReminderScheduler.notificationsDeniedMessage
            case .notDetermined:
                do {
                    if try await center.requestAuthorization(options: [.alert, .sound, .badge]) {
                        await enableWriterNotification(id: id, key: key)
                    } else { notificationAlertMessage = ReaderPodDailyReminderScheduler.notificationsNotGrantedMessage }
                } catch { notificationAlertMessage = ReaderPodDailyReminderScheduler.notificationsErrorMessage }
            default: await enableWriterNotification(id: id, key: key)
            }
        }
    }

    @MainActor
    private func enableWriterNotification(id: String, key: String) async {
        enabledByFeedID[id] = true
        UserDefaults.standard.set(true, forKey: key)
        if UserDefaults.standard.bool(forKey: "readerpod.customize.pushEnabled") {
            await ReaderPodDailyReminderScheduler.schedule(store: store)
        }
    }
}

// MARK: - Send Feedback Sheet

struct SendFeedbackSheet: View {
    private enum FeedbackCategory: String, CaseIterable, Identifiable {
        case idea = "Feature Idea", bug = "Bug Report", reading = "Reading & Audio", other = "Other"
        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .idea: String(localized: "Feature Idea")
            case .bug: String(localized: "Bug Report")
            case .reading: String(localized: "Reading & Audio")
            case .other: String(localized: "Other")
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var selectedCategory: FeedbackCategory = .idea
    @State private var feedbackText: String = ""
    @State private var isSubmitting: Bool = false
    @State private var didSubmit: Bool = false
    @State private var isPresentingMailUnavailableAlert: Bool = false

    private var trimmedFeedback: String {
        feedbackText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var feedbackMailtoURL: URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "support@getreaderpod.app"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "ReaderPod iOS Feedback · \(selectedCategory.rawValue)"),
            URLQueryItem(name: "body", value: trimmedFeedback)
        ]
        return components.url
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Topic", selection: $selectedCategory) {
                        ForEach(FeedbackCategory.allCases) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.menu)
                }

                Section {
                    TextField("Tell us what's working or what we can improve…", text: $feedbackText, axis: .vertical)
                        .lineLimit(5...10)
                } header: { Text("Message") } footer: {
                    Text("Opens Mail to send your message to support@getreaderpod.app.")
                }
            }
            .navigationTitle("Send Feedback")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(didSubmit ? String(localized: "Opened") : String(localized: "Send")) { submitFeedback() }
                        .disabled(trimmedFeedback.isEmpty || isSubmitting)
                }
            }
            .alert("Mail Unavailable", isPresented: $isPresentingMailUnavailableAlert) {
                Button("Copy Feedback") {
                    UIPasteboard.general.string = trimmedFeedback
                    ClipboardLinkPromptModifier.markInternalCopyHandled()
                }
                Button("OK", role: .cancel) {}
            } message: {
                Text("No Mail app is configured on this device. Copy your message and email it to support@getreaderpod.app.")
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func submitFeedback() {
        guard let mailURL = feedbackMailtoURL else {
            isPresentingMailUnavailableAlert = true
            return
        }
        isSubmitting = true
        openURL(mailURL) { accepted in
            isSubmitting = false
            if accepted {
                didSubmit = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    dismiss()
                }
            } else {
                isPresentingMailUnavailableAlert = true
            }
        }
    }
}

// MARK: - Data Portability Export Preview Sheet (JSON / Markdown)

struct PersonalDataExportSheet: View {
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "PersonalDataExport")

    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedFormat: Int = 0
    @State private var preparedExport: (key: String, url: URL)?
    @State private var exportAlertTitle: String = String(localized: "Nothing to Export")
    @State private var exportAlertMessage: String? = nil

    private var formatLabel: String { selectedFormat == 0 ? "Markdown" : "JSON" }
    private var fileName: String { selectedFormat == 0 ? "readerpod-export.md" : "readerpod-export.json" }
    private var formatDescription: String {
        selectedFormat == 0
            ? String(localized: "Readable Markdown notes for Obsidian, Bear, or any text editor.")
            : String(localized: "Full structured JSON backup for archiving or developer tools.")
    }
    private var hasExportableData: Bool { !(store.items.isEmpty && store.annotations.isEmpty && store.subscriptions.isEmpty) }
    private var exportRefreshKey: String { "\(selectedFormat)-\(store.items.count)-\(store.annotationsRevision)-\(store.subscriptions.count)" }
    private var currentExportURL: URL? { preparedExport?.key == exportRefreshKey ? preparedExport?.url : nil }
    private var exportText: String { selectedFormat == 0 ? markdownExportContent : store.exportPersonalDataJSON() }

    private var markdownExportContent: String {
        let base = store.exportPersonalDataMarkdown()
        guard !base.contains("## Followed Feeds"), !base.contains("## RSS Subscriptions") else { return base }
        let feedLines: [String] = store.subscriptions.isEmpty
            ? ["_No followed feeds yet._"]
            : store.subscriptions.map { sub in
                let cleanTitle = sub.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = cleanTitle.isEmpty ? sub.siteDomain : cleanTitle
                let cleanURL = sub.feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleanURL.isEmpty ? "- \(label) — `\(sub.status.rawValue)`" : "- [\(label)](\(cleanURL)) — `\(sub.status.rawValue)`"
            }
        return ([base, "", "## Followed Feeds", ""] + feedLines).joined(separator: "\n")
    }

    private var exportButtonLabel: some View {
        Label("Export \(formatLabel)", systemImage: "square.and.arrow.up")
            .font(DesignTokens.Typography.subheadlineSemibold)
            .foregroundStyle(DesignTokens.Colors.systemBackground)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(DesignTokens.Colors.textPrimary, in: Capsule())
            .contentShape(Capsule())
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Format") {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                        Picker("Export Format", selection: $selectedFormat) {
                            Text(verbatim: "Markdown").tag(0); Text(verbatim: "JSON").tag(1)
                        }
                        .pickerStyle(.segmented)
                        Text(formatDescription)
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                }

                Section {
                    exportSummaryRow(icon: "books.vertical", title: "Library Articles", count: store.items.count)
                    exportSummaryRow(icon: "highlighter", title: "Highlights & Notes", count: store.annotations.count)
                    exportSummaryRow(icon: "dot.radiowaves.up.forward", title: "Followed Feeds", count: store.subscriptions.count)
                } header: { Text("Included in Export") } footer: {
                    Text("Your data stays yours. Exports are saved as a local \(fileName) file on this device.")
                }

                Section {
                    Group {
                        if !hasExportableData {
                            Button {
                                exportAlertTitle = String(localized: "Nothing to Export")
                                exportAlertMessage = String(localized: "There is no library data to export yet.")
                            } label: { exportButtonLabel }
                        } else if let fileURL = currentExportURL {
                            ShareLink(item: fileURL, subject: Text("ReaderPod Data Export"), preview: SharePreview(fileName, image: Image(systemName: "doc.text"))) {
                                exportButtonLabel
                            }
                        } else {
                            Button { prepareExportFile(surfaceError: true) } label: { exportButtonLabel }
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, DesignTokens.Spacing.xs)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Export Data")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { SheetCloseButton { dismiss() } } }
            .task(id: exportRefreshKey) {
                if hasExportableData { prepareExportFile(surfaceError: false) } else { preparedExport = nil }
            }
            .alert(exportAlertTitle, isPresented: Binding(get: { exportAlertMessage != nil }, set: { if !$0 { exportAlertMessage = nil } })) {
                Button("OK", role: .cancel) { exportAlertMessage = nil }
            } message: { Text(exportAlertMessage ?? "") }
        }
        .presentationDetents([.medium, .large])
    }

    private func prepareExportFile(surfaceError: Bool) {
        let key = exportRefreshKey
        let targetURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try exportText.write(to: targetURL, atomically: true, encoding: .utf8)
            preparedExport = (key: key, url: targetURL)
        } catch {
            preparedExport = nil
            Self.logger.error("Failed to write personal data export file \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            if surfaceError {
                exportAlertTitle = String(localized: "Export Failed")
                exportAlertMessage = String(localized: "Couldn’t prepare \(fileName) on this device. Please try again.")
            }
        }
    }

    private func exportSummaryRow(icon: String, title: LocalizedStringKey, count: Int) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            SettingsIconLabel(icon: icon, title: title)
            Spacer(minLength: DesignTokens.Spacing.sm)
            Text(count, format: .number).font(DesignTokens.Typography.subheadline.monospacedDigit()).foregroundStyle(DesignTokens.Colors.textSecondary)
        }
    }
}

// MARK: - 06C · API and CLI (`33:956`, `33:1016`, `33:1090`, `33:1163`)

struct APIAndCLISettingsView: View {
    @State private var tokens: [PersonalAPITokenDTO] = []
    @State private var newTokenName: String = ""
    @State private var newlyCreatedToken: CreatedAPITokenDTO?
    @State private var isPresentingCreateSheet: Bool = false
    @State private var copiedNewToken: Bool = false
    @State private var copiedCLISnippet: Bool = false
    @State private var isQuickstartExpanded: Bool = false
    @State private var isLoading: Bool = false
    @State private var isCreating: Bool = false
    @State private var requiresSignIn: Bool = false
    @State private var loadErrorMessage: String?
    @State private var createErrorMessage: String?
    @State private var pendingRevokeToken: PersonalAPITokenDTO?
    @State private var failedRevokeToken: PersonalAPITokenDTO?
    @State private var alertRequiresSignIn: Bool = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?

    private var isCreateDisabled: Bool { requiresSignIn || loadErrorMessage != nil || isLoading }
    private var isGenerateDisabled: Bool { newTokenName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isCreating }
    private var isShowingAlert: Binding<Bool> { Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } }) }
    private var cliCurlSnippet: String? {
        let baseURL = LiveServicesManager.apiBaseURL
        guard baseURL.scheme?.lowercased() == "https" else { return nil }
        let url = baseURL.appendingPathComponent("library").absoluteString.replacingOccurrences(of: "'", with: "%27")
        return "curl -H 'Authorization: Bearer <YOUR_API_TOKEN>' '\(url)'"
    }

    var body: some View {
        List {
            Section("API Tokens") {
                if isLoading && tokens.isEmpty {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        ProgressView().controlSize(.small)
                        Text("Loading tokens…").font(DesignTokens.Typography.subheadline).foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                } else if requiresSignIn && tokens.isEmpty {
                    ContentUnavailableView {
                        Label("Sign In Required", systemImage: "person.crop.circle.badge.exclamationmark")
                    } description: {
                        Text("Sign in to your ReaderPod account to create and manage personal API tokens.")
                    } actions: {
                        Button {
                            NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                        } label: { primaryActionPill("Sign In") }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.api.signInButton")
                    }
                    .listRowBackground(Color.clear)
                } else if let loadErrorMessage, tokens.isEmpty {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        Text(loadErrorMessage).font(DesignTokens.Typography.subheadline).foregroundStyle(DesignTokens.Colors.textSecondary)
                        Button("Try Again") { Task { await loadTokens() } }.font(DesignTokens.Typography.subheadlineSemibold)
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                } else if tokens.isEmpty {
                    ContentUnavailableView {
                        Label("No API Tokens", systemImage: "key")
                    } description: {
                        Text("Create a personal token to access your ReaderPod library from REST API scripts, cURL, or AI agents.")
                    } actions: {
                        Button { presentCreateTokenSheet() } label: { primaryActionPill("Create Token") }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.api.createButton")
                    }
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(tokens) { token in tokenRow(token) }
                }
            }

            if let cliCurlSnippet {
                Section {
                    DisclosureGroup("Example Request", isExpanded: $isQuickstartExpanded) {
                        Text(verbatim: cliCurlSnippet)
                            .font(DesignTokens.Typography.caption.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .textSelection(.enabled)
                            .padding(.vertical, DesignTokens.Spacing.xs)

                        Button {
                            copyText(cliCurlSnippet) { copiedCLISnippet = $0 }
                        } label: {
                            Label(copiedCLISnippet ? String(localized: "Copied Command") : String(localized: "Copy Command"), systemImage: copiedCLISnippet ? "checkmark" : "doc.on.doc")
                                .font(DesignTokens.Typography.subheadlineMedium)
                        }
                    }
                    .accessibilityIdentifier("settings.api.quickstart")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("API Access")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { presentCreateTokenSheet() } label: {
                    Image(systemName: "plus").font(DesignTokens.Typography.body.weight(.semibold))
                }
                .disabled(isCreateDisabled)
                .accessibilityLabel("Create Token")
                .accessibilityIdentifier("settings.api.toolbarAdd")
            }
        }
        .sheet(isPresented: $isPresentingCreateSheet) { createTokenSheet }
        .task { await loadTokens() }
        .refreshable { await loadTokens() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.authDidChange"))) { _ in
            Task { await loadTokens() }
        }
        .background(
            Color.clear.alert(
                "Revoke \"\(pendingRevokeToken?.name ?? String(localized: "API Token"))\"?",
                isPresented: Binding(get: { pendingRevokeToken != nil }, set: { if !$0 { pendingRevokeToken = nil } }),
                presenting: pendingRevokeToken
            ) { token in
                Button("Revoke", role: .destructive) { pendingRevokeToken = nil; revokeToken(token) }
                Button("Cancel", role: .cancel) { pendingRevokeToken = nil }
            } message: { _ in
                Text("Any script, integration, or agent using this token will immediately lose access to your ReaderPod account.")
            }
        )
        .alert(alertTitle, isPresented: isShowingAlert) {
            if alertRequiresSignIn {
                Button("Sign In") {
                    alertRequiresSignIn = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                    }
                }
                Button("Cancel", role: .cancel) { alertRequiresSignIn = false }
            } else if let token = failedRevokeToken {
                Button("Retry") { failedRevokeToken = nil; revokeToken(token) }
                Button("Cancel", role: .cancel) { failedRevokeToken = nil }
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func primaryActionPill(_ title: LocalizedStringKey) -> some View {
        Text(title).font(DesignTokens.Typography.subheadlineSemibold).foregroundStyle(DesignTokens.Colors.systemBackground)
            .padding(.horizontal, DesignTokens.Spacing.xl).frame(minHeight: 44)
            .background(DesignTokens.Colors.textPrimary, in: Capsule()).contentShape(Capsule())
    }

    private func tokenRow(_ token: PersonalAPITokenDTO) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            SettingsRowIcon(systemName: "key")
            VStack(alignment: .leading, spacing: 2) {
                Text(token.name).font(DesignTokens.Typography.body.weight(.medium)).foregroundStyle(DesignTokens.Colors.textPrimary)
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Text(verbatim: "\(token.prefix)••••••••").font(DesignTokens.Typography.caption.monospaced()).foregroundStyle(DesignTokens.Colors.textSecondary).lineLimit(1)
                    if let formattedDate = Self.formattedCreatedDate(from: token.createdAt) {
                        Text(verbatim: "· \(formattedDate)").font(DesignTokens.Typography.caption).foregroundStyle(DesignTokens.Colors.textSecondary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Revoke", systemImage: "trash", role: .destructive) { pendingRevokeToken = token }
        }
        .contextMenu {
            Button("Revoke Token", systemImage: "trash", role: .destructive) { pendingRevokeToken = token }
        }
    }

    private static func formattedCreatedDate(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let date = (try? Date(trimmed, strategy: .iso8601))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed))
        return date?.formatted(date: .abbreviated, time: .omitted)
    }

    private func copyText(_ value: String, setCopied: @escaping @MainActor (Bool) -> Void) {
        UIPasteboard.general.string = value
        ClipboardLinkPromptModifier.markInternalCopyHandled()
        setCopied(true)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            setCopied(false)
        }
    }

    private var createTokenSheet: some View {
        NavigationStack {
            List {
                if let created = newlyCreatedToken {
                    Section {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                            SettingsIconLabel(icon: "key.fill", verbatimTitle: created.name)
                            Text(verbatim: created.token)
                                .font(DesignTokens.Typography.caption.monospaced())
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .padding(DesignTokens.Spacing.md)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
                                .textSelection(.enabled)
                            Button {
                                copyText(created.token) { copiedNewToken = $0 }
                            } label: {
                                Label(copiedNewToken ? String(localized: "Copied Token") : String(localized: "Copy Token"), systemImage: copiedNewToken ? "checkmark" : "doc.on.doc")
                                    .font(DesignTokens.Typography.subheadlineSemibold)
                                    .foregroundStyle(DesignTokens.Colors.systemBackground)
                                    .frame(maxWidth: .infinity, minHeight: 46)
                                    .background(DesignTokens.Colors.textPrimary, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, DesignTokens.Spacing.xs)
                    } header: { Text("Your API Token") } footer: {
                        Text("Store this token somewhere safe. You won't be able to view the full secret again after closing.")
                    }
                } else {
                    Section {
                        TextField("Token name (e.g. Personal Script, AI Agent)", text: $newTokenName)
                            .font(DesignTokens.Typography.body)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                    } header: { Text("Token Name") } footer: {
                        Text("Give this token a descriptive name so you know where it's used.")
                    }

                    Section {
                        Button { createToken() } label: {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                if isCreating {
                                    ProgressView().tint(DesignTokens.Colors.systemBackground).controlSize(.small)
                                }
                                Text(isCreating ? String(localized: "Creating Token…") : String(localized: "Create Token"))
                                    .font(DesignTokens.Typography.subheadlineSemibold)
                            }
                            .foregroundStyle(DesignTokens.Colors.systemBackground)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(DesignTokens.Colors.textPrimary.opacity(isGenerateDisabled ? 0.35 : 1.0), in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isGenerateDisabled)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    } footer: {
                        if let createErrorMessage {
                            Text(createErrorMessage).foregroundStyle(DesignTokens.Colors.destructive)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(newlyCreatedToken == nil ? String(localized: "New API Token") : String(localized: "Token Created"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    SheetCloseButton(accessibilityLabel: newlyCreatedToken == nil ? String(localized: "Cancel") : String(localized: "Done")) {
                        isPresentingCreateSheet = false
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func presentCreateTokenSheet() {
        newTokenName = ""; newlyCreatedToken = nil; createErrorMessage = nil; isPresentingCreateSheet = true
    }

    private func isUnauthorizedError(_ error: Error) -> Bool {
        guard case .serverError(let code, _) = error as? IntegrationsError else { return false }
        return code == 401 || code == 403
    }

    private func markSignInRequired() {
        requiresSignIn = true
        tokens = []
    }

    @MainActor
    private func loadTokens() async {
        guard LiveServicesManager.currentUserID != nil else {
            markSignInRequired(); loadErrorMessage = nil; return
        }
        isLoading = true; requiresSignIn = false; loadErrorMessage = nil
        defer { isLoading = false }
        do {
            tokens = try await IntegrationsService.shared.listAPITokens()
        } catch {
            if isUnauthorizedError(error) { markSignInRequired() }
            else { loadErrorMessage = String(localized: "Couldn’t load API tokens. Check your connection and try again.") }
        }
    }

    private func createToken() {
        let name = newTokenName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        isCreating = true; createErrorMessage = nil
        Task { @MainActor in
            defer { isCreating = false }
            do {
                newlyCreatedToken = try await IntegrationsService.shared.createAPIToken(name: name)
                newTokenName = ""
                await loadTokens()
            } catch {
                if isUnauthorizedError(error) {
                    markSignInRequired()
                    createErrorMessage = String(localized: "Sign in to your account to create an API token.")
                } else {
                    createErrorMessage = String(localized: "Couldn’t create token. Please try again.")
                }
            }
        }
    }

    private func revokeToken(_ token: PersonalAPITokenDTO) {
        Task { @MainActor in
            do {
                try await IntegrationsService.shared.revokeAPIToken(id: token.id)
                tokens.removeAll { $0.id == token.id }
                if newlyCreatedToken?.id == token.id { newlyCreatedToken = nil }
            } catch {
                if isUnauthorizedError(error) {
                    markSignInRequired(); alertRequiresSignIn = true; failedRevokeToken = nil
                    alertTitle = String(localized: "Sign In Required")
                    alertMessage = String(localized: "Sign in again to revoke API tokens.")
                } else {
                    alertRequiresSignIn = false; failedRevokeToken = token
                    alertTitle = String(localized: "Revoke Failed")
                    alertMessage = String(localized: "Couldn’t revoke \"\(token.name)\". Check your connection and try again.")
                }
            }
        }
    }
}

#Preview {
    ProfileSheetView(store: ReaderPodAppStore.previewStore())
}
