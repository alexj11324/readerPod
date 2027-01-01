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
        guard !blockDurations.isEmpty,
              totalSeconds.isFinite,
              totalSeconds > 1,
              currentElapsed.isFinite,
              !delta.isNaN else {
            return nil
        }

        let safeBlocks = blockDurations.map { $0.isFinite ? max(0, $0) : 0 }
        let safeDecoded = currentBlockDecodedDuration.isFinite ? max(0, currentBlockDecodedDuration) : 0
        let safePlayback = currentBlockPlaybackTime.isFinite ? max(0, currentBlockPlaybackTime) : 0
        let safeCurrent = min(max(currentElapsed, 0), totalSeconds)
        let upperBound = max(totalSeconds - 0.5, 0)

        var targetTime = min(max(safeCurrent + delta, 0), upperBound)
        if delta > 0 {
            targetTime = max(targetTime, safeCurrent)
        } else if delta < 0 {
            targetTime = min(targetTime, safeCurrent)
        }

        let located = locateBlock(for: targetTime, in: safeBlocks)

        // Forward skip landing inside the same block:
        // - If buffered audio is ready and has room ahead without moving backward, seek inside this block.
        // - Otherwise, if another paragraph follows, jump forward to the next paragraph instead of
        //   restarting the current paragraph from 0:00!
        if delta > 0, located.blockIndex == currentBlockIndex {
            let desiredOffset = max(0, targetTime - located.blockStart)
            let maxBufferedOffset = max(safeDecoded - 0.05, 0)
            if isCurrentBlockBufferedSeekable,
               safeDecoded > 0.5,
               safePlayback + delta < safeDecoded - 0.5,
               desiredOffset <= maxBufferedOffset,
               located.blockStart + desiredOffset >= safeCurrent {
                return BlockSeekPlan(
                    targetBlockIndex: currentBlockIndex,
                    targetElapsedSeconds: min(totalSeconds, located.blockStart + desiredOffset),
                    offsetWithinTargetBlock: desiredOffset,
                    canSeekWithinCurrentBufferedBlock: true
                )
            }
            if currentBlockIndex >= 0, currentBlockIndex + 1 < safeBlocks.count {
                let nextIndex = currentBlockIndex + 1
                let nextStart = safeBlocks.prefix(nextIndex).reduce(0, +)
                return BlockSeekPlan(
                    targetBlockIndex: nextIndex,
                    targetElapsedSeconds: min(totalSeconds, max(safeCurrent, nextStart)),
                    offsetWithinTargetBlock: 0,
                    canSeekWithinCurrentBufferedBlock: false
                )
            }
        }

        return planSeekInternal(
            targetSeconds: targetTime,
            totalSeconds: totalSeconds,
            safeBlocks: safeBlocks,
            currentBlockIndex: currentBlockIndex,
            isCurrentBlockBufferedSeekable: isCurrentBlockBufferedSeekable,
            safeDecoded: safeDecoded,
            minimumElapsed: delta > 0 ? safeCurrent : 0,
            allowUpToTotal: delta > 0 && targetTime > upperBound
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
        guard !blockDurations.isEmpty,
              totalSeconds.isFinite,
              totalSeconds > 1,
              !targetSeconds.isNaN else {
            return nil
        }
        let safeBlocks = blockDurations.map { $0.isFinite ? max(0, $0) : 0 }
        let safeDecoded = currentBlockDecodedDuration.isFinite ? max(0, currentBlockDecodedDuration) : 0
        return planSeekInternal(
            targetSeconds: targetSeconds,
            totalSeconds: totalSeconds,
            safeBlocks: safeBlocks,
            currentBlockIndex: currentBlockIndex,
            isCurrentBlockBufferedSeekable: isCurrentBlockBufferedSeekable,
            safeDecoded: safeDecoded,
            minimumElapsed: 0,
            allowUpToTotal: false
        )
    }

    private static func planSeekInternal(
        targetSeconds: Double,
        totalSeconds: Double,
        safeBlocks: [Double],
        currentBlockIndex: Int,
        isCurrentBlockBufferedSeekable: Bool,
        safeDecoded: Double,
        minimumElapsed: Double,
        allowUpToTotal: Bool
    ) -> BlockSeekPlan {
        let upperLimit = allowUpToTotal ? totalSeconds : max(totalSeconds - 0.5, 0)
        let clamped = min(max(targetSeconds, minimumElapsed), upperLimit)
        let located = locateBlock(for: clamped, in: safeBlocks)
        let rawOffset = max(0, clamped - located.blockStart)
        let maxBufferedOffset = max(safeDecoded - 0.05, 0)
        let canIntraBlock = (located.blockIndex == currentBlockIndex)
            && isCurrentBlockBufferedSeekable
            && safeDecoded > 0.5
            && (located.blockStart + min(rawOffset, maxBufferedOffset) >= minimumElapsed)
        let effectiveOffset = canIntraBlock
            ? min(rawOffset, maxBufferedOffset)
            : rawOffset
        let finalElapsed = min(totalSeconds, max(minimumElapsed, located.blockStart + effectiveOffset))
        return BlockSeekPlan(
            targetBlockIndex: located.blockIndex,
            targetElapsedSeconds: finalElapsed,
            offsetWithinTargetBlock: max(0, effectiveOffset),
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
        case .signInRequired:
            return String(localized: "Sign In Required")
        case .membershipChecking, .membershipCheckUnavailable, .voiceRequestDeclined:
            return message
        case .unavailable:
            return String(localized: "Voice Unavailable")
        case .retryable:
            return String(localized: "Playback Unavailable")
        case .admission(.tierRequired(.pro, _, _, _)):
            return String(localized: "ReaderPod Pro Required")
        case .admission(.tierRequired(.plus, _, _, _)):
            return String(localized: "ReaderPod Plus Required")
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
        case .unavailable, .retryable:
            return true
        case .admission(.tierRequired(let requiredTier, let currentTier, _, _)):
            return requiredTier == .pro && (currentTier == .trial || currentTier == .plus || currentTier == .pro)
        case .admission(.quotaExceeded):
            return isFrontierAllowanceExhausted
        case .admission(.rateLimited), .admission(.membershipUnavailable), .signInRequired, .membershipChecking, .membershipCheckUnavailable, .voiceRequestDeclined:
            return false
        }
    }

    @MainActor
    static func presentAudioSignIn(reauthenticate: Bool) {
        NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"),
                                        object: nil, userInfo: ["reauthenticate": reauthenticate])
    }

    public var showsUpgradeAction: Bool {
        preferredUpgradeTier != nil
    }
}

