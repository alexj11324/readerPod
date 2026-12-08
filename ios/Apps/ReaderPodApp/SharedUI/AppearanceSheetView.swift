import SwiftUI

/// Matter / Figma `03F · Editing Appearance` sheet:
/// - Clean neutral sheet background (prevents highlight bleed-through)
/// - Theme mode selector (`Match System` / `Light` / `Dark`) + 4-column equal-width rounded-rect swatch grid
///   (`White`, `Sepia`, `Dawn`, `Paper` in Light; `Carbon`, `Black`, `Winter`, `Forest` in Dark) with 2pt blue active border
/// - Explicit `Brightness` label with primary-tinted slider
/// - Font pill opening Figma's 10-font grouped picker sheet
/// - Consistent icon stepper pills for Font Size, Spacing, and Width
public struct AppearanceSheetView: View {
    @Binding var settings: ReaderAppearanceSettings
    @Binding var searchQuery: String
    public let onActivateSearch: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @State private var isPresentingFontPicker: Bool = false

    public init(
        settings: Binding<ReaderAppearanceSettings>,
        searchQuery: Binding<String> = .constant(""),
        onActivateSearch: @escaping () -> Void = {}
    ) {
        self._settings = settings
        self._searchQuery = searchQuery
        self.onActivateSearch = onActivateSearch
    }

    private enum AppearanceModeOption: String, CaseIterable {
        case matchSystem = "Match System"
        case light = "Light"
        case dark = "Dark"
    }

    private var currentModeOption: AppearanceModeOption {
        if settings.theme == .matchSystem {
            return .matchSystem
        }
        return settings.theme.isDarkSwatch ? .dark : .light
    }

    private var isShowingDarkSwatches: Bool {
        switch currentModeOption {
        case .matchSystem:
            return systemColorScheme == .dark
        case .light:
            return false
        case .dark:
            return true
        }
    }

    private var activeSwatches: [ReaderTheme] {
        isShowingDarkSwatches ? ReaderTheme.darkSwatches : ReaderTheme.lightSwatches
    }

    private var resolvedSelectedSwatch: ReaderTheme {
        if settings.theme == .matchSystem {
            return systemColorScheme == .dark ? .carbon : .light
        }
        if settings.theme == .dark {
            return .carbon
        }
        return settings.theme
    }

    private var sheetBackground: Color {
        isShowingDarkSwatches
            ? Color(red: 0.10, green: 0.10, blue: 0.11)
            : Color(red: 0.96, green: 0.96, blue: 0.97)
    }

    private var controlStroke: Color {
        isShowingDarkSwatches ? Color.white.opacity(0.22) : Color.black.opacity(0.11)
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
            // 1. Theme Mode Row + 4-Column Swatch Grid
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Text("Theme")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 96, alignment: .leading)

