import AVKit
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(WebKit)
import WebKit
#endif

// MARK: - Hero Video Metadata & Resolution

/// Structured metadata encoded in `ContentBlock.plainText` for hero `video` blocks
/// without modifying the canonical `ReaderPodCore.ContentBlock` schema.
public struct HeroVideoBlockMetadata: Codable, Sendable, Equatable {
    public let posterURL: String?
    public let embedURL: String?
    public let provider: String?
    public let durationSeconds: Int?

    public init(
        posterURL: String? = nil,
        embedURL: String? = nil,
        provider: String? = nil,
        durationSeconds: Int? = nil
    ) {
        self.posterURL = posterURL
        self.embedURL = embedURL
        self.provider = provider
        self.durationSeconds = durationSeconds
    }

    public func encodedJSONString() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decode(from raw: String) -> HeroVideoBlockMetadata? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(HeroVideoBlockMetadata.self, from: data)
    }
}

/// Resolved playable hero video descriptor for `ArticleHeroVideoBannerView`.
public struct ArticleHeroVideoDescriptor: Sendable, Equatable, Identifiable {
    public var id: String { locatorID }
    public let locatorID: String
    public let playbackURL: URL
    public let embedURL: URL?
    public let posterURL: URL?
    public let durationSeconds: Int?
    public let provider: String?
    public let canonicalURL: URL?
    public let title: String

    private static let directMediaExtensions: Set<String> = ["mp4", "m3u8", "mov", "m4v"]

    /// Returns `true` when `playbackURL` points to a direct media stream playable by `AVPlayer`.
    public var isDirectMediaURL: Bool {
        let ext = playbackURL.pathExtension.lowercased()
        if Self.directMediaExtensions.contains(ext) {
            return true
        }
        let lowerPath = playbackURL.path.lowercased()
        return lowerPath.contains(".mp4") || lowerPath.contains(".m3u8") || lowerPath.contains(".mov")
    }

    /// Compact duration/source badge copy (e.g., `"12 min · Video"` or `"Watch Video"`).
    public var badgeLabel: String {
        if let durationSeconds, durationSeconds > 0 {
            if durationSeconds < 60 {
                return String(localized: "\(durationSeconds)s · Video")
            }
            let minutes = max(1, Int((Double(durationSeconds) / 60.0).rounded()))
            return String(localized: "\(minutes) min · Video")
        }
        return String(localized: "Watch Video")
    }

    /// Client-side recognition for editorial video article URLs (Aeon Videos, Psyche Films, TED, Vimeo, etc.).
    public static func isKnownVideoArticleURL(_ rawURL: String) -> Bool {
        guard let url = URL(string: rawURL), let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased()
        if (host == "aeon.co" || host.hasSuffix(".aeon.co")) && path.hasPrefix("/videos/") {
            return true
        }
        if (host == "psyche.co" || host.hasSuffix(".psyche.co")) && path.hasPrefix("/films/") {
            return true
        }
        if (host == "ted.com" || host.hasSuffix(".ted.com")) && path.hasPrefix("/talks/") {
            return true
        }
        if host == "vimeo.com" || host.hasSuffix(".vimeo.com") {
            return true
        }
        if (host == "shortoftheweek.com" || host.hasSuffix(".shortoftheweek.com")) && !path.isEmpty && path != "/" {
            return true
        }
        return false
    }

