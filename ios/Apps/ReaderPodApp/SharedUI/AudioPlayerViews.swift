import AVKit
import ReaderPodCore
import SwiftUI

// MARK: - Floating Liquid Glass Mini Player (Figma `03E` 32:3690)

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
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(red: 0.96, green: 0.96, blue: 0.97))
                                .frame(width: 36, height: 36)
                            Text(monogram(for: item.sourceDomain))
                                .font(.system(.callout, design: .serif).weight(.bold))
                                .foregroundStyle(Color(red: 0.10, green: 0.10, blue: 0.12))
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Text(controller.remainingMinutesLabel)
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
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.isPlaying ? "Pause audio" : "Play audio")

                Button {
                    controller.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close mini player")
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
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
        }
    }
}

// MARK: - Full Audio Player Sheet (Figma `03E` 32:3818–32:4007)

public typealias AudioFullPlayerSheetView = FullAudioPlayerSheet

public struct FullAudioPlayerSheet: View {
    @Bindable var controller: AudioPlayerController
    public let onSelectLocator: ((String) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var isScrubbing: Bool = false
    @State private var scrubbedSeconds: Double = 0
    @State private var isShowingLiveTranscript: Bool = false

    private var playerBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.118, green: 0.118, blue: 0.118)
            : Color(red: 0.965, green: 0.965, blue: 0.972)
    }

    private var primaryInk: Color {
        colorScheme == .dark ? .white : Color(red: 0.08, green: 0.08, blue: 0.10)
    }

    private var secondaryInk: Color {
        colorScheme == .dark ? .white.opacity(0.55) : Color.secondary
    }

    private var controlInk: Color {
        colorScheme == .dark ? .white.opacity(0.88) : Color(red: 0.15, green: 0.15, blue: 0.18)
    }

    public init(
        controller: AudioPlayerController,
        onSelectLocator: ((String) -> Void)? = nil
    ) {
        self.controller = controller
        self.onSelectLocator = onSelectLocator
    }

    private func publicationName(for domain: String) -> String {
        let cleaned = domain
            .replacingOccurrences(of: "www.", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.localizedCaseInsensitiveContains("paulgraham") {
            return "Paul Graham"
        }
        return cleaned
    }

    private func publicationMonogram(for domain: String) -> String {
        let name = publicationName(for: domain)
        return String(name.prefix(1)).uppercased()
    }

    public var body: some View {
        ZStack {
            playerBackground
                .ignoresSafeArea()

            if let item = controller.activeItem {
                VStack(spacing: 0) {
                    // Toggle between Editorial Artwork and Apple Podcasts-style Live Word-by-Word Transcript
                    if isShowingLiveTranscript {
                        liveTranscriptView
                            .padding(.horizontal, 24)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    } else {
                        Spacer(minLength: 20)

                        editorialArtwork(for: item)
                            .padding(.horizontal, 28)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))

                        Spacer(minLength: 28)
                    }

                    // Bold Title + Publication Subtitle
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(primaryInk)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        Text(publicationName(for: item.sourceDomain))
                            .font(.subheadline)
                            .foregroundStyle(secondaryInk)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28)

                    Spacer(minLength: 18)

                    // Playback Scrubber with Timestamps
                    VStack(spacing: 6) {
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
                        .tint(primaryInk)

                        HStack {
                            Text(formatTime(isScrubbing ? scrubbedSeconds : controller.elapsedSeconds))
                            Spacer()
                            Text("- \(formatTime(max(0, controller.totalSeconds - (isScrubbing ? scrubbedSeconds : controller.elapsedSeconds))))")
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(secondaryInk)
                    }
                    .padding(.horizontal, 28)

                    Spacer(minLength: 28)

                    // Large Transport Controls: -15 | Pause/Play | +15
                    HStack(spacing: 44) {
                        Button {
                            controller.skip(seconds: -15)
                        } label: {
                            Image(systemName: "gobackward.15")
                                .font(.system(size: 28, weight: .regular))
                                .foregroundStyle(primaryInk)
                                .frame(width: 48, height: 48)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Skip back 15 seconds")

                        Button {
                            controller.togglePlayPause()
                        } label: {
                            Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 38, weight: .semibold))
                                .foregroundStyle(primaryInk)
                                .frame(width: 56, height: 56)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")

                        Button {
                            controller.skip(seconds: 15)
                        } label: {
                            Image(systemName: "goforward.15")
                                .font(.system(size: 28, weight: .regular))
                                .foregroundStyle(primaryInk)
                                .frame(width: 48, height: 48)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Skip forward 15 seconds")
                    }

                    Spacer(minLength: 36)

                    // 4-Icon Bottom Bar: 1.0x Speed | Voice | AirPlay | Sleep Timer
                    HStack {
                        // 1. Speed (11-step 0.5x–3.0x)
                        Menu {
                            ForEach(AudioPlayerController.availableRates, id: \.self) { rate in
                                Button {
                                    controller.setPlaybackRate(rate)
                                } label: {
                                    HStack {
                                        Text(String(format: "%.1fx", rate))
                                        if abs(controller.playbackRate - rate) < 0.01 {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Text(String(format: "%.1fx", controller.playbackRate))
                                .font(.subheadline.monospacedDigit().weight(.medium))
                                .foregroundStyle(controlInk)
                                .frame(width: 54, height: 44)
                        }
                        .accessibilityLabel("Playback speed \(String(format: "%.1fx", controller.playbackRate))")

                        Spacer()

                        // 2. Live Word-by-Word Transcript Toggle (Apple Podcasts style)
                        Button {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                isShowingLiveTranscript.toggle()
                            }
                        } label: {
                            Image(systemName: isShowingLiveTranscript ? "quote.bubble.fill" : "quote.bubble")
                                .font(.body.weight(.medium))
                                .foregroundStyle(isShowingLiveTranscript ? Color.accentColor : controlInk)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isShowingLiveTranscript ? "Show artwork" : "Show live transcript")

                        Spacer()

                        // 3. Voice Picker + Track Language
                        Menu {
                            Section("Voice") {
                                ForEach(AudioPlayerController.availableVoices, id: \.self) { voice in
                                    Button {
                                        controller.selectVoice(voice)
                                    } label: {
                                        HStack {
                                            Text(voice)
                                            if controller.selectedVoiceName == voice {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            }
                            Section("Language") {
                                ForEach(AudioTrackMode.allCases) { mode in
                                    Button {
                                        controller.switchAudioMode(to: mode)
                                    } label: {
                                        HStack {
                                            Text(mode == .translated ? controller.targetLanguage.humanName : mode.shortLabel)
                                            if controller.audioMode == mode {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "person.wave.2.fill")
                                .font(.body.weight(.medium))
                                .foregroundStyle(controlInk)
                                .frame(width: 48, height: 44)
                        }
                        .accessibilityLabel("Voice: \(controller.selectedVoiceName)")

                        Spacer()

                        // 3. AirPlay
                        AirPlayRouteButton()
                            .frame(width: 48, height: 44)
                            .accessibilityLabel("AirPlay audio output")

                        Spacer()

                        // 4. Sleep Timer
                        Menu {
                            Button {
                                controller.setSleepTimer(minutes: nil)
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
                                    controller.setSleepTimer(minutes: mins)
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
                                Image(systemName: "moon.stars.fill")
                                    .font(.body.weight(.medium))
                                if let mins = controller.sleepTimerMinutes {
                                    Text("\(mins)m")
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                }
                            }
                            .foregroundStyle(controlInk)
                            .frame(width: 54, height: 44)
                        }
                        .accessibilityLabel(
                            controller.sleepTimerMinutes.map { "Sleep timer \($0) minutes" } ?? "Sleep timer off"
                        )
                    }
                    .padding(.horizontal, 28)
                    .padding(.bottom, 28)
                }
            } else {
                ContentUnavailableView(
                    "Nothing Playing",
                    systemImage: "headphones",
                    description: Text("Tap play inside any article to start listening.")
                )
                .foregroundStyle(primaryInk)
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(playerBackground)
    }

    private var liveTranscriptView: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 20) {
                    Spacer(minLength: 18)
                    ForEach(Array(controller.spokenBlocks.enumerated()), id: \.element.locatorID) { index, block in
                        let isCurrent = controller.activeLocatorID == block.locatorID
                        let spokenText = controller.textToSpeak(for: block)
                        Button {
                            controller.seekToLocator(block.locatorID)
                            if !controller.isPlaying {
                                controller.togglePlayPause()
                            }
                        } label: {
                            Group {
                                if isCurrent {
                                    Text(
                                        SpokenTextHighlighter.attributedText(
                                            spokenText,
                                            spokenRange: controller.activeSpokenRange,
                                            primaryColor: primaryInk,
                                            dimmedColor: primaryInk.opacity(0.36)
                                        )
                                    )
                                } else {
                                    Text(spokenText)
                                        .foregroundStyle(primaryInk.opacity(index < controller.currentBlockIndex ? 0.34 : 0.42))
                                }
                            }
                            .font(.system(.title3, design: .serif).weight(isCurrent ? .medium : .regular))
                            .lineSpacing(5)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .animation(.easeInOut(duration: 0.22), value: isCurrent)
                        }
                        .buttonStyle(.plain)
                        .id(block.locatorID)
                    }
                    Spacer(minLength: 28)
                }
            }
            .frame(maxHeight: 360)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: 0.10),
                        .init(color: .black, location: 0.88),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .onAppear {
                if let activeID = controller.activeLocatorID {
                    proxy.scrollTo(activeID, anchor: .center)
                }
            }
            .onChange(of: controller.activeLocatorID) { _, newID in
                guard let newID else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
        }
    }

    private func editorialArtwork(for item: LibraryItemViewModel) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(colorScheme == .dark ? Color(red: 0.96, green: 0.96, blue: 0.97) : Color.white)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.0 : 0.08), lineWidth: 0.5)
                )

            Text(publicationMonogram(for: item.sourceDomain))
                .font(.system(size: 132, weight: .bold, design: .serif))
                .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.10))
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 320)
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.32 : 0.10), radius: 20, y: 10)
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
        view.tintColor = UIColor(red: 0.24, green: 0.58, blue: 0.98, alpha: 1.0)
        view.activeTintColor = UIColor(red: 0.24, green: 0.58, blue: 0.98, alpha: 1.0)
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
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                )
                .shadow(color: Color.black.opacity(0.08), radius: 10, y: 4)
        }
    }
}
