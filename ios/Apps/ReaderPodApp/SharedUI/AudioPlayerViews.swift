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

    private var activeVoice: TTSVoiceOption {
        TTSVoiceCatalog.voice(named: controller.selectedVoiceName)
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
        }
    }
}

@available(iOS 26.0, *)
private struct NativeAccessoryMiniPlayerBody: View {
    let item: LibraryItemViewModel
    let controller: AudioPlayerController
    let activeVoice: TTSVoiceOption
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
    let activeVoice: TTSVoiceOption
    let isInline: Bool
    let onExpand: () -> Void
    let onOpenVoicePicker: () -> Void

    var body: some View {
        let failure = controller.playbackFailure
        HStack(spacing: isInline ? 6 : DesignTokens.Spacing.sm) {
            Button {
                if failure?.canRetry == true {
                    controller.retryPlayback()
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
            .accessibilityHint(failure?.canRetry == true ? "Retries playback." : "Opens the audio player.")

            Button {
                controller.togglePlayPause()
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
            .disabled(failure?.canRetry == false)
            .accessibilityLabel(
                controller.isBuffering
                    ? "Loading audio"
                    : (controller.isPlaying ? "Pause audio" : "Play audio")
            )

            if !isInline, !controller.isPlayingRemoteStream {
                Button(action: onOpenVoicePicker) {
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

// MARK: - Full Audio Player Sheet (Figma `03E` 32:3818–32:4007)

public typealias AudioFullPlayerSheetView = FullAudioPlayerSheet

public struct FullAudioPlayerSheet: View {
    @Bindable var controller: AudioPlayerController
    public let onSelectLocator: ((String) -> Void)?
    private let onOpenArticle: ((LibraryItemViewModel) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var isScrubbing: Bool = false
    @State private var scrubbedSeconds: Double = 0
    @State private var isShowingLiveTranscript: Bool = false
    @State private var followsTranscript = true
    @State private var isPresentingVoicePicker: Bool = false
    @State private var isChaptersExpanded: Bool = false

    private var activeVoice: TTSVoiceOption {
        TTSVoiceCatalog.voice(named: controller.selectedVoiceName)
    }

    private var playerBackground: Color {
        DesignTokens.Colors.obsidianCanvas
    }

    private var primaryInk: Color {
        .white
    }

    private var secondaryInk: Color {
        .white.opacity(0.76)
    }

    private var controlInk: Color {
        .white.opacity(0.88)
    }

    private var sleepTimerBadgeText: String? {
        controller.sleepTimerRemainingLabel ?? controller.sleepTimerOption.shortBadge
    }

    private var sleepTimerAccessibilityValue: String {
        switch controller.sleepTimerOption {
        case .off: return String(localized: "Off")
        case .endOfSection: return String(localized: "When chapter ends")
        case .endOfArticle:
            return controller.isPlayingRemoteStream
                ? String(localized: "When episode ends")
                : String(localized: "When article ends")
        case .minutes(let mins):
            if let remaining = controller.sleepTimerRemainingLabel {
                return String(localized: "\(remaining) remaining")
            }
            return mins == 60 ? String(localized: "1 hour") : String(localized: "\(mins) minutes")
        }
    }

    @ViewBuilder
    private var artworkReactiveBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    DesignTokens.Colors.obsidianSurface,
                    DesignTokens.Colors.obsidianCanvas
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            if let item = controller.activeItem,
               let heroURL = ArticleEditorialMetadata.heroImageURL(for: item) {
                FixedAspectImage(
                    url: heroURL,
                    refererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL),
                    fillsParentFrame: true,
                    cornerRadius: 0,
                    contentMode: .fill,
                    placeholder: { Color.clear },
                    failure: { Color.clear }
                )
                .scaleEffect(1.35)
                .saturation(1.35)
                .blur(radius: 75, opaque: false)
                .clipped()
                .allowsHitTesting(false)
            }

            // Apple Podcasts-style deep atmospheric scrim so artwork tint shines through while white controls stay WCAG AA crisp
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.62), location: 0.0),
                    .init(color: Color.black.opacity(0.68), location: 0.50),
                    .init(color: Color.black.opacity(0.78), location: 1.0)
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
        onSelectLocator: ((String) -> Void)? = nil,
        onOpenArticle: ((LibraryItemViewModel) -> Void)? = nil
    ) {
        self.controller = controller
        self.onSelectLocator = onSelectLocator
        self.onOpenArticle = onOpenArticle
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
                            .padding(.horizontal, DesignTokens.Spacing.xxl)
                            .padding(.top, DesignTokens.Spacing.xl)
                            .padding(.bottom, DesignTokens.Spacing.sm)

                        // Real-headings-only Chapters pill (hidden if article has < 2 real headings)
                        if !controller.realChapters.isEmpty {
                            chaptersHeaderAndDrawer
                                .padding(.horizontal, DesignTokens.Spacing.xxl)
                                .padding(.bottom, DesignTokens.Spacing.sm)
                        }

                        if !isChaptersExpanded {
                            // Full-height, high-readability progressive word-by-word transcript
                            liveTranscriptView(for: item)
                                .padding(.horizontal, DesignTokens.Spacing.xxl)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .transition(.opacity)
                        } else {
                            Spacer(minLength: 0)
                        }
                    } else {
                        coverArtTopBar(for: item)
                            .padding(.horizontal, DesignTokens.Spacing.xxl)
                            .padding(.top, DesignTokens.Spacing.lg)

                        Spacer(minLength: DesignTokens.Spacing.lg)

                        editorialArtwork(for: item)
                            .padding(.horizontal, DesignTokens.Spacing.xxl)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))

                        Spacer(minLength: DesignTokens.Spacing.lg)

                        // Bold Title + Publication Subtitle
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                            Text(item.title)
                                .font(DesignTokens.Typography.sectionHeader)
                                .foregroundStyle(primaryInk)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            Text(publicationName(for: item.sourceDomain))
                                .font(DesignTokens.Typography.subheadline)
                                .foregroundStyle(secondaryInk)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DesignTokens.Spacing.xxl)
                        .padding(.bottom, DesignTokens.Spacing.md)
                    }

                    if let failure = controller.playbackFailure {
                        AudioPlayerErrorBannerView(failure: failure) {
                            controller.retryPlayback()
                        }
                        .padding(.horizontal, DesignTokens.Spacing.xxl)
                        .padding(.bottom, DesignTokens.Spacing.sm)
                    }

                    // Compact Bottom Transport Deck (Apple Podcasts proportions)
                    VStack(spacing: 0) {
                        // Playback Scrubber with Timestamps
                        VStack(spacing: DesignTokens.Spacing.xs) {
                            Slider(
                                value: Binding(
                                    get: { isScrubbing ? scrubbedSeconds : controller.elapsedSeconds },
                                    set: { newVal in
                                        scrubbedSeconds = newVal
                                        if !isScrubbing {
                                            followsTranscript = true
                                            controller.seek(to: newVal)
                                        }
                                    }
                                ),
                                in: 0...max(controller.totalSeconds, 1),
                                onEditingChanged: { editing in
                                    if editing {
                                        scrubbedSeconds = controller.elapsedSeconds
                                    }
                                    isScrubbing = editing
                                    if !editing {
                                        followsTranscript = true
                                        controller.seek(to: scrubbedSeconds)
                                    }
                                }
                            )
                            .tint(primaryInk)
                            .accessibilityLabel("Playback position")
                            .accessibilityValue(
                                "\(formatTime(isScrubbing ? scrubbedSeconds : controller.elapsedSeconds)) of \(formatTime(controller.totalSeconds))"
                            )

                            HStack {
                                Text(formatTime(isScrubbing ? scrubbedSeconds : controller.elapsedSeconds))
                                Spacer()
                                Text(verbatim: "-\(formatTime(max(0, controller.totalSeconds - (isScrubbing ? scrubbedSeconds : controller.elapsedSeconds))))")
                            }
                            .font(DesignTokens.Typography.caption.monospacedDigit())
                            .foregroundStyle(secondaryInk)
                            .accessibilityHidden(true)
                        }
                        .padding(.horizontal, DesignTokens.Spacing.xxl)
                        .padding(.top, DesignTokens.Spacing.sm)

                        // Row 1 — Apple Podcasts 5-Item Main Transport Row: [1x] [↺15] [▶/⏸] [↻30] [🌙]
                        HStack {
                            // Speed + Enhance Dialogue Menu (far left, matching Apple Podcasts)
                            Menu {
                                Toggle(isOn: $controller.enhanceDialogue) {
                                    Label("Enhance Dialogue", systemImage: "person.wave.2")
                                }
                                Divider()
                                ForEach(AudioPlaybackSpeedPresets, id: \.self) { rate in
                                    Button {
                                        controller.setPlaybackRate(rate)
                                    } label: {
                                        HStack {
                                            Text(AudioPlayerController.formattedPlaybackRate(rate))
                                            if abs(controller.playbackRate - rate) < 0.01 {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            } label: {
                                VStack(spacing: 2) {
                                    Text(AudioPlayerController.formattedPlaybackRate(controller.playbackRate))
                                        .font(DesignTokens.Typography.subheadlineSemibold.monospacedDigit())
                                        .foregroundStyle(primaryInk)
                                    Circle()
                                        .fill(controller.enhanceDialogue ? primaryInk.opacity(0.76) : Color.clear)
                                        .frame(width: 4, height: 4)
                                }
                                .frame(width: 48, height: 48)
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Playback speed")
                            .accessibilityValue(
                                controller.enhanceDialogue
                                    ? String(localized: "\(AudioPlayerController.formattedPlaybackRate(controller.playbackRate)), Enhance Dialogue on")
                                    : AudioPlayerController.formattedPlaybackRate(controller.playbackRate)
                            )

                            Spacer()

                            Button {
                                controller.skip(seconds: -15)
                            } label: {
                                Image(systemName: "gobackward.15")
                                    .font(.title.weight(.regular))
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
                                Group {
                                    if controller.isBuffering {
                                        ProgressView()
                                            .tint(primaryInk)
                                            .scaleEffect(1.2)
                                    } else {
                                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                                            .font(.largeTitle.weight(.semibold))
                                            .foregroundStyle(primaryInk)
                                    }
                                }
                                .frame(width: 56, height: 56)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(controller.playbackFailure?.canRetry == false)
                            .accessibilityLabel(
                                controller.isBuffering
                                    ? "Loading audio"
                                    : (controller.isPlaying ? "Pause" : "Play")
                            )

                            Spacer()

                            Button {
                                controller.skip(seconds: 30)
                            } label: {
                                Image(systemName: "goforward.30")
                                    .font(.title.weight(.regular))
                                    .foregroundStyle(primaryInk)
                                    .frame(width: 48, height: 48)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Skip forward 30 seconds")

                            Spacer()

                            // Complete Sleep Timer Menu (far right, matching Apple Podcasts 1:1)
                            Menu {
                                if !controller.isPlayingRemoteStream && !controller.realChapters.isEmpty {
                                    sleepTimerMenuButton("When chapter ends", option: .endOfSection)
                                }
                                sleepTimerMenuButton(
                                    controller.isPlayingRemoteStream ? "When episode ends" : "When article ends",
                                    option: .endOfArticle
                                )
                                Divider()
                                ForEach(AudioPlayerController.availableSleepTimers.reversed(), id: \.self) { mins in
                                    if mins == 60 {
                                        sleepTimerMenuButton("1 hour", option: .minutes(mins))
                                    } else {
                                        sleepTimerMenuButton("\(mins) minutes", option: .minutes(mins))
                                    }
                                }
                                Divider()
                                sleepTimerMenuButton("Off", option: .off)
                            } label: {
                                VStack(spacing: 3) {
                                    Image(systemName: controller.sleepTimerOption == .off ? "moon.zzz" : "moon.zzz.fill")
                                        .font(.title3.weight(.medium))
                                        .foregroundStyle(controller.sleepTimerOption == .off ? controlInk : primaryInk)
                                    if let badge = sleepTimerBadgeText {
                                        Text(badge)
                                            .font(DesignTokens.Typography.badge.monospacedDigit())
                                            .foregroundStyle(DesignTokens.Colors.obsidianCanvas)
                                            .padding(.horizontal, DesignTokens.Spacing.xs)
                                            .padding(.vertical, 1)
                                            .background(Color.white.opacity(0.92), in: Capsule())
                                            .lineLimit(1)
                                    }
                                }
                                .frame(minWidth: 48, minHeight: 48)
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Sleep timer")
                            .accessibilityValue(sleepTimerAccessibilityValue)
                        }
                        .padding(.horizontal, DesignTokens.Spacing.xxl)
                        .padding(.top, DesignTokens.Spacing.md)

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
                                Image(systemName: isShowingLiveTranscript ? "captions.bubble.fill" : "captions.bubble")
                                    .font(.title3.weight(.medium))
                                    .foregroundStyle(
                                        isShowingLiveTranscript
                                            ? DesignTokens.Colors.obsidianCanvas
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
                            .accessibilityLabel(isShowingLiveTranscript ? "Hide transcript" : "Show transcript")
                            .accessibilityAddTraits(isShowingLiveTranscript ? .isSelected : [])

                            Spacer()

                            // 2. Voice Orb Picker (filtered by live catalog flags) — hidden for direct podcast streams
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
                                    .contentShape(Rectangle())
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
                        .padding(.horizontal, DesignTokens.Spacing.xxl)
                        .padding(.top, DesignTokens.Spacing.lg)
                        .padding(.bottom, DesignTokens.Spacing.lg)
                    }
                }
            } else {
                VStack(spacing: 0) {
                    HStack {
                        collapsePlayerButton
                        Spacer()
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 16)

                    Spacer()

                    ContentUnavailableView(
                        "Nothing Playing",
                        systemImage: "headphones",
                        description: Text("Tap play inside any article to start listening.")
                    )
                    .foregroundStyle(primaryInk)

                    Spacer()
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(playerBackground)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $isPresentingVoicePicker) {
            VoicePickerSheet(controller: controller, dismissHostBeforePaywall: { dismiss() })
        }
        .alert(
            controller.transcriptGenerationError?.title ?? "",
            isPresented: Binding(
                get: { controller.transcriptGenerationError != nil },
                set: { if !$0 { controller.transcriptGenerationError = nil } }
            ),
            presenting: controller.transcriptGenerationError
        ) { error in
            switch error {
            case .authRequired:
                Button("Sign In") {
                    controller.transcriptGenerationError = nil
                    dismiss()
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(350))
                        NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                    }
                }
                Button("Cancel", role: .cancel) { controller.transcriptGenerationError = nil }
            case .retryable:
                Button("Retry") {
                    controller.transcriptGenerationError = nil
                    controller.generateTranscriptForActiveItem()
                }
                Button("Cancel", role: .cancel) { controller.transcriptGenerationError = nil }
            }
        } message: { error in
            Text(error.message)
        }
        .onAppear {
            controller.applyAudioSessionPreferences()
            controller.refreshRemoteCommandPreferences()
        }
    }

    @ViewBuilder
    private func sleepTimerMenuButton(_ title: LocalizedStringKey, option: SleepTimerOption) -> some View {
        Button {
            controller.setSleepTimer(option: option)
        } label: {
            if controller.sleepTimerOption == option {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var collapsePlayerButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "chevron.down")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(primaryInk)
                .frame(width: 40, height: 40)
                .readerPodGlassCircle(interactive: false)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Collapse audio player")
    }

    private func coverArtTopBar(for item: LibraryItemViewModel) -> some View {
        HStack {
            collapsePlayerButton

            Spacer(minLength: DesignTokens.Spacing.sm)

            openArticleButton(for: item)
            moreOptionsMenu(for: item)
        }
    }

    @ViewBuilder
    private func openArticleButton(for item: LibraryItemViewModel) -> some View {
        if let onOpenArticle, !controller.isPlayingRemoteStream {
            Button {
                dismiss()
                onOpenArticle(item)
            } label: {
                Image(systemName: "doc.text")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(primaryInk)
                    .frame(width: 40, height: 40)
                    .readerPodGlassCircle(interactive: false)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open Article")
            .accessibilityIdentifier("audio.player.openArticle")
        }
    }

    private func moreOptionsMenu(for item: LibraryItemViewModel) -> some View {
        Menu {
            if !controller.isPlayingRemoteStream {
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
            }

            if let shareURL = URL(string: item.canonicalURL) {
                ShareLink(item: shareURL, subject: Text(item.title)) {
                    Label("Share Article", systemImage: "square.and.arrow.up")
                }
            }

            Divider()

            Button {
                controller.stop()
                dismiss()
            } label: {
                Label("Close Player", systemImage: "xmark.circle")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(DesignTokens.Typography.subheadlineSemibold)
                .foregroundStyle(primaryInk)
                .frame(width: 40, height: 40)
                .readerPodGlassCircle(interactive: false)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More audio options")
    }

    private func compactTranscriptHeader(for item: LibraryItemViewModel) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            collapsePlayerButton

            PlayingArticleThumbnail(item: item, size: 44, cornerRadius: DesignTokens.Radius.md)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(DesignTokens.Typography.subheadline.weight(.bold))
                    .foregroundStyle(primaryInk)
                    .lineLimit(1)

                Text(publicationName(for: item.sourceDomain))
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(secondaryInk)
                    .lineLimit(1)
            }

            Spacer(minLength: DesignTokens.Spacing.sm)

            openArticleButton(for: item)
            moreOptionsMenu(for: item)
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
                    Text(isChaptersExpanded ? String(localized: "Chapters") : (controller.currentChapter?.title ?? String(localized: "Chapters")))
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
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Chapters")
            .accessibilityValue(isChaptersExpanded ? String(localized: "Expanded") : (controller.currentChapter?.title ?? String(localized: "Collapsed")))
            .accessibilityHint(isChaptersExpanded ? "Collapses chapter list" : "Expands chapter list")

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
                                    Text(verbatim: "\(chapter.index)")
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
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Chapter \(chapter.index): \(chapter.title)")
                            .accessibilityAddTraits(isCurrent ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 320)
            }
        }
        .background(
            DesignTokens.Colors.obsidianSurface.opacity(0.72),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .strokeBorder(DesignTokens.Colors.obsidianBorder, lineWidth: DesignTokens.Border.hairline)
        )
    }

    @ViewBuilder
    private func liveTranscriptView(for item: LibraryItemViewModel) -> some View {
        let isAudioOrVideoItem = controller.isPlayingRemoteStream
            || item.sourceType == .podcast
            || item.sourceType == .youtube
        if isAudioOrVideoItem {
            if item.transcriptSegments.isEmpty {
                AudioPlayerEmptyTranscriptView(controller: controller)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            Spacer(minLength: 24)
                            ForEach(item.transcriptSegments, id: \.locatorID) { segment in
                                let isCurrent = controller.activeLocatorID == segment.locatorID
                                Button {
                                    followsTranscript = true
                                    controller.seekToLocator(segment.locatorID)
                                    onSelectLocator?(segment.locatorID)
                                    if !controller.isPlaying {
                                        controller.togglePlayPause()
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 8) {
                                            Text(formatTime(Double(max(0, segment.startMS)) / 1000.0))
                                                .font(.caption.monospacedDigit().weight(.semibold))
                                                .foregroundStyle(isCurrent ? primaryInk : secondaryInk)
                                            if let speaker = segment.speaker, !speaker.isEmpty {
                                                Text(speaker)
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(secondaryInk)
                                            }
                                        }
                                        Text(segment.text)
                                            .font(.system(.title2, design: .serif, weight: .semibold))
                                            .foregroundStyle(isCurrent ? primaryInk : primaryInk.opacity(0.64))
                                            .lineSpacing(6)
                                            .multilineTextAlignment(.leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                                    .animation(.easeInOut(duration: 0.2), value: isCurrent)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(
                                    Text(verbatim: "\(formatTime(Double(max(0, segment.startMS)) / 1000.0)). \(segment.text)")
                                )
                                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                                .id(segment.locatorID)
                            }
                            Spacer(minLength: 36)
                        }
                    }
                    .mask(transcriptFadeMask)
                    .modifier(transcriptFollow(proxy: proxy))
                }
            }
        } else if controller.spokenBlocks.isEmpty {
            ContentUnavailableView(
                "Transcript Unavailable",
                systemImage: "text.quote",
                description: Text("No readable text is available for this article.")
            )
            .foregroundStyle(primaryInk)
        } else {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        Spacer(minLength: 24)
                        ForEach(Array(controller.spokenBlocks.enumerated()), id: \.element.locatorID) { index, block in
                            let isCurrent = controller.activeLocatorID == block.locatorID
                            let spokenText = isCurrent
                                ? controller.tickState.spokenText ?? controller.textToSpeak(for: block)
                                : controller.textToSpeak(for: block)
                            Button {
                                followsTranscript = true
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
                                    tickState: isCurrent ? controller.tickState : nil,
                                    followsSpokenLine: isCurrent && followsTranscript
                                )
                                .font(.system(.title2, design: .serif, weight: .semibold))
                                .lineSpacing(6)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                                .animation(.easeInOut(duration: 0.2), value: isCurrent)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(spokenText)
                            .accessibilityAddTraits(isCurrent ? .isSelected : [])
                            .id(block.locatorID)
                        }
                        Spacer(minLength: 36)
                    }
                }
                .mask(transcriptFadeMask)
                .modifier(transcriptFollow(proxy: proxy))
            }
        }
    }

    private func transcriptFollow(proxy: ScrollViewProxy) -> TranscriptFollowModifier {
        TranscriptFollowModifier(
            activeLocator: controller.activeLocatorID, followsTranscript: $followsTranscript, proxy: proxy
        )
    }

    private struct TranscriptFollowModifier: ViewModifier {
        let activeLocator: String?
        @Binding var followsTranscript: Bool
        let proxy: ScrollViewProxy

        func body(content: Content) -> some View {
            content
                .onAppear {
                    followsTranscript = true
                    if let activeLocator { proxy.scrollTo(activeLocator, anchor: .top) }
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting { followsTranscript = false }
                }
                .onChange(of: activeLocator) { _, locator in
                    guard followsTranscript, let locator else { return }
                    withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(locator, anchor: .top) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !followsTranscript, let activeLocator {
                        Button("Follow playback") {
                            followsTranscript = true
                            withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(activeLocator, anchor: .top) }
                        }
                        .buttonStyle(.bordered)
                        .padding(.bottom, DesignTokens.Spacing.sm)
                    }
                }
        }
    }

    private var transcriptFadeMask: some View {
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
    }

    private func editorialArtwork(for item: LibraryItemViewModel) -> some View {
        Group {
            if let heroURL = ArticleEditorialMetadata.heroImageURL(for: item) {
                FixedAspectImage(
                    url: heroURL,
                    refererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL),
                    fillsParentFrame: true,
                    cornerRadius: DesignTokens.Radius.xl,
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
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                .strokeBorder(DesignTokens.Colors.obsidianBorder, lineWidth: DesignTokens.Border.hairline)
        )
        .shadow(color: Color.black.opacity(0.36), radius: 20, y: 10)
    }

    private func typographicCoverCard(for item: LibraryItemViewModel) -> some View {
        ZStack(alignment: .bottomLeading) {
            DesignTokens.Colors.obsidianSurface

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                SourceFaviconView(
                    domain: item.sourceDomain,
                    fallbackTitle: item.title,
                    size: 44,
                    cornerRadius: DesignTokens.Radius.md
                )
                Spacer()
                Text(publicationName(for: item.sourceDomain).uppercased())
                    .font(DesignTokens.Typography.captionSemibold)
                    .tracking(1.1)
                    .foregroundStyle(secondaryInk)
                Text(item.title)
                    .font(.system(.title2, design: .serif, weight: .bold))
                    .foregroundStyle(primaryInk)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                Text(item.authorsDisplay)
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(secondaryInk)
                    .lineLimit(1)
            }
            .padding(DesignTokens.Spacing.xxl)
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
        view.activeTintColor = .systemBlue
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = inactiveTint
    }
}
