import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Apple News–inspired brand-colored publication masthead band.
///
/// Sits cleanly BELOW the iOS 26 floating Liquid Glass navigation bar while seamlessly extending its
/// auto-extracted brand color upward behind the translucent toolbar, status bar, and rubber-band
/// overscroll — eliminating white fog over hero artwork and adapting automatically to every site.
///
/// Rendering hierarchy (zero hardcoded publisher whitelists):
/// 1. X Posts / X Articles: real official `BrandX` asset (`BrandXMarkView`) on obsidian black — never fake text `X`/`𝕏`.
/// 2. Permanent Cloudflare R2 horizontal wordmark PNG (hydrated on Frame 0 from Discover or via
///    `PublisherBrandRegistryClient`; rasterized once at the Edge from SVG via `@resvg/resvg-wasm`).
/// 3. Universal publication icon (`SourceFaviconView`) + first-party `og:site_name` (or clean domain) in editorial serif.
struct ArticlePublicationMastheadView: View {
    let domain: String
    let sourceType: SourceType
    let publicationTitle: String
    let theme: ReaderTheme

    @Environment(\.colorScheme) private var systemColorScheme
    @State private var resolvedBrandColor: Color?
    @State private var resolvedSiteName: String?
    @State private var brandMetadataRevision: Int = 0
    #if canImport(UIKit)
    @State private var resolvedWordmark: PublisherWordmarkService.ResolvedWordmark?
    #endif

    static func resolvedTitle(for item: LibraryItemViewModel) -> String {
        switch item.sourceType {
        case .xArticle: return "X Article"
        case .xPost: return "X"
        case .wechat: return "WeChat"
        case .youtube: return "YouTube"
        case .podcast: return "Podcast"
        case .web:
            let domain = AuthorIdentityMatcher.normalizedDomain(from: item.sourceDomain)
            if let discoveredSiteName = EditorialBrandMetadataCache.siteName(for: domain),
               !discoveredSiteName.isEmpty {
                return discoveredSiteName
            }
            return domain
        }
    }

    init(
        domain: String,
        sourceType: SourceType,
        publicationTitle: String,
        theme: ReaderTheme
    ) {
        self.domain = domain
        self.sourceType = sourceType
        self.publicationTitle = publicationTitle
        self.theme = theme
        let normalizedDomain = AuthorIdentityMatcher.normalizedDomain(from: domain)
        self._resolvedBrandColor = State(
            initialValue: EditorialBrandColorExtractor.cachedBannerColor(for: normalizedDomain)
        )
        self._resolvedSiteName = State(
            initialValue: EditorialBrandMetadataCache.siteName(for: normalizedDomain)
        )
        #if canImport(UIKit)
        let isXSource = sourceType == .xPost || sourceType == .xArticle
        self._resolvedWordmark = State(
            initialValue: isXSource ? nil : PublisherWordmarkService.cachedWordmark(for: normalizedDomain)
        )
        #endif
    }

    private var isXSource: Bool {
        sourceType == .xPost || sourceType == .xArticle
    }

    private var displayTitle: String {
        if sourceType == .web, let resolvedSiteName, !resolvedSiteName.isEmpty {
            return resolvedSiteName
        }
        return publicationTitle
    }

