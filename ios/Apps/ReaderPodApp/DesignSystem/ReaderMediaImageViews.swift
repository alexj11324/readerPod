import ReaderPodCore
import SwiftUI

/// Uncropped natural-aspect remote image for editorial charts, diagrams, inline article figures,
/// and embedded tweet photos (Issue #49).
///
/// Guarantees:
/// - Passes signal-driven article-origin `refererURL` (fixes CDN hotlink HTTP 403 without publisher whitelists).
/// - Reserves consistent geometry (`200pt`) across loading and failure states to avoid layout jumps.
/// - Reports honest failure categories (shows "Image unavailable offline" ONLY when truly offline) with a
///   per-image Retry button that reloads ONLY this image without triggering an article refetch.
public struct NaturalFitRemoteImage: View {
    public let url: URL
    public var refererURL: URL? = nil
    public var isDeviceOffline: Bool = false
    public var cornerRadius: CGFloat = 10
    public var maxHeight: CGFloat = 440
    public var surfaceColor: Color = Color.secondary.opacity(0.12)
    public var onOpenFullScreen: ((URL) -> Void)? = nil

    @State private var isShowingFullScreen: Bool = false
    @State private var retryNonce: Int = 0
    @State private var lastFailureCategory: FeedRefreshErrorCategory = .unknown
    @Namespace private var naturalZoomNamespace

    private let reservedPlaceholderHeight: CGFloat = 200

    public init(
        url: URL,
        refererURL: URL? = nil,
        isDeviceOffline: Bool = false,
        cornerRadius: CGFloat = 10,
        maxHeight: CGFloat = 440,
        surfaceColor: Color = Color.secondary.opacity(0.12),
        onOpenFullScreen: ((URL) -> Void)? = nil
    ) {
        self.url = url
        self.refererURL = refererURL
        self.isDeviceOffline = isDeviceOffline
        self.cornerRadius = cornerRadius
        self.maxHeight = maxHeight
        self.surfaceColor = surfaceColor
        self.onOpenFullScreen = onOpenFullScreen
    }

    private var failureDisplayMessage: String {
        if isDeviceOffline && lastFailureCategory == .unknown {
            return FeedRefreshErrorCategory.offline.imageUserFacingMessage
        }
        return lastFailureCategory.imageUserFacingMessage
    }

    private var failureIconName: String {
        if lastFailureCategory == .offline || (isDeviceOffline && lastFailureCategory == .unknown) {
            return "wifi.slash"
        }
        return "photo.badge.exclamationmark"
    }

    public var body: some View {
        let remoteImage = CachedRemoteImage(
            url: url,
            refererURL: refererURL,
            retryID: retryNonce,
            maxPixelSize: RemoteImageCache.defaultMaxPixelSize,
            telemetrySurface: .articleInline,
            onOutcome: { outcome in
                if outcome.image == nil {
                    lastFailureCategory = outcome.detailedErrorCategory
                        ?? (isDeviceOffline ? .offline : .unknown)
                }
            },
            content: { image in
                image
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if let onOpenFullScreen {
                            onOpenFullScreen(url)
                        } else {
                            isShowingFullScreen = true
                        }
                    }
            },
            placeholder: {
                ZStack {
                    surfaceColor
                    DelayedInlineImageProgress()
                }
                .frame(maxWidth: .infinity)
                .frame(height: reservedPlaceholderHeight)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            },
            failure: {
                ZStack {
                    surfaceColor
                    VStack(spacing: DesignTokens.Spacing.sm) {
                        Label(failureDisplayMessage, systemImage: failureIconName)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        Button {
                            retryNonce += 1
                        } label: {
                            Label("Retry Image", systemImage: "arrow.clockwise")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 14)
                                .frame(minHeight: 34)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("reader.inlineImage.retryButton")
                    }
                    .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity)
                .frame(height: reservedPlaceholderHeight)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        )

        if onOpenFullScreen != nil {
            remoteImage
        } else {
            remoteImage
                .matchedTransitionSource(id: "natural-zoom-\(url.absoluteString)", in: naturalZoomNamespace)
                .fullScreenCover(isPresented: $isShowingFullScreen) {
                    FullScreenImageViewer(url: url, refererURL: refererURL)
                        .navigationTransition(.zoom(sourceID: "natural-zoom-\(url.absoluteString)", in: naturalZoomNamespace))
                }
        }
    }
}