                    Menu {
                        Button {
                            settings.theme = .matchSystem
                        } label: {
                            HStack {
                                Text("Match System")
                                if currentModeOption == .matchSystem {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }

                        Button {
                            if settings.theme.isDarkSwatch || settings.theme == .matchSystem {
                                settings.theme = .light
                            }
                        } label: {
                            HStack {
                                Text("Light")
                                if currentModeOption == .light {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }

                        Button {
                            if !settings.theme.isDarkSwatch || settings.theme == .matchSystem {
                                settings.theme = .carbon
                            }
                        } label: {
                            HStack {
                                Text("Dark")
                                if currentModeOption == .dark {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(currentModeOption.rawValue)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 44)
                        .readerPodGlassCapsule(interactive: true)
                    }
                    .accessibilityLabel("Theme mode: \(currentModeOption.rawValue)")
                }

                // 4-Column Equal-Width Rounded-Rect Theme Grid
                HStack(spacing: 8) {
                    ForEach(activeSwatches) { theme in
                        swatchTile(theme)
                    }
                }
            }

            // 2. Brightness Row (Explicit Label + Flanking Sun Icons + Primary-Tinted Slider)
            HStack(spacing: 12) {
                Text("Brightness")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .leading)

                HStack(spacing: 8) {
                    Image(systemName: "sun.min")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    Slider(value: $settings.brightness, in: 0.1...1.0)
                        .tint(.primary)
                        .accessibilityLabel("Brightness")

                    Image(systemName: "sun.max")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }

            Divider()

            // 3. Font Row (Opens 10-Font Grouped Picker Sheet)
            HStack(spacing: 12) {
                Text("Font")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .leading)

                Button {
                    isPresentingFontPicker = true
                } label: {
                    HStack(spacing: 6) {
                        Text(settings.fontFamily.label)
                            .font(settings.fontFamily.bodyFont(size: 16))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .readerPodGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Font family: \(settings.fontFamily.label)")
            }

            // 4. Font Size Row
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Font Size")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("\(Int(settings.fontSize)) pt")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .frame(width: 96, alignment: .leading)

                HStack(spacing: 10) {
                    stepperPill(
                        enabled: settings.fontSize > 14,
                        accessibilityLabel: "Decrease font size"
                    ) {
                        settings.fontSize = max(14, settings.fontSize - 1)
                    } label: {
                        HStack(spacing: 8) {
                            Text("A")
                                .font(.system(size: 14, weight: .medium, design: .serif))
                            Image(systemName: "arrowtriangle.down.fill")
                                .font(.system(size: 7))
                                .foregroundStyle(.secondary)
                        }
                    }

                    stepperPill(
                        enabled: settings.fontSize < 28,
                        accessibilityLabel: "Increase font size"
                    ) {
                        settings.fontSize = min(28, settings.fontSize + 1)
                    } label: {
                        HStack(spacing: 8) {
                            Text("A")
                                .font(.system(size: 19, weight: .medium, design: .serif))
                            Image(systemName: "arrowtriangle.up.fill")
                                .font(.system(size: 7))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // 5. Spacing Row
            HStack(spacing: 12) {
                Text("Spacing")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .leading)

                HStack(spacing: 10) {
                    stepperPill(
                        enabled: settings.lineSpacing > 2,
                        accessibilityLabel: "Decrease line spacing"
                    ) {
                        settings.lineSpacing = max(2, settings.lineSpacing - 1)
                    } label: {
                        HStack(spacing: 8) {
                            VStack(spacing: 2) {
                                Capsule().frame(width: 14, height: 1.5)
                                Capsule().frame(width: 14, height: 1.5)
                                Capsule().frame(width: 14, height: 1.5)
                            }
                            Image(systemName: "arrowtriangle.down.fill")
                                .font(.system(size: 7))
                                .foregroundStyle(.secondary)
                        }
                    }

                    stepperPill(
                        enabled: settings.lineSpacing < 14,
                        accessibilityLabel: "Increase line spacing"
                    ) {
                        settings.lineSpacing = min(14, settings.lineSpacing + 1)
                    } label: {
                        HStack(spacing: 8) {
                            VStack(spacing: 4.5) {
                                Capsule().frame(width: 14, height: 1.5)
                                Capsule().frame(width: 14, height: 1.5)
                                Capsule().frame(width: 14, height: 1.5)
                            }
                            Image(systemName: "arrowtriangle.up.fill")
                                .font(.system(size: 7))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // 6. Width Row (Icon Steppers matching Figma 03F)
            HStack(spacing: 12) {
                Text("Width")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .leading)

                HStack(spacing: 10) {
                    stepperPill(
                        enabled: settings.marginWidth != .wide,
                        accessibilityLabel: "Narrower text width"
                    ) {
                        switch settings.marginWidth {
                        case .compact: settings.marginWidth = .standard
                        case .standard: settings.marginWidth = .wide
                        case .wide: break
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.right.and.line.vertical.and.arrow.left")
                                .font(.system(size: 14, weight: .medium))
                            Image(systemName: "arrowtriangle.down.fill")
                                .font(.system(size: 7))
                                .foregroundStyle(.secondary)
                        }
                    }

                    stepperPill(
                        enabled: settings.marginWidth != .compact,
                        accessibilityLabel: "Wider text width"
                    ) {
                        switch settings.marginWidth {
                        case .wide: settings.marginWidth = .standard
                        case .standard: settings.marginWidth = .compact
                        case .compact: break
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.left.and.line.vertical.and.arrow.right")
                                .font(.system(size: 14, weight: .medium))
                            Image(systemName: "arrowtriangle.up.fill")
                                .font(.system(size: 7))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(sheetBackground.ignoresSafeArea())
        .preferredColorScheme(isShowingDarkSwatches ? .dark : .light)
        .presentationDetents([.height(450), .medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(sheetBackground)
        .sheet(isPresented: $isPresentingFontPicker) {
            FontPickerSheetView(
                selectedFont: $settings.fontFamily,
                isDark: isShowingDarkSwatches
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private func swatchTile(_ theme: ReaderTheme) -> some View {
        let isSelected = resolvedSelectedSwatch == theme
        let tileBackground: Color = theme == .carbon
            ? Color(red: 0.21, green: 0.21, blue: 0.23)
            : theme.backgroundColor(for: systemColorScheme)
        return Button {
            settings.theme = theme
        } label: {
            Text(theme.label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .background(
                    tileBackground,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            isSelected ? Color.accentColor : controlStroke,
                            lineWidth: isSelected ? 2 : 0.75
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(theme.label) theme")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func stepperPill<Content: View>(
        enabled: Bool,
        accessibilityLabel: String,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Content
    ) -> some View {
        Button(action: action) {
            label()
                .foregroundStyle(enabled ? Color.primary : Color.secondary.opacity(0.4))
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .readerPodGlassCapsule(interactive: enabled)
                .opacity(enabled ? 1.0 : 0.5)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(accessibilityLabel)
    }
}

// MARK: - 10-Font Grouped Picker Sheet (Figma `03F` 32:2871–32:2955)

private struct FontPickerSheetView: View {
    @Binding var selectedFont: ReaderFontFamily
    let isDark: Bool

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                fontSection(title: "Serif", fonts: ReaderFontFamily.serifGroup)
                fontSection(title: "Sans-Serif", fonts: ReaderFontFamily.sansGroup)
                fontSection(title: "Accessibility", fonts: ReaderFontFamily.accessibilityGroup)
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Font")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(isDark ? .dark : .light)
    }

    private func fontSection(title: String, fonts: [ReaderFontFamily]) -> some View {
        Section(title) {
            ForEach(fonts) { font in
                Button {
                    selectedFont = font
                    dismiss()
                } label: {
                    HStack {
                        Text(font.label)
                            .font(font.bodyFont(size: 17))
                            .foregroundStyle(.primary)
                        Spacer()
                        if selectedFont == font {
                            Image(systemName: "checkmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

#Preview {
    AppearanceSheetView(
        settings: .constant(ReaderAppearanceSettings())
    )
}
