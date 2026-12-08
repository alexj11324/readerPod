import SwiftUI

/// Reader Appearance Sheet — strictly aligned with Apple iOS 26 HIG (matte surfaces inside modal sheets,
/// zero Liquid Glass inside content controls) and Matter-level editorial typography craft:
/// - Flat matte `Auto | Light | Dark` segmented control
/// - 4-column `Aa` theme swatch card (`White`/`Sepia`/`Dawn`/`Paper` or `Carbon`/`Black`/`Winter`/`Forest`)
/// - Brightness slider
/// - Grouped matte card for Font (pushes 12-font real-typeface picker), Size, Line spacing, and Margins
public struct AppearanceSheetView: View {
    @Binding var settings: ReaderAppearanceSettings
    @Binding var searchQuery: String
    public let onActivateSearch: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var isShowingFontPicker: Bool = false

    public init(
        settings: Binding<ReaderAppearanceSettings>,
        searchQuery: Binding<String> = .constant(""),
        onActivateSearch: @escaping () -> Void = {}
    ) {
        self._settings = settings
        self._searchQuery = searchQuery
        self.onActivateSearch = onActivateSearch
    }

    private enum AppearanceModeOption: String, CaseIterable, Identifiable {
        case matchSystem = "Auto"
        case light = "Light"
        case dark = "Dark"

        var id: String { rawValue }

        var systemImage: String {
            switch self {
            case .matchSystem: return "circle.lefthalf.filled"
            case .light: return "sun.max"
            case .dark: return "moon"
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
        isShowingDarkSwatches
            ? Color(red: 0.11, green: 0.11, blue: 0.12)
            : Color(red: 0.95, green: 0.95, blue: 0.96)
    }

    private var cardSurface: Color {
        isShowingDarkSwatches
            ? Color(red: 0.16, green: 0.16, blue: 0.18)
            : Color(uiColor: .systemBackground)
    }

    private var pillSurface: Color {
        isShowingDarkSwatches
            ? Color.white.opacity(0.10)
            : Color.black.opacity(0.06)
    }

    private var activeSegmentSurface: Color {
        isShowingDarkSwatches
            ? Color.white.opacity(0.18)
            : Color(uiColor: .systemBackground)
    }

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 16) {
                    modeSegmentedControl

                    // 4-Column Aa Theme Swatch Container
                    HStack(spacing: 8) {
                        ForEach(activeSwatches) { theme in
                            swatchTile(theme)
                        }
                    }
                    .padding(10)
                    .background(cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                    // Brightness Slider Row
                    HStack(spacing: 10) {
                        Image(systemName: "sun.min")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)

                        Slider(value: $settings.brightness, in: 0.1...1.0)
                            .tint(.primary)
                            .accessibilityLabel("Brightness")

                        Image(systemName: "sun.max")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 4)

                    // Grouped Typography Card (Font, Size, Line spacing, Margins)
                    VStack(spacing: 0) {
                        Button {
                            isShowingFontPicker = true
                        } label: {
                            HStack {
                                Text("Font")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(settings.fontFamily.label)
                                    .font(settings.fontFamily.bodyFont(size: 16))
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Font: \(settings.fontFamily.label)")

                        Divider().padding(.leading, 16)

                        // Size Row
                        HStack {
                            HStack(spacing: 6) {
                                Text("Size")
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
                                decreaseLabel: "Decrease font size",
                                increaseLabel: "Increase font size",
                                onDecrease: { settings.fontSize = max(14, settings.fontSize - 1) },
                                onIncrease: { settings.fontSize = min(28, settings.fontSize + 1) },
                                leftContent: {
                                    Text("A")
                                        .font(.system(size: 13, weight: .medium))
                                },
                                rightContent: {
                                    Text("A")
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
                                Text("Line spacing")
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
                                Text(settings.marginWidth.label)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            pairedCapsuleStepper(
                                canDecrease: settings.marginWidth != .wide,
                                canIncrease: settings.marginWidth != .compact,
                                decreaseLabel: "Narrower text column",
                                increaseLabel: "Wider text column",
                                onDecrease: {
                                    if settings.marginWidth == .compact {
                                        settings.marginWidth = .standard
                                    } else if settings.marginWidth == .standard {
                                        settings.marginWidth = .wide
                                    }
                                },
                                onIncrease: {
                                    if settings.marginWidth == .wide {
                                        settings.marginWidth = .standard
                                    } else if settings.marginWidth == .standard {
                                        settings.marginWidth = .compact
                                    }
                                },
                                leftContent: {
                                    Image(systemName: "arrow.right.to.line.compact")
                                        .font(.system(size: 13, weight: .medium))
                                },
                                rightContent: {
                                    Image(systemName: "arrow.left.and.right")
                                        .font(.system(size: 13, weight: .medium))
                                }
                            )
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 52)
                    }
                    .background(cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(sheetBackground.ignoresSafeArea())
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Reset") {
                        settings = ReaderAppearanceSettings()
                    }
                    .disabled(settings == ReaderAppearanceSettings())
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .navigationDestination(isPresented: $isShowingFontPicker) {
                FontPickerListView(
                    selectedFont: $settings.fontFamily,
                    sheetBackground: sheetBackground,
                    cardSurface: cardSurface
                )
            }
        }
        .presentationDetents([.height(500), .large])
        .presentationDragIndicator(.visible)
        .presentationBackgroundInteraction(.enabled(upThrough: .height(500)))
        .presentationBackground(sheetBackground)
        .sensoryFeedback(.selection, trigger: settings.theme)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.75), trigger: settings.fontSize)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.75), trigger: settings.lineSpacing)
        .sensoryFeedback(.selection, trigger: settings.marginWidth)
        .sensoryFeedback(.selection, trigger: settings.fontFamily)
        .preferredColorScheme(
            currentModeOption == .matchSystem
                ? nil
                : (isShowingDarkSwatches ? .dark : .light)
        )
    }

