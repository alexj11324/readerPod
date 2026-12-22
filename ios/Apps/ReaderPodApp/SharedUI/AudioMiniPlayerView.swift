import AVKit
import ReaderPodCore
import SwiftUI

// MARK: - Floating Liquid Glass Mini Player (Figma `03E` 32:3690)

public struct AudioMiniPlayerView: View {
    @Bindable var controller: AudioPlayerController
    public let usesNativeAccessoryChrome: Bool
    public let onExpand: () -> Void
    @State private var isPresentingVoicePicker: Bool = false

    public init(
        controller: AudioPlayerController,
        usesNativeAccessoryChrome: Bool = false,
        onExpand: @escaping () -> Void
    ) {
        self.controller = controller
        self.usesNativeAccessoryChrome = usesNativeAccessoryChrome
        self.onExpand = onExpand
    }

    private var activeVoice: TTSVoiceOption? {
        controller.activeVoice ?? (controller.selectedVoiceName.isEmpty ? nil : TTSVoiceCatalog.voice(named: controller.selectedVoiceName))
    }

    public var body: some View {
        if let item = controller.activeItem {
            Group {
                if usesNativeAccessoryChrome, #available(iOS 26.0, *) {
                    NativeAccessoryMiniPlayerBody(
                        item: item,
                        controller: controller,
                        activeVoice: activeVoice,
                        onExpand: onExpand,
                        onOpenVoicePicker: { isPresentingVoicePicker = true }
                    )
                } else {
                    MiniPlayerRow(
                        item: item,
                        controller: controller,
                        activeVoice: activeVoice,
                        isInline: false,
                        onExpand: onExpand,
                        onOpenVoicePicker: { isPresentingVoicePicker = true }
                    )
                    // Multi-control container (expand / play-pause / voice / dismiss): glass must stay
                    // non-interactive so it never competes with the inner Buttons (Rule 70).
                    .readerPodGlassCapsule(interactive: false)
                }
            }
            .sheet(isPresented: $isPresentingVoicePicker) {
                VoicePickerSheet(controller: controller)
            }
            .audioPlaybackFailureAlert(
                controller: controller,
                isActivePresenter: !controller.isFullPlayerVisible && !controller.isVoicePickerVisible,
                onChooseVoice: { isPresentingVoicePicker = true },
                onUpgrade: { targetTier in
                    ReaderPodAppStore.current?.openSubscriptionPaywall(preferredTier: targetTier)
                }
            )
        }
    }
}

@available(iOS 26.0, *)
private struct NativeAccessoryMiniPlayerBody: View {
    let item: LibraryItemViewModel
    let controller: AudioPlayerController
    let activeVoice: TTSVoiceOption?
    let onExpand: () -> Void
    let onOpenVoicePicker: () -> Void
    @Environment(\.tabViewBottomAccessoryPlacement) private var accessoryPlacement

    var body: some View {
        MiniPlayerRow(
            item: item,
            controller: controller,
            activeVoice: activeVoice,
            isInline: accessoryPlacement == .inline,
            onExpand: onExpand,
            onOpenVoicePicker: onOpenVoicePicker
        )
    }
}

private struct MiniPlayerRow: View {
    let item: LibraryItemViewModel
    let controller: AudioPlayerController
    let activeVoice: TTSVoiceOption?
    let isInline: Bool
    let onExpand: () -> Void
    let onOpenVoicePicker: () -> Void

    var body: some View {
        let failure = controller.playbackFailure
        HStack(spacing: isInline ? 6 : DesignTokens.Spacing.sm) {
            Button {
                if failure != nil {
                    controller.presentPlaybackFailureAlertIfNeeded()
                } else {
                    onExpand()
                }
            } label: {
                HStack(spacing: isInline ? DesignTokens.Spacing.sm : 10) {
                    PlayingArticleThumbnail(
                        item: item, size: isInline ? 28 : 34,
                        cornerRadius: isInline ? 6 : DesignTokens.Radius.sm
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            if isInline, failure != nil {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .accessibilityHidden(true)
                            }
                            Text(isInline && failure?.canRetry == false ? failure?.compactMessage ?? item.title : item.title)
                                .font(DesignTokens.Typography.footnote.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .lineLimit(1)
                        }

                        if !isInline {
                            if let failure {
                                HStack(spacing: DesignTokens.Spacing.xs) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                    Text(failure.compactMessage)
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.orange)
                            } else {
                                Text(controller.remainingMinutesLabel)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                failure.map { "\(item.title). \($0.message)" } ?? String(localized: "Open audio player for \(item.title)")
            )
            .accessibilityHint(failure != nil ? "Shows playback options." : "Opens the audio player.")

            Button {
                if failure != nil && failure?.canRetry == false {
                    controller.presentPlaybackFailureAlertIfNeeded()
                } else {
                    controller.togglePlayPause()
                }
            } label: {
                Group {
                    if controller.isBuffering {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(DesignTokens.Typography.body.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                controller.isBuffering
                    ? "Loading audio"
                    : (controller.isPlaying ? "Pause audio" : "Play audio")
            )

            if !isInline, !controller.isPlayingRemoteStream {
                Button(action: onOpenVoicePicker) {
                    if let activeVoice {
                        VoiceOrbView(
                            voiceID: activeVoice.id,
                            primaryColor: activeVoice.primaryColor,
                            secondaryColor: activeVoice.secondaryColor,
                            accentColor: activeVoice.accentColor,
                            size: 28,
                            isAnimating: controller.isPlaying
                        )
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    } else {
                        Image(systemName: "waveform.slash")
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    activeVoice.map { String(localized: "Choose voice: \($0.displayName)") }
                        ?? String(localized: "Choose voice")
                )
            }

            Button {
                controller.stop()
            } label: {
                Image(systemName: "xmark")
                    .font(DesignTokens.Typography.captionSemibold)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close mini player")
        }
        .padding(.leading, isInline ? 10 : DesignTokens.Spacing.md)
        .padding(.trailing, isInline ? DesignTokens.Spacing.xs : DesignTokens.Spacing.sm)
        .padding(.vertical, isInline ? 0 : 6)
        .overlay(alignment: .bottom) {
            if !isInline {
                MiniPlayerProgressBar(controller: controller)
            }
        }
        .clipShape(Capsule())
    }
}

private struct MiniPlayerProgressBar: View {
    let controller: AudioPlayerController

    private var progressRatio: Double {
        guard controller.totalSeconds > 0 else { return 0 }
        return min(max(controller.elapsedSeconds / controller.totalSeconds, 0), 1)
    }

    var body: some View {
        Capsule()
            .fill(DesignTokens.Colors.textPrimary)
            .frame(height: 2)
            .scaleEffect(x: progressRatio, y: 1, anchor: .leading)
            .padding(.horizontal, DesignTokens.Spacing.lg)
    }
}

// MARK: - Native AirPlay Route Picker Wrapper

struct AirPlayRouteButton: UIViewRepresentable {
    let inactiveTint: UIColor

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = inactiveTint
        view.activeTintColor = .systemBlue
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = inactiveTint
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: AVRoutePickerView,
        context: Context
    ) -> CGSize? {
        CGSize(width: proposal.width ?? 44, height: proposal.height ?? 44)
    }
}