extension ReaderPodAppStore {
    /// Account-scoped presentation result. Never interprets the display fallback
    /// `paidSubscriptionTier == .free` as verified free.
    func audioAdmission(for requiredTier: SubscriptionTier) -> AudioPlaybackFailure? {
        AudioPlaybackFailure.localAdmission(
            requiredTier: requiredTier,
            hasAccess: requiredTier == .pro ? hasFrontierTTSAccess : hasStandardTTSAccess,
            signedIn: LiveServicesManager.productReadLease != nil,
            confirmedFree: isConfirmedFree,
            verifiedPaidTier: subscriptionVerification?.tier,
            verificationUnavailable: isSubscriptionStatusUnavailable
        )
    }
}

/// Native Apple centered `.alert` presenter for audio/voice playback failures,
/// replacing hand-rolled inline warning banners with actionable system dialogs.
struct AudioPlaybackFailureAlertModifier: ViewModifier {
    @Bindable var controller: AudioPlayerController
    let isActivePresenter: Bool
    let showChooseVoiceButton: Bool
    let onChooseVoice: () -> Void
    let onUpgrade: (SubscriptionTier) -> Void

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
                    if let reauthenticate = failure.signInAction {
                        Button("Sign In") {
                            controller.dismissPlaybackAlert()
                            AudioPlaybackFailure.presentAudioSignIn(reauthenticate: reauthenticate)
                        }
                    } else if failure.needsMembershipRefresh {
                        Button("Try Again") {
                            controller.dismissPlaybackAlert()
                            controller.refreshAudioMembership()
                        }
                    } else if failure.canRetry {
                        Button("Try Again") {
                            controller.dismissPlaybackAlert()
                            controller.retryPlayback()
                        }
                    }
                    if showChooseVoiceButton
                        && !controller.isPlayingRemoteStream
                        && failure.showsChooseVoiceAction
                        && (ReaderPodAppStore.current?.hasStandardTTSAccess == true) {
                        let label: LocalizedStringKey = {
                            if failure.isFrontierAllowanceExhausted { return "Choose Standard Voice" }
                            if case .admission(.tierRequired(.pro, let currentTier, _, _)) = failure,
                               currentTier != .free {
                                return "Choose Standard Voice"
                            }
                            return "Choose Voice"
                        }()
                        Button(label) {
                            controller.dismissPlaybackAlert()
                            onChooseVoice()
                        }
                    }
                    if let targetTier = failure.preferredUpgradeTier, ReaderPodAppStore.current?.paidSubscriptionTier != .pro {
                        Button("Upgrade") {
                            controller.dismissPlaybackAlert()
                            onUpgrade(targetTier)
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
        onUpgrade: @escaping (SubscriptionTier) -> Void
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
