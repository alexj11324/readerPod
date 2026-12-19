import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Modal guide that teaches saving to Queue from the system Share menu.
///
/// The visual stage is a vector illustration of the iOS Share menu and its
/// "Apps → Favorites" editor, so it stays crisp in Light/Dark Mode and every locale.
struct QueueShareGuideSheet: View {
    /// Name the Share menu shows for the containing app (includes side-by-side Dev builds).
    let destinationName: String

    @Environment(\.dismiss) private var dismiss
    @State private var stage: QueueShareGuideStage = .shareMenu

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxl) {
                    QueueShareGuideMockupStage(selection: $stage, destinationName: destinationName)
                    QueueShareGuideSteps(destinationName: destinationName)
                }
                .frame(maxWidth: 520, alignment: .leading)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.top, DesignTokens.Spacing.sm)
                .padding(.bottom, DesignTokens.Spacing.lg)
                .frame(maxWidth: .infinity)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("queue.saveGuide.screen")
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                QueueShareGuideDock()
            }
            .navigationTitle("Save from Any App")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Label("Done", systemImage: "xmark")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel("Done")
                    .accessibilityIdentifier("queue.saveGuide.close")
                }
            }
        }
    }
}

// MARK: - Visual stage

enum QueueShareGuideStage: Hashable, CaseIterable, Identifiable {
    case shareMenu
    case pinToTop

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .shareMenu: return "Share Menu"
        case .pinToTop: return "Pin to Top"
        }
    }
}

/// Soft rounded stage that hosts the Share menu illustrations behind a native segmented switcher.
struct QueueShareGuideMockupStage: View {
    @Binding var selection: QueueShareGuideStage
    let destinationName: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var animatedSelection: Binding<QueueShareGuideStage> {
        Binding(
            get: { selection },
            set: { newValue in
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                    selection = newValue
                }
            }
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Spacing.xxl, style: .continuous)
        VStack(spacing: DesignTokens.Spacing.lg) {
            Picker("Example", selection: animatedSelection) {
                ForEach(QueueShareGuideStage.allCases) { stage in
                    Text(stage.title).tag(stage)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 300)
            .accessibilityIdentifier("queue.saveGuide.stagePicker")

            ZStack {
                switch selection {
                case .shareMenu:
                    QueueShareSheetMockCard(destinationName: destinationName)
                        .transition(stageTransition)
                case .pinToTop:
                    QueueAppsFavoritesMockCard(destinationName: destinationName)
                        .transition(stageTransition)
                }
            }
            .frame(maxWidth: 360)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(illustrationLabel)
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("queue.saveGuide.illustration")
        }
        .padding(DesignTokens.Spacing.lg)
        .padding(.bottom, DesignTokens.Spacing.sm)
        .frame(maxWidth: .infinity)
        .background(DesignTokens.Colors.groupedSurface, in: shape)
        .overlay {
            shape.strokeBorder(
                DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: contrast),
                lineWidth: DesignTokens.Border.hairline
            )
        }
    }

    private var stageTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97))
    }

    private var illustrationLabel: Text {
        switch selection {
        case .shareMenu:
            return Text("Example iOS Share menu with \(destinationName) highlighted in the row of apps.")
        case .pinToTop:
            return Text("Example iOS Apps list with \(destinationName) added to Favorites.")
        }
    }
}

// MARK: - Mock app tiles

private enum QueueShareGuideApp {
    case airDrop
    case messages
    case safari
    case readerPod(String)
    case notes
    case reminders

    var name: Text {
        switch self {
        case .airDrop: return Text(verbatim: "AirDrop")
        case .messages: return Text("Messages")
        case .safari: return Text(verbatim: "Safari")
        case .readerPod(let name): return Text(verbatim: name)
        case .notes: return Text("Notes")
        case .reminders: return Text("Reminders")
        }
    }
}

