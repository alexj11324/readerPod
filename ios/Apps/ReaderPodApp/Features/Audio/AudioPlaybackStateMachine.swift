import ReaderPodCore
import SwiftUI

/// Explicit mutually-exclusive playback state machine driving player chrome & transport capabilities.
public enum AudioPlaybackState: Equatable, Sendable {
    case idle
    case loading
    case playing
    case paused
    case failed(AudioPlaybackFailure)

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Pure, deterministic timeline seek/skip planner guaranteeing that:
/// 1. Unseekable / failed playback never mutates elapsed time or snaps to 0:00.
/// 2. Forward skip (`delta > 0`) never moves backward to 0:00 (even while streaming or unbuffered).
public enum AudioSeekPlanner {
    public struct BlockSeekPlan: Equatable, Sendable {
        public let targetBlockIndex: Int
        public let targetElapsedSeconds: Double
        public let offsetWithinTargetBlock: Double
        public let canSeekWithinCurrentBufferedBlock: Bool
    }

    public static func planSkip(
        delta: Double,
        currentElapsed: Double,
        totalSeconds: Double,
        blockDurations: [Double],
        currentBlockIndex: Int,
        isCurrentBlockBufferedSeekable: Bool,
        currentBlockDecodedDuration: Double,
        currentBlockPlaybackTime: Double
    ) -> BlockSeekPlan? {
        guard !blockDurations.isEmpty, totalSeconds > 1 else { return nil }
        let safeCurrent = min(max(currentElapsed, 0), totalSeconds)
        let upperBound = max(totalSeconds - 0.5, 0)
        var targetTime = min(max(safeCurrent + delta, 0), upperBound)
        if delta > 0 {
            targetTime = max(targetTime, safeCurrent)
        } else if delta < 0 {
            targetTime = min(targetTime, safeCurrent)
        }

        let located = locateBlock(for: targetTime, in: blockDurations)

        // Forward skip landing inside the same block:
        // - If buffered audio is ready and has room ahead, seek to the exact second inside this block.
        // - Otherwise, if another paragraph follows, jump forward to the next paragraph instead of
        //   restarting the current paragraph from 0:00!
        if delta > 0, located.blockIndex == currentBlockIndex {
            let activeDur = max(
                currentBlockDecodedDuration,
                blockDurations.indices.contains(currentBlockIndex) ? blockDurations[currentBlockIndex] : 0
            )
            if isCurrentBlockBufferedSeekable, currentBlockPlaybackTime + delta < activeDur - 0.5 {
                let offset = max(0, min(targetTime - located.blockStart, max(currentBlockDecodedDuration - 0.05, 0)))
                return BlockSeekPlan(
                    targetBlockIndex: currentBlockIndex,
                    targetElapsedSeconds: located.blockStart + offset,
                    offsetWithinTargetBlock: offset,
                    canSeekWithinCurrentBufferedBlock: true
                )
            }
            if currentBlockIndex + 1 < blockDurations.count {
                let nextIndex = currentBlockIndex + 1
                let nextStart = blockDurations.prefix(nextIndex).reduce(0, +)
                return BlockSeekPlan(
                    targetBlockIndex: nextIndex,
                    targetElapsedSeconds: max(safeCurrent, nextStart),
                    offsetWithinTargetBlock: 0,
                    canSeekWithinCurrentBufferedBlock: false
                )
            }
        }

        return planSeek(
            targetSeconds: targetTime,
            totalSeconds: totalSeconds,
            blockDurations: blockDurations,
            currentBlockIndex: currentBlockIndex,
            isCurrentBlockBufferedSeekable: isCurrentBlockBufferedSeekable,
            currentBlockDecodedDuration: currentBlockDecodedDuration
        )
    }

    public static func planSeek(
        targetSeconds: Double,
        totalSeconds: Double,
        blockDurations: [Double],
        currentBlockIndex: Int,
        isCurrentBlockBufferedSeekable: Bool,
        currentBlockDecodedDuration: Double
    ) -> BlockSeekPlan? {
        guard !blockDurations.isEmpty, totalSeconds > 1 else { return nil }
        let clamped = min(max(targetSeconds, 0), max(totalSeconds - 0.5, 0))
        let located = locateBlock(for: clamped, in: blockDurations)
        let rawOffset = max(0, clamped - located.blockStart)
        let canIntraBlock = (located.blockIndex == currentBlockIndex)
            && isCurrentBlockBufferedSeekable
            && currentBlockDecodedDuration > 0.5
        let effectiveOffset = canIntraBlock
            ? min(rawOffset, max(currentBlockDecodedDuration - 0.05, 0))
            : rawOffset
        return BlockSeekPlan(
            targetBlockIndex: located.blockIndex,
            targetElapsedSeconds: located.blockStart + effectiveOffset,
            offsetWithinTargetBlock: effectiveOffset,
            canSeekWithinCurrentBufferedBlock: canIntraBlock
        )
    }

