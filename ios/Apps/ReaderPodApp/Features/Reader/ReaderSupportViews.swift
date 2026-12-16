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
    let isConfirmedLink: Bool
    public let surfaceColor: Color?
    public let onOpenOriginal: () -> Void
    public let onRetry: (() -> Void)?

    public init(
        accessState: AccessState,
        fallbackReason: String? = nil,
        isConfirmedLink: Bool = false,
        surfaceColor: Color? = nil,
        onOpenOriginal: @escaping () -> Void,
        onRetry: (() -> Void)? = nil
    ) {
        self.accessState = accessState
        self.fallbackReason = fallbackReason
        self.isConfirmedLink = isConfirmedLink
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
        case .metadataOnly: return "link"
        case .paywallPreview: return "lock.fill"
        case .partialExtraction: return "exclamationmark.triangle.fill"
        case .fetchFailed: return "wifi.exclamationmark"
        case .unsupportedFormat: return "doc.questionmark"
        case .publicFull, .authorizedFull: return "doc.questionmark"
        }
    }

    private var tintColor: Color {
        switch accessState {
        case .metadataOnly, .paywallPreview: return .secondary
        case .partialExtraction: return .orange
        case .fetchFailed: return .red
        case .unsupportedFormat: return .secondary
        case .publicFull, .authorizedFull: return .secondary
        }
    }

    var titleText: String {
        switch accessState {
        case .metadataOnly: return isConfirmedLink ? "Link only" : "Article details only"
        case .paywallPreview: return "Subscriber-Only Article"
        case .partialExtraction: return "Preview Only"
        case .fetchFailed: return "Open Original Page"
        case .unsupportedFormat: return "Open in Safari"
        // This is a warning, never a rights badge. The publisher may
        // permit full text even though no complete copy has arrived.
        case .publicFull, .authorizedFull: return "Full text unavailable"
        }
    }

    var detailText: String {
        switch accessState {
        case .metadataOnly:
            return "Only the article details are available here. Open the publisher’s page to read it."
        case .paywallPreview:
            return "Sign in on the publisher's site to read the full article with your subscription."
        case .partialExtraction:
            return "Only a preview was available from the publisher. Open the original page in Safari to read the full text."
        case .fetchFailed:
            return "We couldn't load a clean reader view for this page. You can read the original directly in Safari."
        case .unsupportedFormat:
            return "View this file directly in Safari."
        case .publicFull, .authorizedFull:
            return onRetry == nil ? "Open the original page to read it." : "Try again or open the original page to read it."
        }
    }
}

/// Only durable deliveries with an authorized, unchanged provisional row
/// have this affordance. An audio URL uses the transcript reader, not the article reader.
struct SharedLinkDeliveryNotice: View {
    let store: ReaderPodAppStore
    let item: LibraryItemViewModel

