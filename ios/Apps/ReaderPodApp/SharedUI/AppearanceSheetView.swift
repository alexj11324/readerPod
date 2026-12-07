import SwiftUI

/// Matter / Figma `06 · Reader Appearance` compact floating sheet:
/// - Theme: Match System toggle pill + swatch pills (White, Sepia, Dawn, Paper in Light; Carbon, Black in Dark)
/// - Brightness: native Slider with sun icons
/// - Font: dropdown menu pill (New York, SF Pro, PingFang, SF Mono)
/// - Font Size: [A ▾] [A ▴] pill buttons
/// - Spacing: [≡ ▾] [≡ ▴] pill buttons
/// - Width: [Narrow] [Wide] pill buttons
public struct AppearanceSheetView: View {
    @Binding var settings: ReaderAppearanceSettings
    @Binding var searchQuery: String
    public let onActivateSearch: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    public init(
        settings: Binding<ReaderAppearanceSettings>,
        searchQuery: Binding<String> = .constant(""),
        onActivateSearch: @escaping () -> Void = {}
    ) {
        self._settings = settings
        self._searchQuery = searchQuery
        self.onActivateSearch = onActivateSearch
    }

    private var activeSwatches: [ReaderTheme] {
        switch settings.theme {
        case .carbon, .dark, .pureBlack:
            return ReaderTheme.darkSwatches + ReaderTheme.lightSwatches
        case .light, .sepia, .dawn, .paper:
            return ReaderTheme.lightSwatches + ReaderTheme.darkSwatches
        case .matchSystem:
            return systemColorScheme == .dark
                ? ReaderTheme.darkSwatches + ReaderTheme.lightSwatches
                : ReaderTheme.lightSwatches + ReaderTheme.darkSwatches
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 1. Theme Row
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Theme")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Spacer()

                    Button {
                        settings.theme = (settings.theme == .matchSystem)
                            ? (systemColorScheme == .dark ? .carbon : .light)
                            : .matchSystem
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "circle.lefthalf.filled")
                                .font(.caption.weight(.semibold))
                            Text("Match System")
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            settings.theme == .matchSystem
                                ? Color.primary
                                : Color(.secondarySystemFill),
                            in: Capsule()
                        )
                        .foregroundStyle(
                            settings.theme == .matchSystem
                                ? Color(.systemBackground)
                                : Color.primary
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(settings.theme == .matchSystem ? .isSelected : [])
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(activeSwatches) { theme in
                            swatchPill(theme)
                        }
                    }
                }
            }

            // 2. Brightness Row
            HStack(spacing: 12) {
                Image(systemName: "sun.min")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Slider(value: $settings.brightness, in: 0.1...1.0)
                    .accessibilityLabel("Brightness")

                Image(systemName: "sun.max")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Divider()

            // 3. Font Row
            HStack {
                Text("Font")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)

                Spacer()

                Menu {
                    ForEach(ReaderFontFamily.allCases) { family in
                        Button {
                            settings.fontFamily = family
                        } label: {
                            HStack {
                                Text(family.label)
                                if settings.fontFamily == family {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(settings.fontFamily.label)
                            .font(.subheadline.weight(.medium))
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemFill), in: Capsule())
                }
                .accessibilityLabel("Font family: \(settings.fontFamily.label)")
            }

            // 4. Font Size Row
            HStack {
                Text("Font Size")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)

                Spacer()

                HStack(spacing: 8) {
                    stepperPill(
                        enabled: settings.fontSize > 14,
                        accessibilityLabel: "Decrease font size"
                    ) {
                        settings.fontSize = max(14, settings.fontSize - 1)
                    } label: {
                        HStack(spacing: 3) {
                            Text("A")
                                .font(.footnote.weight(.semibold))
                            Image(systemName: "arrowtriangle.down.fill")
                                .font(.system(size: 8))
                        }
                    }

                    stepperPill(
                        enabled: settings.fontSize < 28,
                        accessibilityLabel: "Increase font size"
                    ) {
                        settings.fontSize = min(28, settings.fontSize + 1)
                    } label: {
                        HStack(spacing: 3) {
                            Text("A")
                                .font(.callout.weight(.semibold))
                            Image(systemName: "arrowtriangle.up.fill")
                                .font(.system(size: 8))
                        }
                    }
                }
            }

            // 5. Spacing Row
            HStack {
                Text("Spacing")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)

                Spacer()

                HStack(spacing: 8) {
                    stepperPill(
                        enabled: settings.lineSpacing > 2,
                        accessibilityLabel: "Decrease line spacing"
                    ) {
                        settings.lineSpacing = max(2, settings.lineSpacing - 1)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "line.3.horizontal")
                                .font(.caption.weight(.semibold))
                            Image(systemName: "arrowtriangle.down.fill")
                                .font(.system(size: 8))
                        }
                    }

                    stepperPill(
                        enabled: settings.lineSpacing < 14,
                        accessibilityLabel: "Increase line spacing"
                    ) {
                        settings.lineSpacing = min(14, settings.lineSpacing + 1)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "line.3.horizontal")
                                .font(.caption.weight(.semibold))
                            Image(systemName: "arrowtriangle.up.fill")
                                .font(.system(size: 8))
                        }
                    }
                }
            }

            // 6. Width Row
            HStack {
                Text("Width")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)

                Spacer()

                HStack(spacing: 8) {
                    widthPill(
                        title: "Narrow",
                        isSelected: settings.marginWidth == .wide,
                        action: { settings.marginWidth = .wide }
                    )

                    widthPill(
                        title: "Wide",
                        isSelected: settings.marginWidth == .compact || settings.marginWidth == .standard,
                        action: {
                            settings.marginWidth = (settings.marginWidth == .wide) ? .standard : .compact
                        }
                    )
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 18)
        .presentationDetents([.height(370), .medium])
        .presentationDragIndicator(.visible)
    }

    private func swatchPill(_ theme: ReaderTheme) -> some View {
        let isSelected = settings.theme == theme
        return Button {
            settings.theme = theme
        } label: {
            Text(theme.label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(
                    theme.backgroundColor(for: systemColorScheme),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.primary.opacity(0.16),
                            lineWidth: isSelected ? 2 : 1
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
                .foregroundStyle(enabled ? Color.primary : Color.secondary.opacity(0.45))
                .frame(width: 68, height: 34)
                .background(Color(.secondarySystemFill), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(accessibilityLabel)
    }

    private func widthPill(
        title: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSelected ? Color(.systemBackground) : Color.primary)
                .frame(width: 68, height: 34)
                .background(
                    isSelected ? Color.primary : Color(.secondarySystemFill),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#Preview {
    AppearanceSheetView(
        settings: .constant(ReaderAppearanceSettings())
    )
}
