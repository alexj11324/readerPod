import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

private struct ReaderMediaZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var readerMediaZoomNamespace: Namespace.ID? {
        get { self[ReaderMediaZoomNamespaceKey.self] }
        set { self[ReaderMediaZoomNamespaceKey.self] = newValue }
    }
}

/// Reserves exact Frame-0 natural-fit height `min(maxHeight, contentWidth * h / w)` from
/// `ImageAspectRatioCache` when pixel dimensions are known (falling back to `fallbackHeight` only
/// on cold first-ever encounter of an uncached URL) without `GeometryReader` or async state hops.
struct NaturalFitReservedFrameLayout: Layout {
    let url: URL
    let maxHeight: CGFloat
    let fallbackHeight: CGFloat
    var aspectRatioCache: ImageAspectRatioCache = .shared

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache _: inout ()
    ) -> CGSize {
        let width = proposal.width ?? subviews.first?.sizeThatFits(proposal).width ?? 0
        let resolvedFallback = min(maxHeight, fallbackHeight)
        let height: CGFloat
        if width > 0,
           let fitted = aspectRatioCache.fittedHeight(
               for: url,
               contentWidth: width,
               maxHeight: maxHeight
           ) {
            height = fitted
        } else {
            height = resolvedFallback
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal _: ProposedViewSize,
        subviews: Subviews,
        cache _: inout ()
    ) {
        let exactProposal = ProposedViewSize(width: bounds.width, height: bounds.height)
        for subview in subviews {
            subview.place(
                at: CGPoint(x: bounds.midX, y: bounds.midY),
                anchor: .center,
                proposal: exactProposal
            )
        }
    }
}

/// Uncropped natural-aspect remote image for editorial charts, diagrams, inline article figures,
/// and embedded tweet photos (Issue #49).
///
/// Guarantees:
/// - Passes signal-driven article-origin `refererURL` (fixes CDN hotlink HTTP 403 without publisher whitelists).
/// - Computes exact fitted height `min(maxHeight, contentWidth * h / w)` on Frame 0 from
///   `ImageAspectRatioCache` (falling back to `200pt` only when dimensions have never been seen).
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
    var aspectRatioCache: ImageAspectRatioCache = .shared

    @State private var isShowingFullScreen: Bool = false
    @State private var retryNonce: Int = 0
    @State private var lastFailureCategory: FeedRefreshErrorCategory = .unknown
    @Environment(\.readerMediaZoomNamespace) private var sharedZoomNamespace
    @Namespace private var naturalZoomNamespace

    private let reservedPlaceholderHeight: CGFloat = 200

    public init(
        url: URL,
        refererURL: URL? = nil,
        isDeviceOffline: Bool = false,
        cornerRadius: CGFloat = 10,
        maxHeight: CGFloat = 440,
        surfaceColor: Color = Color.secondary.opacity(0.12),
        onOpenFullScreen: ((URL) -> Void)? = nil,
        aspectRatioCache: ImageAspectRatioCache = .shared
    ) {
        self.url = url
        self.refererURL = refererURL
        self.isDeviceOffline = isDeviceOffline
        self.cornerRadius = cornerRadius
        self.maxHeight = maxHeight
        self.surfaceColor = surfaceColor
        self.onOpenFullScreen = onOpenFullScreen
        self.aspectRatioCache = aspectRatioCache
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
            revealSurfaceColor: surfaceColor,
            revealCornerRadius: cornerRadius,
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
                NaturalFitReservedFrameLayout(
                    url: url,
                    maxHeight: maxHeight,
                    fallbackHeight: reservedPlaceholderHeight,
                    aspectRatioCache: aspectRatioCache
                ) {
                    ZStack {
                        surfaceColor
                        DelayedInlineImageProgress()
                    }
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
            },
            failure: {
                NaturalFitReservedFrameLayout(
                    url: url,
                    maxHeight: maxHeight,
                    fallbackHeight: reservedPlaceholderHeight,
                    aspectRatioCache: aspectRatioCache
                ) {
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
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
            }
        )

        if onOpenFullScreen != nil {
            if let sharedZoomNamespace {
                remoteImage
                    .matchedTransitionSource(id: "reader-img-\(url.absoluteString)", in: sharedZoomNamespace)
            } else {
                remoteImage
            }
        } else {
            remoteImage
                .matchedTransitionSource(id: "natural-zoom-\(url.absoluteString)", in: naturalZoomNamespace)
                .fullScreenCover(isPresented: $isShowingFullScreen) {
                    FullScreenImageViewer(
                        url: url,
                        refererURL: refererURL,
                        enableCustomSwipeToDismiss: false
                    )
                        .navigationTransition(.zoom(sourceID: "natural-zoom-\(url.absoluteString)", in: naturalZoomNamespace))
                }
        }
    }
}

struct DelayedInlineImageProgress: View {
    var tint: Color? = nil
    @State private var isVisible = false