    private var activeBannerColor: Color {
        if isXSource {
            return Color.black
        }
        return resolvedBrandColor
            ?? DesignTokens.Colors.editorialMastheadFallback(for: theme, colorScheme: systemColorScheme)
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            mastheadMarkContent
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 52)
        .padding(.horizontal, DesignTokens.Spacing.xl)
        .padding(.top, DesignTokens.Spacing.xs)
        .padding(.bottom, DesignTokens.Spacing.md)
        .background(alignment: .bottom) {
            activeBannerColor
                .frame(height: 460)
                .animation(.easeOut(duration: 0.25), value: resolvedBrandColor)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(height: DesignTokens.Border.hairline)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Published by \(displayTitle)")
        .accessibilityIdentifier("reader.publicationMasthead")
        .task(id: "\(domain)|\(sourceType.rawValue)|\(publicationTitle)") {
            let normalizedDomain = AuthorIdentityMatcher.normalizedDomain(from: domain)
            resolvedSiteName = EditorialBrandMetadataCache.siteName(for: normalizedDomain)
            if isXSource {
                resolvedBrandColor = nil
                #if canImport(UIKit)
                resolvedWordmark = nil
                #endif
                return
            }
            guard !normalizedDomain.isEmpty, normalizedDomain.contains(".") else { return }

            resolvedBrandColor = EditorialBrandColorExtractor.cachedBannerColor(for: normalizedDomain)
            #if canImport(UIKit)
            resolvedWordmark = PublisherWordmarkService.cachedWordmark(for: normalizedDomain)
            #endif

            if !EditorialBrandMetadataCache.hasPermanentBrandMetadata(for: normalizedDomain) {
                let localThemeHex = EditorialBrandMetadataCache.themeColorHex(for: normalizedDomain)
                let localSiteName = EditorialBrandMetadataCache.siteName(for: normalizedDomain)
                if let profile = await PublisherBrandRegistryClient.resolve(
                    domain: normalizedDomain,
                    themeColorHint: localThemeHex,
                    siteNameHint: localSiteName
                ) {
                    guard !Task.isCancelled else { return }
                    if let updatedSiteName = EditorialBrandMetadataCache.siteName(for: normalizedDomain) ?? profile.siteName,
                       !updatedSiteName.isEmpty {
                        resolvedSiteName = updatedSiteName
                    }
                    if let refreshedColor = EditorialBrandColorExtractor.cachedBannerColor(for: normalizedDomain) {
                        resolvedBrandColor = refreshedColor
                    }
                    brandMetadataRevision += 1
                }
            }

            guard !Task.isCancelled else { return }

            if let cachedColor = EditorialBrandColorExtractor.cachedBannerColor(for: normalizedDomain) {
                resolvedBrandColor = cachedColor
            } else if let extractedColor = await EditorialBrandColorExtractor.resolveBannerColor(for: normalizedDomain) {
                guard !Task.isCancelled else { return }
                resolvedBrandColor = extractedColor
            }

            #if canImport(UIKit)
            if resolvedWordmark == nil,
               let mark = await PublisherWordmarkService.resolveWordmark(for: normalizedDomain) {
                guard !Task.isCancelled else { return }
                resolvedWordmark = mark
            }
            #endif
        }
    }

    @ViewBuilder
    private var mastheadMarkContent: some View {
        if isXSource {
            HStack(spacing: DesignTokens.Spacing.xs) {
                BrandXMarkView(size: sourceType == .xArticle ? 22 : 26, style: .masthead)
                if sourceType == .xArticle {
                    Text("ARTICLE")
                        .font(.caption.weight(.semibold))
                        .tracking(1.6)
                        .foregroundStyle(Color.white.opacity(0.88))
                }
            }
        } else {
            #if canImport(UIKit)
            if let wordmark = resolvedWordmark {
                wordmarkImageView(wordmark)
            } else {
                universalEditorialMark
            }
            #else
            universalEditorialMark
            #endif
        }
    }

    #if canImport(UIKit)
    @ViewBuilder
    private func wordmarkImageView(_ wordmark: PublisherWordmarkService.ResolvedWordmark) -> some View {
        let baseImage = Image(uiImage: wordmark.image)
            .resizable()
            .interpolation(.high)
        if wordmark.needsWhiteTint {
            baseImage
                .renderingMode(.template)
                .scaledToFit()
                .foregroundStyle(.white)
                .frame(maxWidth: 240, maxHeight: 28)
        } else {
            baseImage
                .scaledToFit()
                .frame(maxWidth: 240, maxHeight: 28)
        }
    }
    #endif

