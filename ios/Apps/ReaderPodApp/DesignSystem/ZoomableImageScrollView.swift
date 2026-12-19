import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif
#if canImport(VisionKit)
import VisionKit
#endif

/// Pure geometry and gesture threshold helpers for `ZoomableImageScrollView`.
public enum ZoomableImageMath {
    public static let minimumZoomScale: CGFloat = 1.0
    public static let maximumZoomScale: CGFloat = 5.0
    public static let doubleTapZoomScale: CGFloat = 2.6
    public static let dismissDistanceThreshold: CGFloat = 100
    public static let dismissVelocityThreshold: CGFloat = 650

    /// Returns the largest size preserving `imageSize`'s aspect ratio that fits inside `containerSize`.
    public static func aspectFitSize(imageSize: CGSize, containerSize: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return .zero
        }
        let widthRatio = containerSize.width / imageSize.width
        let heightRatio = containerSize.height / imageSize.height
        let scale = min(widthRatio, heightRatio)
        return CGSize(
            width: (imageSize.width * scale).rounded(.toNearestOrAwayFromZero),
            height: (imageSize.height * scale).rounded(.toNearestOrAwayFromZero)
        )
    }

    /// Computes the `UIScrollView.zoom(to:animated:)` target rect centered on `center` in image coordinates.
    public static func zoomRect(
        forScale targetScale: CGFloat,
        center: CGPoint,
        in containerSize: CGSize
    ) -> CGRect {
        let clampedScale = max(minimumZoomScale, min(targetScale, maximumZoomScale))
        guard containerSize.width > 0, containerSize.height > 0 else { return .zero }
        let width = containerSize.width / clampedScale
        let height = containerSize.height / clampedScale
        return CGRect(
            x: center.x - width * 0.5,
            y: center.y - height * 0.5,
            width: width,
            height: height
        )
    }

    /// Velocity- and distance-aware dismiss decision matching native iOS media lightboxes.
    public static func shouldDismiss(translationY: CGFloat, velocityY: CGFloat) -> Bool {
        abs(translationY) >= dismissDistanceThreshold || abs(velocityY) >= dismissVelocityThreshold
    }

    /// Smoothly fades the black backdrop while dragging vertically to dismiss.
    public static func backdropOpacity(forDragOffsetY offsetY: CGFloat) -> Double {
        let progress = min(1.0, abs(offsetY) / 360.0)
        return max(0.22, 1.0 - progress * 0.78)
    }

    /// Subtle scale-down during interactive vertical dismiss drag (`1.0` -> `0.86`).
    public static func dismissDragScale(forDragOffsetY offsetY: CGFloat) -> CGFloat {
        let progress = min(1.0, abs(offsetY) / 420.0)
        return max(0.86, 1.0 - progress * 0.14)
    }
}

#if canImport(UIKit)
/// Native `Transferable` photo wrapper so iOS Share Sheet exposes Save Image, Copy, and AirDrop photo actions.
struct ShareablePhotoItem: Transferable, Sendable {
    let image: UIImage

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .jpeg) { item in
            if let jpeg = item.image.jpegData(compressionQuality: 0.92) {
                return jpeg
            }
            return item.image.pngData() ?? Data()
        }
    }
}

/// Apple-native full-screen photo canvas backed by `UIScrollView` (120Hz pinch, finger-anchored
/// double-tap zoom, inertial panning, rubber-band bounce) and `VisionKit` Live Text (`ImageAnalysisInteraction`).
struct ZoomableImageScrollView: UIViewRepresentable {
    let image: UIImage
    let isChromeVisible: Bool
    let enableCustomSwipeToDismiss: Bool
    let onToggleChrome: () -> Void
    let onBackdropOpacityChanged: (Double) -> Void
    let onDismiss: () -> Void

    func makeUIView(context: Context) -> ZoomableImageContainerView {
        let container = ZoomableImageContainerView(enableCustomSwipeToDismiss: enableCustomSwipeToDismiss)
        container.onToggleChrome = onToggleChrome
        container.onBackdropOpacityChanged = onBackdropOpacityChanged
        container.onDismiss = onDismiss
        container.updateImage(image)
        container.setChromeVisible(isChromeVisible, animated: false)
        return container
    }

