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

            HStack(spacing: 10) {
                Button {
                    onOpenOriginal()
                } label: {
                    Label("Open in Safari", systemImage: "safari")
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
        case .paywallPreview: return .secondary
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

struct ArticleLoadingSkeletonView: View {
    let theme: ReaderTheme

    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(theme.secondarySurfaceColor(for: systemColorScheme))
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(theme.secondarySurfaceColor(for: systemColorScheme))
                        .frame(width: 140, height: 14)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(theme.secondarySurfaceColor(for: systemColorScheme))
                        .frame(width: 100, height: 12)
                }
            }

            VStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(theme.secondarySurfaceColor(for: systemColorScheme))
                    .frame(height: 28)
                RoundedRectangle(cornerRadius: 6)
                    .fill(theme.secondarySurfaceColor(for: systemColorScheme))
                    .frame(width: 220, height: 28)
            }
            .frame(maxWidth: .infinity)

            VStack(alignment: .leading, spacing: 12) {
                ForEach(0..<6, id: \.self) { idx in
                    RoundedRectangle(cornerRadius: 4)
                        .fill(theme.secondarySurfaceColor(for: systemColorScheme))
                        .frame(maxWidth: idx % 3 == 2 ? 230 : .infinity)
                        .frame(height: 15)
                }
            }
            .padding(.top, 8)

            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading article…")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 12)
        }
        .redacted(reason: .placeholder)
        .padding(.top, 12)
    }
}

struct ArticleHeroBannerView: View {
    let url: URL
    let caption: String?
    let theme: ReaderTheme
    let horizontalPadding: CGFloat
    var onImageLoadFailed: (() -> Void)? = nil
    var onOpenFullScreen: ((URL) -> Void)? = nil

    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FixedAspectImage(
                url: url,
                height: 230,
                cornerRadius: 0,
                contentMode: .fill,
                enableFullScreenTap: true,
                onOpenFullScreen: onOpenFullScreen,
                placeholder: {
                    ZStack {
                        theme.secondarySurfaceColor(for: systemColorScheme)
                        ProgressView()
                    }
                },
                failure: {
                    Color.clear
                        .onAppear {
                            onImageLoadFailed?()
                        }
                }
            )
            .frame(maxWidth: .infinity)
            .clipped()

            if let caption, !caption.isEmpty {
                Text(caption)
                    .font(.system(size: 13, weight: .regular, design: .serif).italic())
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, horizontalPadding)
            }
        }
    }
}

struct ArticleReaderHeaderView: View {
    let item: LibraryItemViewModel
    let languageMode: ReaderLanguageMode
    let targetLanguage: SupportedLanguage
    var detectedArticleLanguage: ArticleLanguageCode = "en"
    let appearance: ReaderAppearanceSettings
    let authorDisplayName: String
    let authorProfile: AuthorEntityProfile?
    var authorID: String? = nil
    var preResolvedAvatarURL: URL? = nil
    let formattedPublishDate: String
    var isSummaryExpanded: Bool = false
    var isTranslating: Bool = false
    let onTapAuthor: () -> Void
    var onTapSummary: (() -> Void)? = nil
    var onToggleTranslate: (() -> Void)? = nil

    @Environment(\.colorScheme) private var systemColorScheme
    @State private var remotePortraitURL: URL? = nil

