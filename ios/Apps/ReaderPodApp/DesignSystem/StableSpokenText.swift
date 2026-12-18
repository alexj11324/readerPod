import Foundation
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// High-frequency (5–10Hz) playback tick state isolated from `AudioPlayerController`.
///
/// Architecture Rule (Leaf-Only Observation):
/// Parent views such as `ArticleReaderView`, `DiscoverView`, and `QueueListView` observe
/// low-frequency session metadata (`isPlaying`, `activeLocatorID`, `hasActiveSession`) on
/// `AudioPlayerController`, while ONLY leaf views (`StableSpokenText`, progress scrubbers)
/// read `tickState.activeSpokenRange` or `tickState.elapsedSeconds`. This prevents 10Hz
/// full-screen SwiftUI view-tree invalidations during TTS playback.
@MainActor
@Observable
public final class AudioPlaybackTickState {
    public var elapsedSeconds: Double = 0
    public var activeSpokenRange: NSRange? = nil
    var spokenText: String?
    var spokenTrack: HighlightTrack = .original

    public init() {}

    func spokenText(on track: HighlightTrack) -> String? {
        spokenTrack == track ? spokenText : nil
    }

    func matches(text: String, track: HighlightTrack) -> Bool {
        spokenText(on: track) == text
    }

    func updateSpokenRange(
        from progress: SpokenTextProgress, position: TimeInterval, duration: TimeInterval, isEstimate: Bool = false
    ) {
        let range = progress.range(elapsed: position, duration: duration)
        // An extra chunk can expand an estimate; only a real media duration or a seek can move the reader back.
        if isEstimate, let previous = activeSpokenRange, (range?.length ?? 0) < previous.length { return }
        if activeSpokenRange != range { activeSpokenRange = range }
    }
}

/// Leaf-only SwiftUI view for progressive word-by-word spoken highlighting.
///
/// Only the single active paragraph receives a non-nil `tickState`; all other paragraphs
/// use the same paragraph layout without observing the playback clock.
public struct StableSpokenText: View {
    private let plainText: String
    private let baseColor: Color
    private let spokenColor: Color
    private let upcomingColor: Color
    private let tickState: AudioPlaybackTickState?
    private let followsSpokenLine: Bool
    @ScaledMetric(relativeTo: .title2) private var captionPointSize: CGFloat = 22

    public init(
        plainText: String,
        baseColor: Color,
        spokenColor: Color,
        upcomingColor: Color,
        tickState: AudioPlaybackTickState?,
        followsSpokenLine: Bool = false
    ) {
        self.plainText = plainText
        self.baseColor = baseColor
        self.spokenColor = spokenColor
        self.upcomingColor = upcomingColor
        self.tickState = tickState
        self.followsSpokenLine = followsSpokenLine
    }

    public var body: some View {
        #if canImport(UIKit)
        let text = tickState?.spokenText ?? plainText
        let baseFont = UIFont.systemFont(ofSize: captionPointSize, weight: .semibold)
        let serif = baseFont.fontDescriptor.withDesign(.serif) ?? baseFont.fontDescriptor
        let font = UIFont(descriptor: serif, size: captionPointSize)
        TextKit2ParagraphView(
            text: text,
            font: font,
            lineSpacing: 6,
            primaryColor: UIColor(tickState == nil ? baseColor : spokenColor),
            dimmedColor: UIColor(upcomingColor),
            track: tickState?.spokenTrack ?? .original,
            isAudioPlayingBlock: tickState != nil,
            audioTickState: tickState,
            followsSpokenLine: followsSpokenLine,
            isNarrationCaption: true
        )
        .accessibilityHidden(true)
        #else
        if let tickState {
            Text(
                SpokenTextHighlighter.attributedText(
                    tickState.spokenText ?? plainText,
                    spokenRange: tickState.activeSpokenRange,
                    primaryColor: spokenColor,
                    dimmedColor: upcomingColor
                )
            )
        } else {
            Text(plainText)
                .foregroundStyle(baseColor)
        }
        #endif
    }
}

#if canImport(UIKit)
/// Uses the UIKit paragraph’s actual caret geometry; it never estimates scroll offsets from the text.
@MainActor
final class NarrationLineFollow {
    private var requestedSpeechLine: CGFloat?
    func revealSpeechLine(in textView: UITextView, range: NSRange?) {
        guard let range, range.length > 0, textView.selectedRange.length == 0 else {
            requestedSpeechLine = nil
            return
        }
        var ancestor = textView.superview
        while let view = ancestor {
            if let scroll = view as? UIScrollView, scroll.isScrollEnabled {
                guard !scroll.isTracking, !scroll.isDragging, !scroll.isDecelerating,
                      let position = textView.position(
                        from: textView.beginningOfDocument, offset: NSMaxRange(range) - 1
                      ) else { return }
                let line = textView.convert(textView.caretRect(for: position), to: scroll)
                guard let target = Self.speechFollowTarget(
                    line: line, visible: scroll.bounds.inset(by: scroll.adjustedContentInset)
                ), requestedSpeechLine != line.minY else { return }
                requestedSpeechLine = line.minY
                Task { @MainActor [weak self, weak scroll] in
                    guard self?.requestedSpeechLine == line.minY, let scroll,
                          !scroll.isTracking, !scroll.isDragging, !scroll.isDecelerating else { return }
                    scroll.scrollRectToVisible(target, animated: true)
                }
                return
            }
            ancestor = view.superview
        }
    }

    static func speechFollowTarget(line: CGRect, visible: CGRect) -> CGRect? {
        guard line.minY.isFinite, line.height > 0, visible.height > line.height else { return nil }
        let margin = visible.height * 0.16
        let readingWindow = visible.insetBy(dx: 0, dy: margin)
        guard line.minY < readingWindow.minY || line.maxY > readingWindow.maxY else { return nil }
        return CGRect(x: visible.midX, y: line.minY - margin, width: 1, height: line.height + margin * 2)
    }
}
#endif
