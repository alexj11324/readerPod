import SwiftUI

/// Layout-stable remote image primitive enforced by `scripts/ios-architecture-guard.sh`.
///
/// Guarantees zero layout shift during loading and prevents decoded images from overflowing
/// parent bounds by anchoring geometry to an explicit `height` or `aspectRatio` before
/// rendering `AsyncImage` inside a clipped `Color.clear.overlay`.
public struct FixedAspectImage<Placeholder: View, Failure: View>: View {
    private let url: URL?
    private let fixedHeight: CGFloat?
    private let aspectRatioValue: CGFloat?
    private let cornerRadius: CGFloat
    private let contentMode: ContentMode
    private let enableFullScreenTap: Bool
    private let placeholder: () -> Placeholder
    private let failure: () -> Failure

    @State private var isShowingFullScreen: Bool = false
    @Namespace private var imageZoomNamespace

    public init(
        url: URL?,
        height: CGFloat,
        cornerRadius: CGFloat = 0,
        contentMode: ContentMode = .fill,
        enableFullScreenTap: Bool = false,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.fixedHeight = height
        self.aspectRatioValue = nil
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.enableFullScreenTap = enableFullScreenTap
        self.placeholder = placeholder
        self.failure = failure
    }

    public init(
        url: URL?,
        aspectRatio: CGFloat,
        cornerRadius: CGFloat = 0,
        contentMode: ContentMode = .fill,
        enableFullScreenTap: Bool = false,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.fixedHeight = nil
        self.aspectRatioValue = aspectRatio
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.enableFullScreenTap = enableFullScreenTap
        self.placeholder = placeholder
        self.failure = failure
    }

    /// Fills a caller-provided fixed `.frame(...)` without allowing the decoded image's intrinsic
    /// size to expand or overflow parent bounds.
    public init(
        url: URL?,
        fillsParentFrame: Bool,
        cornerRadius: CGFloat = 0,
        contentMode: ContentMode = .fill,
        enableFullScreenTap: Bool = false,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.fixedHeight = nil
        self.aspectRatioValue = nil
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.enableFullScreenTap = enableFullScreenTap
        self.placeholder = placeholder
        self.failure = failure
    }

    public var body: some View {
        geometryContainer
            .overlay {
                if let url {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: contentMode)
                                .transition(.opacity.animation(.easeIn(duration: 0.18)))
                        case .failure:
                            failure()
                        case .empty:
                            placeholder()
                        @unknown default:
                            placeholder()
                        }
                    }
                } else {
                    failure()
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .matchedTransitionSource(id: "zoom-\(url?.absoluteString ?? "none")", in: imageZoomNamespace)
            .contentShape(Rectangle())
            .onTapGesture {
                if enableFullScreenTap, url != nil {
                    isShowingFullScreen = true
                }
            }
            .fullScreenCover(isPresented: $isShowingFullScreen) {
                if let url {
                    FullScreenImageViewer(url: url)
                        .navigationTransition(.zoom(sourceID: "zoom-\(url.absoluteString)", in: imageZoomNamespace))
                }
            }
    }

    @ViewBuilder
    private var geometryContainer: some View {
        if let fixedHeight {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: fixedHeight)
        } else if let aspectRatioValue {
            Color.clear
                .aspectRatio(aspectRatioValue, contentMode: .fit)
        } else {
            Color.clear
        }
    }
}

/// Uncropped natural-aspect remote image for editorial charts, diagrams, and embedded tweet photos.
/// Preserves 100% of the image without cropping top/bottom labels and opens `FullScreenImageViewer` on tap.
public struct NaturalFitRemoteImage: View {
    public let url: URL
    public var cornerRadius: CGFloat = 10
    public var maxHeight: CGFloat = 440
    public var surfaceColor: Color = Color.secondary.opacity(0.12)

    @State private var isShowingFullScreen: Bool = false
    @Namespace private var naturalZoomNamespace

    public init(
        url: URL,
        cornerRadius: CGFloat = 10,
        maxHeight: CGFloat = 440,
        surfaceColor: Color = Color.secondary.opacity(0.12)
    ) {
        self.url = url
        self.cornerRadius = cornerRadius
        self.maxHeight = maxHeight
        self.surfaceColor = surfaceColor
    }

    public var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isShowingFullScreen = true
                    }
                    .transition(.opacity.animation(.easeIn(duration: 0.18)))
            case .failure:
                ZStack {
                    surfaceColor
                    Label("Image unavailable offline", systemImage: "photo")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 160)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            case .empty:
                ZStack {
                    surfaceColor
                    ProgressView()
                }
                .frame(maxWidth: .infinity)
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            @unknown default:
                EmptyView()
            }
        }
        .matchedTransitionSource(id: "natural-zoom-\(url.absoluteString)", in: naturalZoomNamespace)
        .fullScreenCover(isPresented: $isShowingFullScreen) {
            FullScreenImageViewer(url: url)
                .navigationTransition(.zoom(sourceID: "natural-zoom-\(url.absoluteString)", in: naturalZoomNamespace))
        }
    }
}

/// Native full-screen zoomable lightbox viewer for article banners, inline diagrams, and tweet media.
public struct FullScreenImageViewer: View {
    public let url: URL

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var dismissDragY: CGFloat = 0

    public init(url: URL) {
        self.url = url
    }

    public var body: some View {
        ZStack {
            Color.black
                .opacity(max(0.35, 1.0 - abs(dismissDragY) / 360.0))
                .ignoresSafeArea()

            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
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
                case .failure:
                    VStack(spacing: 10) {
                        Image(systemName: "photo")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.6))
                        Text("Image unavailable")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                case .empty:
                    ProgressView()
                        .tint(.white)
                @unknown default:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .top) {
            HStack {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Share image")

                Spacer()

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close image viewer")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
        .preferredColorScheme(.dark)
    }
}