    /// Resolves the hero video descriptor for an article if one exists, returning `nil` for standard articles.
    public static func resolve(for item: LibraryItemViewModel) -> ArticleHeroVideoDescriptor? {
        guard !item.isTranscriptItem else { return nil }

        let candidateBlock: ContentBlock?
        if let explicitHero = item.blocks.first(where: { $0.blockType == "video" && $0.locatorID == "hero-video" }) {
            candidateBlock = explicitHero
        } else if isKnownVideoArticleURL(item.canonicalURL),
                  let firstVideo = item.blocks.first(where: { $0.blockType == "video" }) {
            candidateBlock = firstVideo
        } else if item.sourceType != .xPost, item.sourceType != .xArticle {
            let firstParagraphIndex = item.blocks.firstIndex(where: { $0.blockType == "paragraph" }) ?? item.blocks.count
            candidateBlock = item.blocks.prefix(firstParagraphIndex).first(where: { $0.blockType == "video" })
        } else {
            candidateBlock = nil
        }

        guard let block = candidateBlock else { return nil }

        let metadata = HeroVideoBlockMetadata.decode(from: block.plainText)
        let primaryURL = block.mediaRef.flatMap(sanitizedHTTPURL)
            ?? metadata?.embedURL.flatMap(sanitizedHTTPURL)
        guard let playbackURL = primaryURL else { return nil }

        let embedURL = metadata?.embedURL.flatMap(sanitizedHTTPURL)
        let posterFromBlock = metadata?.posterURL.flatMap(sanitizedHTTPURL)
            ?? sanitizedHTTPURL(block.plainText)
        let resolvedPosterURL = posterFromBlock
            ?? ArticleEditorialMetadata.heroBannerURL(for: item)
            ?? ArticleEditorialMetadata.heroImageURL(for: item)
        let durationSeconds = metadata?.durationSeconds ?? block.level
        let provider = metadata?.provider?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? inferredProvider(from: embedURL ?? playbackURL)

        return ArticleHeroVideoDescriptor(
            locatorID: block.locatorID,
            playbackURL: playbackURL,
            embedURL: embedURL,
            posterURL: resolvedPosterURL,
            durationSeconds: durationSeconds,
            provider: provider,
            canonicalURL: sanitizedHTTPURL(item.canonicalURL),
            title: item.title
        )
    }

    private static func sanitizedHTTPURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }

    private static func inferredProvider(from url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        if host.contains("vimeo.com") { return "Vimeo" }
        if host.contains("youtube.com") || host.contains("youtube-nocookie.com") || host == "youtu.be" { return "YouTube" }
        if host.contains("aeon.co") { return "Aeon" }
        return nil
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

// MARK: - Apple iOS 26 HIG Playable Video Hero Banner

/// Full-bleed 16:9 playable video hero banner with Liquid Glass centered Play control,
/// top/bottom legibility scrims, compact duration/source pill, and native full-screen playback.
struct ArticleHeroVideoBannerView: View {
    let video: ArticleHeroVideoDescriptor
    let theme: ReaderTheme
    let onPlay: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        Button(action: onPlay) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .overlay {
                    posterLayer
                }
                .overlay {
                    legibilityScrims
                }
                .overlay {
                    playControlBadge
                }
                .overlay(alignment: .bottomTrailing) {
                    durationPill
                }
                .clipped()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("reader.heroVideoBanner")
        .accessibilityLabel("Play video: \(video.title)")
        .accessibilityHint("Opens full-screen video player")
    }

    @ViewBuilder
    private var posterLayer: some View {
        if let posterURL = video.posterURL {
            CachedRemoteImage(
                url: posterURL,
                refererURL: ImageRefererPolicy.originReferer(forArticleURL: video.canonicalURL),
                content: { image in
                    image
                        .resizable()
                        .scaledToFill()
                        .clipped()
                },
                placeholder: {
                    fallbackPosterBackdrop(showSpinner: true)
                },
                failure: {
                    fallbackPosterBackdrop(showSpinner: false)
                }
            )
        } else {
            fallbackPosterBackdrop(showSpinner: false)
        }
    }

    private func fallbackPosterBackdrop(showSpinner: Bool) -> some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color.black.opacity(0.88),
                    theme.secondarySurfaceColor(for: systemColorScheme)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if showSpinner {
                ProgressView()
                    .tint(.white)
            }
        }
    }

    private var legibilityScrims: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color.black.opacity(0.42),
                    Color.black.opacity(0.0)
                ],
                startPoint: .top,
                endPoint: .center
            )
            LinearGradient(
                colors: [
                    Color.black.opacity(0.0),
                    Color.black.opacity(0.48)
                ],
                startPoint: .center,
                endPoint: .bottom
            )
        }
        .allowsHitTesting(false)
    }

    private var playControlBadge: some View {
        Image(systemName: "play.fill")
            .font(.title2.weight(.semibold))
            .foregroundStyle(.white)
            .offset(x: 2)
            .frame(width: 60, height: 60)
            // Decorative badge inside the banner-wide Button label: glass must stay non-interactive (Rule 70).
            .readerPodGlassCircle(interactive: false)
            .contentShape(Circle())
            .shadow(color: Color.black.opacity(0.28), radius: 12, x: 0, y: 4)
    }

    private var durationPill: some View {
        HStack(spacing: 5) {
            Image(systemName: "play.rectangle.fill")
                .font(.caption2.weight(.semibold))
            Text(video.badgeLabel)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.66), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
        )
        .padding(.trailing, 14)
        .padding(.bottom, 12)
    }
}

