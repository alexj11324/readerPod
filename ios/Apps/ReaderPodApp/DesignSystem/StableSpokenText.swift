import Foundation
import SwiftUI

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

    public init() {}
}

/// Leaf-only SwiftUI view for progressive word-by-word spoken highlighting.
///
/// Only the single active paragraph receives a non-nil `tickState`; all other paragraphs
/// render static `Text` with zero observation overhead and zero layout reflow.
public struct StableSpokenText: View {
    private let plainText: String
    private let baseColor: Color
    private let spokenColor: Color
    private let upcomingColor: Color
    private let tickState: AudioPlaybackTickState?

    public init(
        plainText: String,
        baseColor: Color,
        spokenColor: Color,
        upcomingColor: Color,
        tickState: AudioPlaybackTickState?
    ) {
        self.plainText = plainText
        self.baseColor = baseColor
        self.spokenColor = spokenColor
        self.upcomingColor = upcomingColor
        self.tickState = tickState
    }

    public var body: some View {
        if let tickState {
            Text(
                SpokenTextHighlighter.attributedText(
                    plainText,
                    spokenRange: tickState.activeSpokenRange,
                    primaryColor: spokenColor,
                    dimmedColor: upcomingColor
                )
            )
        } else {
            Text(plainText)
                .foregroundStyle(baseColor)
        }
    }
}
