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
                    if isShowingLiveTranscript {
                        // Apple Podcasts-style compact top header pinned above full-height transcript
                        compactTranscriptHeader(for: item)
                            .padding(.horizontal, 24)
                            .padding(.top, 20)
                            .padding(.bottom, 8)

                        // Full-height, high-readability progressive word-by-word transcript (~60% of screen)
                        liveTranscriptView
                            .padding(.horizontal, 24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .transition(.opacity)
                    } else {
                        Spacer(minLength: 24)

                        editorialArtwork(for: item)
                            .padding(.horizontal, 28)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))

                        Spacer(minLength: 24)

                        // Bold Title + Publication Subtitle
                        VStack(alignment: .leading, spacing: 5) {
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
                        .padding(.bottom, 16)
                    }

                    // Compact Bottom Transport Deck (Apple Podcasts proportions)
                    VStack(spacing: 0) {
                        // Playback Scrubber with Timestamps
                        VStack(spacing: 4) {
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
                                Text("-\(formatTime(max(0, controller.totalSeconds - (isScrubbing ? scrubbedSeconds : controller.elapsedSeconds))))")
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(secondaryInk)
                        }
                        .padding(.horizontal, 28)
                        .padding(.top, 8)

                        // Transport Controls: -15 | Pause/Play | +15
                        HStack(spacing: 48) {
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
                        .padding(.top, 12)

                        // Bottom Control Bar: Speed | Transcript | Voice | AirPlay | Sleep Timer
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
                                    .frame(width: 52, height: 44)
                            }
                            .accessibilityLabel("Playback speed \(String(format: "%.1fx", controller.playbackRate))")

                            Spacer()

                            // 2. Live Word-by-Word Transcript Toggle (Apple Podcasts pill style)
                            Button {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    isShowingLiveTranscript.toggle()
                                }
                            } label: {
                                Image(systemName: isShowingLiveTranscript ? "quote.bubble.fill" : "quote.bubble")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(isShowingLiveTranscript ? primaryInk : controlInk)
                                    .frame(width: 40, height: 40)
                                    .background(
                                        Circle()
                                            .fill(isShowingLiveTranscript ? primaryInk.opacity(0.12) : Color.clear)
                                    )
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
                                    .frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("Voice: \(controller.selectedVoiceName)")

                            Spacer()

                            // 4. AirPlay
                            AirPlayRouteButton()
                                .frame(width: 44, height: 44)
                                .accessibilityLabel("AirPlay audio output")

                            Spacer()

                            // 5. Sleep Timer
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
                                .frame(width: 52, height: 44)
                            }
                            .accessibilityLabel(
                                controller.sleepTimerMinutes.map { "Sleep timer \($0) minutes" } ?? "Sleep timer off"
                            )
                        }
                        .padding(.horizontal, 24)
                        .padding(.top, 14)
                        .padding(.bottom, 16)
                    }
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

    private func compactTranscriptHeader(for item: LibraryItemViewModel) -> some View {
        HStack(spacing: 12) {
            if let heroURL = ArticleEditorialMetadata.heroImageURL(for: item) {
                FixedAspectImage(
                    url: heroURL,
                    fillsParentFrame: true,
                    cornerRadius: 10,
                    contentMode: .fill,
                    placeholder: { Color.secondary.opacity(0.12) },
                    failure: {
                        SourceFaviconView(
                            domain: item.sourceDomain,
                            fallbackTitle: item.title,
                            size: 44,
                            cornerRadius: 10
                        )
                    }
                )
                .frame(width: 44, height: 44)
            } else {
                SourceFaviconView(
                    domain: item.sourceDomain,
                    fallbackTitle: item.title,
                    size: 44,
                    cornerRadius: 10
                )
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(primaryInk)
                    .lineLimit(1)

                Text(publicationName(for: item.sourceDomain))
                    .font(.caption)
                    .foregroundStyle(secondaryInk)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                withAnimation(.easeInOut(duration: 0.25)) {
                    isShowingLiveTranscript = false
                }
            } label: {
                Image(systemName: "photo")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(secondaryInk)
                    .frame(width: 32, height: 32)
                    .background(primaryInk.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Return to artwork view")
        }
    }

    private var liveTranscriptView: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 24) {
                    Spacer(minLength: 24)
                    ForEach(Array(controller.spokenBlocks.enumerated()), id: \.element.locatorID) { index, block in
                        let isCurrent = controller.activeLocatorID == block.locatorID
                        let spokenText = controller.textToSpeak(for: block)
                        Button {
                            controller.seekToLocator(block.locatorID)
                            if !controller.isPlaying {
                                controller.togglePlayPause()
                            }
                        } label: {
                            StableSpokenText(
                                plainText: spokenText,
                                baseColor: primaryInk.opacity(index < controller.currentBlockIndex ? 0.42 : 0.48),
                                spokenColor: primaryInk,
                                upcomingColor: primaryInk.opacity(0.46),
                                tickState: isCurrent ? controller.tickState : nil
                            )
                            .font(.system(size: 22, weight: .semibold, design: .serif))
                            .lineSpacing(6)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .animation(.easeInOut(duration: 0.2), value: isCurrent)
                        }
                        .buttonStyle(.plain)
                        .id(block.locatorID)
                    }
                    Spacer(minLength: 36)
                }
            }
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: 0.07),
                        .init(color: .black, location: 0.90),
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
        Group {
            if let heroURL = ArticleEditorialMetadata.heroImageURL(for: item) {
                FixedAspectImage(
                    url: heroURL,
                    fillsParentFrame: true,
                    cornerRadius: 22,
                    contentMode: .fill,
                    placeholder: { Color.secondary.opacity(0.10) },
                    failure: { typographicCoverCard(for: item) }
                )
            } else {
                typographicCoverCard(for: item)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 320)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.12), radius: 20, y: 10)
    }

    private func typographicCoverCard(for item: LibraryItemViewModel) -> some View {
        ZStack(alignment: .bottomLeading) {
            (colorScheme == .dark ? Color(red: 0.14, green: 0.14, blue: 0.16) : Color.white)

            VStack(alignment: .leading, spacing: 14) {
                SourceFaviconView(
                    domain: item.sourceDomain,
                    fallbackTitle: item.title,
                    size: 44,
                    cornerRadius: 10
                )
                Spacer()
                Text(publicationName(for: item.sourceDomain).uppercased())
                    .font(.caption.weight(.semibold))
                    .tracking(1.1)
                    .foregroundStyle(secondaryInk)
                Text(item.title)
                    .font(.system(size: 24, weight: .bold, design: .serif))
                    .foregroundStyle(primaryInk)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                Text(item.authorsDisplay)
                    .font(.subheadline)
                    .foregroundStyle(secondaryInk)
                    .lineLimit(1)
            }
            .padding(24)
        }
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
