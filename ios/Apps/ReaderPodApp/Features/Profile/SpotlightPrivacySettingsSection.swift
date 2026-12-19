import ReaderPodCore
import SwiftUI

/// Native iOS inset-grouped privacy controls for opt-in on-device Core Spotlight indexing
/// (ADR-0051, Issue #51). Strictly keeps both toggles fail-closed (`false`) by default,
/// avoids synchronous `UserDefaults` reads in `body`, and preserves GRDB FTS5 in-app search.
struct SpotlightPrivacySettingsSection: View {
    @Bindable var store: ReaderPodAppStore

    private var spotlightEnabledBinding: Binding<Bool> {
        Binding(
            get: { store.isSpotlightIndexingEnabled },
            set: { newValue in
                let includePrivate = newValue ? store.includePrivateSpotlightContent : false
                store.spotlightPreferenceMutationVersion &+= 1
                store.isSpotlightIndexingEnabled = newValue
                if !newValue {
                    store.includePrivateSpotlightContent = false
                }
                Task { @MainActor in
                    _ = await store.setSpotlightPrivacySettings(
                        enabled: newValue,
                        includePrivateContent: includePrivate
                    )
                }
            }
        )
    }

    private var includePrivateContentBinding: Binding<Bool> {
        Binding(
            get: { store.includePrivateSpotlightContent },
            set: { newValue in
                store.spotlightPreferenceMutationVersion &+= 1
                store.includePrivateSpotlightContent = newValue
                let enabled = store.isSpotlightIndexingEnabled
                Task { @MainActor in
                    _ = await store.setSpotlightPrivacySettings(
                        enabled: enabled,
                        includePrivateContent: newValue
                    )
                }
            }
        )
    }

    var body: some View {
        Section {
            Toggle(isOn: spotlightEnabledBinding) {
                spotlightRowLabel(
                    icon: "magnifyingglass",
                    title: "Index Library in Spotlight"
                )
            }
            .accessibilityIdentifier("settings.spotlight.enabled")

            if store.isSpotlightIndexingEnabled {
                Toggle(isOn: includePrivateContentBinding) {
                    spotlightRowLabel(
                        icon: "envelope.badge.shield.half.filled",
                        title: "Include Private Newsletters & Files",
                        subtitle: "Titles and short excerpts only — never full bodies"
                    )
                }
                .accessibilityIdentifier("settings.spotlight.includePrivate")
            }

            Button {
                Task { @MainActor in
                    _ = await store.clearSpotlightIndex()
                }
            } label: {
                SettingsActionRow(
                    icon: "trash",
                    title: store.isUpdatingSpotlightIndex
                        ? "Updating Spotlight Index…"
                        : "Clear Spotlight Index",
                    subtitle: store.spotlightStatusMessage,
                    isLoading: store.isUpdatingSpotlightIndex,
                    isDestructive: false
                )
            }
            .disabled(store.isUpdatingSpotlightIndex)
            .accessibilityIdentifier("settings.spotlight.clearIndex")
        } header: {
            Text("Spotlight Search")
        } footer: {
            Text("Indexes titles and short excerpts locally on this device only. Paywalled previews, failed imports, and private newsletters stay excluded unless opted in. Signing out or clearing caches removes the Spotlight index while keeping in-app search intact.")
                .accessibilityIdentifier("settings.spotlight.footer")
        }
        .task {
            await store.syncSpotlightPreferencesFromService()
        }
    }

    private func spotlightRowLabel(icon: String, title: LocalizedStringKey, subtitle: LocalizedStringKey? = nil) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Image(systemName: icon)
                .font(DesignTokens.Typography.body)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .frame(width: 24, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)

                if let subtitle {
                    Text(subtitle)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
            }
        }
    }
}
