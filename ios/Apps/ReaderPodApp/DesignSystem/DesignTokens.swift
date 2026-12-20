import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Canonical design tokens for ReaderPodApp (Apple iOS 26 HIG & 4pt/8pt spatial grid).
///
/// All new UI surfaces MUST pull colors, spacing, corner radii, and Dynamic Type fonts
/// from `DesignTokens` instead of raw `Color(red:)` literals or fixed `.font(.system(size:))`.
public enum DesignTokens {

    // MARK: - 4pt / 8pt Spacing Scale

    public enum Spacing {
        /// 4pt — tight micro-gap (badge padding, icon-to-label gap).
        public static let xs: CGFloat = 4
        /// 8pt — compact element spacing.
        public static let sm: CGFloat = 8
        /// 12pt — standard inner component spacing.
        public static let md: CGFloat = 12
        /// 16pt — standard screen horizontal margin & section padding.
        public static let lg: CGFloat = 16
        /// 20pt — comfortable card/sheet horizontal margin.
        public static let xl: CGFloat = 20
        /// 24pt — generous section separation.
        public static let xxl: CGFloat = 24
        /// 32pt — major vertical rhythm break.
        public static let xxxl: CGFloat = 32
    }

    // MARK: - Continuous Corner Radii

    public enum Radius {
        /// 8pt — small thumbnails, favicons, inline tags.
        public static let sm: CGFloat = 8
        /// 12pt — compact controls, code blocks, inline media.
        public static let md: CGFloat = 12
        /// 16pt — standard grouped content cards & banners.
        public static let lg: CGFloat = 16
        /// 22pt — prominent hero cards, paywall containers, modals.
        public static let xl: CGFloat = 22
        /// 999pt — full capsule / pill geometry.
        public static let pill: CGFloat = 999
    }

    // MARK: - Border & Stroke Metrics

    public enum Border {
        /// Standard crisp 0.5pt hairline border for grouped content cards.
        public static let hairline: CGFloat = 0.5
        /// High-contrast 1.25pt border when `colorSchemeContrast == .increased`.
        public static let highContrast: CGFloat = 1.25
    }

    // MARK: - Semantic Color Tokens

    public enum Colors {
        /// Editorial reading list canvas (`#F3F3F5` in Light Mode, native grouped dark in Dark Mode).
        public static func canvas(for colorScheme: ColorScheme) -> Color {
            #if canImport(UIKit)
            colorScheme == .dark
                ? Color(uiColor: .systemGroupedBackground)
                : Color(red: 243.0 / 255.0, green: 243.0 / 255.0, blue: 245.0 / 255.0)
            #else
            colorScheme == .dark
                ? Color(red: 0.11, green: 0.11, blue: 0.12)
                : Color(red: 243.0 / 255.0, green: 243.0 / 255.0, blue: 245.0 / 255.0)
            #endif
        }

        /// Native grouped content-layer card/row surface (replaces misused content-layer Liquid Glass).
        public static var groupedSurface: Color {
            #if canImport(UIKit)
            Color(uiColor: .secondarySystemGroupedBackground)
            #else
            Color.primary.opacity(0.06)
            #endif
        }

        /// Secondary elevated surface inside grouped containers.
        public static var elevatedSurface: Color {
            #if canImport(UIKit)
            Color(uiColor: .tertiarySystemGroupedBackground)
            #else
            Color.primary.opacity(0.10)
            #endif
        }

        /// Opaque high-contrast charcoal toast surface (`#1C1C1E` Light / `#2C2C2E` Dark) so scrolling text never bleeds through.
        public static func toastSurface(for colorScheme: ColorScheme) -> Color {
            colorScheme == .dark
                ? Color(red: 44.0 / 255.0, green: 44.0 / 255.0, blue: 46.0 / 255.0)
                : Color(red: 28.0 / 255.0, green: 28.0 / 255.0, blue: 30.0 / 255.0)
        }

        /// High-contrast sky-blue action tint (e.g. `Undo`) on opaque dark toast surfaces.
        public static let toastAction: Color = Color(red: 0.42, green: 0.72, blue: 1.0)

        /// System primary background (used for inverted text on prominent pills).
        public static var systemBackground: Color {
            #if canImport(UIKit)
            Color(uiColor: .systemBackground)
            #else
            Color.white
            #endif
        }