    // MARK: - Subviews

    private var modeSegmentedControl: some View {
        HStack(spacing: 4) {
            ForEach(AppearanceModeOption.allCases) { option in
                let isSelected = currentModeOption == option
                Button {
                    switch option {
                    case .matchSystem:
                        settings.theme = .matchSystem
                    case .light:
                        if settings.theme.isDarkSwatch || settings.theme == .matchSystem {
                            settings.theme = .light
                        }
                    case .dark:
                        if !settings.theme.isDarkSwatch || settings.theme == .matchSystem {
                            settings.theme = .carbon
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: option.systemImage)
                            .font(.system(size: 13, weight: .medium))
                        Text(option.rawValue)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                    }
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .background(
                        isSelected ? activeSegmentSurface : Color.clear,
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Theme mode: \(option.rawValue)")
            }
        }
        .padding(4)
        .background(cardSurface, in: Capsule())
    }

    private func swatchTile(_ theme: ReaderTheme) -> some View {
        let isSelected = resolvedSelectedSwatch == theme
        let tileBG = theme.backgroundColor(for: systemColorScheme)
        let tileText = theme.primaryTextColor(for: systemColorScheme)

        return Button {
            settings.theme = theme
        } label: {
            VStack(spacing: 2) {
                Text("Aa")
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
        .accessibilityLabel("\(theme.label) theme")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func pairedCapsuleStepper<Left: View, Right: View>(
        canDecrease: Bool,
        canIncrease: Bool,
        decreaseLabel: String,
        increaseLabel: String,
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

// MARK: - Editorial Font Picker (12 Real Typefaces Rendered in Their Own Cut)

private struct FontPickerListView: View {
    @Binding var selectedFont: ReaderFontFamily
    let sheetBackground: Color
    let cardSurface: Color

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                fontSection(title: "Editorial Serif", fonts: ReaderFontFamily.serifGroup)
                fontSection(title: "Sans & Accessibility", fonts: ReaderFontFamily.sansGroup)
                fontSection(title: "Global Languages", fonts: ReaderFontFamily.globalGroup)
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .background(sheetBackground.ignoresSafeArea())
        .navigationTitle("Font")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func fontSection(title: String, fonts: [ReaderFontFamily]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 6)

            VStack(spacing: 0) {
                ForEach(Array(fonts.enumerated()), id: \.element.id) { index, font in
                    let isSelected = selectedFont == font
                    Button {
                        selectedFont = font
                    } label: {
                        HStack(spacing: 8) {
                            Text(font.label)
                                .font(font.bodyFont(size: 18))
                                .foregroundStyle(.primary)
                            if let badge = font.regionBadge {
                                Text(badge)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                            }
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
}
