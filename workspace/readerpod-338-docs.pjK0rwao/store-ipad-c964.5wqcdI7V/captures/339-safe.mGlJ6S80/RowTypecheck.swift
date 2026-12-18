import SwiftUI
enum DesignTokens {
    enum Typography { static let captionSemibold: Font = .caption.weight(.semibold) }
    enum Spacing { static let sm: CGFloat = 8; static let md: CGFloat = 12 }
}
struct Theme { func secondaryTextColor(for _: ColorScheme) -> Color { .secondary } }
struct CodeHeaderTypecheck: View {
    let onCopyCode: (() -> Void)?
    let codeLanguage: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var systemColorScheme
    let theme = Theme()
    var body: some View {
        VStack {
                if let onCopyCode {
                    let layout = dynamicTypeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                        : AnyLayout(HStackLayout(alignment: .center, spacing: DesignTokens.Spacing.sm))
                    layout {
                        if let codeLanguage, !codeLanguage.isEmpty {
                            Text(codeLanguage)
                                .font(DesignTokens.Typography.captionSemibold)
                                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        }
                        Button(action: onCopyCode) {
                            Label("Copy code", systemImage: "doc.on.doc")
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .accessibilityIdentifier("reader.code.copy")
                    }
                    .padding(.horizontal, DesignTokens.Spacing.md)
                } else if let codeLanguage, !codeLanguage.isEmpty {
                    Text(codeLanguage)
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .padding(.top, DesignTokens.Spacing.sm)
                }

        }
    }
}
