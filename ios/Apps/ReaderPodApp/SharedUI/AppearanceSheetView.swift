import SwiftUI

/// Reader Appearance Sheet — strictly aligned with Apple iOS 26 HIG (matte surfaces inside modal sheets,
/// no Liquid Glass inside content controls). Typography and layout options:
/// - Flat matte `System | Light | Dark` segmented control
/// - 4-column `Aa` theme swatch card (`White`/`Sepia`/`Dawn`/`Paper` or `Carbon`/`Black`/`Winter`/`Forest`)
/// - Grouped matte card for Font (pushes 12-font real-typeface picker), Text Size, Line Spacing, and Margins
public struct AppearanceSheetView: View {
    @Binding var settings: ReaderAppearanceSettings
    @Binding var searchQuery: String
    public let includesChineseScript: Bool
    public let onActivateSearch: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.dismiss) private var dismiss
    @AppStorage("readerpod.reader.themeExplicitOverride") private var hasExplicitThemeOverride: Bool = false
    @State private var isShowingFontPicker: Bool = false

    public init(
        settings: Binding<ReaderAppearanceSettings>,
        searchQuery: Binding<String> = .constant(""),
        includesChineseScript: Bool = false,
        onActivateSearch: @escaping () -> Void = {}
    ) {
        self._settings = settings
        self._searchQuery = searchQuery
        self.includesChineseScript = includesChineseScript
        self.onActivateSearch = onActivateSearch
    }

    private enum AppearanceModeOption: String, CaseIterable, Identifiable {
        case matchSystem = "System"
        case light = "Light"
        case dark = "Dark"

        var id: String { rawValue }

        var label: String {
            switch self {
            case .matchSystem: return String(localized: "System")
            case .light: return String(localized: "Light")
            case .dark: return String(localized: "Dark")
            }
        }
    }

    private var currentModeOption: AppearanceModeOption {
        if settings.theme == .matchSystem { return .matchSystem }
        return settings.theme.isDarkSwatch ? .dark : .light
    }

    private var isShowingDarkSwatches: Bool {
        switch currentModeOption {
        case .matchSystem: return systemColorScheme == .dark
        case .light: return false
        case .dark: return true
        }
    }

    private var activeSwatches: [ReaderTheme] {
        isShowingDarkSwatches ? ReaderTheme.darkSwatches : ReaderTheme.lightSwatches
    }

    private var resolvedSelectedSwatch: ReaderTheme {
        if settings.theme == .matchSystem {
            return systemColorScheme == .dark ? .carbon : .light
        }
        if settings.theme == .dark { return .carbon }
        return settings.theme
    }

    private var sheetBackground: Color {
        Color(uiColor: .systemGroupedBackground)
    }

    private var cardSurface: Color {
        Color(uiColor: .secondarySystemGroupedBackground)
    }

    private var pillSurface: Color {
        Color(uiColor: .tertiarySystemFill)
    }

    private var showsChineseFontOption: Bool {
        includesChineseScript
            || LanguagePreferences.shared.preferredReadingLanguage == .zhHans
            || ReaderPodAppStore.current?.languagePreferences.preferredReadLanguage == .zhHans
            || Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
            || settings.chineseFontFamily != .notoSerifSC
    }

    private var fontSummaryText: String {
        settings.fontPairingSummary(includeChinese: showsChineseFontOption)
    }

    private var marginsLabel: String {
        switch settings.marginWidth {
        case .compact: return String(localized: "Narrow")
        case .standard: return String(localized: "Standard")
        case .wide: return String(localized: "Wide")
        }
    }

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 16) {
                    modeSegmentedControl

                    // 4-Column Aa Theme Swatch Container
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            ForEach(activeSwatches) { theme in
                                swatchTile(theme)
                            }
                        }
                        .padding(10)
                        .background(cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                        if hasExplicitThemeOverride {
                            Button {
                                hasExplicitThemeOverride = false
                                UserDefaults.standard.set(false, forKey: "readerpod.reader.themeExplicitOverride")
                                settings.theme = resolveAppConfiguredTheme()
                            } label: {
                                Label("Match App Theme", systemImage: "circle.lefthalf.filled")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("reader.appearance.matchAppTheme")
                        }
                    }

                    // Grouped Typography Card (Font, Text Size, Line Spacing, Margins)
                    VStack(spacing: 0) {
                        Button {
                            isShowingFontPicker = true
                        } label: {
                            HStack {
                                Text("Font")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(settings.pairedBodyAttributed(fontSummaryText, size: 15))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Font: \(fontSummaryText)")

                        Divider().padding(.leading, 16)

                        // Text Size Row
                        HStack {
                            HStack(spacing: 6) {
                                Text("Text Size")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text("\(Int(settings.fontSize))pt")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            pairedCapsuleStepper(
                                canDecrease: settings.fontSize > 14,
                                canIncrease: settings.fontSize < 28,
                                decreaseLabel: "Decrease text size",
                                increaseLabel: "Increase text size",
                                onDecrease: { settings.fontSize = max(14, settings.fontSize - 1) },
                                onIncrease: { settings.fontSize = min(28, settings.fontSize + 1) },
                                leftContent: {
                                    Text(verbatim: "A")
                                        .font(.system(size: 13, weight: .medium))
                                },
                                rightContent: {
                                    Text(verbatim: "A")
                                        .font(.system(size: 18, weight: .semibold))
                                }
                            )
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 52)

                        Divider().padding(.leading, 16)

                        // Line Spacing Row
                        HStack {
                            HStack(spacing: 6) {
                                Text("Line Spacing")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text("\(Int(settings.lineSpacing))pt")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            pairedCapsuleStepper(
                                canDecrease: settings.lineSpacing > 2,
                                canIncrease: settings.lineSpacing < 16,
                                decreaseLabel: "Decrease line spacing",
                                increaseLabel: "Increase line spacing",
                                onDecrease: { settings.lineSpacing = max(2, settings.lineSpacing - 1) },
                                onIncrease: { settings.lineSpacing = min(16, settings.lineSpacing + 1) },
                                leftContent: {
                                    Image(systemName: "minus")
                                        .font(.system(size: 14, weight: .medium))
                                },
                                rightContent: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 14, weight: .medium))
                                }
                            )
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 52)

                        Divider().padding(.leading, 16)

                        // Margins Row
                        HStack {
                            HStack(spacing: 6) {
                                Text("Margins")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text(marginsLabel)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            pairedCapsuleStepper(
                                canDecrease: settings.marginWidth != .compact,
                                canIncrease: settings.marginWidth != .wide,
                                decreaseLabel: "Narrower margins",
                                increaseLabel: "Wider margins",
                                onDecrease: {
                                    if settings.marginWidth == .wide {
                                        settings.marginWidth = .standard
                                    } else if settings.marginWidth == .standard {
                                        settings.marginWidth = .compact
                                    }
                                },
                                onIncrease: {
                                    if settings.marginWidth == .compact {
                                        settings.marginWidth = .standard
                                    } else if settings.marginWidth == .standard {
                                        settings.marginWidth = .wide
                                    }
                                },
                                leftContent: {
                                    Image(systemName: "minus")
                                        .font(.system(size: 14, weight: .medium))
                                },
                                rightContent: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 14, weight: .medium))
                                }
                            )
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 52)
                    }
                    .background(cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                    if settings != ReaderAppearanceSettings() || hasExplicitThemeOverride {
                        Button("Reset to Defaults") {
                            hasExplicitThemeOverride = false
                            UserDefaults.standard.set(false, forKey: "readerpod.reader.themeExplicitOverride")
                            settings = ReaderAppearanceSettings()
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(sheetBackground.ignoresSafeArea())
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .navigationDestination(isPresented: $isShowingFontPicker) {
                FontPickerListView(
                    settings: $settings,
                    showChineseScript: showsChineseFontOption,
                    sheetBackground: sheetBackground,
                    cardSurface: cardSurface
                )
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .presentationBackground(sheetBackground)
        .sensoryFeedback(.selection, trigger: settings.theme)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.75), trigger: settings.fontSize)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.75), trigger: settings.lineSpacing)
        .sensoryFeedback(.selection, trigger: settings.marginWidth)
        .sensoryFeedback(.selection, trigger: settings.fontFamily)
        .sensoryFeedback(.selection, trigger: settings.chineseFontFamily)
        .onChange(of: settings) { _, newValue in
            persistAppearance(newValue)
        }
        .preferredColorScheme(
            currentModeOption == .matchSystem
                ? nil
                : (isShowingDarkSwatches ? .dark : .light)
        )
    }

    // MARK: - Persistence & Subviews

    private func persistAppearance(_ value: ReaderAppearanceSettings) {
        let defaults = UserDefaults.standard
        defaults.set(value.theme.rawValue, forKey: "readerpod.reader.theme")
        defaults.set(value.theme.rawValue, forKey: "readerpod.appearance.readerTheme")
        defaults.set(value.fontFamily.rawValue, forKey: "readerpod.reader.fontFamily")
        defaults.set(value.chineseFontFamily.rawValue, forKey: "readerpod.reader.chineseFontFamily")
        defaults.set(value.fontSize, forKey: "readerpod.reader.fontSize")
        defaults.set(value.lineSpacing, forKey: "readerpod.reader.lineSpacing")
        defaults.set(value.marginWidth.rawValue, forKey: "readerpod.reader.marginWidth")
    }

    private var modeSelectionBinding: Binding<AppearanceModeOption> {
        Binding(
            get: { currentModeOption },
            set: { option in
                switch option {
                case .matchSystem:
                    hasExplicitThemeOverride = false
                    UserDefaults.standard.set(false, forKey: "readerpod.reader.themeExplicitOverride")
                    settings.theme = .matchSystem
                case .light:
                    hasExplicitThemeOverride = true
                    UserDefaults.standard.set(true, forKey: "readerpod.reader.themeExplicitOverride")
                    if settings.theme.isDarkSwatch || settings.theme == .matchSystem {
                        settings.theme = .light
                    }
                case .dark:
                    hasExplicitThemeOverride = true
                    UserDefaults.standard.set(true, forKey: "readerpod.reader.themeExplicitOverride")
                    if !settings.theme.isDarkSwatch || settings.theme == .matchSystem {
                        settings.theme = .carbon
                    }
                }
            }
        )
    }

    private func resolveAppConfiguredTheme() -> ReaderTheme {
        let defaults = UserDefaults.standard
        let appTheme = defaults.string(forKey: "readerpod.appearance.appTheme") ?? "system"
        let isDark: Bool
        switch appTheme {
        case "dark": isDark = true
        case "light": isDark = false
        default: isDark = (systemColorScheme == .dark)
        }
        if isDark {
            switch defaults.string(forKey: "readerpod.appearance.darkInterfaceColor") ?? "carbon" {
            case "black": return .pureBlack
            case "winter": return .winter
            case "forest": return .forest
            default: return .carbon
            }
        }
        switch defaults.string(forKey: "readerpod.appearance.lightInterfaceColor") ?? "white" {
        case "sepia": return .sepia
        case "dawn": return .dawn
        case "paper": return .paper
        default: return .light
        }
    }

    private var modeSegmentedControl: some View {
        Picker("Theme Mode", selection: modeSelectionBinding) {
            ForEach(AppearanceModeOption.allCases) { option in
                Text(option.label).tag(option)
            }
        }
        .pickerStyle(.segmented)
    }

    private func swatchTile(_ theme: ReaderTheme) -> some View {
        let isSelected = resolvedSelectedSwatch == theme
        let tileBG = theme.backgroundColor(for: systemColorScheme)
        let tileText = theme.primaryTextColor(for: systemColorScheme)

        return Button {
            hasExplicitThemeOverride = true
            UserDefaults.standard.set(true, forKey: "readerpod.reader.themeExplicitOverride")
            settings.theme = theme
        } label: {
            VStack(spacing: 2) {
                Text(verbatim: "Aa")
                    .font(settings.fontFamily.bodyFont(size: 18))
                    .foregroundStyle(tileText)
                Text(theme.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tileText.opacity(0.75))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 60)
            .background(tileBG, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color.primary.opacity(isShowingDarkSwatches ? 0.14 : 0.10),
                        lineWidth: isSelected ? 2 : 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "\(theme.label) theme"))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func pairedCapsuleStepper<Left: View, Right: View>(
        canDecrease: Bool,
        canIncrease: Bool,
        decreaseLabel: LocalizedStringKey,
        increaseLabel: LocalizedStringKey,
        onDecrease: @escaping () -> Void,
        onIncrease: @escaping () -> Void,
        @ViewBuilder leftContent: () -> Left,
        @ViewBuilder rightContent: () -> Right
    ) -> some View {
        HStack(spacing: 0) {
            Button(action: onDecrease) {
                leftContent()
                    .foregroundStyle(canDecrease ? .primary : .tertiary)
                    .frame(minWidth: 48, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canDecrease)
            .accessibilityLabel(decreaseLabel)

            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 0.75, height: 18)

            Button(action: onIncrease) {
                rightContent()
                    .foregroundStyle(canIncrease ? .primary : .tertiary)
                    .frame(minWidth: 48, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canIncrease)
            .accessibilityLabel(increaseLabel)
        }
        .background(pillSurface, in: Capsule())
    }
}

// MARK: - Script-Paired Editorial Font Picker (Live Bilingual Preview + English / 中文 Tabs)

struct FontPickerListView: View {
    private enum ScriptTab: String, CaseIterable, Identifiable {
        case english = "English"
        case chinese = "中文"

        var id: String { rawValue }
    }

    @Binding var settings: ReaderAppearanceSettings
    var showChineseScript: Bool = true
    var initialShowChineseTab: Bool = false
    var sheetBackground: Color = Color(uiColor: .systemGroupedBackground)
    var cardSurface: Color = Color(uiColor: .secondarySystemGroupedBackground)

    @State private var selectedScript: ScriptTab

    init(
        settings: Binding<ReaderAppearanceSettings>,
        showChineseScript: Bool = true,
        initialShowChineseTab: Bool = false,
        sheetBackground: Color = Color(uiColor: .systemGroupedBackground),
        cardSurface: Color = Color(uiColor: .secondarySystemGroupedBackground)
    ) {
        self._settings = settings
        self.showChineseScript = showChineseScript
        self.initialShowChineseTab = initialShowChineseTab
        self.sheetBackground = sheetBackground
        self.cardSurface = cardSurface
        self._selectedScript = State(initialValue: (showChineseScript && initialShowChineseTab) ? .chinese : .english)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                livePreviewCard

                if showChineseScript {
                    Picker("Script", selection: $selectedScript) {
                        ForEach(ScriptTab.allCases) { tab in
                            Text(verbatim: tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("appearance.font.scriptPicker")
                }

                if !showChineseScript || selectedScript == .english {
                    latinFontSection(title: "Serif", fonts: ReaderFontFamily.latinSerifGroup)
                    latinFontSection(title: "Sans-Serif", fonts: ReaderFontFamily.latinSansGroup)
                } else {
                    chineseFontSection
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .background(sheetBackground.ignoresSafeArea())
        .navigationTitle("Font")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: selectedScript)
    }

    private var livePreviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(settings.pairedBodyAttributed(settings.fontPairingSummary(includeChinese: showChineseScript), size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Preview")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.tertiary)
            }

            Text(settings.pairedBodyAttributed("Good typography makes complex ideas feel effortless to read.", size: 17))
                .foregroundStyle(.primary)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)

            if showChineseScript {
                Text(settings.pairedTranslationAttributed("好的排版让思想自然流淌（Typography），中英混排如翻阅精装书。", size: 17))
                    .foregroundStyle(.secondary)
                    .lineSpacing(7)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.accentColor.opacity(0.45))
                            .frame(width: 2)
                    }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("appearance.font.livePreview")
    }

    private func latinFontSection(title: LocalizedStringKey, fonts: [ReaderFontFamily]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 6)

            VStack(spacing: 0) {
                ForEach(Array(fonts.enumerated()), id: \.element.id) { index, font in
                    let isSelected = settings.fontFamily == font
                    Button {
                        settings.fontFamily = font
                    } label: {
                        HStack(spacing: 8) {
                            Text(font.label)
                                .font(font.bodyFont(size: 18))
                                .foregroundStyle(.primary)
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 18)
                        .frame(minHeight: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < fonts.count - 1 {
                        Divider().padding(.leading, 18)
                    }
                }
            }
            .background(cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    private var chineseFontSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Chinese Fonts")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 6)

            VStack(spacing: 0) {
                let fonts = ReaderChineseFontFamily.allCases
                ForEach(Array(fonts.enumerated()), id: \.element.id) { index, font in
                    let isSelected = settings.chineseFontFamily == font
                    Button {
                        settings.chineseFontFamily = font
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(font.label)
                                    .font(font.sampleFont(size: 18))
                                    .foregroundStyle(.primary)
                                Text(font.styleDescriptor)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .frame(minHeight: 56)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < fonts.count - 1 {
                        Divider().padding(.leading, 18)
                    }
                }
            }
            .background(cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }
}
