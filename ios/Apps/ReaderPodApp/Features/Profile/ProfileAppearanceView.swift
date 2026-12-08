import ClerkKit
import ReaderPodCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 13 · Language & Audio Settings

struct LanguageAudioSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @AppStorage("readerpod.reader.defaultMode") private var defaultReaderModeRaw: String = ReaderLanguageMode.original.rawValue
    @AppStorage("readerpod.audio.voice") private var selectedVoice: String = TTSVoiceCatalog.defaultVoice(forLanguageCode: "en").displayName
    @State private var selectedPlaybackRate: Double = 1.0

    private var availableVoices: [String] {
        AudioPlayerController.availableVoices
    }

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
            if availableVoices.contains(selectedVoice) {
                if store.audioPlayer.selectedVoiceName != selectedVoice {
                    store.audioPlayer.selectVoice(selectedVoice)
                }
            } else {
                selectedVoice = store.audioPlayer.selectedVoiceName
            }
        }
        .onChange(of: selectedVoice) { _, newValue in
            if store.audioPlayer.selectedVoiceName != newValue {
                store.audioPlayer.selectVoice(newValue)
            }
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

func formatPlaybackSpeed(_ rate: Double) -> String {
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
    @State private var appIconErrorMessage: String? = nil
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
        let title: String
        let alternateIconName: String?
    }

    private let lightSwatches: [InterfaceSwatch] = [
        InterfaceSwatch(id: "white", label: "White", fill: Color.white, textColor: Color(red: 0.12, green: 0.12, blue: 0.14), readerTheme: .light),
        InterfaceSwatch(id: "sepia", label: "Sepia", fill: Color(red: 0.92, green: 0.88, blue: 0.81), textColor: Color(red: 0.22, green: 0.17, blue: 0.12), readerTheme: .sepia),
        InterfaceSwatch(id: "dawn", label: "Dawn", fill: Color(red: 0.95, green: 0.92, blue: 0.89), textColor: Color(red: 0.20, green: 0.16, blue: 0.14), readerTheme: .dawn),
        InterfaceSwatch(id: "paper", label: "Paper", fill: Color(red: 0.88, green: 0.88, blue: 0.89), textColor: Color(red: 0.14, green: 0.14, blue: 0.16), readerTheme: .paper)
    ]

    private let darkSwatches: [InterfaceSwatch] = [
        InterfaceSwatch(id: "carbon", label: "Carbon", fill: Color(red: 0.19, green: 0.19, blue: 0.21), textColor: .white, readerTheme: .carbon),
        InterfaceSwatch(id: "black", label: "Black", fill: Color(red: 0.05, green: 0.05, blue: 0.06), textColor: .white, readerTheme: .pureBlack),
        InterfaceSwatch(id: "winter", label: "Winter", fill: Color(red: 0.14, green: 0.17, blue: 0.25), textColor: .white, readerTheme: .winter),
        InterfaceSwatch(id: "forest", label: "Forest", fill: Color(red: 0.13, green: 0.17, blue: 0.14), textColor: .white, readerTheme: .forest)
    ]

    private let appIcons: [AppIconChoice] = [
        AppIconChoice(id: "classic", title: "Default", alternateIconName: nil)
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
                                    selectedThemeMode = "dark"
                                } else {
                                    lightInterfaceColor = swatch.id
                                    selectedThemeMode = "light"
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
                                                isSelected
                                                    ? Color.blue
                                                    : (isEffectiveDark ? Color.white.opacity(0.20) : Color.primary.opacity(0.12)),
                                                lineWidth: isSelected ? 2 : 1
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

                // Bottom: Bundled App Icon card (only shown when multiple alternate icons are available)
                if appIcons.count > 1 {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("App Icon")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)

                        HStack(spacing: 16) {
                            ForEach(appIcons) { icon in
                                let isSelected = selectedAppIcon == icon.id
                                Button {
                                    applyAlternateAppIcon(icon)
                                } label: {
                                    HStack(spacing: 14) {
                                        AppIconTilePreview(isSelected: isSelected)

                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(icon.title)
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Text("ReaderPod standard icon")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }

                                        Spacer()

                                        if isSelected {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.title3)
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("\(icon.title) App Icon")
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                        .padding(16)
                        .background(
                            Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                        )
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(forcedColorScheme)
        .alert("Unable to Change App Icon", isPresented: Binding(
            get: { appIconErrorMessage != nil },
            set: { if !$0 { appIconErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { appIconErrorMessage = nil }
        } message: {
            Text(appIconErrorMessage ?? "")
        }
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

    private func applyAlternateAppIcon(_ icon: AppIconChoice) {
        guard UIApplication.shared.supportsAlternateIcons else {
            selectedAppIcon = "classic"
            return
        }
        guard UIApplication.shared.alternateIconName != icon.alternateIconName else {
            selectedAppIcon = icon.id
            return
        }
        Task { @MainActor in
            do {
                try await UIApplication.shared.setAlternateIconName(icon.alternateIconName)
                selectedAppIcon = icon.id
            } catch {
                appIconErrorMessage = error.localizedDescription
            }
        }
    }
}

struct ThemeModePreviewCard: View {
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
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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

struct DiagonalBottomRightTriangle: Shape {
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
    let isSelected: Bool

    var body: some View {
        Image("BrandAppIcon")
            .resizable()
            .scaledToFit()
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .shadow(color: Color.black.opacity(0.16), radius: 8, x: 0, y: 4)
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(isSelected ? Color.blue : Color.primary.opacity(0.08), lineWidth: isSelected ? 2.5 : 0.75)
            )
    }
}