private struct QueueShareGuideAppIcon: View {
    let app: QueueShareGuideApp
    let size: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous)
        Group {
            switch app {
            case .messages:
                assetIcon("BrandMessages")
            case .readerPod:
                assetIcon("BrandAppIcon")
            case .airDrop:
                symbolIcon("dot.radiowaves.up.forward", foreground: .white, background: Color.blue.gradient)
            case .safari:
                symbolIcon("safari.fill", foreground: .blue, background: Color.white.gradient)
            case .notes:
                symbolIcon("note.text", foreground: .white, background: Color.yellow.gradient)
            case .reminders:
                symbolIcon("checklist", foreground: .orange, background: Color.white.gradient)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: DesignTokens.Border.hairline)
        }
    }

    private func assetIcon(_ name: String) -> some View {
        Image(name)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
    }

    private func symbolIcon(_ symbol: String, foreground: Color, background: AnyGradient) -> some View {
        ZStack {
            Rectangle().fill(background)
            Image(systemName: symbol)
                .resizable()
                .scaledToFit()
                .fontWeight(.semibold)
                .foregroundStyle(foreground)
                .frame(width: size * 0.54, height: size * 0.54)
        }
    }
}

/// Accent "Tap" callout pinned to the element the user should press.
private struct QueueShareGuideTapPill: View {
    var body: some View {
        Text("Tap")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, 2)
            .background(DesignTokens.Colors.accent, in: Capsule())
            .shadow(color: DesignTokens.Colors.accent.opacity(0.35), radius: 6, y: 2)
            .fixedSize()
    }
}

private struct QueueShareGuideMockCardChrome: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Spacing.xl, style: .continuous)
        content
            .background(Color(uiColor: .systemGroupedBackground), in: shape)
            .overlay {
                shape.strokeBorder(
                    DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: contrast),
                    lineWidth: DesignTokens.Border.hairline
                )
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.4 : 0.10), radius: 18, y: 8)
    }
}

// MARK: - Tab 1: Share menu

private struct QueueShareSheetMockCard: View {
    let destinationName: String

    private let tileSize: CGFloat = 52

    var body: some View {
        VStack(spacing: 0) {
            linkPreview
            Divider()
            appRow
            actionRows
        }
        .modifier(QueueShareGuideMockCardChrome())
    }

    private var linkPreview: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Image(systemName: "newspaper.fill")
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 18)
                .foregroundStyle(DesignTokens.Colors.accent)
                .frame(width: 40, height: 40)
                .background(DesignTokens.Colors.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("The Quiet Power of Slow Reading")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(verbatim: "getreaderpod.app")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "xmark")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(Color(uiColor: .tertiarySystemFill), in: Circle())
        }
        .padding(DesignTokens.Spacing.md)
    }

    private var appRow: some View {
        HStack(alignment: .top, spacing: 0) {
            appTile(.airDrop)
            appTile(.messages)
            readerPodTile
            appTile(.safari)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.top, DesignTokens.Spacing.xl)
        .padding(.bottom, DesignTokens.Spacing.md)
    }

    private func appTile(_ app: QueueShareGuideApp) -> some View {
        VStack(spacing: 6) {
            QueueShareGuideAppIcon(app: app, size: tileSize)
            app.name
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
    }

    private var readerPodTile: some View {
        let ring = RoundedRectangle(cornerRadius: tileSize * 0.2237 + 4, style: .continuous)
        return VStack(spacing: 6) {
            QueueShareGuideAppIcon(app: .readerPod(destinationName), size: tileSize)
                .padding(3)
                .overlay {
                    ring.strokeBorder(DesignTokens.Colors.accent, lineWidth: 2)
                }
                .shadow(color: DesignTokens.Colors.accent.opacity(0.35), radius: 10)
                .overlay(alignment: .top) {
                    QueueShareGuideTapPill()
                        .offset(y: -12)
                }
                .padding(-3)
            Text(verbatim: destinationName)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(DesignTokens.Colors.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
    }

    private var actionRows: some View {
        VStack(spacing: 0) {
            actionRow(title: "Copy", symbol: "doc.on.doc")
            Divider()
                .padding(.leading, DesignTokens.Spacing.lg)
            actionRow(title: "Add to Reading List", symbol: "eyeglasses")
        }
        .background(
            DesignTokens.Colors.groupedSurface,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        )
        .padding([.horizontal, .bottom], DesignTokens.Spacing.md)
    }

    private func actionRow(title: LocalizedStringKey, symbol: String) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: DesignTokens.Spacing.sm)
            Image(systemName: symbol)
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .frame(minHeight: 44)
    }
}