    func updateUIView(_ uiView: ZoomableImageContainerView, context: Context) {
        uiView.onToggleChrome = onToggleChrome
        uiView.onBackdropOpacityChanged = onBackdropOpacityChanged
        uiView.onDismiss = onDismiss
        uiView.updateImage(image)
        uiView.setChromeVisible(isChromeVisible, animated: true)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: ZoomableImageContainerView,
        context: Context
    ) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

@MainActor
final class ZoomableImageContainerView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var onToggleChrome: (() -> Void)?
    var onBackdropOpacityChanged: ((Double) -> Void)?
    var onDismiss: (() -> Void)?

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let enableCustomSwipeToDismiss: Bool
    private var lastLaidOutBoundsSize: CGSize = .zero
    private var currentImageIdentity: ObjectIdentifier?
    private var currentImageSize: CGSize = .zero
    private var isDismissing: Bool = false

    private lazy var doubleTapRecognizer: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        tap.numberOfTapsRequired = 2
        tap.delegate = self
        return tap
    }()

    private lazy var singleTapRecognizer: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.require(toFail: doubleTapRecognizer)
        tap.delegate = self
        return tap
    }()

    private lazy var dismissPanRecognizer: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        return pan
    }()

    #if canImport(VisionKit)
    private lazy var liveTextAnalyzer = ImageAnalyzer()
    private var liveTextInteraction: ImageAnalysisInteraction?
    private var liveTextTask: Task<Void, Never>?
    #endif

    init(enableCustomSwipeToDismiss: Bool) {
        self.enableCustomSwipeToDismiss = enableCustomSwipeToDismiss
        super.init(frame: .zero)
        backgroundColor = .clear
        clipsToBounds = false

        scrollView.delegate = self
        scrollView.minimumZoomScale = ZoomableImageMath.minimumZoomScale
        scrollView.maximumZoomScale = ZoomableImageMath.maximumZoomScale
        scrollView.bounces = true
        scrollView.bouncesZoom = true
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .normal
        scrollView.backgroundColor = .clear
        scrollView.clipsToBounds = false
        addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        imageView.clipsToBounds = true
        scrollView.addSubview(imageView)

        scrollView.addGestureRecognizer(doubleTapRecognizer)
        scrollView.addGestureRecognizer(singleTapRecognizer)
        if enableCustomSwipeToDismiss {
            addGestureRecognizer(dismissPanRecognizer)
            scrollView.panGestureRecognizer.require(toFail: dismissPanRecognizer)
        }

        configureLiveTextIfSupported()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    deinit {
        #if canImport(VisionKit)
        liveTextTask?.cancel()
        #endif
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isDismissing else { return }
        let boundsSize = bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }

        if boundsSize != lastLaidOutBoundsSize {
            lastLaidOutBoundsSize = boundsSize
            scrollView.transform = .identity
            scrollView.frame = bounds
            relayoutImageAtBaseScale(resetZoom: true)
        } else {
            centerImageView()
        }
    }

    func updateImage(_ newImage: UIImage) {
        let identity = ObjectIdentifier(newImage)
        guard identity != currentImageIdentity else { return }
        let hadPreviousImage = (currentImageIdentity != nil)
        let previousSize = currentImageSize
        currentImageIdentity = identity
        currentImageSize = newImage.size
        imageView.image = newImage

        // Preserve user's active zoom/pan when upgrading silently from 1600px inline preview to 2400px HD.
        let isZoomedIn = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
        let aspectRatioUnchanged = hadPreviousImage
            && previousSize.width > 0 && previousSize.height > 0
            && newImage.size.width > 0 && newImage.size.height > 0
            && abs((previousSize.width / previousSize.height) - (newImage.size.width / newImage.size.height)) < 0.02

        if !(isZoomedIn && aspectRatioUnchanged) {
            relayoutImageAtBaseScale(resetZoom: !isZoomedIn)
        }
        analyzeImageForLiveText(newImage)
    }

    func setChromeVisible(_ visible: Bool, animated: Bool) {
        #if canImport(VisionKit)
        liveTextInteraction?.setSupplementaryInterfaceHidden(!visible, animated: animated)
        #endif
    }

    private func relayoutImageAtBaseScale(resetZoom: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let fitted = ZoomableImageMath.aspectFitSize(imageSize: currentImageSize, containerSize: bounds.size)
        guard fitted.width > 0, fitted.height > 0 else { return }

        if resetZoom {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
        }
        imageView.frame = CGRect(origin: .zero, size: fitted)
        scrollView.contentSize = fitted
        centerImageView()
    }

    private func centerImageView() {
        let boundsSize = scrollView.bounds.size
        let contentFrame = imageView.frame
        let horizontalInset = max((boundsSize.width - contentFrame.width) * 0.5, 0)
        let verticalInset = max((boundsSize.height - contentFrame.height) * 0.5, 0)
        let targetInset = UIEdgeInsets(
            top: verticalInset,
            left: horizontalInset,
            bottom: verticalInset,
            right: horizontalInset
        )
        if scrollView.contentInset != targetInset {
            scrollView.contentInset = targetInset
        }
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageView()
    }

    // MARK: - Gestures

    @objc
    private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        if scrollView.zoomScale > scrollView.minimumZoomScale + 0.05 {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
        } else {
            let tapPoint = recognizer.location(in: imageView)
            let rect = ZoomableImageMath.zoomRect(
                forScale: ZoomableImageMath.doubleTapZoomScale,
                center: tapPoint,
                in: scrollView.bounds.size
            )
            scrollView.zoom(to: rect, animated: true)
        }
    }

    @objc
    private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        onToggleChrome?()
    }

    @objc
    private func handleDismissPan(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        let velocity = recognizer.velocity(in: self)

        switch recognizer.state {
        case .changed:
            let scale = ZoomableImageMath.dismissDragScale(forDragOffsetY: translation.y)
            scrollView.transform = CGAffineTransform(translationX: translation.x * 0.35, y: translation.y)
                .scaledBy(x: scale, y: scale)
            onBackdropOpacityChanged?(ZoomableImageMath.backdropOpacity(forDragOffsetY: translation.y))

        case .ended:
            if ZoomableImageMath.shouldDismiss(translationY: translation.y, velocityY: velocity.y) {
                isDismissing = true
                let exitY: CGFloat = (translation.y >= 0 ? 1 : -1) * max(bounds.height * 0.65, 360)
                UIView.animate(
                    withDuration: 0.2,
                    delay: 0,
                    options: [.curveEaseOut, .beginFromCurrentState]
                ) {
                    self.scrollView.transform = CGAffineTransform(translationX: translation.x * 0.5, y: exitY)
                        .scaledBy(x: 0.82, y: 0.82)
                    self.scrollView.alpha = 0
                } completion: { _ in
                    self.onDismiss?()
                }
                onBackdropOpacityChanged?(0)
            } else {
                snapBackAfterCancelledDismiss()
            }

        case .cancelled, .failed:
            snapBackAfterCancelledDismiss()

        default:
            break
        }
    }

    private func snapBackAfterCancelledDismiss() {
        UIView.animate(
            withDuration: 0.34,
            delay: 0,
            usingSpringWithDamping: 0.84,
            initialSpringVelocity: 0.4,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.scrollView.transform = .identity
        }
        onBackdropOpacityChanged?(1.0)
    }

    // MARK: - UIGestureRecognizerDelegate

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === dismissPanRecognizer {
            guard scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01 else { return false }
            #if canImport(VisionKit)
            if liveTextInteraction?.hasActiveTextSelection == true { return false }
            #endif
            let velocity = dismissPanRecognizer.velocity(in: self)
            return abs(velocity.y) > abs(velocity.x) * 1.15
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        #if canImport(VisionKit)
        if gestureRecognizer === singleTapRecognizer || gestureRecognizer === doubleTapRecognizer,
           let interaction = liveTextInteraction {
            let pointInImage = touch.location(in: imageView)
            if interaction.hasInteractiveItem(at: pointInImage)
                || interaction.hasSupplementaryInterface(at: pointInImage)
                || interaction.hasActiveTextSelection {
                return false
            }
        }
        #endif
        return true
    }

    // MARK: - Apple VisionKit Live Text

    private func configureLiveTextIfSupported() {
        #if canImport(VisionKit)
        guard ImageAnalyzer.isSupported else { return }
        let interaction = ImageAnalysisInteraction()
        interaction.preferredInteractionTypes = [.textSelection, .dataDetectors]
        interaction.supplementaryInterfaceContentInsets = UIEdgeInsets(top: 72, left: 16, bottom: 24, right: 16)
        imageView.addInteraction(interaction)
        liveTextInteraction = interaction
        #endif
    }

    private func analyzeImageForLiveText(_ image: UIImage) {
        #if canImport(VisionKit)
        guard ImageAnalyzer.isSupported, let interaction = liveTextInteraction else { return }
        liveTextTask?.cancel()
        let analyzer = liveTextAnalyzer
        liveTextTask = Task { @MainActor [weak self, weak interaction] in
            let config = ImageAnalyzer.Configuration([.text, .machineReadableCode])
            guard let analysis = try? await analyzer.analyze(image, configuration: config),
                  !Task.isCancelled,
                  let self,
                  let interaction,
                  self.currentImageIdentity == ObjectIdentifier(image) else {
                return
            }
            interaction.analysis = analysis
        }
        #endif
    }
}
#endif
