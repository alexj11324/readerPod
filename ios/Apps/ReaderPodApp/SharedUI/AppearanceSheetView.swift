import SwiftUI

/// Matter-style Appearance Sheet: 4 live themes (Light, Dark, Sepia, Pure Black),
/// font family picker, font size, line spacing, margin controls, and in-article search trigger.
public struct AppearanceSheetView: View {
    @Binding var settings: ReaderAppearanceSettings
    @Binding var searchQuery: String
    public let onActivateSearch: () -> Void

    @Environment(\.dismiss) private var dismiss

    public init(
        settings: Binding<ReaderAppearanceSettings>,
        searchQuery: Binding<String>,
        onActivateSearch: @escaping () -> Void
    ) {
        self._settings = settings
        self._searchQuery = searchQuery
        self.onActivateSearch = onActivateSearch
    }

    public var body: some View {
        NavigationStack {
            List {
                // Live 4-Theme Swatch Picker
                Section("Theme") {
                    HStack(spacing: 10) {
                        ForEach(ReaderTheme.allCases) { theme in
                            themeButton(theme)
                        }
                    }
                    .padding(.vertical, 6)
                }

                // Font Family Picker
                Section("Typography") {
                    Picker("Font Family", selection: $settings.fontFamily) {
                        ForEach(ReaderFontFamily.allCases) { family in
                            Text(family.label)
                                .font(family.bodyFont(size: 16))
                                .tag(family)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.vertical, 4)

                    // Font Size Controls
                    HStack {
                        Label("Font Size", systemImage: "textformat.size")
                        Spacer()
                        Text("\(Int(settings.fontSize)) pt")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Stepper(
                            "Font Size",
                            value: $settings.fontSize,
                            in: 14...28,
                            step: 1
                        )
                        .labelsHidden()
                    }

                    // Line Spacing Controls
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label("Line Spacing", systemImage: "text.alignleft")
                            Spacer()
                            Text(String(format: "%.0f pt", settings.lineSpacing))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.lineSpacing, in: 2...14, step: 1)
                    }

                    // Margin Width Controls
                    Picker("Margins", selection: $settings.marginWidth) {
                        ForEach(ReaderMarginWidth.allCases) { margin in
                            Text(margin.label).tag(margin)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                // In-Article Search
                Section("In-Article Search") {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Find word or phrase in article…", text: $searchQuery)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit {
                                dismiss()
                                onActivateSearch()
                            }
                        if !searchQuery.isEmpty {
                            Button {
                                searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Button {
                        dismiss()
                        onActivateSearch()
                    } label: {
                        Label("Show Search Bar in Reader", systemImage: "doc.text.magnifyingglass")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func themeButton(_ theme: ReaderTheme) -> some View {
        let isSelected = settings.theme == theme
        return Button {
            settings.theme = theme
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(theme.backgroundColor)
                        .frame(height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.accentColor : Color.primary.opacity(0.18),
                                    lineWidth: isSelected ? 2.5 : 1
                                )
                        )
                    Text("Aa")
                        .font(.system(.callout, design: settings.fontFamily.design).weight(.semibold))
                        .foregroundStyle(theme.primaryTextColor)
                }

                Text(theme.label)
                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(theme.label) theme")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#Preview {
    AppearanceSheetView(
        settings: .constant(ReaderAppearanceSettings()),
        searchQuery: .constant(""),
        onActivateSearch: {}
    )
}