// MARK: - Top-Level Reader Full-Screen Media Cover

enum ReaderFullScreenMedia: Identifiable {
    case video(ArticleHeroVideoDescriptor)
    case image(URL, referer: URL? = nil)

    var id: String {
        switch self {
        case .video(let video): return "video-\(video.id)"
        case .image(let url, _): return "image-\(url.absoluteString)"
        }
    }
}

struct ReaderFullScreenMediaView: View {
    let media: ReaderFullScreenMedia

    var body: some View {
        switch media {
        case .video(let video):
            if video.isDirectMediaURL {
                DirectVideoPlayerSheet(videoURL: video.playbackURL, canonicalURL: video.canonicalURL)
            } else {
                EmbeddedVideoPlayerSheet(
                    embedURL: video.embedURL ?? video.playbackURL,
                    canonicalURL: video.canonicalURL,
                    title: video.title
                )
            }
        case .image(let imageURL, let refererURL):
            FullScreenImageViewer(url: imageURL, refererURL: refererURL)
        }
    }
}

// MARK: - Direct Native AVKit Full-Screen Player

struct DirectVideoPlayerSheet: View {
    let videoURL: URL
    let canonicalURL: URL?

    @Environment(\.dismiss) private var dismiss
    #if !canImport(UIKit)
    @Environment(\.openURL) private var openURL
    #endif
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea(edges: .bottom)
            } else {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 12) {
                if let canonicalURL {
                    Button {
                        openInSafari(canonicalURL)
                    } label: {
                        Label("Open in Safari", systemImage: "safari")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.readerPodGlassCapsule)
                    .accessibilityIdentifier("reader.videoPlayer.openInSafari")
                }

                Spacer(minLength: 8)

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.readerPodGlassCircle)
                .accessibilityLabel("Close video player")
                .accessibilityIdentifier("reader.videoPlayer.close")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 8)
        }
        .background {
            Color.black.ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            let avPlayer = AVPlayer(url: videoURL)
            avPlayer.allowsExternalPlayback = true
            player = avPlayer
            avPlayer.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private func openInSafari(_ targetURL: URL) {
        #if canImport(UIKit)
        UIApplication.shared.open(targetURL)
        #else
        openURL(targetURL)
        #endif
    }
}

// MARK: - Embedded Video Full-Screen Sheet (Vimeo / YouTube / iframe)

struct EmbeddedVideoPlayerSheet: View {
    let embedURL: URL
    let canonicalURL: URL?
    let title: String

    @Environment(\.dismiss) private var dismiss
    #if !canImport(UIKit)
    @Environment(\.openURL) private var openURL
    #endif
    @State private var isLoading: Bool = true
    @State private var loadErrorMessage: String?
    @State private var reloadToken: Int = 0

