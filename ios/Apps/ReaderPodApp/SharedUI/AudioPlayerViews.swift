import AVKit
import ReaderPodCore
import SwiftUI

// MARK: - Floating Liquid Glass Mini Player (Figma `03E` 32:3690)

public struct AudioMiniPlayerView: View {
    @Bindable var controller: AudioPlayerController
    public let onExpand: () -> Void
    @State private var isPresentingVoicePicker: Bool = false

    public init(controller: AudioPlayerController, onExpand: @escaping () -> Void) {
        self.controller = controller
        self.onExpand = onExpand
    }

    private var activeVoice: TTSVoiceOption {
        TTSVoiceCatalog.voice(named: controller.selectedVoiceName)
    }

    private var progressRatio: Double {
        guard controller.totalSeconds > 0 else { return 0 }
        return min(max(controller.elapsedSeconds / controller.totalSeconds, 0), 1)
    }

    public var body: some View {
        if let item = controller.activeItem {
            HStack(spacing: 8) {
                Button {
                    onExpand()
                } label: {
                    HStack(spacing: 10) {
                        SourceFaviconView(
                            domain: item.sourceDomain,
                            fallbackTitle: item.title,
                            size: 36,
                            cornerRadius: 8
                        )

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

                // Play / Pause shifted left to make room for Voice Orb selector
                Button {
                    controller.togglePlayPause()
                } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.isPlaying ? "Pause audio" : "Play audio")

                // Animated Voice Orb Selector (Fish Audio / Xiaomi MiMo / Edge TTS) — hidden for direct podcast streams
                if !controller.isPlayingRemoteStream {
                    Button {
                        isPresentingVoicePicker = true
                    } label: {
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
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Choose voice: \(activeVoice.displayName)")
                }

                Button {
                    controller.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close mini player")
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) {
                Capsule()
                    .fill(Color.primary)
                    .frame(height: 2)
                    .scaleEffect(x: progressRatio, y: 1, anchor: .leading)
                    .padding(.horizontal, 16)
            }
            .readerPodGlassCapsule()
            .sheet(isPresented: $isPresentingVoicePicker) {
                VoicePickerSheet(controller: controller)
            }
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
    @State private var isPresentingVoicePicker: Bool = false
    @State private var isChaptersExpanded: Bool = false

    private var activeVoice: TTSVoiceOption {
        TTSVoiceCatalog.voice(named: controller.selectedVoiceName)
    }

    private var playerBackground: Color {
        Color(red: 0.13, green: 0.12, blue: 0.16)
    }

    private var primaryInk: Color {
        .white
    }

    private var secondaryInk: Color {
        .white.opacity(0.66)
    }

    private var controlInk: Color {
        .white.opacity(0.88)
    }

    @ViewBuilder
    private var artworkReactiveBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.17, green: 0.15, blue: 0.22),
                    Color(red: 0.10, green: 0.10, blue: 0.14)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            if let item = controller.activeItem,
               let heroURL = ArticleEditorialMetadata.heroImageURL(for: item) {
                FixedAspectImage(
                    url: heroURL,
                    fillsParentFrame: true,
                    cornerRadius: 0,
                    contentMode: .fill,
                    placeholder: { Color.clear },
                    failure: { Color.clear }
                )
                .scaleEffect(1.35)
                .saturation(1.35)
                .blur(radius: 75, opaque: true)
                .clipped()
                .allowsHitTesting(false)
            }

            // Apple Podcasts-style deep atmospheric scrim so artwork tint shines through while white controls stay 100% crisp
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.42), location: 0.0),
                    .init(color: Color.black.opacity(0.50), location: 0.50),
                    .init(color: Color.black.opacity(0.68), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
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
            artworkReactiveBackground

            if let item = controller.activeItem {
                VStack(spacing: 0) {
                    if isShowingLiveTranscript {
                        // Apple Podcasts-style compact top header pinned above full-height transcript
                        compactTranscriptHeader(for: item)
                            .padding(.horizontal, 24)
                            .padding(.top, 20)
                            .padding(.bottom, 8)

                        // Real-headings-only Chapters pill (hidden if article has < 2 real headings)
                        if !controller.realChapters.isEmpty {
                            chaptersHeaderAndDrawer
                                .padding(.horizontal, 24)
                                .padding(.bottom, 8)
                        }

                        if !isChaptersExpanded {
                            // Full-height, high-readability progressive word-by-word transcript
                            liveTranscriptView
                                .padding(.horizontal, 24)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .transition(.opacity)
                        }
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

                        // Row 1 — Apple Podcasts 5-Item Main Transport Row: [1x] [↺15] [▶/⏸] [↻30] [🌙]
                        HStack {
                            // Speed + Enhance Dialogue Menu (far left, matching Apple Podcasts)
                            Menu {
                                Toggle(isOn: $controller.enhanceDialogue) {
                                    Label("Enhance Dialogue", systemImage: "wand.and.stars")
                                }
                                Divider()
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
                                VStack(spacing: 2) {
                                    Text(String(format: "%.1fx", controller.playbackRate))
                                        .font(.subheadline.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(primaryInk)
                                    Circle()
                                        .fill(controller.enhanceDialogue ? primaryInk.opacity(0.6) : Color.clear)
                                        .frame(width: 4, height: 4)
                                }
                                .frame(width: 48, height: 48)
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Playback speed \(String(format: "%.1fx", controller.playbackRate))")

                            Spacer()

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

                            Spacer()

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

                            Spacer()

                            Button {
                                controller.skip(seconds: 30)
                            } label: {
                                Image(systemName: "goforward.30")
                                    .font(.system(size: 28, weight: .regular))
                                    .foregroundStyle(primaryInk)
                                    .frame(width: 48, height: 48)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Skip forward 30 seconds")

                            Spacer()

                            // Complete Sleep Timer Menu (far right, matching Apple Podcasts 1:1)
                            Menu {
                                if !controller.realChapters.isEmpty {
                                    Button {
                                        controller.setSleepTimer(option: .endOfSection)
                                    } label: {
                                        HStack {
                                            Text("When section ends")
                                            if controller.sleepTimerOption == .endOfSection {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }

                                Button {
                                    controller.setSleepTimer(option: .endOfArticle)
                                } label: {
                                    HStack {
                                        Text("When article ends")
                                        if controller.sleepTimerOption == .endOfArticle {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }

                                Divider()

                                ForEach(AudioPlayerController.availableSleepTimers.reversed(), id: \.self) { mins in
                                    Button {
                                        controller.setSleepTimer(option: .minutes(mins))
                                    } label: {
                                        HStack {
                                            Text(mins == 60 ? "1 hour" : "\(mins) minutes")
                                            if controller.sleepTimerOption == .minutes(mins) {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }

                                Divider()

                                Button {
                                    controller.setSleepTimer(option: .off)
                                } label: {
                                    HStack {
                                        Text("Off")
                                        if controller.sleepTimerOption == .off {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            } label: {
                                VStack(spacing: 2) {
                                    Image(systemName: "moon.zzz")
                                        .font(.system(size: 20, weight: .medium))
                                        .foregroundStyle(controller.sleepTimerOption == .off ? controlInk : Color.accentColor)
                                    if let badge = controller.sleepTimerOption.shortBadge {
                                        Text(badge)
                                            .font(.caption2.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .frame(width: 48, height: 48)
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Sleep timer")
                        }
                        .padding(.horizontal, 24)
                        .padding(.top, 14)

                        // Row 2 — Spacious Bottom Utility Bar (Apple Podcasts 3-slot airy rhythm)
                        HStack {
                            Spacer()

                            // 1. Live Transcript Toggle (Apple Podcasts 1:1 — bare icon when off, solid matte pill when on, zero glass)
                            Button {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    isShowingLiveTranscript.toggle()
                                    if !isShowingLiveTranscript { isChaptersExpanded = false }
                                }
                            } label: {
                                Image(systemName: isShowingLiveTranscript ? "quote.bubble.fill" : "quote.bubble")
                                    .font(.title3.weight(.medium))
                                    .foregroundStyle(
                                        isShowingLiveTranscript
                                            ? Color(red: 0.14, green: 0.13, blue: 0.18)
                                            : Color.white.opacity(0.76)
                                    )
                                    .frame(width: 44, height: 44)
                                    .background {
                                        Circle()
                                            .fill(isShowingLiveTranscript ? Color.white.opacity(0.84) : Color.clear)
                                            .padding(3)
                                    }
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(isShowingLiveTranscript ? "Show artwork" : "Show live transcript")

                            Spacer()

                            // 2. Voice Orb Picker (Fish Audio / Xiaomi MiMo / Edge TTS) — hidden for direct podcast streams
                            if !controller.isPlayingRemoteStream {
                                Button {
                                    isPresentingVoicePicker = true
                                } label: {
                                    VoiceOrbView(
                                        voiceID: activeVoice.id,
                                        primaryColor: activeVoice.primaryColor,
                                        secondaryColor: activeVoice.secondaryColor,
                                        accentColor: activeVoice.accentColor,
                                        size: 30,
                                        isAnimating: controller.isPlaying
                                    )
                                    .frame(width: 44, height: 44)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Voice: \(activeVoice.displayName)")

                                Spacer()
                            }

                            // 3. AirPlay
                            AirPlayRouteButton(
                                inactiveTint: UIColor.white.withAlphaComponent(0.82)
                            )
                                .frame(width: 44, height: 44)
                                .accessibilityLabel("AirPlay audio output")

                            Spacer()
                        }
                        .padding(.horizontal, 24)
                        .padding(.top, 18)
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
        .preferredColorScheme(.dark)
        .sheet(isPresented: $isPresentingVoicePicker) {
            VoicePickerSheet(controller: controller)
        }
        .onAppear {
            controller.applyAudioSessionPreferences()
            controller.refreshRemoteCommandPreferences()
        }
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

            Menu {
                if !controller.isPlayingRemoteStream {
                    Button {
                        isPresentingVoicePicker = true
                    } label: {
                        Label("Choose Voice (\(activeVoice.displayName))", systemImage: "waveform.circle")
                    }
                }

                Menu {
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
                } label: {
                    Label("Audio Language", systemImage: "globe")
                }

                if let shareURL = URL(string: item.canonicalURL) {
                    ShareLink(item: shareURL, subject: Text(item.title)) {
                        Label("Share Article", systemImage: "square.and.arrow.up")
                    }
                }

                Divider()

                Button {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        isShowingLiveTranscript = false
                    }
                } label: {
                    Label("Show Cover Art", systemImage: "photo")
                }

                Button(role: .destructive) {
                    controller.stop()
                    dismiss()
                } label: {
                    Label("Stop Listening", systemImage: "stop.circle")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(primaryInk)
                    .frame(width: 40, height: 40)
                    .readerPodGlassCircle()
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More audio options")
        }
    }

    private var chaptersHeaderAndDrawer: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.25)) {
                    isChaptersExpanded.toggle()
                }
            } label: {
                HStack {
                    Text(isChaptersExpanded ? "Sections" : (controller.currentChapter?.title ?? "Sections"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(primaryInk)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: isChaptersExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(secondaryInk)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            }
            .buttonStyle(.plain)

            if isChaptersExpanded {
                Divider()
                    .padding(.horizontal, 16)
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(controller.realChapters) { chapter in
                            let isCurrent = controller.currentChapter?.id == chapter.id
                            Button {
                                controller.seekToLocator(chapter.locatorID)
                                onSelectLocator?(chapter.locatorID)
                                withAnimation(.snappy(duration: 0.25)) {
                                    isChaptersExpanded = false
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Text("\(chapter.index)")
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(isCurrent ? primaryInk : secondaryInk)
                                        .frame(width: 22, alignment: .leading)
                                    Text(chapter.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(isCurrent ? primaryInk : secondaryInk)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 320)
            }
        }
        .background(primaryInk.opacity(0.06), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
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
                            onSelectLocator?(block.locatorID)
                            if !controller.isPlaying {
                                controller.togglePlayPause()
                            }
                        } label: {
                            StableSpokenText(
                                plainText: spokenText,
                                baseColor: primaryInk.opacity(index < controller.currentBlockIndex ? 0.62 : 0.66),
                                spokenColor: primaryInk,
                                upcomingColor: primaryInk.opacity(0.62),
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
        if total >= 3600 {
            let hours = total / 3600
            let mins = (total % 3600) / 60
            let secs = total % 60
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

// MARK: - Native AirPlay Route Picker Wrapper

private struct AirPlayRouteButton: UIViewRepresentable {
    let inactiveTint: UIColor

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = inactiveTint
        view.activeTintColor = UIColor(red: 0.24, green: 0.58, blue: 0.98, alpha: 1.0)
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = inactiveTint
    }
}