// MARK: - Tab 2: Apps → Favorites

private struct QueueAppsFavoritesMockCard: View {
    let destinationName: String

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            topBar
            sectionHeader("Favorites")
            group {
                row(.airDrop)
                rowDivider
                readerPodRow
            }
            sectionHeader("Suggestions")
                .padding(.top, DesignTokens.Spacing.xs)
            group {
                row(.notes)
                rowDivider
                row(.reminders)
            }
        }
        .padding(DesignTokens.Spacing.md)
        .padding(.bottom, DesignTokens.Spacing.xs)
        .modifier(QueueShareGuideMockCardChrome())
    }

    private var topBar: some View {
        ZStack {
            Text("Apps")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            HStack {
                Image(systemName: "checkmark")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.blue, in: Circle())
                Spacer()
                Text("Edit")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .frame(minHeight: 32)
                    .background(DesignTokens.Colors.groupedSurface, in: Capsule())
            }
        }
        .padding(.bottom, DesignTokens.Spacing.xs)
    }

    private func sectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, DesignTokens.Spacing.xs)
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0, content: content)
            .background(
                DesignTokens.Colors.groupedSurface,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
            )
    }

    private var rowDivider: some View {
        Divider().padding(.leading, 52)
    }

    private func row(_ app: QueueShareGuideApp) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            QueueShareGuideAppIcon(app: app, size: 28)
            app.name
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .frame(minHeight: 44)
    }

    private var readerPodRow: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            QueueShareGuideAppIcon(app: .readerPod(destinationName), size: 28)
            Text(verbatim: destinationName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 0)
            QueueShareGuideTapPill()
            Image(systemName: "plus.circle.fill")
                .font(.title3)
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, DesignTokens.Colors.success)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .frame(minHeight: 44)
        .background(DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.22 : 0.10))
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: DesignTokens.Radius.md, bottomTrailingRadius: DesignTokens.Radius.md, style: .continuous))
    }
}

// MARK: - Steps

private struct QueueShareGuideSteps: View {
    let destinationName: String

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            step(1, Text("Tap **Share** on any article, post, or link in Safari or another app."))
            step(2, Text("Choose **\(destinationName)** in the row of apps to save it straight to your Queue."))
            step(3, Text("To pin it first, scroll right to **More**, tap **Edit**, and tap **+** next to **\(destinationName)**."))
        }
        .padding(.horizontal, DesignTokens.Spacing.xs)
        .accessibilityIdentifier("queue.saveGuide.steps")
    }

    private func step(_ number: Int, _ text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.md) {
            Text(number, format: .number)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .frame(width: 30, height: 30)
                .background(DesignTokens.Colors.groupedSurface, in: Circle())
                .accessibilityHidden(true)
            text
                .font(.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Bottom dock

private struct QueueShareGuideDock: View {
    var body: some View {
        VStack(spacing: 0) {
            if let shareURL = URL(string: "https://getreaderpod.app") {
                ShareLink(item: shareURL) {
                    Label("Open Share Menu", systemImage: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.systemBackground)
                        .frame(maxWidth: 480, minHeight: 52)
                        .frame(maxWidth: .infinity)
                        .background(Color.primary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("queue.saveGuide.openShareMenu")
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.top, DesignTokens.Spacing.sm)
        .padding(.bottom, DesignTokens.Spacing.sm)
        .background(Color(uiColor: .systemGroupedBackground))
    }
}
