import ReaderPodCore
import SwiftUI

// MARK: - Multi-Language Feed Discovery Picker Sheet

/// Native multi-select language sheet for RSS & RSSHub discovery.
/// Allows toggling "All Languages", picking any combination of 12 primary languages (with live feed
/// counts), or adding any ISO-639 language via a searchable picker.
public struct FeedLanguagesPickerSheet: View {
    @Bindable var preferences: LanguagePreferences
    @Bindable var directory: FeedDirectoryService

    @Environment(\.dismiss) private var dismiss
    @State private var isShowingAllISOLanguages: Bool = false

    public init(
        preferences: LanguagePreferences = .shared,
        directory: FeedDirectoryService = .shared
    ) {
        self.preferences = preferences
        self.directory = directory
    }

    private var customSelectedLanguages: [String] {
        let primarySet = Set(LanguagePreferences.primaryFeedDiscoveryLanguages)
        return preferences.feedDiscoveryLanguages.filter { !primarySet.contains($0) }
    }

    private var allLanguagesBinding: Binding<Bool> {
        Binding(
            get: { preferences.feedDiscoveryShowAllLanguages },
            set: { newValue in
                preferences.feedDiscoveryShowAllLanguages = newValue
            }
        )
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(isOn: allLanguagesBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("All Languages")
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                            Text("Show feeds across every available language")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                        }
                    }
                    .accessibilityIdentifier("feedLanguages.allToggle")
                }

                Section {
                    ForEach(LanguagePreferences.primaryFeedDiscoveryLanguages, id: \.self) { code in
                        languageRow(code: code)
                    }
                } header: {
                    Text("Feed Languages")
                } footer: {
                    Text("Select one or more languages to personalize Trending feeds and categories.")
                }

                if !customSelectedLanguages.isEmpty {
                    Section("Other Selected Languages") {
                        ForEach(customSelectedLanguages, id: \.self) { code in
                            languageRow(code: code)
                        }
                    }
                }

                Section {
                    Button {
                        isShowingAllISOLanguages = true
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: "plus.circle")
                                .foregroundStyle(DesignTokens.Colors.accent)
                            Text("Add Other Language…")
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.accent)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(DesignTokens.Typography.caption.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("feedLanguages.addOtherButton")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Feed Languages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("feedLanguages.doneButton")
                }
            }
            .navigationDestination(isPresented: $isShowingAllISOLanguages) {
                OtherISOLanguagePickerView(preferences: preferences)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func languageRow(code: String) -> some View {
        let isSelected = !preferences.feedDiscoveryShowAllLanguages
            && preferences.feedDiscoveryLanguages.contains(code)
        let feedCount = directory.feedCount(forLanguageCode: code)
        let nativeName = LanguagePreferences.displayName(for: code)
        let localizedName = Locale.current.localizedString(forIdentifier: code)

        return Button {
            preferences.toggleFeedDiscoveryLanguage(code)
        } label: {
            HStack(spacing: DesignTokens.Spacing.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(nativeName)
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                    if let localizedName,
                       !localizedName.isEmpty,
                       localizedName.caseInsensitiveCompare(nativeName) != .orderedSame {
                        Text(localizedName.localizedCapitalized)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                }

                Spacer(minLength: DesignTokens.Spacing.sm)

                if feedCount > 0 {
                    Text("\(feedCount)")
                        .font(DesignTokens.Typography.footnote.monospacedDigit())
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(isSelected ? DesignTokens.Colors.accent : DesignTokens.Colors.textSecondary.opacity(0.45))
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(nativeName), \(feedCount) feeds")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("feedLanguages.row.\(code)")
    }
}

// MARK: - Searchable ISO-639 Language Picker

private struct OtherISOLanguagePickerView: View {
    @Bindable var preferences: LanguagePreferences
    @Environment(\.dismiss) private var dismiss
    @State private var searchText: String = ""

    private struct ISOLanguageOption: Identifiable, Hashable {
        let code: String
        let nativeName: String
        let localizedName: String

        var id: String { code }
    }

    private static let allISOOptions: [ISOLanguageOption] = {
        let primarySet = Set(LanguagePreferences.primaryFeedDiscoveryLanguages)
        var seen = Set<String>()
        var options: [ISOLanguageOption] = []
        for langCode in Locale.LanguageCode.isoLanguageCodes {
            let raw = langCode.identifier
            let normalized = LanguagePreferences.normalizeLanguageCode(raw)
            guard normalized.count >= 2,
                  !primarySet.contains(normalized),
                  seen.insert(normalized).inserted else {
                continue
            }
            let localized = Locale.current.localizedString(forLanguageCode: normalized) ?? normalized.uppercased()
            let native = Locale(identifier: normalized).localizedString(forLanguageCode: normalized) ?? localized
            options.append(
                ISOLanguageOption(
                    code: normalized,
                    nativeName: native.localizedCapitalized,
                    localizedName: localized.localizedCapitalized
                )
            )
        }
        return options.sorted {
            $0.localizedName.localizedCaseInsensitiveCompare($1.localizedName) == .orderedAscending
        }
    }()

    private var filteredOptions: [ISOLanguageOption] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return Self.allISOOptions }
        return Self.allISOOptions.filter {
            $0.code.lowercased().contains(needle)
                || $0.nativeName.lowercased().contains(needle)
                || $0.localizedName.lowercased().contains(needle)
        }
    }

    var body: some View {
        List {
            ForEach(filteredOptions) { option in
                let isSelected = !preferences.feedDiscoveryShowAllLanguages
                    && preferences.feedDiscoveryLanguages.contains(option.code)
                Button {
                    preferences.addFeedDiscoveryLanguage(option.code)
                    dismiss()
                } label: {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.localizedName)
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                            if option.nativeName.caseInsensitiveCompare(option.localizedName) != .orderedSame {
                                Text("\(option.nativeName) · \(option.code)")
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                            } else {
                                Text(option.code)
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                            }
                        }
                        Spacer()
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                                .foregroundStyle(DesignTokens.Colors.accent)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .listStyle(.plain)
        .navigationTitle("Add Language")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search language or ISO code"
        )
    }
}
