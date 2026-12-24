import os
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// RAII lease tracking `ReaderPodAppStore.activeReaderDepth` and the active Reader's open article identity
/// cleanly across interactive push/pop transitions and background ID reconciliation.
final class ReaderDepthLease: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private let leaseToken = UUID()
    private var store: ReaderPodAppStore?

    @MainActor func acquire(store: ReaderPodAppStore, item: LibraryItemViewModel? = nil) {
        lock.lock()
        let acquired: Bool
        if self.store == nil {
            self.store = store
            acquired = true
        } else {
            acquired = false
        }
        lock.unlock()
        if acquired { store.activeReaderDepth += 1 }
        if let item {
            store.registerOpenReaderLease(token: leaseToken, item: item)
        }
    }

    @MainActor func updateItem(_ item: LibraryItemViewModel, in store: ReaderPodAppStore) {
        lock.lock()
        let isHeld = self.store === store
        lock.unlock()
        if isHeld {
            store.registerOpenReaderLease(token: leaseToken, item: item)
        }
    }

    @MainActor func release(isShowingAuthorDetail: Bool, hasPushedSimilar: Bool) {
        guard !isShowingAuthorDetail && !hasPushedSimilar else { return }
        lock.lock()
        let target = self.store
        self.store = nil
        lock.unlock()
        if let target {
            target.unregisterOpenReaderLease(token: leaseToken)
            target.activeReaderDepth = max(0, target.activeReaderDepth - 1)
        }
    }

    deinit {
        lock.lock()
        let target = self.store
        self.store = nil
        lock.unlock()
        let token = leaseToken
        if let target {
            Task { @MainActor in
                target.unregisterOpenReaderLease(token: token)
                target.activeReaderDepth = max(0, target.activeReaderDepth - 1)
            }
        }
    }
}

/// Apple News–aligned signal-driven publication masthead band.
///
/// Sits cleanly BELOW the iOS 26 floating Liquid Glass navigation bar while seamlessly extending its
/// resolved editorial canvas upward behind the translucent toolbar, status bar, and rubber-band
/// overscroll — adapting automatically across Apple News's 3 archetypes with zero hardcoded domain lists:
/// 1. Seamless Light (e.g. chromatic crimson wordmark on crisp white paper — un-tinted).
/// 2. Tinted Light (`#F3F4F6` subtle editorial band with black/monochrome wordmark or favicon + serif title).
/// 3. Dark Brand (pure `#000000` or genuine deep-dark brand hex `L <= 0.055`, e.g. `#00262F`, + light wordmark,
///    or X Posts / X Articles with official `BrandX`, or Dark Reader themes).
struct ArticlePublicationMastheadView: View {
    let domain: String
    let sourceType: SourceType
    let publicationTitle: String
    let theme: ReaderTheme
    var onSurfacePolarityChanged: ((Bool) -> Void)? = nil
    var onSiteNameResolved: ((String) -> Void)? = nil

    @Environment(\.colorScheme) private var systemColorScheme
    @State private var resolvedBrandHex: String?
    @State private var resolvedDarkSurfaceHex: String?
    @State private var resolvedSiteName: String?
    @State private var brandMetadataRevision: Int = 0
    #if canImport(UIKit)
    @State private var resolvedWordmarkSet: PublisherWordmarkService.ResolvedWordmarkSet?
    #endif

    static func resolvedTitle(for item: LibraryItemViewModel) -> String {
        switch item.sourceType {
        case .xArticle: return String(localized: "X Article")
        case .xPost: return "X"
        case .wechat: return String(localized: "WeChat")
        case .youtube: return "YouTube"
        case .podcast: return String(localized: "Podcast")
        case .pdf: return "PDF"
        case .epub: return "EPUB"
        case .web:
            let effectiveDomain = item.effectivePublisherDomain
            if !LiveWebArticleExtractor.isAggregatorWrapperHost(effectiveDomain) {
                if let discoveredSiteName = EditorialBrandMetadataCache.siteName(for: effectiveDomain),
                   !discoveredSiteName.isEmpty {
                    return discoveredSiteName
                }
                let displayName = LiveWebArticleExtractor.publisherDisplayName(for: effectiveDomain)
                if !displayName.isEmpty {
                    return displayName
                }
            }
            let fallbackName = item.effectivePublisherDisplayName
            if !fallbackName.isEmpty && !LiveWebArticleExtractor.isAggregatorWrapperHost(fallbackName) {
                return fallbackName
            }
            return AuthorIdentityMatcher.normalizedDomain(from: item.sourceDomain)
        }
    }

