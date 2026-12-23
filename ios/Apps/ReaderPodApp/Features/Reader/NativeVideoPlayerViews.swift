import AVKit
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
/// Apple-native full-screen video player backed by `AVPlayerViewController`
/// (native AirPlay, Picture-in-Picture, speed/subtitle controls, pinch-to-fill, and swipe-to-dismiss).
struct NativeAVPlayerViewController: UIViewControllerRepresentable {
    let player: AVPlayer
    var allowsPictureInPicture: Bool = true
    var showsPlaybackControls: Bool = true

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = showsPlaybackControls
        controller.allowsPictureInPicturePlayback = allowsPictureInPicture
        controller.canStartPictureInPictureAutomaticallyFromInline = allowsPictureInPicture
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.exitsFullScreenWhenPlaybackEnds = false
        controller.videoGravity = .resizeAspect
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
        uiViewController.showsPlaybackControls = showsPlaybackControls
        uiViewController.allowsPictureInPicturePlayback = allowsPictureInPicture
        uiViewController.canStartPictureInPictureAutomaticallyFromInline = allowsPictureInPicture
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        uiViewController.player = nil
    }
}

/// Pure, testable state machine for inline video poster-to-AVPlayerLayer handoff.
/// Guarantees the poster/theme surface stays solidly visible until `AVPlayerLayer.isReadyForDisplay`
/// reports `true` for the active `videoURL` and resets cleanly on URL change or cell recycling.
public struct InlineVideoPlaybackHandoffState: Equatable, Sendable {
    public private(set) var activeVideoURL: URL?
    public private(set) var hasPlayer: Bool = false
    public private(set) var isLayerReadyForDisplay: Bool = false
    public var isVisible: Bool = false
    public var isShowingFullScreen: Bool = false

    public init(activeVideoURL: URL? = nil) {
        self.activeVideoURL = activeVideoURL
    }

    /// Video layer is revealed ONLY once an active player is attached and its `AVPlayerLayer`
    /// has decoded at least one displayable frame (`isReadyForDisplay == true`).
    public var showsVideoLayer: Bool {
        hasPlayer && isLayerReadyForDisplay
    }

    /// Poster & theme surface remain visible underneath while the player is missing or buffering.
    public var keepsPosterVisible: Bool {
        !showsVideoLayer
    }

    public var shouldAutoPlay: Bool {
        isVisible && !isShowingFullScreen
    }

    /// Resets handoff state when switching to a different `videoURL` (e.g. recycled collection cell).
    /// Returns `true` when any previously attached player must be torn down.
    @discardableResult
    public mutating func prepareForVideoURL(_ url: URL) -> Bool {
        guard activeVideoURL != url else { return false }
        let hadPreviousPlayer = hasPlayer
        activeVideoURL = url
        hasPlayer = false
        isLayerReadyForDisplay = false
        return hadPreviousPlayer
    }

    public mutating func markPlayerAttached(for url: URL, initiallyReady: Bool = false) {
        activeVideoURL = url
        hasPlayer = true
        isLayerReadyForDisplay = initiallyReady
    }

    public mutating func updateLayerReadyForDisplay(_ isReady: Bool, for url: URL) {
        guard hasPlayer, activeVideoURL == url else { return }
        isLayerReadyForDisplay = isReady
    }

    public mutating func markPlayerTornDown() {
        hasPlayer = false
        isLayerReadyForDisplay = false
    }

    /// Sanitizes candidate inline video poster strings so plain captions or relative paths are never
    /// passed as remote poster URLs.
    public static func sanitizedPosterURL(from raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }
}

/// Lightweight native `AVPlayerLayer` host for gapless inline looping videos (`AVQueuePlayer` + `AVPlayerLooper`).
/// Observes `AVPlayerLayer.isReadyForDisplay` via KVO so callers keep the poster solidly visible
/// until the first video frame is decoded, eliminating white/blank flashes on scroll and autoplay.
struct NativePlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var videoGravity: AVLayerVideoGravity = .resizeAspectFill
    var onReadyForDisplayChanged: ((Bool) -> Void)? = nil

    func makeUIView(context: Context) -> PlayerLayerContainerView {
        let view = PlayerLayerContainerView()
        view.onReadyForDisplayChanged = onReadyForDisplayChanged
        view.attach(player: player, videoGravity: videoGravity)
        return view
    }

    func updateUIView(_ uiView: PlayerLayerContainerView, context: Context) {
        uiView.onReadyForDisplayChanged = onReadyForDisplayChanged
        uiView.attach(player: player, videoGravity: videoGravity)
    }

    static func dismantleUIView(_ uiView: PlayerLayerContainerView, coordinator: ()) {
        uiView.detach()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: PlayerLayerContainerView,
        context: Context
    ) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

@MainActor
final class PlayerLayerContainerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        // Safe because `layerClass` returns `AVPlayerLayer.self`.
        (layer as? AVPlayerLayer) ?? AVPlayerLayer()
    }

    var onReadyForDisplayChanged: ((Bool) -> Void)?

    private var readyForDisplayObservation: NSKeyValueObservation?
    private var attachGeneration: UInt64 = 0
    private var lastReportedReady: Bool?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
        playerLayer.backgroundColor = UIColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    func attach(player: AVPlayer?, videoGravity: AVLayerVideoGravity) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if playerLayer.videoGravity != videoGravity {
            playerLayer.videoGravity = videoGravity
        }
        let playerChanged = playerLayer.player !== player
        if playerChanged {
            readyForDisplayObservation?.invalidate()
            readyForDisplayObservation = nil
            attachGeneration &+= 1
            lastReportedReady = nil
            playerLayer.player = player
        }
        CATransaction.commit()

        guard playerChanged else { return }
        let expectedGeneration = attachGeneration
        guard player != nil else {
            Task { @MainActor [weak self] in
                guard let self, self.attachGeneration == expectedGeneration else { return }
                self.reportReadyForDisplayIfChanged(false)
            }
            return
        }

        readyForDisplayObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] observedLayer, _ in
            let isReady = observedLayer.isReadyForDisplay
            Task { @MainActor [weak self] in
                guard let self,
                      self.attachGeneration == expectedGeneration,
                      self.playerLayer.player != nil else {
                    return
                }
                self.reportReadyForDisplayIfChanged(isReady)
            }
        }
    }

    func detach() {
        readyForDisplayObservation?.invalidate()
        readyForDisplayObservation = nil
        attachGeneration &+= 1
        onReadyForDisplayChanged = nil
        lastReportedReady = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.player = nil
        CATransaction.commit()
    }

    private func reportReadyForDisplayIfChanged(_ isReady: Bool) {
        guard lastReportedReady != isReady else { return }
        lastReportedReady = isReady
        onReadyForDisplayChanged?(isReady)
    }
}
#endif