    private var theme: ReaderTheme { appearance.theme }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onTapAuthor) {
                HStack(spacing: 12) {
                    let effectiveAuthorID = authorID ?? item.authorID ?? authorProfile?.authorID
                    let resolvedAvatarURL = remotePortraitURL
                        ?? preResolvedAvatarURL
                        ?? item.authorAvatarURL.flatMap(URL.init(string:))
                        ?? authorProfile?.avatarURL.flatMap(URL.init(string:))
                        ?? AuthorAvatarCache.url(authorID: effectiveAuthorID, itemID: item.id, authorName: authorDisplayName, domain: item.sourceDomain)
                    AuthorPortraitAvatarView(
                        authorName: authorDisplayName,
                        domain: item.sourceDomain,
                        avatarURL: resolvedAvatarURL,
                        isPersonalSite: authorProfile?.isPersonalSite ?? false,
                        size: 48,
                        cornerRadius: 12
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        Text(authorDisplayName)
                            .font(.headline)
                            .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                            .lineLimit(1)
                        Text("\(formattedPublishDate) · \(max(1, item.estimatedMinutes)) min read")
                            .font(.subheadline)
                            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 48, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Author: \(authorDisplayName), \(formattedPublishDate), \(max(1, item.estimatedMinutes)) minute read")
            .task(id: "\(authorID ?? item.authorID ?? "")|\(item.sourceDomain)|\(authorDisplayName)") {
                remotePortraitURL = nil
                let effectiveAuthorID = authorID ?? item.authorID ?? authorProfile?.authorID
                let hasFrameZeroAvatar = preResolvedAvatarURL != nil
                    || item.authorAvatarURL.flatMap(URL.init(string:)) != nil
                    || authorProfile?.avatarURL.flatMap(URL.init(string:)) != nil
                    || AuthorAvatarCache.url(authorID: effectiveAuthorID, itemID: item.id, authorName: authorDisplayName, domain: item.sourceDomain) != nil
                guard !hasFrameZeroAvatar, (effectiveAuthorID != nil || !item.sourceDomain.isEmpty) else { return }
                let trimmed = authorDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let authorHint = (trimmed.contains(".") && !trimmed.contains(" ")) ? nil : trimmed
                if let remote = await AuthorDirectory.resolveRemote(
                    domain: item.sourceDomain, sampleTitle: authorHint, authorID: effectiveAuthorID,
                    xHandle: AuthorIdentityMatcher.extractXHandle(from: item.canonicalURL),
                    articleURL: item.canonicalURL, refresh: false
                ), AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorDisplayName, candidate: remote.displayName),
                   let raw = remote.avatarURL, let url = URL(string: raw) {
                    remotePortraitURL = url
                }
            }

            VStack(spacing: 12) {
                let translatedTitle = LiveTranslationCache.shared.translatedTitle(
                    for: item.articleID,
                    originalTitle: item.title,
                    targetLanguage: targetLanguage
                ) ?? ArticleTranslationHelper.translatedTitle(item.title, targetLanguage: targetLanguage)

                let primaryTitle = languageMode == .fullTranslation ? translatedTitle : item.title
                Text(appearance.pairedTitleAttributed(primaryTitle, size: 32))
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)

                if languageMode == .bilingual
                    && LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage)
                    && translatedTitle != item.title {
                    Text(appearance.pairedTitleAttributed(translatedTitle, size: 21))
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                }

                let offersInlineTranslate = onToggleTranslate != nil
                    && LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage)
                if onTapSummary != nil || offersInlineTranslate {
                    HStack(spacing: 10) {
                        if let onTapSummary {
                            Button(action: onTapSummary) {
                                HStack(spacing: 6) {
                                    Image(systemName: "sparkles")
                                        .font(.footnote.weight(.semibold))
                                    Text("Summary")
                                        .font(.subheadline.weight(.medium))
                                    Image(systemName: isSummaryExpanded ? "chevron.up" : "chevron.down")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                                }
                                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(theme.secondarySurfaceColor(for: systemColorScheme), in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(isSummaryExpanded ? "Hide article summary" : "Show article summary")
                        }

                        if offersInlineTranslate, let onToggleTranslate {
                            ReaderHeaderTranslatePill(
                                languageMode: languageMode,
                                isTranslating: isTranslating,
                                primaryTextColor: theme.primaryTextColor(for: systemColorScheme),
                                secondaryTextColor: theme.secondaryTextColor(for: systemColorScheme),
                                surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme),
                                onToggleTranslate: onToggleTranslate
                            )
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.top, 20)
        }
        .padding(.bottom, 8)
    }
}

