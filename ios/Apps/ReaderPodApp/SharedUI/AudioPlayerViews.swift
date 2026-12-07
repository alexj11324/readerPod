import ReaderPodCore
import SwiftUI

// MARK: - Floating Liquid Glass Mini Player

public struct AudioMiniPlayerView: View {
    @Bindable var controller: AudioPlayerController
    public let onExpand: () -> Void

    public init(controller: AudioPlayerController, onExpand: @escaping () -> Void) {
        self.controller = controller
        self.onExpand = onExpand
    }

    private var progressRatio: Double {
        guard controller.totalSeconds > 0 else { return 0 }
        return min(max(controller.elapsedSeconds / controller.totalSeconds, 0), 1)
    }

    public var body: some View {
        if let item = controller.activeItem {
            HStack(spacing: 12) {
                Button {
                    onExpand()
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(Color.accentColor.opacity(0.16))
                                .frame(width: 36, height: 36)
                            Image(systemName: controller.isPlaying ? "waveform" : "headphones")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            HStack(spacing: 6) {
                                Text(controller.audioMode.label)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                                Text("·")
                                    .foregroundStyle(.secondary)
                                Text(String(format: "%.2gx", controller.playbackRate))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if let loc = controller.activeLocatorID {
                                    Text("· \(loc.prefix(11))")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                Button {
                    controller.togglePlayPause()
                } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.isPlaying ? "Pause audio" : "Play audio")

                Button {
                    controller.skip(seconds: 15)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.subheadline.weight(.medium))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Skip forward 15 seconds")

                Button {
                    controller.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close mini player")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .overlay(alignment: .bottom) {
                GeometryReader { geo in
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: geo.size.width * progressRatio, height: 2)
                }
                .frame(height: 2)
                .clipShape(Capsule())
                .padding(.horizontal, 16)
            }
            .modifier(LiquidGlassCapsuleModifier())
            .shadow(color: Color.black.opacity(0.08), radius: 10, y: 4)
        }
    }
}

// MARK: - Expandable Full Audio Player Sheet

public struct FullAudioPlayerSheet: View {
    @Bindable var controller: AudioPlayerController
    public let onSelectLocator: ((String) -> Void)?

    @Environment(\.dismiss) private var dismiss

    public init(
        controller: AudioPlayerController,
        onSelectLocator: ((String) -> Void)? = nil
    ) {
        self.controller = controller
        self.onSelectLocator = onSelectLocator
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let item = controller.activeItem {
                    // Header Metadata
                    VStack(spacing: 6) {
                        Text(item.sourceDomain.uppercased())
                            .font(.caption2.weight(.semibold))
                            .tracking(0.8)
                            .foregroundStyle(.secondary)

                        Text(item.title)
                            .font(.title3.weight(.bold))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)

                        Text(item.authorsDisplay)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        if controller.isOfflinePreviewFallback {
                            Label(
                                "Local AVSpeechSynthesizer Preview (Offline-Ready)",
                                systemImage: "waveform.badge.mic"
                            )
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 20)

                    // Independent Original TTS / Translated TTS Toggle
                    Picker(
                        "Audio Track",
                        selection: Binding(
                            get: { controller.audioMode },
                            set: { controller.switchAudioMode(to: $0) }
                        )
                    ) {
                        Text("Original TTS (EN)").tag(AudioTrackMode.original)
                        Text("Translated TTS (\(controller.targetLanguage.shortCode))").tag(AudioTrackMode.translated)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 20)

                    // Progress Bar & Timestamps
                    VStack(spacing: 6) {
                        ProgressView(
                            value: controller.elapsedSeconds,
                            total: max(controller.totalSeconds, 1)
                        )
                        .tint(Color.accentColor)

                        HStack {
                            Text(formatTime(controller.elapsedSeconds))
                            Spacer()
                            if let loc = controller.activeLocatorID {
                                Text(loc)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("-\(formatTime(max(0, controller.totalSeconds - controller.elapsedSeconds)))")
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 20)

                    // Transport Controls (±15s, Play/Pause, Playback Speed)
                    HStack(spacing: 28) {
                        Menu {
                            ForEach(AudioPlayerController.availableRates, id: \.self) { rate in
                                Button {
                                    controller.setPlaybackRate(rate)
                                } label: {
                                    HStack {
                                        Text(String(format: "%.2gx", rate))
                                        if abs(controller.playbackRate - rate) < 0.01 {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Text(String(format: "%.2gx", controller.playbackRate))
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .frame(width: 52, height: 36)
                                .background(Color(.secondarySystemBackground), in: Capsule())
                        }
                        .accessibilityLabel("Playback speed \(String(format: "%.2gx", controller.playbackRate))")

                        Button {
                            controller.skip(seconds: -15)
                        } label: {
                            Image(systemName: "gobackward.15")
                                .font(.title2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Skip back 15 seconds")

                        Button {
                            controller.togglePlayPause()
                        } label: {
                            Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 58))
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")

                        Button {
                            controller.skip(seconds: 15)
                        } label: {
                            Image(systemName: "goforward.15")
                                .font(.title2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Skip forward 15 seconds")

                        Button(role: .destructive) {
                            controller.stop()
                            dismiss()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.subheadline)
                                .frame(width: 44, height: 36)
                                .background(Color(.secondarySystemBackground), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Stop playback")
                    }

                    Divider()

                    // Synchronized Paragraph List bound to locatorID
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(controller.spokenBlocks) { block in
                                    let isActive = controller.activeLocatorID == block.locatorID
                                    Button {
                                        controller.seekToLocator(block.locatorID)
                                        onSelectLocator?(block.locatorID)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack {
                                                Text(block.locatorID)
                                                    .font(.caption2.monospaced())
                                                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                                Spacer()
                                                if isActive {
                                                    Label("Now Playing", systemImage: "waveform")
                                                        .font(.caption2.weight(.semibold))
                                                        .foregroundStyle(Color.accentColor)
                                                }
                                            }

                                            Text(controller.textToSpeak(for: block))
                                                .font(.subheadline)
                                                .foregroundStyle(isActive ? .primary : .secondary)
                                                .multilineTextAlignment(.leading)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        .padding(12)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(
                                            isActive
                                                ? Color.accentColor.opacity(0.12)
                                                : Color(.secondarySystemBackground),
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .id(block.locatorID)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.bottom, 20)
                        }
                        .onChange(of: controller.activeLocatorID) { _, newLocator in
                            if let newLocator {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    proxy.scrollTo(newLocator, anchor: .center)
                                }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "No Active Audio",
                        systemImage: "headphones",
                        description: Text("Tap the play button inside any article to start Original or Translated TTS.")
                    )
                }
            }
            .padding(.top, 12)
            .navigationTitle("Audio Reader")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.large])
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

// MARK: - Liquid Glass Helper (iOS 26+ with clean iOS 18 Material Fallback)

public struct LiquidGlassCapsuleModifier: ViewModifier {
    public init() {}

    public func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: Capsule())
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                )
        }
    }
}