    var body: some View {
        Group {
            if isVisible {
                if let tint {
                    ProgressView()
                        .tint(tint)
                } else {
                    ProgressView()
                }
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

/// Apple-native full-screen zoomable lightbox viewer backed by `UIScrollView` (120Hz pinch,
/// double-tap zoom-to-point, inertial panning, rubber-band bounce) and `VisionKit` Live Text.
public struct FullScreenImageViewer: View {
    public let url: URL
    public var refererURL: URL? = nil
    public var enableCustomSwipeToDismiss: Bool = true

    @Environment(\.dismiss) private var dismiss
    @State private var loadedImage: UIImage?
    @State private var didFail: Bool = false
    @State private var showDelayedSpinner: Bool = false
    @State private var isChromeVisible: Bool = true
    @State private var backdropOpacity: Double = 1.0
    @State private var retryNonce: Int = 0
    @State private var lastFailureCategory: FeedRefreshErrorCategory = .unknown

    private static let fullScreenMaxPixelSize = 2400

    public init(
        url: URL,
        refererURL: URL? = nil,
        enableCustomSwipeToDismiss: Bool = true
    ) {
        self.url = url
        self.refererURL = refererURL
        self.enableCustomSwipeToDismiss = enableCustomSwipeToDismiss
        let immediate = RemoteImageCache.shared.bestAvailableMemoryImage(
            for: url,
            maxPixelSize: Self.fullScreenMaxPixelSize
        )
        self._loadedImage = State(initialValue: immediate)
    }

    public var body: some View {
        ZStack {
            Color.black
                .opacity(backdropOpacity)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            if let loadedImage {
                ZoomableImageScrollView(
                    image: loadedImage,
                    isChromeVisible: isChromeVisible,
                    enableCustomSwipeToDismiss: enableCustomSwipeToDismiss,
                    onToggleChrome: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isChromeVisible.toggle()
                        }
                    },
                    onBackdropOpacityChanged: { opacity in
                        backdropOpacity = opacity
                    },
                    onDismiss: {
                        dismiss()
                    }
                )
                .ignoresSafeArea()
            } else if didFail {
                ContentUnavailableView {
                    Label(
                        lastFailureCategory.imageUserFacingMessage,
                        systemImage: lastFailureCategory == .offline ? "wifi.slash" : "photo.badge.exclamationmark"
                    )
                } actions: {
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
            } else if showDelayedSpinner {
                ProgressView()
                    .tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                if let loadedImage {
                    ShareLink(
                        item: ShareablePhotoItem(image: loadedImage),
                        preview: SharePreview(String(localized: "Image"), image: Image(uiImage: loadedImage))
                    ) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .readerPodGlassCircle(interactive: false)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel("Share image")
                    .accessibilityIdentifier("image_viewer.share")
                } else {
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
                }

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
            .opacity(isChromeVisible ? 1 : 0)
            .allowsHitTesting(isChromeVisible)
        }
        .statusBarHidden(!isChromeVisible)
        .preferredColorScheme(.dark)
        .task(id: "\(url.absoluteString)#\(retryNonce)") {
            await loadFullResolutionImage()
        }
    }

    @MainActor
    private func loadFullResolutionImage() async {
        let isManualRetry = retryNonce > 0
        if !isManualRetry,
           let exactHD = RemoteImageCache.shared.memoryImage(for: url, maxPixelSize: Self.fullScreenMaxPixelSize) {
            loadedImage = exactHD
            didFail = false
            showDelayedSpinner = false
            return
        }

        if isManualRetry {
            loadedImage = nil
            didFail = false
        }

        let hadPreview = (loadedImage != nil)
        var spinnerTask: Task<Void, Never>?
        if !hadPreview {
            showDelayedSpinner = false
            spinnerTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                if !Task.isCancelled, loadedImage == nil, !didFail {
                    showDelayedSpinner = true
                }
            }
        }

        let timer = ReliabilityOperationTimer()
        let outcome = await RemoteImageCache.shared.loadImageOutcome(
            for: url,
            refererURL: refererURL,
            maxPixelSize: Self.fullScreenMaxPixelSize,
            bypassCache: isManualRetry
        )
        spinnerTask?.cancel()
        guard !Task.isCancelled else { return }

        let elapsedMS = timer.elapsedMilliseconds()
        let statusBucket = ReliabilityErrorCategory.httpStatusBucket(for: outcome.httpStatus)
        if let fetched = outcome.image {
            loadedImage = fetched
            didFail = false
            showDelayedSpinner = false
            LiveServicesManager.reliabilityTelemetry.recordArticleImageLoad(
                operationID: timer.operationID,
                surface: .fullScreen,
                result: .success,
                cacheHit: outcome.cacheSource,
                durationMS: elapsedMS,
                networkState: .online,
                httpStatusBucket: statusBucket,
                usedArticleReferer: outcome.usedArticleReferer,
                retriedWithReferer: outcome.retriedWithReferer,
                isRetry: isManualRetry
            )
        } else if loadedImage == nil {
            lastFailureCategory = outcome.detailedErrorCategory ?? .unknown
            didFail = true
            showDelayedSpinner = false
            let errorCat = outcome.errorCategory ?? .unknown
            LiveServicesManager.reliabilityTelemetry.recordArticleImageLoad(
                operationID: timer.operationID,
                surface: .fullScreen,
                result: .failure,
                cacheHit: outcome.cacheSource,
                errorCategory: errorCat,
                durationMS: elapsedMS,
                networkState: errorCat == .offline ? .offline : .online,
                httpStatusBucket: statusBucket,
                usedArticleReferer: outcome.usedArticleReferer,
                retriedWithReferer: outcome.retriedWithReferer,
                isRetry: isManualRetry
            )
        }
    }
}