// MARK: - Embedded X / Tweet Card (Readwise-style inline card with text, images & video)

struct EmbeddedTweetCardView: View {
    let payload: EmbeddedTweetPayload
    let translatedText: String?
    let showBilingual: Bool
    let theme: ReaderTheme
    var onOpenFullScreen: ((URL) -> Void)? = nil

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.openURL) private var openURL
    @State private var isExpanded: Bool = false

    private var formattedPostedDate: String? {
        guard let ts = payload.createdTimestamp else { return nil }
        let date = Date(timeIntervalSince1970: ts)
        let datePart = date.formatted(date: .abbreviated, time: .omitted)
        let timePart = date.formatted(date: .omitted, time: .shortened)
        return "Posted \(datePart) at \(timePart)"
    }

    private func isLongTweetText(_ text: String) -> Bool {
        text.count > 480 || text.filter({ $0 == "\n" }).count >= 9
    }

    private func linkifiedText(_ text: String) -> AttributedString {
        var attr = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return attr
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in detector.matches(in: text, options: [], range: nsRange) {
            guard let url = match.url,
                  let swiftRange = Range(match.range, in: text),
                  let attrRange = Range(swiftRange, in: attr) else { continue }
            attr[attrRange].link = url
            attr[attrRange].foregroundColor = Color(uiColor: .systemBlue)
        }
        return attr
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                if let avatarStr = payload.avatarURL, let avatarURL = URL(string: avatarStr) {
                    FixedAspectImage(
                        url: avatarURL,
                        height: 40,
                        cornerRadius: 20,
                        placeholder: {
                            SourceFaviconView(domain: "x.com", fallbackTitle: payload.authorName, size: 40, cornerRadius: 20)
                        },
                        failure: {
                            SourceFaviconView(domain: "x.com", fallbackTitle: payload.authorName, size: 40, cornerRadius: 20)
                        }
                    )
                    .frame(width: 40, height: 40)
                } else {
                    SourceFaviconView(domain: "x.com", fallbackTitle: payload.authorName, size: 40, cornerRadius: 20)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(payload.authorName)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                        .lineLimit(1)
                    Text("@\(payload.screenName)")
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Button {
                    if let url = URL(string: payload.tweetURL) {
                        #if canImport(UIKit)
                        UIApplication.shared.open(url)
                        #else
                        openURL(url)
                        #endif
                    }
                } label: {
                    Text("𝕏")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme).opacity(0.85))
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open post on X")
            }

            let primaryText = (!showBilingual ? translatedText : nil) ?? payload.text
            let canCollapse = isLongTweetText(primaryText)
            if !primaryText.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(linkifiedText(primaryText))
                        .font(.body)
                        .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                        .tint(Color(uiColor: .systemBlue))
                        .lineSpacing(4)
                        .lineLimit(canCollapse && !isExpanded ? 10 : nil)
                        .fixedSize(horizontal: false, vertical: true)

                    if canCollapse {
                        Button {
                            withAnimation(.snappy(duration: 0.22)) {
                                isExpanded.toggle()
                            }
                        } label: {
                            Text(isExpanded ? "Show less" : "Show more")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBlue))
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if showBilingual, let translatedText, !translatedText.isEmpty, translatedText != payload.text {
                Text(translatedText)
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineSpacing(4)
                    .lineLimit(canCollapse && !isExpanded ? 10 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.accentColor.opacity(0.45))
                            .frame(width: 2)
                    }
            }

            if let videoStr = payload.videoURL, let videoURL = URL(string: videoStr) {
                InlineVideoBlockView(
                    videoURL: videoURL,
                    posterURL: payload.videoPosterURL.flatMap(URL.init(string:)),
                    surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme),
                    height: 200
                )
            } else if !payload.imageURLs.isEmpty {
                VStack(spacing: 8) {
                    ForEach(payload.imageURLs.prefix(4), id: \.self) { imgStr in
                        if let imgURL = URL(string: imgStr) {
                            NaturalFitRemoteImage(
                                url: imgURL,
                                cornerRadius: 10,
                                maxHeight: 420,
                                surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme),
                                onOpenFullScreen: onOpenFullScreen
                            )
                        }
                    }
                }
            }

            if let quoted = payload.quotedTweet {
                nestedQuotedTweetCard(quoted)
            }

            if let posted = formattedPostedDate {
                Text(posted)
                    .font(.footnote)
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .padding(.top, 2)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(theme.secondarySurfaceColor(for: systemColorScheme).opacity(0.45))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(systemColorScheme == .dark ? 0.16 : 0.12), lineWidth: 1)
        )
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func nestedQuotedTweetCard(_ quoted: EmbeddedQuotedTweet) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let avatarStr = quoted.avatarURL, let avatarURL = URL(string: avatarStr) {
                    FixedAspectImage(
                        url: avatarURL,
                        height: 22,
                        cornerRadius: 11,
                        placeholder: {
                            SourceFaviconView(domain: "x.com", fallbackTitle: quoted.authorName, size: 22, cornerRadius: 11)
                        },
                        failure: {
                            SourceFaviconView(domain: "x.com", fallbackTitle: quoted.authorName, size: 22, cornerRadius: 11)
                        }
                    )
                    .frame(width: 22, height: 22)
                } else {
                    SourceFaviconView(domain: "x.com", fallbackTitle: quoted.authorName, size: 22, cornerRadius: 11)
                }

                Text(quoted.authorName)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .lineLimit(1)

                Text("@\(quoted.screenName)")
                    .font(.footnote)
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineLimit(1)

                if let ts = quoted.createdTimestamp {
                    Text("· \(Date(timeIntervalSince1970: ts).formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            if let articleTitle = quoted.articleTitle, !articleTitle.isEmpty {
                Button {
                    if let url = URL(string: quoted.tweetURL) {
                        openURL(url)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        if let coverStr = quoted.articleCoverURL, let coverURL = URL(string: coverStr) {
                            FixedAspectImage(
                                url: coverURL,
                                height: 150,
                                cornerRadius: 0,
                                contentMode: .fill,
                                placeholder: {
                                    theme.secondarySurfaceColor(for: systemColorScheme)
                                },
                                failure: { EmptyView() }
                            )
                            .overlay(alignment: .bottom) {
                                LinearGradient(
                                    colors: [.clear, theme.secondarySurfaceColor(for: systemColorScheme)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                                .frame(height: 54)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("𝕏 Article")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))

                            Text(articleTitle)
                                .font(.title3.weight(.bold))
                                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)

                            if let preview = quoted.articlePreview, !preview.isEmpty {
                                Text(preview)
                                    .font(.subheadline)
                                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, quoted.articleCoverURL != nil ? 4 : 14)
                        .padding(.bottom, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .background(theme.secondarySurfaceColor(for: systemColorScheme))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if !quoted.text.isEmpty {
                Text(linkifiedText(quoted.text))
                    .font(.subheadline)
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .tint(Color(uiColor: .systemBlue))
                    .lineSpacing(3)
                    .lineLimit(8)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let videoStr = quoted.videoURL, let videoURL = URL(string: videoStr) {
                InlineVideoBlockView(
                    videoURL: videoURL,
                    posterURL: quoted.videoPosterURL.flatMap(URL.init(string:)),
                    surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme),
                    height: 170
                )
            } else if let firstImg = quoted.imageURLs.first, let imgURL = URL(string: firstImg) {
                NaturalFitRemoteImage(
                    url: imgURL,
                    cornerRadius: 8,
                    maxHeight: 280,
                    surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme),
                    onOpenFullScreen: onOpenFullScreen
                )
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(theme.backgroundColor(for: systemColorScheme).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(systemColorScheme == .dark ? 0.14 : 0.10), lineWidth: 1)
        )
    }
}

// MARK: - Figma 03G · Paywall & Original-Site Handoff Views

/// `03G.01` — Preview + Soft Fade Handoff:
/// Renders 1–2 public lead paragraphs fading smoothly into the reader paper background over ~80pt,
/// followed by a calm grouped Handoff Card with zero error chrome and zero Liquid Glass.
public struct PaywallPreviewHandoffSection: View {
    public let item: LibraryItemViewModel
    public let previewBlocks: [ContentBlock]
    public let appearance: ReaderAppearanceSettings
    public let theme: ReaderTheme
    public let onOpenOriginal: () -> Void
    public let onArchive: () -> Void
    public let onRemoveFromQueue: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @State private var isConfirmingDelete: Bool = false

    public init(
        item: LibraryItemViewModel,
        previewBlocks: [ContentBlock],
        appearance: ReaderAppearanceSettings,
        theme: ReaderTheme,
        onOpenOriginal: @escaping () -> Void,
        onArchive: @escaping () -> Void,
        onRemoveFromQueue: @escaping () -> Void
    ) {
        self.item = item
        self.previewBlocks = previewBlocks
        self.appearance = appearance
        self.theme = theme
        self.onOpenOriginal = onOpenOriginal
        self.onArchive = onArchive
        self.onRemoveFromQueue = onRemoveFromQueue
    }

    private var cleanHost: String {
        LiveWebArticleExtractor.cleanPublisherHost(for: item.sourceDomain)
    }

    private var paperBackground: Color {
        theme.backgroundColor(for: systemColorScheme)
    }

    private var bodyFont: Font {
        appearance.pairedBodyFont(size: appearance.fontSize)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ZStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Array(previewBlocks.prefix(2))) { block in
                        Text(block.plainText)
                            .font(bodyFont)
                            .lineSpacing(appearance.lineSpacing)
                            .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 12)

                LinearGradient(
                    colors: [
                        paperBackground.opacity(0),
                        paperBackground.opacity(0.82),
                        paperBackground
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 84)
                .allowsHitTesting(false)
            }

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    Text("Subscriber-Only Article")
                        .font(.headline)
                        .foregroundStyle(.primary)
                }

                Text("ReaderPod respects publisher paywalls. Continue on \(cleanHost) to read with your subscription — your Safari login works automatically.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    onOpenOriginal()
                } label: {
                    HStack(spacing: 6) {
                        Text("Continue on \(cleanHost)")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(Color.primary, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)

                HStack(spacing: 12) {
                    Spacer(minLength: 0)
                    Button {
                        onArchive()
                    } label: {
                        Text("Archive")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(minHeight: 44)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Text("·")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)

                    Button(role: .destructive) {
                        isConfirmingDelete = true
                    } label: {
                        Text("Delete")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(DesignTokens.Colors.destructive)
                            .frame(minHeight: 44)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
                .padding(.top, -4)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                theme.secondarySurfaceColor(for: systemColorScheme),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(systemColorScheme == .dark ? 0.12 : 0.08),
                        lineWidth: 0.5
                    )
            )
            .accessibilityElement(children: .contain)
            .confirmationDialog(
                "Delete article?",
                isPresented: $isConfirmingDelete,
                titleVisibility: .visible
            ) {
                Button("Delete Article", role: .destructive) {
                    onRemoveFromQueue()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently removes the article from your library.")
            }
        }
    }
}

/// `03G.02` — Strict Paywall / Zero Preview Direct Handoff:
/// Centered publisher identity, subtle paywalled capsule tag, centered serif title, metadata,
/// and calm grouped Safari View handoff card.
public struct PaywallDirectHandoffView: View {
    public let item: LibraryItemViewModel
    public let theme: ReaderTheme
    public let onOpenOriginal: () -> Void
    public let onKeepInQueue: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    public init(
        item: LibraryItemViewModel,
        theme: ReaderTheme,
        onOpenOriginal: @escaping () -> Void,
        onKeepInQueue: @escaping () -> Void
    ) {
        self.item = item
        self.theme = theme
        self.onOpenOriginal = onOpenOriginal
        self.onKeepInQueue = onKeepInQueue
    }

    private var cleanHost: String {
        LiveWebArticleExtractor.cleanPublisherHost(for: item.sourceDomain)
    }

    private var publisherName: String {
        LiveWebArticleExtractor.publisherDisplayName(for: item.sourceDomain)
    }

    private var metadataLine: String {
        var parts: [String] = []
        let author = item.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        if !author.isEmpty && author.caseInsensitiveCompare(cleanHost) != .orderedSame {
            parts.append(author)
        }
        let dateText = (item.publishedAt ?? item.savedAt).formatted(date: .abbreviated, time: .omitted)
        parts.append(dateText)
        return parts.joined(separator: " · ")
    }

    public var body: some View {
        VStack(spacing: 18) {
            SourceFaviconView(
                domain: item.sourceDomain,
                fallbackTitle: publisherName,
                artworkURL: ArticleEditorialMetadata.heroImageURL(for: item),
                size: 64,
                cornerRadius: 16
            )
            .padding(.top, 16)

            HStack(spacing: 5) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text("\(cleanHost) · Subscriber-Only")
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                theme.secondarySurfaceColor(for: systemColorScheme),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        Color.primary.opacity(systemColorScheme == .dark ? 0.12 : 0.08),
                        lineWidth: 0.5
                    )
            )

            Text(item.title)
                .font(.system(.title2, design: .serif).weight(.bold))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)

            if !metadataLine.isEmpty {
                Text(metadataLine)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    Text("Read on \(publisherName)")
                        .font(.headline)
                        .foregroundStyle(.primary)
                }

                Text("ReaderPod respects publisher paywalls. Open this article in Safari to read with your subscription automatically.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    onOpenOriginal()
                } label: {
                    HStack(spacing: 6) {
                        Text("Open in Safari")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(Color.primary, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)

                Button {
                    onKeepInQueue()
                } label: {
                    Text("Keep in Queue")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, -4)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                theme.secondarySurfaceColor(for: systemColorScheme),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(systemColorScheme == .dark ? 0.12 : 0.08),
                        lineWidth: 0.5
                    )
            )
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
    }
}

/// `03G.03` — Compact Pre-Import / Post-Save Notice Sheet when saving a non-allowlisted paywalled URL.
public struct PaywallSavedNoticeSheet: View {
    public let item: LibraryItemViewModel
    public let onOpenInSafari: () -> Void
    public let onKeepInQueue: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    public init(
        item: LibraryItemViewModel,
        onOpenInSafari: @escaping () -> Void,
        onKeepInQueue: @escaping () -> Void
    ) {
        self.item = item
        self.onOpenInSafari = onOpenInSafari
        self.onKeepInQueue = onKeepInQueue
    }

    private var cleanHost: String {
        LiveWebArticleExtractor.cleanPublisherHost(for: item.sourceDomain)
    }

    private var publisherName: String {
        LiveWebArticleExtractor.publisherDisplayName(for: item.sourceDomain)
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    SourceFaviconView(
                        domain: item.sourceDomain,
                        fallbackTitle: publisherName,
                        size: 44,
                        cornerRadius: 12
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Saved to Queue")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text("\(publisherName) · Subscriber-Only")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Text("ReaderPod respects publisher paywalls. This article is saved to your Queue so you can open it in Safari with your subscription login.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(cleanHost)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Text("Safari ↗")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07), in: Capsule())
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
                .background(
                    Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08),
                            lineWidth: 0.5
                        )
                )

                VStack(spacing: 6) {
                    Button {
                        onOpenInSafari()
                    } label: {
                        HStack(spacing: 6) {
                            Text("Open in Safari")
                                .font(.subheadline.weight(.semibold))
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Color.primary, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        onKeepInQueue()
                    } label: {
                        Text("Keep in Queue")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 22)
            .padding(.bottom, 16)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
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