    var body: some View {
        if let choice = store.sharedLinkRetry(item) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Cloud save paused", systemImage: "icloud.slash")
                    .font(.subheadline.weight(.semibold))
                Text(store.isOfflineMode
                     ? "Your link is on this device. Reconnect to retry."
                     : "Your link is on this device. Automatic retries have stopped.")
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                if store.retryingSharedLinks.contains(choice.delivery.itemID) {
                    ProgressView("Retrying cloud save")
                } else {
                    Button("Retry Cloud Save") {
                        Task { await store.retrySharedLink(choice) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isOfflineMode)
                    .accessibilityIdentifier("reader.retrySharedLink")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A successful save, copy availability and publisher permissions are
/// independent. Keep retrying delivery distinct from requesting article text.
struct ReaderAvailabilityNotices: View {
    let store: ReaderPodAppStore
    let item: LibraryItemViewModel
    let completeness: BodyCompleteness
    let hasBlocks: Bool
    let theme: ReaderTheme
    let openOriginal: () -> Void
    let retry: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        SharedLinkDeliveryNotice(store: store, item: item)

        let verified = completeness == .full
        let hasFullAccess = item.accessState == .publicFull || item.accessState == .authorizedFull
        let showsAccessBanner = item.accessState == .metadataOnly
            || (!item.isTranscriptItem && (!hasFullAccess || !verified))
        if !hasBlocks, item.savedVia == .rss, let preview = item.feedPreview,
           preview.matches(item), item.bodyCompleteness == .summaryOnly {
            FeedLinkPreviewView(preview: preview)
        }

        if showsAccessBanner {
            AccessStateBannerView(
                accessState: item.accessState,
                fallbackReason: item.fallbackReason,
                isConfirmedLink: store.isConfirmedLibraryLink(item),
                surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme),
                onOpenOriginal: openOriginal,
                onRetry: item.accessState == .metadataOnly ? nil : retry
            )
        }

        if !hasBlocks && !showsAccessBanner {
            ReaderUnavailableFallbackView(
                theme: theme,
                onOpenInSafari: openOriginal,
                onRetry: retry
            )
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
        }
        .redacted(reason: .placeholder)
        .padding(.top, 12)
        .accessibilityLabel("Loading article")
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
                AuthorPortraitAvatarView(
                    authorName: payload.authorName,
                    domain: "x.com",
                    avatarURL: payload.avatarURL.flatMap(URL.init(string:)),
                    size: 40,
                    cornerRadius: 20,
                    isCircular: true
                )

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
                    BrandXMarkView(size: 22, style: .badge)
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
                AuthorPortraitAvatarView(
                    authorName: quoted.authorName,
                    domain: "x.com",
                    avatarURL: quoted.avatarURL.flatMap(URL.init(string:)),
                    size: 22,
                    cornerRadius: 11,
                    isCircular: true
                )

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
                            HStack(spacing: DesignTokens.Spacing.xs) {
                                BrandXMarkView(size: 14, style: .badge)
                                Text("Article")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            }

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

// MARK: - Paywall & Original-Site Handoff Views (Apple iOS 26 HIG Aligned)

/// Crisp vector mark for Apple News (diagonal N glyph).
private struct AppleNewsBrandMark: View {
    var size: CGFloat = 18
    var monochromeOnTint: Bool = false

    var body: some View {
        ZStack {
            if !monochromeOnTint {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(Color(uiColor: .systemPink))
            }
            Canvas { context, canvasSize in
                let w = canvasSize.width
                let h = canvasSize.height
                var diag = Path()
                diag.move(to: CGPoint(x: w * 0.22, y: h * 0.18))
                diag.addLine(to: CGPoint(x: w * 0.42, y: h * 0.18))
                diag.addLine(to: CGPoint(x: w * 0.78, y: h * 0.82))
                diag.addLine(to: CGPoint(x: w * 0.58, y: h * 0.82))
                diag.closeSubpath()
                context.fill(diag, with: .color(.white))

                var bottomLeft = Path()
                bottomLeft.move(to: CGPoint(x: w * 0.22, y: h * 0.44))
                bottomLeft.addLine(to: CGPoint(x: w * 0.44, y: h * 0.82))
                bottomLeft.addLine(to: CGPoint(x: w * 0.22, y: h * 0.82))
                bottomLeft.closeSubpath()
                context.fill(bottomLeft, with: .color(.white))

                var topRight = Path()
                topRight.move(to: CGPoint(x: w * 0.56, y: h * 0.18))
                topRight.addLine(to: CGPoint(x: w * 0.78, y: h * 0.18))
                topRight.addLine(to: CGPoint(x: w * 0.78, y: h * 0.56))
                topRight.closeSubpath()
                context.fill(topRight, with: .color(.white))
            }
            .padding(monochromeOnTint ? 0 : size * 0.08)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Pressable high-contrast capsule button style that respects Reduce Motion and Increase Contrast
/// while avoiding the root `.tint(.primary)` dark-mode white-on-white pitfall.
private struct PressableCapsuleButtonStyle: ButtonStyle {
    let backgroundColor: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 50)
            .background {
                ZStack {
                    backgroundColor
                    if contrast == .increased {
                        Color.black.opacity(0.24)
                    }
                }
                .clipShape(Capsule())
            }
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.84 : 1.0)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// Shared single-layer Apple HIG handoff action container used across Reader paywall handoff surfaces.
/// Uses explicit high-contrast system colors + native bordered capsule secondary button so controls
/// achieve WCAG contrast across Light, Dark, and Increase Contrast modes with zero nested cards and
/// zero content-layer Liquid Glass.
private struct PaywallHandoffActionBlock: View {
    let item: LibraryItemViewModel
    let theme: ReaderTheme
    let onOpenOriginal: () -> Void
    let onOpenInAppleNews: ((URL) -> Void)?

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.openURL) private var openURL

    private var effectiveColorScheme: ColorScheme {
        theme == .matchSystem ? systemColorScheme : (theme.isDarkSwatch ? .dark : .light)
    }

    private var cleanHost: String {
        item.effectivePublisherDomain
    }

    private var publisherName: String {
        item.effectivePublisherDisplayName
    }

    /// Strips a leading `"The "` when embedded after `"this "` or `"your "`
    /// (e.g. `"this Wall Street Journal story"` instead of `"this The Wall Street Journal story"`).
    private var possessivePublisherName: String {
        if publisherName.lowercased().hasPrefix("the ") {
            return String(publisherName.dropFirst(4))
        }
        return publisherName
    }

    private var appleNewsURL: URL? {
        item.appleNewsURL
    }

    private var hasDistinctPublisherWebURL: Bool {
        guard appleNewsURL != nil else { return false }
        return !cleanHost.isEmpty && !LiveWebArticleExtractor.isAggregatorWrapperHost(cleanHost)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(appleNewsURL != nil ? "Continue in Apple News" : "Continue on \(publisherName)")
                    .font(.headline)
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))

                Text(
                    appleNewsURL != nil
                        ? "Open this \(possessivePublisherName) story in Apple News to read in full."
                        : "Sign in with your \(possessivePublisherName) subscription in Safari."
                )
                .font(.subheadline)
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: DesignTokens.Spacing.sm) {
                if let appleNewsURL {
                    Button {
                        if let onOpenInAppleNews {
                            onOpenInAppleNews(appleNewsURL)
                        } else {
                            openURL(appleNewsURL)
                        }
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            AppleNewsBrandMark(size: 18, monochromeOnTint: true)
                            Text("Open in Apple News")
                                .font(.body.weight(.semibold))
                        }
                    }
                    .buttonStyle(PressableCapsuleButtonStyle(backgroundColor: Color(uiColor: .systemPink)))
                    .accessibilityIdentifier("reader.paywall.openAppleNews")

                    if hasDistinctPublisherWebURL {
                        Button {
                            onOpenOriginal()
                        } label: {
                            Label("Open on \(cleanHost)", systemImage: "safari")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .buttonBorderShape(.capsule)
                        .accessibilityIdentifier("reader.paywall.openPublisherWeb")
                    }
                } else {
                    Button {
                        onOpenOriginal()
                    } label: {
                        Label("Open in Safari", systemImage: "safari")
                            .font(.body.weight(.semibold))
                    }
                    .buttonStyle(PressableCapsuleButtonStyle(backgroundColor: Color(uiColor: .systemBlue)))
                    .accessibilityIdentifier("reader.paywall.openSafari")
                }
            }
            .padding(.top, DesignTokens.Spacing.xs)
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            theme.secondarySurfaceColor(for: systemColorScheme),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                .strokeBorder(
                    DesignTokens.Colors.hairlineBorder(for: effectiveColorScheme, contrast: contrast),
                    lineWidth: DesignTokens.Border.hairline
                )
        )
        .environment(\.colorScheme, effectiveColorScheme)
        .accessibilityElement(children: .contain)
    }
}

/// Unified Reader paywall preview + handoff section:
/// Renders 1–2 authentic public preview paragraphs fading smoothly into the reader paper background,
/// followed by a calm, Apple iOS 26 HIG–compliant handoff block.
public struct PaywallPreviewHandoffSection: View {
    public let item: LibraryItemViewModel
    public let previewBlocks: [ContentBlock]
    public let appearance: ReaderAppearanceSettings
    public let theme: ReaderTheme
    public let displayText: ((ContentBlock) -> String)?
    public let onOpenOriginal: () -> Void
    public let onArchive: () -> Void
    public let onRemoveFromQueue: () -> Void
    public let onOpenInAppleNews: ((URL) -> Void)?