    private static func locateBlock(for targetTime: Double, in blockDurations: [Double]) -> (blockIndex: Int, blockStart: Double) {
        var running: Double = 0
        for (idx, dur) in blockDurations.enumerated() {
            if running + dur >= targetTime || idx == blockDurations.count - 1 {
                return (idx, running)
            }
            running += dur
        }
        return (0, 0)
    }
}

extension AudioPlaybackFailure {
    public var alertTitle: String {
        switch self {
        case .unavailable:
            return String(localized: "Voice Unavailable")
        case .retryable:
            return String(localized: "Playback Unavailable")
        case .admission(.tierRequired(.pro, _, _, _)):
            return String(localized: "ReaderPod Pro Required")
        case .admission(.tierRequired):
            return String(localized: "Subscription Required")
        case .admission(.quotaExceeded):
            return String(localized: "Audio Limit Reached")
        case .admission(.rateLimited):
            return String(localized: "Audio Temporarily Limited")
        case .admission(.membershipUnavailable):
            return String(localized: "Membership Verification Unavailable")
        }
    }

    public var showsChooseVoiceAction: Bool {
        switch self {
        case .unavailable, .retryable, .admission(.tierRequired), .admission(.membershipUnavailable):
            return true
        case .admission(.quotaExceeded), .admission(.rateLimited):
            return false
        }
    }

    public var showsUpgradeAction: Bool {
        switch self {
        case .admission(.tierRequired), .admission(.quotaExceeded):
            return true
        case .unavailable, .retryable, .admission(.rateLimited), .admission(.membershipUnavailable):
            return false
        }
    }
}

/// Native Apple centered `.alert` presenter for audio/voice playback failures,
/// replacing hand-rolled inline warning banners with actionable system dialogs.
struct AudioPlaybackFailureAlertModifier: ViewModifier {
    @Bindable var controller: AudioPlayerController
    let isActivePresenter: Bool
    let showChooseVoiceButton: Bool
    let onChooseVoice: () -> Void
    let onUpgrade: () -> Void

    private var isPresented: Binding<Bool> {
        Binding(
            get: { isActivePresenter && controller.presentedPlaybackAlert != nil },
            set: { if !$0 { controller.dismissPlaybackAlert() } }
        )
    }

    func body(content: Content) -> some View {
        content
            .background(
                Color.clear.alert(
                    controller.presentedPlaybackAlert?.alertTitle ?? "",
                    isPresented: isPresented,
                    presenting: controller.presentedPlaybackAlert
                ) { failure in
                    if failure.canRetry {
                        Button("Try Again") {
                            controller.dismissPlaybackAlert()
                            controller.retryPlayback()
                        }
                    }
                    if showChooseVoiceButton && !controller.isPlayingRemoteStream && failure.showsChooseVoiceAction {
                        let label: LocalizedStringKey = {
                            if case .admission(.tierRequired) = failure {
                                return "Choose Standard Voice"
                            }
                            return "Choose Voice"
                        }()
                        Button(label) {
                            controller.dismissPlaybackAlert()
                            onChooseVoice()
                        }
                    }
                    if failure.showsUpgradeAction && ReaderPodAppStore.current?.paidSubscriptionTier != .pro {
                        Button("Upgrade") {
                            controller.dismissPlaybackAlert()
                            onUpgrade()
                        }
                    }
                    Button("Cancel", role: .cancel) {
                        controller.dismissPlaybackAlert()
                    }
                } message: { failure in
                    Text(failure.message)
                }
            )
    }
}

extension View {
    func audioPlaybackFailureAlert(
        controller: AudioPlayerController,
        isActivePresenter: Bool = true,
        showChooseVoiceButton: Bool = true,
        onChooseVoice: @escaping () -> Void,
        onUpgrade: @escaping () -> Void
    ) -> some View {
        modifier(
            AudioPlaybackFailureAlertModifier(
                controller: controller,
                isActivePresenter: isActivePresenter,
                showChooseVoiceButton: showChooseVoiceButton,
                onChooseVoice: onChooseVoice,
                onUpgrade: onUpgrade
            )
        )
    }
}
