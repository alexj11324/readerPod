import Foundation
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// High-frequency (10–20Hz) playback tick state isolated from `AudioPlayerController`.
///
/// Architecture Rule (Leaf-Only Observation):
/// Parent views such as `ArticleReaderView`, `DiscoverView`, and `QueueListView` observe
/// low-frequency session metadata (`isPlaying`, `activeLocatorID`, `hasActiveSession`) on
/// `AudioPlayerController`, while ONLY leaf views (`SpokenTextKit2ParagraphView`,
/// `SpokenAttributedTextView`, `StableSpokenText`, progress scrubbers) read
/// `tickState.activeSpokenRange`, `tickState.activeWordRange`, or `tickState.elapsedSeconds`.
/// This guarantees SwiftUI tracks `@Observable` reads in `View.body` while preventing
/// full-screen view-tree invalidations during TTS playback.
@MainActor
@Observable
public final class AudioPlaybackTickState {
    public var elapsedSeconds: Double = 0
    public var activeSpokenRange: NSRange? = nil
    public var activeWordRange: NSRange? = nil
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
        from progress: SpokenTextProgress,
        position: TimeInterval,
        duration: TimeInterval,
        isEstimate: Bool = false
    ) {
        let resolved = progress.activeProgress(elapsed: position, duration: duration)
        let range = resolved?.spokenRange
        let wordRange = resolved?.wordRange
        // An extra chunk can expand an estimate; only a real media duration or a seek can move the reader back.
        if isEstimate, let previous = activeSpokenRange, (range?.length ?? 0) < previous.length { return }
        if activeSpokenRange != range { activeSpokenRange = range }
        if activeWordRange != wordRange { activeWordRange = wordRange }
    }

    func clearSpokenRanges() {
        if activeSpokenRange != nil { activeSpokenRange = nil }
        if activeWordRange != nil { activeWordRange = nil }
    }
}