    /// Synchronous Frame-0 prediction of whether the masthead canvas is dark, keeping the initial
    /// navigation bar & status bar color scheme aligned with zero flash on view push.
    static func predictedIsDarkSurface(
        domain: String,
        sourceType: SourceType,
        theme: ReaderTheme,
        colorScheme: ColorScheme
    ) -> Bool {
        let isXSource = sourceType == .xPost || sourceType == .xArticle
        let brandDomain = EditorialMastheadPolicy.canonicalBrandDomain(for: domain, sourceType: sourceType)
        let skipRemoteBrand = EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: domain, sourceType: sourceType)
        let brandHex = isXSource ? nil : EditorialBrandColorExtractor.cachedTrueBrandHex(for: brandDomain)
        let darkSurfaceHex = (isXSource || skipRemoteBrand) ? nil : EditorialBrandMetadataCache.darkSurfaceColorHex(for: brandDomain)
        #if canImport(UIKit)
        let wordmarks = (isXSource || skipRemoteBrand) ? nil : PublisherWordmarkService.cachedWordmarkSet(for: brandDomain)
        let darkMetrics = wordmarks?.lightCanvasLogo?.metrics
        let lightMetrics = wordmarks?.darkCanvasLogo?.metrics
        #else
        let darkMetrics: EditorialWordmarkVisualMetrics? = nil
        let lightMetrics: EditorialWordmarkVisualMetrics? = nil
        #endif
        return EditorialMastheadPolicy.decide(
            isXSource: isXSource,
            isDarkReaderTheme: Self.isDarkReaderTheme(theme, systemColorScheme: colorScheme),
            brandColorHex: brandHex,
            darkSurfaceColorHex: darkSurfaceHex,
            darkInkWordmarkMetrics: darkMetrics,
            lightInkWordmarkMetrics: lightMetrics
        ).isDarkSurface
    }

    private static func isDarkReaderTheme(_ theme: ReaderTheme, systemColorScheme: ColorScheme) -> Bool {
        switch theme {
        case .dark, .carbon, .pureBlack:
            return true
        case .matchSystem:
            return systemColorScheme == .dark
        case .light, .paper, .sepia, .dawn, .forest, .winter:
            return false
        }
    }

    init(
        domain: String,
        sourceType: SourceType,
        publicationTitle: String,
        theme: ReaderTheme,
        onSurfacePolarityChanged: ((Bool) -> Void)? = nil,
        onSiteNameResolved: ((String) -> Void)? = nil
    ) {
        self.domain = domain
        self.sourceType = sourceType
        self.publicationTitle = publicationTitle
        self.theme = theme
        self.onSurfacePolarityChanged = onSurfacePolarityChanged
        self.onSiteNameResolved = onSiteNameResolved
        let brandDomain = EditorialMastheadPolicy.canonicalBrandDomain(for: domain, sourceType: sourceType)
        let isXSource = sourceType == .xPost || sourceType == .xArticle
        let skipRemoteBrand = EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: domain, sourceType: sourceType)
        self._resolvedBrandHex = State(
            initialValue: isXSource ? nil : EditorialBrandColorExtractor.cachedTrueBrandHex(for: brandDomain)
        )
        self._resolvedDarkSurfaceHex = State(
            initialValue: (isXSource || skipRemoteBrand) ? nil : EditorialBrandMetadataCache.darkSurfaceColorHex(for: brandDomain)
        )
        self._resolvedSiteName = State(
            initialValue: EditorialBrandMetadataCache.siteName(for: brandDomain)
        )
        #if canImport(UIKit)
        self._resolvedWordmarkSet = State(
            initialValue: (isXSource || skipRemoteBrand) ? nil : PublisherWordmarkService.cachedWordmarkSet(for: brandDomain)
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

    private var mastheadDecision: EditorialMastheadDecision {
        #if canImport(UIKit)
        let darkInkMetrics = resolvedWordmarkSet?.lightCanvasLogo?.metrics
        let lightInkMetrics = resolvedWordmarkSet?.darkCanvasLogo?.metrics
        #else
        let darkInkMetrics: EditorialWordmarkVisualMetrics? = nil
        let lightInkMetrics: EditorialWordmarkVisualMetrics? = nil
        #endif
        return EditorialMastheadPolicy.decide(
            isXSource: isXSource,
            isDarkReaderTheme: Self.isDarkReaderTheme(theme, systemColorScheme: systemColorScheme),
            brandColorHex: resolvedBrandHex,
            darkSurfaceColorHex: resolvedDarkSurfaceHex,
            darkInkWordmarkMetrics: darkInkMetrics,
            lightInkWordmarkMetrics: lightInkMetrics
        )
    }

    private func bannerSurfaceColor(for decision: EditorialMastheadDecision) -> Color {
        switch decision.surfaceStyle {
        case .seamlessLight:
            return theme.backgroundColor(for: systemColorScheme)
        case .tintedLight:
            return DesignTokens.Colors.editorialMastheadLightBand(for: theme, colorScheme: systemColorScheme)
        case .darkBrand:
            if let hexColor = DesignTokens.Colors.color(fromVerifiedHex: decision.darkBannerHex) {
                return hexColor
            }
            return DesignTokens.Colors.editorialMastheadFallback(for: theme, colorScheme: systemColorScheme)
        }
    }

    var body: some View {
        let decision = mastheadDecision
        HStack(spacing: DesignTokens.Spacing.sm) {
            mastheadMarkContent(for: decision)
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 54)
        .padding(.horizontal, DesignTokens.Spacing.xl)
        .padding(.top, DesignTokens.Spacing.xs)
        .padding(.bottom, DesignTokens.Spacing.md)
        .background(alignment: .bottom) {
            bannerSurfaceColor(for: decision)
                .frame(height: 460)
                .animation(.easeOut(duration: 0.22), value: decision)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(DesignTokens.Colors.editorialMastheadHairline(for: decision.surfaceStyle))
                .frame(height: DesignTokens.Border.hairline)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Published by \(displayTitle)")
        .accessibilityIdentifier("reader.publicationMasthead")
        .onAppear {
            onSurfacePolarityChanged?(decision.isDarkSurface)
        }
        .onChange(of: decision.isDarkSurface) { _, isDark in
            onSurfacePolarityChanged?(isDark)
        }
        .task(id: "\(domain)|\(sourceType.rawValue)|\(publicationTitle)") {
            let brandDomain = EditorialMastheadPolicy.canonicalBrandDomain(for: domain, sourceType: sourceType)
            let skipRemoteBrand = EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: domain, sourceType: sourceType)
            resolvedSiteName = EditorialBrandMetadataCache.siteName(for: brandDomain)
            if isXSource {
                resolvedBrandHex = nil
                resolvedDarkSurfaceHex = nil
                #if canImport(UIKit)
                resolvedWordmarkSet = nil
                #endif
                return
            }
            guard !brandDomain.isEmpty, brandDomain.contains(".") else { return }

            resolvedBrandHex = EditorialBrandColorExtractor.cachedTrueBrandHex(for: brandDomain)
            resolvedDarkSurfaceHex = skipRemoteBrand ? nil : EditorialBrandMetadataCache.darkSurfaceColorHex(for: brandDomain)
            #if canImport(UIKit)
            resolvedWordmarkSet = skipRemoteBrand ? nil : PublisherWordmarkService.cachedWordmarkSet(for: brandDomain)
            #endif

            if !skipRemoteBrand && !EditorialBrandMetadataCache.hasPermanentBrandMetadata(for: brandDomain) {
                let localThemeHex = EditorialBrandMetadataCache.themeColorHex(for: brandDomain)
                let localSiteName = EditorialBrandMetadataCache.siteName(for: brandDomain)
                if let profile = await PublisherBrandRegistryClient.resolve(
                    domain: brandDomain,
                    themeColorHint: localThemeHex,
                    siteNameHint: localSiteName
                ) {
                    guard !Task.isCancelled else { return }
                    if let updatedSiteName = EditorialBrandMetadataCache.siteName(for: brandDomain) ?? profile.siteName,
                       !updatedSiteName.isEmpty {
                        resolvedSiteName = updatedSiteName
                        if sourceType == .web {
                            onSiteNameResolved?(updatedSiteName)
                        }
                    }
                    resolvedBrandHex = EditorialBrandColorExtractor.cachedTrueBrandHex(for: brandDomain)
                    resolvedDarkSurfaceHex = EditorialBrandMetadataCache.darkSurfaceColorHex(for: brandDomain)
                    brandMetadataRevision += 1
                }
            }

            guard !Task.isCancelled else { return }

            if resolvedBrandHex == nil,
               let extractedHex = await EditorialBrandColorExtractor.resolveTrueBrandHex(for: brandDomain) {
                guard !Task.isCancelled else { return }
                resolvedBrandHex = extractedHex
            }

            #if canImport(UIKit)
            if !skipRemoteBrand,
               let refreshedSet = await PublisherWordmarkService.resolveWordmarkSet(for: brandDomain) {
                guard !Task.isCancelled else { return }
                resolvedWordmarkSet = refreshedSet
            }
            #endif
        }
    }

    @ViewBuilder
    private func mastheadMarkContent(for decision: EditorialMastheadDecision) -> some View {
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
            if let wordmark = resolvedWordmarkSet?.preferredWordmark(preferDarkInk: decision.preferDarkInkWordmark) {
                wordmarkImageView(wordmark, decision: decision)
            } else {
                universalEditorialMark(for: decision)
            }
            #else
            universalEditorialMark(for: decision)
            #endif
        }
    }

    #if canImport(UIKit)
    @ViewBuilder
    private func wordmarkImageView(
        _ wordmark: PublisherWordmarkService.ResolvedWordmark,
        decision: EditorialMastheadDecision
    ) -> some View {
        let baseImage = Image(uiImage: wordmark.image)
            .resizable()
            .interpolation(.high)
        if decision.isDarkSurface && wordmark.needsWhiteTint {
            baseImage
                .renderingMode(.template)
                .scaledToFit()
                .foregroundStyle(.white)
                .frame(maxWidth: 250, maxHeight: 30)
        } else if !decision.isDarkSurface && wordmark.needsDarkTintOnLight {
            baseImage
                .renderingMode(.template)
                .scaledToFit()
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .frame(maxWidth: 250, maxHeight: 30)
        } else {
            baseImage
                .scaledToFit()
                .frame(maxWidth: 250, maxHeight: 30)
        }
    }
    #endif

    private func universalEditorialMark(for decision: EditorialMastheadDecision) -> some View {
        let titleColor: Color = {
            if decision.isDarkSurface {
                return .white
            }
            if let accentColor = DesignTokens.Colors.color(fromVerifiedHex: decision.lightAccentInkHex) {
                return accentColor
            }
            return theme.primaryTextColor(for: systemColorScheme)
        }()
        return HStack(spacing: DesignTokens.Spacing.sm) {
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
                .foregroundStyle(titleColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

struct ArticleReaderHeroMediaSection: View {
    let heroVideo: ArticleHeroVideoDescriptor?
    let heroBannerURL: URL?
    var articleRefererURL: URL? = nil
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
                refererURL: articleRefererURL,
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
    var refererURL: URL? = nil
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
                refererURL: refererURL,
                aspectRatio: 1.5,
                cornerRadius: DesignTokens.Radius.md,
                contentMode: .fill,
                enableFullScreenTap: true,
                onOpenFullScreen: onOpenFullScreen,
                placeholder: {
                    ZStack {
                        theme.secondarySurfaceColor(for: systemColorScheme)
                        DelayedInlineImageProgress()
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
    let authorProfile: AuthorEntityProfile?
    var authorID: String? = nil
    var preResolvedAvatarURL: URL? = nil
    let formattedPublishDate: String
    var showReadingTime: Bool = true
    var showsPublicationMasthead: Bool = false
    var mastheadPublicationTitle: String? = nil
    var isSummaryExpanded: Bool = false
    var isTranslating: Bool = false
    var isLoading: Bool = false
    let onTapAuthor: () -> Void
    var onTapSummary: (() -> Void)? = nil
    var onToggleTranslate: (() -> Void)? = nil

    @Environment(\.colorScheme) private var systemColorScheme
    @State private var remotePortraitURL: URL? = nil

    private var theme: ReaderTheme { appearance.theme }

    private var metadataLineText: String {
        showReadingTime
            ? String(localized: "\(formattedPublishDate) · \(max(1, item.estimatedMinutes)) min read")
            : formattedPublishDate
    }

    internal var bylineDisplayMode: ReaderHeaderBylineDisplayMode {
        let effectiveDomain = item.effectivePublisherDomain
        let resolvedTitle: String = {
            if let explicit = mastheadPublicationTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty {
                return explicit
            }
            return ArticlePublicationMastheadView.resolvedTitle(for: item)
        }()
        let publisherName = !resolvedTitle.isEmpty
            ? resolvedTitle
            : item.effectivePublisherDisplayName
        return ReaderHeaderBylinePolicy.decide(
            rawAuthors: item.authors,
            resolvedProfileDisplayName: authorProfile?.displayName,
            isPersonalSiteProfile: authorProfile?.isPersonalSite ?? false,
            publisherDisplayName: publisherName,
            publisherDomain: effectiveDomain,
            showsPublicationMasthead: showsPublicationMasthead
        )
    }

    static func displayTitle(for item: LibraryItemViewModel) -> String {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if item.sourceType == .xPost || item.sourceType == .xArticle,
           title.allSatisfy({ $0.isASCII && $0.isNumber }),
           title == URL(string: item.canonicalURL)?.lastPathComponent {
            return item.sourceType == .xPost
                ? String(localized: "X Post")
                : String(localized: "X Article")
        }
        return item.title
    }

    var body: some View {
        let displayMode = bylineDisplayMode
        let showsAuthorRow = isLoading || displayMode != .compactMetadataOnly

        VStack(alignment: .leading, spacing: 0) {
            if isLoading {
                authorBylineRow(displayName: String(localized: "Article author"))
            } else if case .author(let resolvedAuthorName) = displayMode {
                authorBylineRow(displayName: resolvedAuthorName)
            }

            VStack(spacing: DesignTokens.Spacing.md) {
                let translatedTitle = LiveTranslationCache.shared.translatedTitle(
                    for: item.articleID,
                    originalTitle: item.title,
                    targetLanguage: targetLanguage
                ) ?? ArticleTranslationHelper.translatedTitle(item.title, targetLanguage: targetLanguage)

                let articleTitle = Self.displayTitle(for: item)
                let primaryTitle = isLoading ? String(localized: "Article title loading")
                    : (languageMode == .fullTranslation && articleTitle == item.title ? translatedTitle : articleTitle)
                Text(appearance.pairedTitleAttributed(primaryTitle, size: 32))
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)

                if !isLoading && languageMode == .bilingual
                    && LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage)
                    && articleTitle == item.title && translatedTitle != item.title {
                    Text(appearance.pairedTitleAttributed(translatedTitle, size: 21))
                        .foregroundStyle(theme.translationTextColor(for: systemColorScheme))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                }

                if !isLoading && displayMode == .compactMetadataOnly {
                    Text(metadataLineText)
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("reader.header.compactMetadata")
                }

                let offersInlineTranslate = onToggleTranslate != nil
                    && LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage)
                if onTapSummary != nil || offersInlineTranslate {
                    HStack(spacing: 10) {
                        if let onTapSummary {
                            Button(action: onTapSummary) {
                                HStack(spacing: 6) {
                                    Image(systemName: "list.bullet.rectangle.portrait")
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
                            .accessibilityIdentifier(isSummaryExpanded ? "reader.summary.hide" : "reader.summary.show")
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
                    .padding(.top, DesignTokens.Spacing.xs)
                }
            }
            .padding(.top, showsAuthorRow ? DesignTokens.Spacing.xl : DesignTokens.Spacing.xs)
        }
        .padding(.bottom, DesignTokens.Spacing.sm)
    }

    @ViewBuilder
    private func authorBylineRow(displayName: String) -> some View {
        Button(action: onTapAuthor) {
            HStack(spacing: DesignTokens.Spacing.md) {
                let effectiveDomain = item.effectivePublisherDomain
                let effectiveAuthorID = authorID ?? item.authorID ?? authorProfile?.authorID
                let resolvedAvatarURL = remotePortraitURL
                    ?? preResolvedAvatarURL
                    ?? item.authorAvatarURL.flatMap(URL.init(string:))
                    ?? authorProfile?.avatarURL.flatMap(URL.init(string:))
                    ?? AuthorAvatarCache.url(authorID: effectiveAuthorID, itemID: item.id, authorName: displayName, domain: effectiveDomain)
                if isLoading {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                        .fill(theme.secondarySurfaceColor(for: systemColorScheme))
                        .frame(width: 48, height: 48)
                } else {
                    AuthorPortraitAvatarView(
                        authorName: displayName,
                        domain: effectiveDomain,
                        avatarURL: resolvedAvatarURL,
                        isPersonalSite: authorProfile?.isPersonalSite ?? false,
                        size: 48,
                        cornerRadius: DesignTokens.Radius.md
                    )
                }

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text(displayName)
                        .font(DesignTokens.Typography.cardTitle)
                        .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                        .lineLimit(1)
                    Text(isLoading ? String(localized: "Article metadata") : metadataLineText)
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            showReadingTime
                ? String(localized: "Author: \(displayName), \(formattedPublishDate), \(max(1, item.estimatedMinutes)) minute read")
                : String(localized: "Publisher: \(displayName), \(formattedPublishDate)")
        )
        .accessibilityIdentifier("reader.header.authorByline")
        .task(id: "\(authorID ?? item.authorID ?? "")|\(item.effectivePublisherDomain)|\(displayName)") {
            guard !isLoading else { return }
            remotePortraitURL = nil
            let effectiveDomain = item.effectivePublisherDomain
            let effectiveAuthorID = authorID ?? item.authorID ?? authorProfile?.authorID
            let validAvatar: (URL?) -> Bool = { url in
                guard let url else { return false }
                return !LiveWebArticleExtractor.isWrapperAppIconURL(url)
            }
            let hasFrameZeroAvatar = validAvatar(preResolvedAvatarURL)
                || validAvatar(item.authorAvatarURL.flatMap(URL.init(string:)))
                || validAvatar(authorProfile?.avatarURL.flatMap(URL.init(string:)))
                || validAvatar(AuthorAvatarCache.url(authorID: effectiveAuthorID, itemID: item.id, authorName: displayName, domain: effectiveDomain))
            guard !hasFrameZeroAvatar, (effectiveAuthorID != nil || !effectiveDomain.isEmpty) else { return }
            let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let authorHint = (trimmed.contains(".") && !trimmed.contains(" ")) ? nil : trimmed
            if let remote = await AuthorDirectory.resolveRemote(
                domain: effectiveDomain,
                sampleTitle: authorHint,
                authorID: effectiveAuthorID,
                xHandle: AuthorIdentityMatcher.extractXHandle(from: item.canonicalURL),
                articleURL: item.canonicalURL,
                refresh: false
            ), AuthorRegistryCacheStore.isAuthorNameCompatible(requested: displayName, candidate: remote.displayName),
               let raw = remote.avatarURL,
               let url = URL(string: raw),
               !LiveWebArticleExtractor.isWrapperAppIconURL(url) {
                remotePortraitURL = url
            }
        }
    }
}

struct ReaderMoreOptionsMenu: View {
    let canonicalURL: String
    let title: String
    let isFavorite: Bool
    let isPersistedInLibrary: Bool
    let isArchived: Bool
    let onAppearance: () -> Void
    let onFindInArticle: (() -> Void)?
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
                if let onFindInArticle {
                    Button(action: onFindInArticle) { Label("Find in Article", systemImage: "magnifyingglass") }
                }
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
                        Label(isArchived ? "Move to Queue" : "Archive", systemImage: isArchived ? "bookmark" : "archivebox")
                    }
                    Button(role: .destructive, action: onDelete) { Label("Delete", systemImage: "trash") }
                }
            }
        } label: {
            Label {
                Text("More reading options")
            } icon: {
                Image(systemName: "ellipsis").font(.subheadline.weight(.medium))
            }
            .labelStyle(.iconOnly)
        }
        .accessibilityLabel("More reading options")
        .accessibilityIdentifier("reader.toolbar.more")
    }
}
