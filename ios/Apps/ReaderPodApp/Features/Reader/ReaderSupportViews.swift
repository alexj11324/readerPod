import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import SafariServices
import UIKit
#endif

// MARK: - Explicit Access State Lock / Warning Banner

public struct AccessStateBannerView: View {
    public let accessState: AccessState
    public let fallbackReason: String?
    public let surfaceColor: Color?
    public let onOpenOriginal: () -> Void
    public let onRetry: (() -> Void)?

    public init(
        accessState: AccessState,
        fallbackReason: String? = nil,
        surfaceColor: Color? = nil,
        onOpenOriginal: @escaping () -> Void,
        onRetry: (() -> Void)? = nil
    ) {
        self.accessState = accessState
        self.fallbackReason = fallbackReason
        self.surfaceColor = surfaceColor
        self.onOpenOriginal = onOpenOriginal
        self.onRetry = onRetry
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .foregroundStyle(tintColor)
                    .accessibilityHidden(true)

                Text(titleText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            Text(detailText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let reason = fallbackReason?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reason.isEmpty {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    onOpenOriginal()
                } label: {
                    Label("Open Original in Safari", systemImage: "safari")
                        .font(.footnote.weight(.semibold))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)

                if let onRetry {
                    Button {
                        onRetry()
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(.footnote.weight(.semibold))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            surfaceColor ?? Color(.secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .accessibilityElement(children: .contain)
    }

    private var iconName: String {
        switch accessState {
        case .paywallPreview: return "lock.fill"
        case .partialExtraction: return "exclamationmark.triangle.fill"
        case .fetchFailed: return "wifi.exclamationmark"
        case .unsupportedFormat: return "doc.questionmark"
        case .publicFull, .authorizedFull: return "checkmark.shield"
        }
    }

    private var tintColor: Color {
        switch accessState {
        case .paywallPreview: return .orange
        case .partialExtraction: return .orange
        case .fetchFailed: return .red
        case .unsupportedFormat: return .secondary
        case .publicFull, .authorizedFull: return .green
        }
    }

    private var titleText: String {
        switch accessState {
        case .paywallPreview: return "Subscriber-Only Article"
        case .partialExtraction: return "Preview Only"
        case .fetchFailed: return "Open Original Page"
        case .unsupportedFormat: return "Open in Safari"
        case .publicFull, .authorizedFull: return "Full Text Available"
        }
    }

    private var detailText: String {
        switch accessState {
        case .paywallPreview:
            return "Sign in on the publisher's site to read the full article with your subscription."
        case .partialExtraction:
            return "Only a preview was available from the publisher. Open the original page in Safari to read the full text."
        case .fetchFailed:
            return "We couldn't load a clean reader view for this page. You can read the original directly in Safari."
        case .unsupportedFormat:
            return "View this file directly in Safari."
        case .publicFull, .authorizedFull:
            return ""
        }
    }
}

// MARK: - Article Reader Header & Hero Artwork

struct ArticleReaderHeaderView: View {
    let item: LibraryItemViewModel
    let languageMode: ReaderLanguageMode
    let targetLanguage: SupportedLanguage
    let appearance: ReaderAppearanceSettings
    let authorDisplayName: String
    let authorProfile: AuthorEntityProfile?
    let formattedPublishDate: String
    let onTapAuthor: () -> Void
    var onTapSummary: (() -> Void)? = nil

    @Environment(\.colorScheme) private var systemColorScheme

    private var theme: ReaderTheme { appearance.theme }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let heroURL = ArticleEditorialMetadata.heroImageURL(for: item) {
                VStack(alignment: .leading, spacing: 8) {
                    FixedAspectImage(
                        url: heroURL,
                        height: 210,
                        cornerRadius: 14,
                        contentMode: .fill,
                        placeholder: {
                            ZStack {
                                theme.secondarySurfaceColor(for: systemColorScheme)
                                ProgressView()
                            }
                        },
                        failure: {
                            EmptyView()
                        }
                    )

                    if let caption = ArticleEditorialMetadata.heroCaption(for: item) {
                        Text(caption)
                            .font(.system(size: 13, weight: .regular, design: .serif).italic())
                            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Button(action: onTapAuthor) {
                HStack(spacing: 12) {
                    let resolvedAvatarURL = AuthorAvatarCache.url(
                        itemID: item.id,
                        authorName: authorDisplayName
                    ) ?? authorProfile?.avatarURL.flatMap(URL.init(string:))
                    if let avatarURL = resolvedAvatarURL {
                        FixedAspectImage(url: avatarURL, height: 40, cornerRadius: 9, placeholder: {
                            SourceFaviconView(domain: item.sourceDomain, fallbackTitle: authorDisplayName, size: 40, cornerRadius: 9)
                        }, failure: {
                            SourceFaviconView(domain: item.sourceDomain, fallbackTitle: authorDisplayName, size: 40, cornerRadius: 9)
                        })
                        .frame(width: 40, height: 40)
                    } else {
                        SourceFaviconView(domain: item.sourceDomain, fallbackTitle: authorDisplayName, size: 40, cornerRadius: 9)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(authorDisplayName)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                            .lineLimit(1)
                        Text("\(formattedPublishDate) · \(max(1, item.estimatedMinutes)) min read")
                            .font(.footnote)
                            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Author: \(authorDisplayName), \(formattedPublishDate), \(max(1, item.estimatedMinutes)) minute read")

            VStack(spacing: 10) {
                Text(
                    languageMode == .fullTranslation
                        ? ArticleTranslationHelper.translatedTitle(item.title, targetLanguage: targetLanguage)
                        : item.title
                )
                .font(appearance.fontFamily.titleFont(size: 28).bold())
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)

                if languageMode == .bilingual && targetLanguage != .en {
                    let translated = ArticleTranslationHelper.translatedTitle(item.title, targetLanguage: targetLanguage)
                    if translated != item.title {
                        Text(translated)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                    }
                }

                if let onTapSummary {
                    Button(action: onTapSummary) {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.caption.weight(.semibold))
                            Text("Summary")
                                .font(.subheadline.weight(.medium))
                        }
                        .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(theme.secondarySurfaceColor(for: systemColorScheme), in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Article Summary")
                }
            }
            .padding(.top, 4)

            Divider()
                .padding(.top, 2)
        }
    }
}

// MARK: - SFSafariViewController Wrapper

public struct SafariFallbackView: UIViewControllerRepresentable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        let controller = SFSafariViewController(url: url, configuration: config)
        controller.dismissButtonStyle = .close
        return controller
    }

    public func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

#Preview {
    NavigationStack {
        ArticleReaderView(
            item: ReaderPodAppStore.sampleItems[0],
            store: ReaderPodAppStore.previewStore()
        )
    }
}