/// Leaf-only SwiftUI view for progressive word-by-word spoken highlighting in the Full Audio Player.
///
/// Reads `tickState.activeSpokenRange` and `tickState.activeWordRange` directly in `body` so
/// SwiftUI Observation invalidates ONLY this leaf caption and passes value-type ranges into
/// `TextKit2ParagraphView.updateUIView`.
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
        let activeSpokenRange = tickState?.activeSpokenRange
        let activeWordRange = tickState?.activeWordRange
        let activeTrack = tickState?.spokenTrack ?? .original
        let text = tickState?.spokenText ?? plainText
        #if canImport(UIKit)
        let isNarrationTrack = tickState?.matches(text: text, track: activeTrack) == true
        let baseFont = UIFont.systemFont(ofSize: captionPointSize, weight: .semibold)
        let serif = baseFont.fontDescriptor.withDesign(.serif) ?? baseFont.fontDescriptor
        let font = UIFont(descriptor: serif, size: captionPointSize)
        TextKit2ParagraphView(
            text: text,
            font: font,
            lineSpacing: 6,
            primaryColor: UIColor(tickState == nil ? baseColor : spokenColor),
            dimmedColor: UIColor(upcomingColor),
            track: activeTrack,
            isNarrationTrack: isNarrationTrack,
            spokenRange: isNarrationTrack ? activeSpokenRange : nil,
            activeWordRange: isNarrationTrack ? activeWordRange : nil,
            followsSpokenLine: followsSpokenLine,
            isNarrationCaption: true
        )
        .accessibilityHidden(true)
        #else
        if tickState != nil {
            Text(
                SpokenTextHighlighter.attributedText(
                    text,
                    spokenRange: activeSpokenRange,
                    activeWordRange: activeWordRange,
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
/// Leaf-only SwiftUI wrapper around `TextKit2ParagraphView` that subscribes to
/// `AudioPlaybackTickState` ONLY for the single actively spoken paragraph.
/// Passing value-type `spokenRange` and `activeWordRange` into `TextKit2ParagraphView` ensures
/// SwiftUI Observation reliably invokes `updateUIView` on every spoken word transition without
/// invalidating the parent `ArticleReaderView` or sibling paragraphs.
struct SpokenTextKit2ParagraphView: View {
    let audioTickState: AudioPlaybackTickState
    let track: HighlightTrack
    let text: String
    let content: (_ isNarrationTrack: Bool, _ spokenRange: NSRange?, _ activeWordRange: NSRange?) -> TextKit2ParagraphView

    var body: some View {
        let isNarrationTrack = audioTickState.matches(text: text, track: track)
        let spokenRange = isNarrationTrack ? audioTickState.activeSpokenRange : nil
        let activeWordRange: NSRange? = {
            guard isNarrationTrack else { return nil }
            if let word = audioTickState.activeWordRange, word.length > 0 {
                return word
            }
            guard let spokenRange, spokenRange.length > 0 else { return nil }
            return SpokenTextProgress(text: text).wordRange(forSpokenRange: spokenRange)
        }()
        content(isNarrationTrack, spokenRange, activeWordRange)
    }
}

/// Tight glyph-bound `CAShapeLayer` backdrop highlighting the currently spoken word in Reader prose
/// without mutating `.backgroundColor` (preserving inline code and Find-in-Article highlights with
/// zero layout reflow across Light, Sepia, and Dark themes).
@MainActor
enum TextKit2SpokenWordBackdrop {
    static func fillColor(isDarkSurface: Bool) -> UIColor {
        UIColor.systemBlue.withAlphaComponent(isDarkSurface ? 0.34 : 0.18)
    }

    static func applySpokenColors(
        to attributed: NSMutableAttributedString,
        spokenRange: NSRange?,
        primaryColor: UIColor,
        dimmedColor: UIColor
    ) {
        let totalLength = attributed.length
        guard totalLength > 0 else { return }
        let fullRange = NSRange(location: 0, length: totalLength)

        guard let spokenRange, spokenRange.location != NSNotFound, spokenRange.length > 0 else {
            attributed.addAttribute(.foregroundColor, value: primaryColor, range: fullRange)
            return
        }

        let spokenEnd = min(NSMaxRange(spokenRange), totalLength)
        if spokenEnd > 0 {
            attributed.addAttribute(
                .foregroundColor,
                value: primaryColor,
                range: NSRange(location: 0, length: spokenEnd)
            )
        }
        if spokenEnd < totalLength {
            attributed.addAttribute(
                .foregroundColor,
                value: dimmedColor,
                range: NSRange(location: spokenEnd, length: totalLength - spokenEnd)
            )
        }
    }

    static func update(
        on textView: UITextView,
        layerSlot: inout CAShapeLayer?,
        activeWordRange: NSRange?,
        isDarkSurface: Bool
    ) {
        guard let range = activeWordRange,
              range.location != NSNotFound,
              range.length > 0,
              let textLayoutManager = textView.textLayoutManager,
              let contentManager = textLayoutManager.textContentManager else {
            layerSlot?.removeFromSuperlayer()
            layerSlot = nil
            return
        }

        let totalLength = textView.textStorage.length
        guard range.location < totalLength else {
            layerSlot?.removeFromSuperlayer()
            layerSlot = nil
            return
        }
        let clampedLength = min(range.length, totalLength - range.location)
        guard clampedLength > 0,
              let docStart = Optional(contentManager.documentRange.location),
              let startLoc = contentManager.location(docStart, offsetBy: range.location),
              let endLoc = contentManager.location(startLoc, offsetBy: clampedLength),
              let textRange = NSTextRange(location: startLoc, end: endLoc) else {
            layerSlot?.removeFromSuperlayer()
            layerSlot = nil
            return
        }

        let layer: CAShapeLayer
        if let existing = layerSlot {
            layer = existing
        } else {
            let created = CAShapeLayer()
            created.name = "readerpod.spokenWordBackdrop"
            created.zPosition = -0.5
            textView.layer.insertSublayer(created, at: 0)
            layerSlot = created
            layer = created
        }

        let path = UIBezierPath()
        textLayoutManager.ensureLayout(for: textRange)
        textLayoutManager.enumerateTextSegments(in: textRange, type: .highlight, options: []) { _, segmentFrame, _, _ in
            guard segmentFrame.width > 0.5, segmentFrame.height > 0.5 else { return true }
            let pillRect = segmentFrame.insetBy(dx: -2.5, dy: -1.0)
            path.append(UIBezierPath(roundedRect: pillRect, cornerRadius: 4.5))
            return true
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.fillColor = fillColor(isDarkSurface: isDarkSurface).cgColor
        layer.path = path.cgPath
        CATransaction.commit()
    }

    static func updateYellowHighlights(
        on textView: UITextView,
        layerSlot: inout CAShapeLayer?,
        ranges: [NSRange],
        isDarkSurface: Bool
    ) {
        guard !ranges.isEmpty,
              let textLayoutManager = textView.textLayoutManager,
              let contentManager = textLayoutManager.textContentManager else {
            layerSlot?.removeFromSuperlayer()
            layerSlot = nil
            return
        }

        let layer: CAShapeLayer
        if let existing = layerSlot {
            layer = existing
        } else {
            let created = CAShapeLayer()
            created.name = "readerpod.yellowHighlightBackdrop"
            created.zPosition = -1
            textView.layer.insertSublayer(created, at: 0)
            layerSlot = created
            layer = created
        }

        let docStart = contentManager.documentRange.location
        let path = UIBezierPath()

        for range in ranges {
            guard let startLoc = contentManager.location(docStart, offsetBy: range.location),
                  let endLoc = contentManager.location(startLoc, offsetBy: range.length),
                  let textRange = NSTextRange(location: startLoc, end: endLoc) else {
                continue
            }
            textLayoutManager.ensureLayout(for: textRange)
            textLayoutManager.enumerateTextSegments(in: textRange, type: .highlight, options: []) { _, segmentFrame, _, _ in
                guard segmentFrame.width > 0.5, segmentFrame.height > 0.5 else { return true }
                let tightRect = TextKit2HighlightPresentation.tightYellowBackdropRect(for: segmentFrame)
                path.append(
                    UIBezierPath(
                        roundedRect: tightRect,
                        cornerRadius: TextKit2HighlightPresentation.tightYellowCornerRadius
                    )
                )
                return true
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.fillColor = TextKit2HighlightPresentation.yellowBackdropFillColor(isDarkSurface: isDarkSurface).cgColor
        layer.path = path.cgPath
        CATransaction.commit()
    }
}

/// Uses the UIKit paragraph's actual caret geometry; it never estimates scroll offsets from the text.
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