    @Environment(\.colorScheme) private var systemColorScheme

    public init(
        item: LibraryItemViewModel,
        previewBlocks: [ContentBlock],
        appearance: ReaderAppearanceSettings,
        theme: ReaderTheme,
        displayText: ((ContentBlock) -> String)? = nil,
        onOpenOriginal: @escaping () -> Void,
        onArchive: @escaping () -> Void,
        onRemoveFromQueue: @escaping () -> Void,
        onOpenInAppleNews: ((URL) -> Void)? = nil
    ) {
        self.item = item
        self.previewBlocks = previewBlocks
        self.appearance = appearance
        self.theme = theme
        self.displayText = displayText
        self.onOpenOriginal = onOpenOriginal
        self.onArchive = onArchive
        self.onRemoveFromQueue = onRemoveFromQueue
        self.onOpenInAppleNews = onOpenInAppleNews
    }

    private var paperBackground: Color {
        theme.backgroundColor(for: systemColorScheme)
    }

    private var bodyFont: Font {
        appearance.pairedBodyFont(size: appearance.fontSize)
    }

    private var cleanPreviewParagraphs: [String] {
        let fromBlocks = previewBlocks
            .map { (displayText?($0) ?? $0.plainText).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0) }
        if !fromBlocks.isEmpty {
            return Array(fromBlocks.prefix(2))
        }
        let fallbackExcerpt = ArticleEditorialMetadata.displayExcerpt(for: item)
        if !fallbackExcerpt.isEmpty {
            return [fallbackExcerpt]
        }
        return []
    }

