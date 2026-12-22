import ReaderPodCore
import SwiftUI

// MARK: - Multi-Language Feed Discovery Picker Sheet

/// Native multi-select language sheet for RSS & RSSHub discovery.
/// Allows toggling "All Languages", picking any combination of preferred and available
/// feed languages, or adding any ISO-639 language via a searchable picker.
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

    private nonisolated static func normalizedDiscoveryCode(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed
                  .replacingOccurrences(of: "_", with: "-")
                  .split(separator: "-")
                  .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                  .filter({ !$0.isEmpty })
                  .isEmpty else {
            return nil
        }
        let normalized = LanguagePreferences.normalizeLanguageCode(trimmed)
        guard !normalized.isEmpty, normalized != "und" else { return nil }
        return normalized
    }

    /// Orders primary feed languages for the picker sheet:
    /// 1. Device preferred and default languages (normalized & deduplicated) always stay at the top,
    ///    even when the directory currently has zero feeds for them.
    /// 2. Remaining non-`"und"` directory languages with `count > 0`, sorted by count descending
    ///    then code ascending.
    public nonisolated static func orderedPrimaryLanguages(
        availableLanguages: [FeedDirectoryLanguageCountDTO],
        preferredLanguages: [String] = Locale.preferredLanguages,
        defaultLanguages: [String] = LanguagePreferences.defaultFeedDiscoveryLanguages()
    ) -> [String] {
        var countsByCode: [String: Int] = [:]
        for entry in availableLanguages where entry.count > 0 {
            guard let normalized = Self.normalizedDiscoveryCode(from: entry.code) else { continue }
            countsByCode[normalized] = max(countsByCode[normalized] ?? 0, entry.count)
        }

        let prioritized = LanguagePreferences.sanitizeDiscoveryLanguages(
            (preferredLanguages + defaultLanguages).compactMap(Self.normalizedDiscoveryCode(from:))
        )
        let seen = Set(prioritized)
        let remaining = countsByCode
            .filter { !seen.contains($0.key) }
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .map(\.key)
        return prioritized + remaining
    }

    /// VoiceOver label for a language row: uses the native display name (plus localized name
    /// when distinct), never exposing internal directory counts.
    public nonisolated static func languageRowAccessibilityLabel(
        code: String,
        locale: Locale = .current
    ) -> String {
        let nativeName = LanguagePreferences.displayName(for: code)
        if let localizedName = locale.localizedString(forIdentifier: code),
           !localizedName.isEmpty,
           localizedName.caseInsensitiveCompare(nativeName) != .orderedSame {
            return "\(nativeName), \(localizedName.localizedCapitalized)"
        }
        return nativeName
    }

    /// Primary feed languages surfacing device preferred/default languages first,
    /// followed by remaining directory languages ordered by live feed count.
    private var primaryLanguages: [String] {
        Self.orderedPrimaryLanguages(
            availableLanguages: directory.availableLanguages,
            preferredLanguages: Locale.preferredLanguages,
            defaultLanguages: LanguagePreferences.defaultFeedDiscoveryLanguages()
        )
    }

    private var customSelectedLanguages: [String] {
        let primarySet = Set(primaryLanguages)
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
                    ForEach(primaryLanguages, id: \.self) { code in
                        languageRow(code: code)
                    }
                } header: {
                    Text("Feed Languages")
                } footer: {
                    Text("Select one or more languages to personalize Popular feeds and categories.")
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
                OtherISOLanguagePickerView(
                    preferences: preferences,
                    excludedLanguages: Set(primaryLanguages)
                )
            }
            .task {
                if directory.availableLanguages.isEmpty {
                    await directory.loadDirectoryIfNeeded(languages: preferences.activeFeedDiscoveryFilterCodes)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func languageRow(code: String) -> some View {
        let isSelected = !preferences.feedDiscoveryShowAllLanguages
            && preferences.feedDiscoveryLanguages.contains(code)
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

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(isSelected ? DesignTokens.Colors.accent : DesignTokens.Colors.textSecondary.opacity(0.45))
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.languageRowAccessibilityLabel(code: code))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("feedLanguages.row.\(code)")
    }
}

// MARK: - Searchable ISO-639 Language Picker

private struct OtherISOLanguagePickerView: View {
    @Bindable var preferences: LanguagePreferences
    let excludedLanguages: Set<String>

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var searchText: String = ""
    @State private var isoOptions: [ISOLanguageOption] = []

    private struct ISOLanguageOption: Identifiable, Hashable {
        let code: String
        let nativeName: String
        let localizedName: String

        var id: String { code }
    }

    private static func buildISOOptions(
        for locale: Locale,
        excluding excludedLanguages: Set<String>
    ) -> [ISOLanguageOption] {
        var seen = Set<String>()
        var options: [ISOLanguageOption] = []
        for langCode in Locale.LanguageCode.isoLanguageCodes {
            let raw = langCode.identifier
            let normalized = LanguagePreferences.normalizeLanguageCode(raw)
            guard normalized.count >= 2,
                  !excludedLanguages.contains(normalized),
                  seen.insert(normalized).inserted else {
                continue
            }
            let localized = locale.localizedString(forIdentifier: normalized)
                ?? locale.localizedString(forLanguageCode: normalized)
                ?? normalized.uppercased()
            let native = LanguagePreferences.displayName(for: normalized)
            options.append(
                ISOLanguageOption(
                    code: normalized,
                    nativeName: native,
                    localizedName: localized.localizedCapitalized
                )
            )
        }
        return options.sorted {
            $0.localizedName.localizedCaseInsensitiveCompare($1.localizedName) == .orderedAscending
        }
    }

    private var optionsReloadKey: String {
        "\(locale.identifier)|\(excludedLanguages.sorted().joined(separator: ","))"
    }

    private var activeOptions: [ISOLanguageOption] {
        isoOptions.isEmpty
            ? Self.buildISOOptions(for: locale, excluding: excludedLanguages)
            : isoOptions
    }

    private var filteredOptions: [ISOLanguageOption] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return activeOptions }
        return activeOptions.filter {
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
                                Text(verbatim: "\(option.nativeName) · \(option.code)")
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
        .task(id: optionsReloadKey) {
            isoOptions = Self.buildISOOptions(for: locale, excluding: excludedLanguages)
        }
    }
}
