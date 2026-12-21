import ReaderPodCore
import SwiftUI

/// Native iOS Settings view exposing Discover personalization controls, muted sources/authors/topics,
/// and an anytime "Restore Hidden Picks" reset action (not hidden behind 0-card empty states).
struct DiscoverPreferencesView: View {
    @Bindable var store: ReaderPodAppStore

    @State private var isRestoringHiddenPicks: Bool = false
    @State private var statusFeedback: String? = nil

    private var mutedSources: [String] {
        store.dismissedDiscoverTargets.compactMap {
            if case .source(let domain) = $0 { return domain }
            return nil
        }
    }

    private var mutedAuthors: [String] {
        store.dismissedDiscoverTargets.compactMap {
            if case .author(let name) = $0 { return name }
            return nil
        }
    }

    private var mutedTopics: [String] {
        store.dismissedDiscoverTargets.compactMap {
            if case .topic(let topic) = $0 { return topic }
            return nil
        }
    }

    private var hiddenArticleCount: Int {
        store.dismissedDiscoverTargets.reduce(0) { partial, target in
            if case .article = target { return partial + 1 }
            return partial
        }
    }

    private var canRestoreOrReset: Bool {
        !store.dismissedDiscoverTargets.isEmpty || !store.personalizationEnabled
    }

    var body: some View {
        List {
            Section {
                Toggle(isOn: $store.personalizationEnabled) {
                    SettingsIconLabel(
                        icon: "line.3.horizontal.decrease.circle",
                        title: "Personalized Recommendations"
                    )
                }
                .accessibilityIdentifier("settings.discover.personalizationToggle")
            } footer: {
                Text("Show tailored sections like For You and Because You Read based on your reading activity.")
            }

            if !mutedSources.isEmpty {
                Section("Muted Sources") {
                    ForEach(mutedSources, id: \.self) { domain in
                        mutedRow(
                            icon: "globe",
                            title: domain,
                            target: .source(domain)
                        )
                    }
                }
            }

            if !mutedAuthors.isEmpty {
                Section("Muted Authors") {
                    ForEach(mutedAuthors, id: \.self) { author in
                        mutedRow(
                            icon: "person.slash",
                            title: author,
                            target: .author(author)
                        )
                    }
                }
            }

            if !mutedTopics.isEmpty {
                Section("Muted Topics") {
                    ForEach(mutedTopics, id: \.self) { topic in
                        mutedRow(
                            icon: "number",
                            title: "#\(topic)",
                            target: .topic(topic)
                        )
                    }
                }
            }

            if hiddenArticleCount > 0 {
                Section("Hidden Articles") {
                    HStack {
                        SettingsIconLabel(icon: "eye.slash", title: "Hidden Articles")
                        Spacer()
                        Text("\(hiddenArticleCount)")
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .monospacedDigit()
                    }
                }
            }

            Section {
                Button {
                    Task { await restoreAllHiddenPicks() }
                } label: {
                    HStack {
                        SettingsIconLabel(
                            icon: "arrow.counterclockwise",
                            title: isRestoringHiddenPicks ? "Restoring…" : "Restore Hidden Picks"
                        )
                        Spacer()
                        if isRestoringHiddenPicks {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(isRestoringHiddenPicks || !canRestoreOrReset)
                .accessibilityIdentifier("settings.discover.restoreHiddenPicks")
            } footer: {
                if let statusFeedback {
                    Text(statusFeedback)
                } else {
                    Text("Clears hidden articles, muted sources, muted authors, and muted topics, and re-enables personalized recommendations.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Discover")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func mutedRow(icon: String, title: String, target: NotInterestedTarget) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            SettingsIconLabel(icon: icon, verbatimTitle: title)
            Spacer(minLength: DesignTokens.Spacing.sm)
            Button("Remove") {
                withAnimation(.snappy) {
                    store.removeDismissedTarget(target)
                }
            }
            .font(DesignTokens.Typography.subheadlineSemibold)
            .foregroundStyle(DesignTokens.Colors.accent)
            .buttonStyle(.plain)
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button("Remove", role: .destructive) {
                withAnimation(.snappy) {
                    store.removeDismissedTarget(target)
                }
            }
        }
    }

    private func restoreAllHiddenPicks() async {
        guard !isRestoringHiddenPicks else { return }
        isRestoringHiddenPicks = true
        defer { isRestoringHiddenPicks = false }

        store.resetPersonalization()
        let synced = await store.resetDiscoverHiddenPreferences()
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        statusFeedback = synced
            ? String(localized: "Restored hidden picks")
            : String(localized: "Restored hidden picks locally")
    }
}
