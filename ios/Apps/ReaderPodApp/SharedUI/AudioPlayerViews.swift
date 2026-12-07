import AVKit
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

    private func monogram(for domain: String) -> String {
        let cleaned = domain
            .replacingOccurrences(of: "www.", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(1)).uppercased()
    }

    public var body: some View {
        if let item = controller.activeItem {
            HStack(spacing: 12) {
                Button {
                    onExpand()
                } label: {
                    HStack(spacing: 10) {
                        // Publication Monogram Artwork
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(red: 0.12, green: 0.13, blue: 0.16))
                                .frame(width: 36, height: 36)
                            Text(monogram(for: item.sourceDomain))
                                .font(.system(.callout, design: .serif).weight(.bold))
                                .foregroundStyle(.white)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Text("Listening · \(String(format: "%.2gx", controller.playbackRate))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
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
                        .fill(Color.primary)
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

// MARK: - Full Audio Player Sheet (Figma `10 · Full Audio Player`)

public typealias AudioFullPlayerSheetView = FullAudioPlayerSheet

public struct FullAudioPlayerSheet: View {
    @Bindable var controller: AudioPlayerController
    public let onSelectLocator: ((String) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var isScrubbing: Bool = false
    @State private var scrubbedSeconds: Double = 0

    private static let obsidianBackground = Color(red: 0.071, green: 0.071, blue: 0.078) // #121214

    public init(
        controller: AudioPlayerController,
        onSelectLocator: ((String) -> Void)? = nil
    ) {
        self.controller = controller
        self.onSelectLocator = onSelectLocator
    }

    private func publicationName(for domain: String) -> String {
        domain
            .replacingOccurrences(of: "www.", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func publicationMonogram(for domain: String) -> String {
        let name = publicationName(for: domain)
        return String(name.prefix(1)).uppercased()
    }

    public var body: some View {
        ZStack {
            Self.obsidianBackground
                .ignoresSafeArea()

            if let item = controller.activeItem {
                VStack(spacing: 0) {
                    // Top Bar: Dismiss chevron + clean Audio Language toggle
                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(width: 36, height: 36)
                                .background(Color.white.opacity(0.10), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss player")

                        Spacer()

                        // Clean Audio Track Selector (Original / Translated)
                        HStack(spacing: 2) {
                            ForEach(AudioTrackMode.allCases) { mode in
                                Button {
                                    controller.switchAudioMode(to: mode)
                                } label: {
                                    Text(mode == .translated ? controller.targetLanguage.humanName : mode.shortLabel)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(
                                            controller.audioMode == mode
                                                ? Color.white
                                                : Color.clear,
                                            in: Capsule()
                                        )
                                        .foregroundStyle(
                                            controller.audioMode == mode
                                                ? Color.black
                                                : Color.white.opacity(0.7)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(3)
                        .background(Color.white.opacity(0.10), in: Capsule())

                        Spacer()

                        Color.clear
                            .frame(width: 36, height: 36)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)

                    Spacer(minLength: 20)

                    // Large Rounded-Square Editorial Artwork
                    editorialArtwork(for: item)
                        .padding(.horizontal, 36)

                    Spacer(minLength: 24)

                    // Bold White Title + Publication / Author
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title)
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        Text("\(item.authorsDisplay) · \(publicationName(for: item.sourceDomain))")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28)

                    Spacer(minLength: 20)

                    // Clean Playback Scrubber with Timestamps
                    VStack(spacing: 8) {
                        Slider(
                            value: Binding(
                                get: { isScrubbing ? scrubbedSeconds : controller.elapsedSeconds },
                                set: { newVal in
                                    scrubbedSeconds = newVal
                                }
                            ),
                            in: 0...max(controller.totalSeconds, 1),
                            onEditingChanged: { editing in
                                isScrubbing = editing
                                if !editing {
                                    controller.seek(to: scrubbedSeconds)
                                }
                            }
                        )
                        .tint(.white)

                        HStack {
                            Text(formatTime(isScrubbing ? scrubbedSeconds : controller.elapsedSeconds))
                            Spacer()
                            Text("-\(formatTime(max(0, controller.totalSeconds - (isScrubbing ? scrubbedSeconds : controller.elapsedSeconds))))")
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.55))
                    }
                    .padding(.horizontal, 28)

                    Spacer(minLength: 22)

                    // Large Transport Controls: ↺15 | ❚❚ | ↻15
                    HStack(spacing: 48) {
                        Button {
                            controller.skip(seconds: -15)
                        } label: {
                            Image(systemName: "gobackward.15")
                                .font(.system(size: 30, weight: .medium))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Skip back 15 seconds")

                        Button {
                            controller.togglePlayPause()
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(Color.white)
                                    .frame(width: 74, height: 74)
                                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 30, weight: .semibold))
                                    .foregroundStyle(Self.obsidianBackground)
                                    .offset(x: controller.isPlaying ? 0 : 2)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")

                        Button {
                            controller.skip(seconds: 15)
                        } label: {
                            Image(systemName: "goforward.15")
                                .font(.system(size: 30, weight: .medium))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Skip forward 15 seconds")
                    }

                    Spacer(minLength: 28)

                    // 4-Icon Bottom Bar: 1.2x Speed | Voice Picker | AirPlay | Sleep Timer
                    HStack {
                        // 1. Speed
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
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 56, height: 40)
                        }
                        .accessibilityLabel("Playback speed \(String(format: "%.2gx", controller.playbackRate))")

                        Spacer()

                        // 2. Voice Picker
                        Menu {
                            ForEach(AudioPlayerController.availableVoices, id: \.self) { voice in
                                Button {
                                    controller.selectedVoiceName = voice
                                } label: {
                                    HStack {
                                        Text(voice)
                                        if controller.selectedVoiceName == voice {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "waveform")
                                .font(.title3.weight(.medium))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 48, height: 40)
                        }
                        .accessibilityLabel("Voice: \(controller.selectedVoiceName)")

                        Spacer()

                        // 3. AirPlay
                        AirPlayRouteButton()
                            .frame(width: 48, height: 40)
                            .accessibilityLabel("AirPlay audio output")

                        Spacer()

                        // 4. Sleep Timer
                        Menu {
                            Button {
                                controller.sleepTimerMinutes = nil
                            } label: {
                                HStack {
                                    Text("Off")
                                    if controller.sleepTimerMinutes == nil {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }

                            ForEach(AudioPlayerController.availableSleepTimers, id: \.self) { mins in
                                Button {
                                    controller.sleepTimerMinutes = mins
                                } label: {
                                    HStack {
                                        Text("\(mins) minutes")
                                        if controller.sleepTimerMinutes == mins {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: controller.sleepTimerMinutes == nil ? "moon" : "moon.fill")
                                    .font(.title3.weight(.medium))
                                if let mins = controller.sleepTimerMinutes {
                                    Text("\(mins)m")
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                }
                            }
                            .foregroundStyle(controller.sleepTimerMinutes == nil ? .white.opacity(0.85) : .white)
                            .frame(width: 56, height: 40)
                        }
                        .accessibilityLabel(
                            controller.sleepTimerMinutes.map { "Sleep timer \($0) minutes" } ?? "Sleep timer off"
                        )
                    }
                    .padding(.horizontal, 28)
                    .padding(.bottom, 24)
                }
            } else {
                ContentUnavailableView(
                    "Nothing Playing",
                    systemImage: "headphones",
                    description: Text("Tap play inside any article to start listening.")
                )
                .foregroundStyle(.white)
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func editorialArtwork(for item: LibraryItemViewModel) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.16, green: 0.17, blue: 0.21),
                            Color(red: 0.10, green: 0.10, blue: 0.13)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )

            VStack(spacing: 14) {
                Text(publicationMonogram(for: item.sourceDomain))
                    .font(.system(size: 84, weight: .bold, design: .serif))
                    .foregroundStyle(.white.opacity(0.92))

                Text(publicationName(for: item.sourceDomain).uppercased())
                    .font(.caption.weight(.semibold))
                    .tracking(1.6)
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
                    .padding(.horizontal, 20)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 280)
        .shadow(color: Color.black.opacity(0.45), radius: 24, y: 12)
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

// MARK: - Native AirPlay Route Picker Wrapper

private struct AirPlayRouteButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = UIColor.white.withAlphaComponent(0.85)
        view.activeTintColor = UIColor.white
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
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