    private var universalEditorialMark: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if !domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                SourceFaviconView(
                    domain: domain,
                    fallbackTitle: displayTitle,
                    size: 22,
                    cornerRadius: 5,
                    preferSiteIconOnly: true
                )
                .id(brandMetadataRevision)
            }
            Text(displayTitle)
                .font(.system(.title3, design: .serif, weight: .bold))
                .tracking(0.3)
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

struct ArticleReaderHeroMediaSection: View {
    let heroVideo: ArticleHeroVideoDescriptor?
    let heroBannerURL: URL?
    let heroLoadFailed: Bool
    let caption: String?
    let theme: ReaderTheme
    let onPlayVideo: (ArticleHeroVideoDescriptor) -> Void
    let onImageLoadFailed: () -> Void
    let onOpenFullScreenImage: (URL) -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if let heroVideo {
            ArticleHeroVideoBannerView(
                video: heroVideo,
                theme: theme,
                onPlay: { onPlayVideo(heroVideo) }
            )
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .strokeBorder(
                        DesignTokens.Colors.hairlineBorder(for: systemColorScheme, contrast: contrast),
                        lineWidth: DesignTokens.Border.hairline
                    )
            }
        } else if let heroBannerURL, !heroLoadFailed {
            ArticleHeroBannerView(
                url: heroBannerURL,
                caption: caption,
                theme: theme,
                horizontalPadding: 0,
                onImageLoadFailed: onImageLoadFailed,
                onOpenFullScreen: onOpenFullScreenImage
            )
        }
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
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            FixedAspectImage(
                url: url,
                aspectRatio: 1.5,
                cornerRadius: DesignTokens.Radius.md,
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
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .strokeBorder(
                        DesignTokens.Colors.hairlineBorder(for: systemColorScheme, contrast: contrast),
                        lineWidth: DesignTokens.Border.hairline
                    )
            }
            .frame(maxWidth: .infinity)

            if let caption, !caption.isEmpty {
                Text(caption)
                    .font(.system(.footnote, design: .serif))
                    .italic()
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
                    domain: item.sourceDomain,
                    sampleTitle: authorHint,
                    authorID: effectiveAuthorID,
                    xHandle: AuthorIdentityMatcher.extractXHandle(from: item.canonicalURL),
                    articleURL: item.canonicalURL,
                    refresh: false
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

struct ReaderMoreOptionsMenu: View {
    let canonicalURL: String
    let title: String
    let isFavorite: Bool
    let isPersistedInLibrary: Bool
    let isArchived: Bool
    let onAppearance: () -> Void
    let onFindInArticle: () -> Void
    let onNotebook: () -> Void
    let onViewOriginal: () -> Void
    let onToggleFavorite: () -> Void
    let onEditTags: () -> Void
    let onToggleArchive: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Menu {
            Section {
                Button(action: onAppearance) { Label("Appearance", systemImage: "textformat.size") }
                Button(action: onFindInArticle) { Label("Find in Article", systemImage: "magnifyingglass") }
                Button(action: onNotebook) { Label("Notebook", systemImage: "book.pages") }
            }
            Section {
                if let shareURL = URL(string: canonicalURL) {
                    ShareLink(item: shareURL, subject: Text(title)) { Label("Share", systemImage: "square.and.arrow.up") }
                }
                Button(action: onViewOriginal) { Label("View Original", systemImage: "safari") }
                Button(action: onToggleFavorite) {
                    Label(isFavorite ? "Remove Favorite" : "Favorite", systemImage: isFavorite ? "star.fill" : "star")
                }
            }
            if isPersistedInLibrary {
                Section {
                    Button(action: onEditTags) { Label("Edit Tags", systemImage: "tag") }
                    Button(action: onToggleArchive) {
                        Label(isArchived ? "Move to Queue" : "Archive", systemImage: isArchived ? "tray.and.arrow.down" : "archivebox")
                    }
                    Button(role: .destructive, action: onDelete) { Label("Delete", systemImage: "trash") }
                }
            }
        } label: {
            Image(systemName: "ellipsis").font(.subheadline.weight(.medium))
        }
        .accessibilityLabel("More reading options")
    }
}