        /// Subtle hairline border for Light/Dark grouped cards.
        /// Uses explicit `.white` / `.black` instead of `.primary` so Light Reader themes
        /// hosted inside a Dark Mode app never render inverted white-on-light borders.
        public static func hairlineBorder(
            for colorScheme: ColorScheme,
            contrast: ColorSchemeContrast = .standard
        ) -> Color {
            let ink: Color = colorScheme == .dark ? .white : .black
            if contrast == .increased {
                return ink.opacity(colorScheme == .dark ? 0.45 : 0.35)
            }
            return ink.opacity(colorScheme == .dark ? 0.14 : 0.10)
        }

        /// Primary ink.
        public static let textPrimary = Color.primary
        /// Secondary metadata ink.
        public static let textSecondary = Color.secondary
        /// Semantic accent.
        public static let accent = Color.accentColor
        /// Opaque blues for small links on light and dark system backgrounds.
        public static func readableLink(for colorScheme: ColorScheme) -> Color {
            colorScheme == .dark ? toastAction : Color(red: 0, green: 0.32, blue: 0.68)
        }
        /// Destructive action tint.
        public static let destructive = Color.red
        /// Warning / attention / expired session tint.
        public static let warning = Color.orange
        /// Positive / completed status tint.
        public static let success = Color.green

        /// Semantic accent color mapped from SSOT Starter Pack `accent_token` (zero raw hex).
        public static func starterPackAccent(for token: String) -> Color {
            switch token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "indigo": return .indigo
            case "blue": return .blue
            case "teal": return .teal
            case "orange": return .orange
            case "pink": return .pink
            case "purple": return .purple
            case "green": return .green
            case "mint": return .mint
            default: return accent
            }
        }

        /// Obsidian monochrome canvas for the Pro Paywall.
        public static let obsidianCanvas = Color(red: 0.035, green: 0.035, blue: 0.042)
        /// Obsidian elevated card surface for the Pro Paywall.
        public static let obsidianSurface = Color(red: 0.082, green: 0.084, blue: 0.095)
        /// Opaque ink for supporting copy on the paywall's fixed dark surfaces.
        /// Unlike translucent white its color doesn't depend on the animated backdrop.
        public static let obsidianSecondaryText = Color(white: 0.86)
        /// Calm muted ink (~7.3:1 contrast on `#09090B`, WCAG AAA) for legal disclosures,
        /// footer links, and captions on obsidian paywall surfaces.
        public static let obsidianMutedText = Color(white: 0.62)
        /// Subtle obsidian hairline border for dark monochrome cards.
        public static let obsidianBorder = Color.white.opacity(0.14)

        /// Converts a validated `#RRGGBB` / `#RGB` brand hex into a SwiftUI `Color` without mutating
        /// its true hue, saturation, or brightness.
        public static func color(fromVerifiedHex hex: String?) -> Color? {
            guard let rgb = EditorialMastheadPolicy.srgbComponents(ofHex: hex) else {
                return nil
            }
            return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
        }

        /// Apple News–aligned subtle tinted light editorial masthead band (`#F3F4F6` in Light,
        /// gently stepped paper tint in Paper/Sepia/Dawn/Winter/Forest).
        public static func editorialMastheadLightBand(
            for theme: ReaderTheme,
            colorScheme: ColorScheme
        ) -> Color {
            switch theme {
            case .light:
                return Color(red: 0.953, green: 0.957, blue: 0.965) // #F3F4F6 (Apple News WSJ strip)
            case .paper:
                return Color(red: 0.945, green: 0.941, blue: 0.922)
            case .sepia:
                return Color(red: 0.929, green: 0.894, blue: 0.827)
            case .dawn:
                return Color(red: 0.949, green: 0.914, blue: 0.882)
            case .forest:
                return Color(red: 0.910, green: 0.945, blue: 0.922)
            case .winter:
                return Color(red: 0.918, green: 0.937, blue: 0.961)
            case .dark, .carbon, .pureBlack:
                return editorialMastheadFallback(for: theme, colorScheme: colorScheme)
            case .matchSystem:
                return colorScheme == .dark
                    ? editorialMastheadFallback(for: theme, colorScheme: colorScheme)
                    : Color(red: 0.953, green: 0.957, blue: 0.965)
            }
        }