    var body: some View {
        ZStack {
            #if canImport(WebKit) && canImport(UIKit)
            EmbeddedVideoWebView(
                embedURL: embedURL,
                refererURL: canonicalURL,
                reloadToken: reloadToken,
                isLoading: $isLoading,
                loadErrorMessage: $loadErrorMessage
            )
            .ignoresSafeArea(edges: .bottom)
            #endif

            if isLoading && loadErrorMessage == nil {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
            }

            if let loadErrorMessage {
                VStack(spacing: 16) {
                    Image(systemName: "video.slash")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.75))
                    Text("Unable to load embedded video")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(loadErrorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    HStack(spacing: 12) {
                        Button {
                            self.loadErrorMessage = nil
                            isLoading = true
                            reloadToken += 1
                        } label: {
                            Label("Try Again", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.black)
                                .padding(.horizontal, 20)
                                .frame(minHeight: 44)
                                .background(Color.white, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("reader.videoPlayer.retry")

                        let targetURL = canonicalURL ?? embedURL
                        Button {
                            openInSafari(targetURL)
                        } label: {
                            Label("Open in Safari", systemImage: "safari")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.readerPodGlassCapsule)
                    }
                }
                .padding(24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    openInSafari(canonicalURL ?? embedURL)
                } label: {
                    Label("Open in Safari", systemImage: "safari")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.readerPodGlassCapsule)
                .accessibilityIdentifier("reader.videoPlayer.openInSafari")

                Spacer(minLength: 8)

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.readerPodGlassCircle)
                .accessibilityLabel("Close video player")
                .accessibilityIdentifier("reader.videoPlayer.close")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 8)
        }
        .background {
            Color.black.ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .preferredColorScheme(.dark)
    }

    private func openInSafari(_ targetURL: URL) {
        #if canImport(UIKit)
        UIApplication.shared.open(targetURL)
        #else
        openURL(targetURL)
        #endif
    }
}

#if canImport(WebKit) && canImport(UIKit)
private struct EmbeddedVideoWebView: UIViewRepresentable {
    let embedURL: URL
    let refererURL: URL?
    let reloadToken: Int
    @Binding var isLoading: Bool
    @Binding var loadErrorMessage: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(isLoading: $isLoading, loadErrorMessage: $loadErrorMessage)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never

        context.coordinator.hasLoadedEmbed = true
        context.coordinator.lastReloadToken = reloadToken
        loadEmbed(in: webView)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if !context.coordinator.hasLoadedEmbed || context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.hasLoadedEmbed = true
            context.coordinator.lastReloadToken = reloadToken
            loadEmbed(in: uiView)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: WKWebView, context: Context) -> CGSize? {
        CGSize(
            width: proposal.width ?? uiView.bounds.width,
            height: proposal.height ?? uiView.bounds.height
        )
    }

    private func loadEmbed(in webView: WKWebView) {
        // Embed inside an iframe with the article's origin as baseURL (e.g. https://aeon.co/)
        // so Vimeo/YouTube domain-privacy checks receive genuine Sec-Fetch-Dest: iframe + Referer headers.
        if let baseOrigin = refererOriginURL(from: refererURL) {
            let escapedSrc = embedURL.absoluteString
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            let html = """
            <!doctype html>
            <html>
            <head>
            <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no" />
            <style>
              html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: #000; overflow: hidden; }
              iframe { position: fixed; inset: 0; width: 100%; height: 100%; border: 0; background: #000; }
            </style>
            </head>
            <body>
              <iframe src="\(escapedSrc)" allow="autoplay; fullscreen; picture-in-picture; encrypted-media" allowfullscreen playsinline referrerpolicy="strict-origin-when-cross-origin"></iframe>
            </body>
            </html>
            """
            webView.loadHTMLString(html, baseURL: baseOrigin)
            return
        }
        let request = URLRequest(url: embedURL)
        webView.load(request)
    }

    private func refererOriginURL(from url: URL?) -> URL? {
        guard let url, let scheme = url.scheme, let host = url.host else { return nil }
        return URL(string: "\(scheme)://\(host)/")
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        @Binding var isLoading: Bool
        @Binding var loadErrorMessage: String?
        var hasLoadedEmbed: Bool = false
        var lastReloadToken: Int = 0

        init(isLoading: Binding<Bool>, loadErrorMessage: Binding<String?>) {
            self._isLoading = isLoading
            self._loadErrorMessage = loadErrorMessage
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            isLoading = true
            loadErrorMessage = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleError(error)
        }

        private func handleError(_ error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            isLoading = false
            loadErrorMessage = Self.friendlyLoadErrorMessage(for: nsError)
        }

        private static func friendlyLoadErrorMessage(for error: NSError) -> String {
            if error.domain == NSURLErrorDomain {
                switch error.code {
                case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed:
                    return String(localized: "You appear to be offline. Check your connection and try again.")
                case NSURLErrorTimedOut:
                    return String(localized: "The video took too long to load. Try again or open it in Safari.")
                default:
                    break
                }
            }
            return String(localized: "This video couldn't be played here right now. Try again or open it in Safari.")
        }
    }
}
#endif