    public var body: some View {
        let paragraphs = cleanPreviewParagraphs
        let shouldFadeBottom = paragraphs.count >= 2 || (paragraphs.first?.count ?? 0) >= 220
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xl) {
            if !paragraphs.isEmpty {
                ZStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                        ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                            Text(paragraph)
                                .font(bodyFont)
                                .lineSpacing(appearance.lineSpacing)
                                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, shouldFadeBottom ? DesignTokens.Spacing.sm : 0)

                    if shouldFadeBottom {
                        LinearGradient(
                            colors: [
                                paperBackground.opacity(0),
                                paperBackground.opacity(0.68),
                                paperBackground
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 44)
                        .allowsHitTesting(false)
                    }
                }
            }

            PaywallHandoffActionBlock(
                item: item,
                theme: theme,
                onOpenOriginal: onOpenOriginal,
                onOpenInAppleNews: onOpenInAppleNews
            )
        }
    }
}

/// Standalone direct paywall handoff view (retained for previews/tests; shares `PaywallHandoffActionBlock`).
public struct PaywallDirectHandoffView: View {
    public let item: LibraryItemViewModel
    public let theme: ReaderTheme
    public let onOpenOriginal: () -> Void
    public let onKeepInQueue: () -> Void
    public let onOpenInAppleNews: ((URL) -> Void)?

    @Environment(\.colorScheme) private var systemColorScheme

    public init(
        item: LibraryItemViewModel,
        theme: ReaderTheme,
        onOpenOriginal: @escaping () -> Void,
        onKeepInQueue: @escaping () -> Void = {},
        onOpenInAppleNews: ((URL) -> Void)? = nil
    ) {
        self.item = item
        self.theme = theme
        self.onOpenOriginal = onOpenOriginal
        self.onKeepInQueue = onKeepInQueue
        self.onOpenInAppleNews = onOpenInAppleNews
    }

    private var heroCoverURL: URL? {
        ArticleEditorialMetadata.heroImageURL(for: item)
    }

    private var metadataLine: String {
        var parts: [String] = []
        let publisher = item.effectivePublisherDisplayName
        if !publisher.isEmpty {
            parts.append(publisher)
        }
        if let dateText = item.publisherDateText { parts.append(dateText) }
        return parts.joined(separator: " · ")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            Text(item.title)
                .font(.system(.title2, design: .serif).weight(.bold))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, DesignTokens.Spacing.sm)

            if !metadataLine.isEmpty {
                Text(metadataLine)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let heroCoverURL {
                FixedAspectImage(
                    url: heroCoverURL,
                    aspectRatio: 1.5,
                    cornerRadius: DesignTokens.Radius.md,
                    placeholder: {
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                            .fill(theme.secondarySurfaceColor(for: systemColorScheme))
                    },
                    failure: {
                        EmptyView()
                    }
                )
            }

            PaywallHandoffActionBlock(
                item: item,
                theme: theme,
                onOpenOriginal: onOpenOriginal,
                onOpenInAppleNews: onOpenInAppleNews
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, DesignTokens.Spacing.md)
        .accessibilityElement(children: .contain)
    }
}

/// Optional explicit paywall notice sheet (Apple iOS 26 HIG compliant: opaque readable presentation
/// background, zero nested cards inside translucent glass, native prominent capsule button).
public struct PaywallSavedNoticeSheet: View {
    public let item: LibraryItemViewModel
    public let onOpenInSafari: () -> Void
    public let onKeepInQueue: () -> Void
    public let onOpenInAppleNews: ((URL) -> Void)?

    @Environment(\.openURL) private var openURL

    public init(
        item: LibraryItemViewModel,
        onOpenInSafari: @escaping () -> Void,
        onKeepInQueue: @escaping () -> Void,
        onOpenInAppleNews: ((URL) -> Void)? = nil
    ) {
        self.item = item
        self.onOpenInSafari = onOpenInSafari
        self.onKeepInQueue = onKeepInQueue
        self.onOpenInAppleNews = onOpenInAppleNews
    }

    private var publisherName: String {
        item.effectivePublisherDisplayName
    }