        /// Subtle bottom separator hairline for the publication masthead band.
        public static func editorialMastheadHairline(
            for style: EditorialMastheadSurfaceStyle
        ) -> Color {
            switch style {
            case .seamlessLight:
                return .clear
            case .tintedLight:
                return Color.black.opacity(0.06)
            case .darkBrand:
                return Color.white.opacity(0.14)
            }
        }

        /// Dignified deep editorial ink fallback for dark publication mastheads
        /// (Dark Reader themes or dark-canvas publishers).
        public static func editorialMastheadFallback(
            for theme: ReaderTheme,
            colorScheme: ColorScheme
        ) -> Color {
            switch theme {
            case .sepia, .dawn:
                return Color(red: 0.19, green: 0.15, blue: 0.11)
            case .forest:
                return Color(red: 0.08, green: 0.16, blue: 0.12)
            case .winter:
                return Color(red: 0.10, green: 0.15, blue: 0.22)
            case .pureBlack:
                return Color.black
            case .dark, .carbon:
                return Color(red: 0.10, green: 0.11, blue: 0.13)
            case .light, .paper:
                return Color(red: 0.09, green: 0.10, blue: 0.13)
            case .matchSystem:
                return colorScheme == .dark
                    ? Color(red: 0.10, green: 0.11, blue: 0.13)
                    : Color(red: 0.09, green: 0.10, blue: 0.13)
            }
        }
    }

    // MARK: - Dynamic Type Typography Helpers

    public enum Typography {
        /// Large navigation/screen header (scales with Dynamic Type).
        public static let screenTitle: Font = .title.bold()
        /// Section header (e.g. `Today`, `Yesterday`, `This week`).
        public static let sectionHeader: Font = .title3.bold()
        /// Card or article row headline.
        public static let cardTitle: Font = .headline
        /// Standard UI body copy.
        public static let body: Font = .body
        /// Supporting subheadline copy.
        public static let subheadline: Font = .subheadline
        /// Medium-weight subheadline for chips and secondary labels.
        public static let subheadlineMedium: Font = .subheadline.weight(.medium)
        /// Semibold subheadline for primary buttons and CTAs.
        public static let subheadlineSemibold: Font = .subheadline.weight(.semibold)
        /// Excerpt and secondary metadata text.
        public static let footnote: Font = .footnote
        /// Compact caption metadata.
        public static let caption: Font = .caption
        /// Semibold caption for small interactive controls.
        public static let captionSemibold: Font = .caption.weight(.semibold)
        /// Micro badge text (scales with Dynamic Type via `.caption2`).
        public static let badge: Font = .caption2.weight(.bold)

        /// Editorial serif display title that scales cleanly with Dynamic Type.
        public static func editorialTitle(size: CGFloat = 30) -> Font {
            .custom("NewsreaderRoman-Bold", size: size, relativeTo: .title)
        }

        /// Editorial serif body font that scales cleanly with Dynamic Type.
        public static func editorialBody(
            fontName: String = "Newsreader-Regular",
            size: CGFloat = 17
        ) -> Font {
            .custom(fontName, size: size, relativeTo: .body)
        }
    }
}

// MARK: - Native Content-Layer Grouped Surface Modifiers

private struct ReaderPodGroupedSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let borderWidth = contrast == .increased ? DesignTokens.Border.highContrast : DesignTokens.Border.hairline
        content
            .background(DesignTokens.Colors.groupedSurface, in: shape)
            .overlay(
                shape.strokeBorder(
                    DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: contrast),
                    lineWidth: borderWidth
                )
            )
    }
}

private struct ReaderPodGroupedCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let borderWidth = contrast == .increased ? DesignTokens.Border.highContrast : DesignTokens.Border.hairline
        content
            .background(DesignTokens.Colors.groupedSurface, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: contrast),
                    lineWidth: borderWidth
                )
            )
    }
}

public extension View {
    /// Applies a crisp native iOS grouped surface (`secondarySystemGroupedBackground` + hairline border)
    /// for scrolling content-layer cards. Use this instead of Liquid Glass on content-layer surfaces.
    func readerPodGroupedSurface(cornerRadius: CGFloat = DesignTokens.Radius.lg) -> some View {
        modifier(ReaderPodGroupedSurfaceModifier(cornerRadius: cornerRadius))
    }

    /// Applies a crisp native iOS grouped capsule surface for inline content chips and pills.
    func readerPodGroupedCapsule() -> some View {
        modifier(ReaderPodGroupedCapsuleModifier())
    }
}