private struct DelayedInlineImageProgress: View {
    @State private var isVisible = false

    var body: some View {
        Group {
            if isVisible {
                ProgressView()
            }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled {
                isVisible = true
            }
        }
    }
}

/// Native full-screen zoomable lightbox viewer for article banners, inline diagrams, and tweet media.
public struct FullScreenImageViewer: View {
    public let url: URL
    public var refererURL: URL? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var dismissDragY: CGFloat = 0
    @State private var retryNonce: Int = 0
    @State private var lastFailureCategory: FeedRefreshErrorCategory = .unknown

    public init(url: URL, refererURL: URL? = nil) {
        self.url = url
        self.refererURL = refererURL
    }

    public var body: some View {
        ZStack {
            CachedRemoteImage(
                url: url,
                refererURL: refererURL,
                retryID: retryNonce,
                placeholderDelay: .milliseconds(150),
                maxPixelSize: 2400,
                telemetrySurface: .fullScreen,
                onOutcome: { outcome in
                    if outcome.image == nil {
                        lastFailureCategory = outcome.detailedErrorCategory ?? .unknown
                    }
                },
                content: { image in
                    image
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(x: offset.width, y: offset.height + dismissDragY)
                        .gesture(
                            MagnifyGesture()
                                .onChanged { value in
                                    let proposed = lastScale * value.magnification
                                    scale = min(max(proposed, 1.0), 4.5)
                                }
                                .onEnded { _ in
                                    if scale <= 1.02 {
                                        withAnimation(.snappy(duration: 0.22)) {
                                            scale = 1.0
                                            lastScale = 1.0
                                            offset = .zero
                                            lastOffset = .zero
                                        }
                                    } else {
                                        lastScale = scale
                                    }
                                }
                        )
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 12)
                                .onChanged { value in
                                    if scale > 1.05 {
                                        offset = CGSize(
                                            width: lastOffset.width + value.translation.width,
                                            height: lastOffset.height + value.translation.height
                                        )
                                    } else if abs(value.translation.height) > abs(value.translation.width) {
                                        dismissDragY = value.translation.height
                                    }
                                }
                                .onEnded { value in
                                    if scale > 1.05 {
                                        lastOffset = offset
                                    } else if abs(value.translation.height) > 110 {
                                        dismiss()
                                    } else {
                                        withAnimation(.snappy(duration: 0.22)) {
                                            dismissDragY = 0
                                        }
                                    }
                                }
                        )
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            withAnimation(.snappy(duration: 0.24)) {
                                if scale > 1.1 {
                                    scale = 1.0
                                    lastScale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                } else {
                                    scale = 2.5
                                    lastScale = 2.5
                                }
                            }
                        }
                },
                placeholder: {
                    ProgressView()
                        .tint(.white)
                },
                failure: {
                    VStack(spacing: 12) {
                        Image(systemName: lastFailureCategory == .offline ? "wifi.slash" : "photo.badge.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.65))
                        Text(lastFailureCategory.imageUserFacingMessage)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.8))
                        Button {
                            retryNonce += 1
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.readerPodGlassCapsule)
                        .accessibilityIdentifier("image_viewer.retry")
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .readerPodGlassCircle(interactive: false)
                        .contentShape(Circle())
                }
                .accessibilityLabel("Share image")
                .accessibilityIdentifier("image_viewer.share")

                Spacer()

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
                .accessibilityLabel("Close image viewer")
                .accessibilityIdentifier("image_viewer.close")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 8)
        }
        .background {
            Color.black
                .opacity(max(0.35, 1.0 - abs(dismissDragY) / 360.0))
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .preferredColorScheme(.dark)
    }
}