    private var possessivePublisherName: String {
        if publisherName.lowercased().hasPrefix("the ") {
            return String(publisherName.dropFirst(4))
        }
        return publisherName
    }

    private var appleNewsURL: URL? {
        item.appleNewsURL
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                HStack(spacing: DesignTokens.Spacing.md) {
                    SourceFaviconView(
                        domain: item.effectivePublisherDomain,
                        fallbackTitle: publisherName,
                        size: 44,
                        cornerRadius: DesignTokens.Radius.md
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Saved to Queue")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(publisherName)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 0)
                }

                Text(item.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Text(
                    appleNewsURL != nil
                        ? "Open this \(possessivePublisherName) story in Apple News to read in full."
                        : "Sign in with your \(possessivePublisherName) subscription in Safari to read in full."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                VStack(spacing: DesignTokens.Spacing.sm) {
                    if let appleNewsURL {
                        Button {
                            if let onOpenInAppleNews {
                                onOpenInAppleNews(appleNewsURL)
                            } else {
                                openURL(appleNewsURL)
                            }
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                AppleNewsBrandMark(size: 18, monochromeOnTint: true)
                                Text("Open in Apple News")
                                    .font(.body.weight(.semibold))
                            }
                        }
                        .buttonStyle(PressableCapsuleButtonStyle(backgroundColor: Color(uiColor: .systemPink)))
                    } else {
                        Button {
                            onOpenInSafari()
                        } label: {
                            Label("Open in Safari", systemImage: "safari")
                                .font(.body.weight(.semibold))
                        }
                        .buttonStyle(PressableCapsuleButtonStyle(backgroundColor: Color(uiColor: .systemBlue)))
                    }

                    Button {
                        onKeepInQueue()
                    } label: {
                        Text("Done")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                .padding(.top, DesignTokens.Spacing.xs)
            }
            .padding(.horizontal, DesignTokens.Spacing.xl)
            .padding(.top, DesignTokens.Spacing.xxl)
            .padding(.bottom, DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(315), .medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: .systemBackground))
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

// MARK: - Article Reader Next-Article Navigation

enum ReaderQueueNavigation {
    /// Match the visible queue order, wrapping from the end. If the open item
    /// is no longer unread it no longer has a position in that ordering.
    static func next(in items: [LibraryItemViewModel], currentID: String) -> LibraryItemViewModel? {
        var first: LibraryItemViewModel?
        var passedCurrent = false
        for item in items where item.state == .queue && !item.isCompleted {
            if item.id == currentID { passedCurrent = true; continue }
            if passedCurrent { return item }
            if first == nil { first = item }
        }
        return first
    }
}

extension ArticleReaderView {
    var nextQueueArticle: LibraryItemViewModel? {
        ReaderQueueNavigation.next(in: store.items, currentID: liveItem.id)
    }

    // The gesture and its action must agree, including explicit unread on a
    // fully scrolled item, and explicit read on one with no saved progress.
    var hasNextQueueArticle: Bool { nextQueueArticle != nil }

    func openNextArticle() {
        guard let nextItem = nextQueueArticle else { return }
        if store.selectedArticleID == liveItem.id {
            store.selectedArticleID = nextItem.id
        } else {
            pushedSimilarArticle = nextItem
        }
    }

    func annotationsForBlock(itemID: String, locatorID: String) -> [ReaderAnnotation] {
        let aliases = ArticleDocumentProjectionCache.shared.locatorAliases(for: liveItem.articleID)
        return store.annotations(for: itemID).filter {
            LocatorBuilder.resolveLocator($0.locatorID, aliases: aliases) == locatorID
        }
    }

    var formattedPublishDate: String? { liveItem.publisherDateText }

    var appearanceLayoutKey: String {
        "\(store.appearance.fontFamily.rawValue)-\(store.appearance.chineseFontFamily.rawValue)-\(store.appearance.fontSize)-\(store.appearance.lineSpacing)-\(store.appearance.marginWidth.rawValue)"
    }
    var readerArticleTaskKey: String { liveItem.articleID.isEmpty ? liveItem.id : liveItem.articleID }
    var isBookmarked: Bool { store.isItemSavedInQueue(liveItem) }
    var theme: ReaderTheme { store.appearance.theme }
    var targetLanguage: SupportedLanguage {
        let preferred = store.languagePreferences.preferredReadLanguage
        return store.readerLanguagePreferences.translationTarget(for: detectedArticleLanguage, preferred: preferred)
            ?? preferred
    }
}
