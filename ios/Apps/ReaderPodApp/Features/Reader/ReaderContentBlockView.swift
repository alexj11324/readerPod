import AVKit
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Layout-stable paragraph & content block renderer for `ArticleReaderView`.
///
/// Architectural guarantees:
/// - **Leaf-Only Observation**: Receives `audioTickState` ONLY when `isAudioPlayingBlock == true`,
///   so 10Hz TTS word-boundary updates invalidate only the active paragraph and never the parent reader.
/// - **Zero Text Reflow**: Highlight/preview backgrounds expand outward via negative padding on
///   `.background`, and action popovers render in `.overlay` so text width and height never shift.
/// - **Fixed Image Geometry**: Inline images render via `FixedAspectImage` with an explicit height.
struct ReaderContentBlockView: View {
    let block: ContentBlock
    let languageMode: ReaderLanguageMode
    let targetLanguage: SupportedLanguage
    let appearance: ReaderAppearanceSettings
    let annotation: ReaderAnnotation?
    let isAudioPlayingBlock: Bool
    let isPlayingAudio: Bool
    let audioTickState: AudioPlaybackTickState?
    let isCenteredAudioPreview: Bool
    let searchQuery: String
    let isCurrentSearchMatch: Bool
    let isCitationFlash: Bool
    let isHighlightPopoverVisible: Bool
    let onToggleHighlightPopover: () -> Void
    let onQuickHighlight: (HighlightColor, String?) -> Void
    let onEditNote: (String?) -> Void
    let onCopyText: () -> Void
    let onAskCoReader: (String?) -> Void
    let onRemoveHighlight: () -> Void
    let onListenFromHere: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    private var theme: ReaderTheme { appearance.theme }
    private var fontSize: CGFloat { CGFloat(appearance.fontSize) }

    private var translatedText: String {
        if let live = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage) {
            return live
        }
        return ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
    }

    private var showCenteredAudioPreview: Bool {
        isCenteredAudioPreview && isPlayingAudio
    }

    private var isInlineTextKitBlock: Bool {
        block.blockType == "paragraph" || block.blockType == "blockquote" || block.blockType == "list_item"
    }

    private var blockBackgroundColor: Color {
        if isCitationFlash {
            return Color.accentColor.opacity(0.18)
        }
        if isCurrentSearchMatch {
            return Color.orange.opacity(0.12)
        }
        if isAudioPlayingBlock {
            return Color.accentColor.opacity(0.10)
        }
        if showCenteredAudioPreview {
            return Color.primary.opacity(systemColorScheme == .dark ? 0.14 : 0.07)
        }
        if annotation != nil, !isInlineTextKitBlock {
            return HighlightColor.yellow.fillColor
        }
        return Color.clear
    }

    private var backgroundHorizontalOutset: CGFloat {
        showCenteredAudioPreview ? -12 : -6
    }

    private var backgroundVerticalOutset: CGFloat {
        showCenteredAudioPreview ? -10 : -4
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            primaryBlockBody

            if languageMode == .bilingual
                && targetLanguage != .en
                && block.blockType != "code"
                && block.blockType != "divider"
                && block.blockType != "image"
                && block.blockType != "video"
                && block.blockType != "tweet"
                && translatedText != block.plainText {
                Text(highlightedAttributedString(translatedText))
                    .font(appearance.fontFamily.bodyFont(size: max(14, fontSize - 1)))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineSpacing(CGFloat(appearance.lineSpacing))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.accentColor.opacity(0.45))
                            .frame(width: 2)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onToggleHighlightPopover()
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if blockBackgroundColor != .clear {
                RoundedRectangle(cornerRadius: showCenteredAudioPreview ? 12 : 6, style: .continuous)
                    .fill(blockBackgroundColor)
                    .padding(.horizontal, backgroundHorizontalOutset)
                    .padding(.vertical, backgroundVerticalOutset)
            }
        }
        .overlay(alignment: .topTrailing) {
            if showCenteredAudioPreview {
                Button {
                    onListenFromHere()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "play.fill")
                            .font(.caption.weight(.bold))
                        Text("Play from here")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .readerPodGlassCapsule()
                }
                .buttonStyle(.plain)
                .offset(y: -26)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
                .accessibilityLabel("Play from here")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            #if canImport(UIKit)
            if !isInlineTextKitBlock {
                onToggleHighlightPopover()
            }
            #else
            onToggleHighlightPopover()
            #endif
        }
        .zIndex(showCenteredAudioPreview ? 5 : 0)
        .overlay(alignment: .leading) {
            if isAudioPlayingBlock {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor)
                    .frame(width: 3)
                    .offset(x: -8)
            }
        }
    }

    private var highlightActionPopover: some View {
        HStack(spacing: 0) {
            popoverActionButton(title: "Note", systemImage: "square.and.pencil") { onEditNote(annotation?.quotedText) }
            popoverDivider
            popoverActionButton(title: "Copy", systemImage: "doc.on.doc", action: onCopyText)
            popoverDivider
            popoverActionButton(title: "Co-Reader", systemImage: "sparkles") { onAskCoReader(annotation?.quotedText) }
            popoverDivider
            popoverActionButton(title: "Remove", systemImage: "trash", isDestructive: true, action: onRemoveHighlight)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .fixedSize()
    }

    private func popoverActionButton(
        title: String,
        systemImage: String,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(isDestructive ? Color.red : theme.primaryTextColor(for: systemColorScheme))
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var popoverDivider: some View {
        Rectangle()
            .fill(theme.secondaryTextColor(for: systemColorScheme).opacity(0.25))
            .frame(width: 0.75, height: 16)
    }

    private func highlightedAttributedString(_ text: String) -> AttributedString {
        var attr = AttributedString(text)
        if isAudioPlayingBlock, let audioTickState {
            let primary = theme.primaryTextColor(for: systemColorScheme)
            SpokenTextHighlighter.apply(
                to: &attr,
                sourceText: text,
                spokenRange: audioTickState.activeSpokenRange,
                primaryColor: primary,
                dimmedColor: primary.opacity(0.36)
            )
        }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let matchBG = isCurrentSearchMatch
                ? Color(red: 1.0, green: 0.62, blue: 0.14)
                : Color(red: 0.96, green: 0.82, blue: 0.24)
            var searchRange = attr.startIndex..<attr.endIndex
            while let range = attr[searchRange].range(of: trimmed, options: [.caseInsensitive]) {
                attr[range].backgroundColor = matchBG
                attr[range].foregroundColor = .black
                searchRange = range.upperBound..<attr.endIndex
            }
        }
        if let annotation, !annotation.noteBody.isEmpty {
            attr.underlineStyle = .single
            #if canImport(UIKit)
            attr.underlineColor = UIColor(HighlightColor.yellow.tintColor)
            #endif
        }
        return attr
    }

    @ViewBuilder
    private var primaryBlockBody: some View {
        let displayText = (languageMode == .fullTranslation && targetLanguage != .en)
            ? translatedText
            : block.plainText

        switch block.blockType {
        case "heading":
            Text(highlightedAttributedString(displayText))
                .font(appearance.fontFamily.headingFont(level: block.level ?? 2, baseSize: fontSize))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)

        case "blockquote":
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.65))
                    .frame(width: 3)
                #if canImport(UIKit)
                TextKit2ParagraphView(
                    text: displayText,
                    font: appearance.fontFamily.bodyUIFont(size: fontSize, italic: true),
                    lineSpacing: CGFloat(appearance.lineSpacing),
                    primaryColor: UIColor(theme.secondaryTextColor(for: systemColorScheme)),
                    dimmedColor: UIColor(theme.secondaryTextColor(for: systemColorScheme).opacity(0.36)),
                    searchQuery: searchQuery,
                    isCurrentSearchMatch: isCurrentSearchMatch,
                    noteUnderlineColor: (annotation?.noteBody.isEmpty == false) ? UIColor(HighlightColor.yellow.tintColor) : nil,
                    highlightedQuote: annotation?.quotedText,
                    highlightFillColor: annotation != nil ? UIColor(HighlightColor.yellow.fillColor) : nil,
                    isAudioPlayingBlock: isAudioPlayingBlock,
                    audioTickState: audioTickState,
                    onHighlightSelection: { selected, color in onQuickHighlight(color, selected) },
                    onNoteSelection: { selected in onEditNote(selected.isEmpty ? annotation?.quotedText : selected) },
                    onAskCoReaderSelection: { selected in onAskCoReader(selected.isEmpty ? annotation?.quotedText : selected) },
                    onCopyHighlight: onCopyText,
                    onRemoveHighlight: onRemoveHighlight,
                    onListenFromHere: onListenFromHere,
                    onTap: onToggleHighlightPopover
                )
                #else
                Text(highlightedAttributedString(displayText))
                    .font(appearance.fontFamily.bodyFont(size: fontSize).italic())
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineSpacing(CGFloat(appearance.lineSpacing))
                    .fixedSize(horizontal: false, vertical: true)
                #endif
            }
            .padding(.vertical, 4)

        case "code":
            ScrollView(.horizontal, showsIndicators: false) {
                Text(highlightedAttributedString(block.plainText))
                    .font(.footnote.monospaced())
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .padding(12)
            }
            .background(theme.secondarySurfaceColor(for: systemColorScheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

        case "list_item":
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .accessibilityHidden(true)
                #if canImport(UIKit)
                TextKit2ParagraphView(
                    text: displayText,
                    font: appearance.fontFamily.bodyUIFont(size: fontSize),
                    lineSpacing: CGFloat(appearance.lineSpacing),
                    primaryColor: UIColor(theme.primaryTextColor(for: systemColorScheme)),
                    dimmedColor: UIColor(theme.primaryTextColor(for: systemColorScheme).opacity(0.36)),
                    searchQuery: searchQuery,
                    isCurrentSearchMatch: isCurrentSearchMatch,
                    noteUnderlineColor: (annotation?.noteBody.isEmpty == false) ? UIColor(HighlightColor.yellow.tintColor) : nil,
                    highlightedQuote: annotation?.quotedText,
                    highlightFillColor: annotation != nil ? UIColor(HighlightColor.yellow.fillColor) : nil,
                    isAudioPlayingBlock: isAudioPlayingBlock,
                    audioTickState: audioTickState,
                    onHighlightSelection: { selected, color in onQuickHighlight(color, selected) },
                    onNoteSelection: { selected in onEditNote(selected.isEmpty ? annotation?.quotedText : selected) },
                    onAskCoReaderSelection: { selected in onAskCoReader(selected.isEmpty ? annotation?.quotedText : selected) },
                    onCopyHighlight: onCopyText,
                    onRemoveHighlight: onRemoveHighlight,
                    onListenFromHere: onListenFromHere,
                    onTap: onToggleHighlightPopover
                )
                #else
                Text(highlightedAttributedString(displayText))
                    .font(appearance.fontFamily.bodyFont(size: fontSize))
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .lineSpacing(CGFloat(appearance.lineSpacing))
                    .fixedSize(horizontal: false, vertical: true)
                #endif
            }

        case "divider":
            Divider()
                .padding(.vertical, 6)

        case "tweet":
            if let payload = EmbeddedTweetPayload.decode(from: block.mediaRef) {
                EmbeddedTweetCardView(
                    payload: payload,
                    translatedText: (languageMode != .original && targetLanguage != .en && translatedText != block.plainText)
                        ? translatedText
                        : nil,
                    showBilingual: languageMode == .bilingual && targetLanguage != .en,
                    theme: theme
                )
            }

        case "video":
            if let mediaRef = block.mediaRef, let videoURL = URL(string: mediaRef) {
                InlineVideoBlockView(
                    videoURL: videoURL,
                    posterURL: URL(string: block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)),
                    surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme)
                )
            }

        case "image":
            VStack(alignment: .leading, spacing: 6) {
                if let mediaRef = block.mediaRef, let url = URL(string: mediaRef) {
                    FixedAspectImage(
                        url: url,
                        height: 210,
                        cornerRadius: 10,
                        contentMode: .fill,
                        placeholder: {
                            ZStack {
                                theme.secondarySurfaceColor(for: systemColorScheme)
                                ProgressView()
                            }
                        },
                        failure: {
                            ZStack {
                                theme.secondarySurfaceColor(for: systemColorScheme)
                                Label("Image unavailable offline", systemImage: "photo")
                                    .font(.footnote)
                                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            }
                        }
                    )
                }
                if !displayText.isEmpty {
                    Text(displayText)
                        .font(.caption)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                }
            }

        default:
            #if canImport(UIKit)
            TextKit2ParagraphView(
                text: displayText,
                font: appearance.fontFamily.bodyUIFont(size: fontSize),
                lineSpacing: CGFloat(appearance.lineSpacing),
                primaryColor: UIColor(theme.primaryTextColor(for: systemColorScheme)),
                dimmedColor: UIColor(theme.primaryTextColor(for: systemColorScheme).opacity(0.36)),
                searchQuery: searchQuery,
                isCurrentSearchMatch: isCurrentSearchMatch,
                noteUnderlineColor: (annotation?.noteBody.isEmpty == false) ? UIColor(HighlightColor.yellow.tintColor) : nil,
                highlightedQuote: annotation?.quotedText,
                highlightFillColor: annotation != nil ? UIColor(HighlightColor.yellow.fillColor) : nil,
                isAudioPlayingBlock: isAudioPlayingBlock,
                audioTickState: audioTickState,
                onHighlightSelection: { selected, color in onQuickHighlight(color, selected) },
                onNoteSelection: { selected in onEditNote(selected.isEmpty ? annotation?.quotedText : selected) },
                onAskCoReaderSelection: { selected in onAskCoReader(selected.isEmpty ? annotation?.quotedText : selected) },
                onCopyHighlight: onCopyText,
                onRemoveHighlight: onRemoveHighlight,
                onListenFromHere: onListenFromHere,
                onTap: onToggleHighlightPopover
            )
            #else
            Text(highlightedAttributedString(displayText))
                .font(appearance.fontFamily.bodyFont(size: fontSize))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .lineSpacing(CGFloat(appearance.lineSpacing))
                .fixedSize(horizontal: false, vertical: true)
            #endif
        }
    }
}

/// Inline video block renderer (e.g. X Article embedded AmplifyVideo MP4s).
/// Auto-plays muted in a seamless loop when scrolled into view, pauses on disappear,
/// and provides a floating bottom-right Mute/Unmute toggle (default muted).
struct InlineVideoBlockView: View {
    let videoURL: URL
    let posterURL: URL?
    let surfaceColor: Color
    var height: CGFloat = 220

    @State private var player: AVPlayer?
    @State private var isMuted: Bool = true
    @State private var loopTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let player {
                VideoPlayer(player: player)
                    .frame(height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let posterURL {
                FixedAspectImage(
                    url: posterURL,
                    height: height,
                    cornerRadius: 12,
                    contentMode: .fill,
                    placeholder: {
                        ZStack {
                            surfaceColor
                            ProgressView()
                        }
                    },
                    failure: {
                        surfaceColor
                    }
                )
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(surfaceColor)
                    .frame(height: 220)
            }

            Button {
                isMuted.toggle()
                player?.isMuted = isMuted
            } label: {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.black.opacity(0.62), in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(4)
            .accessibilityLabel(isMuted ? "Unmute video" : "Mute video")
        }
        .onAppear {
            startAutoPlayIfNeeded()
        }
        .onDisappear {
            player?.pause()
            loopTask?.cancel()
            loopTask = nil
        }
    }

    private func startAutoPlayIfNeeded() {
        let activePlayer: AVPlayer
        if let existing = player {
            activePlayer = existing
        } else {
            let item = AVPlayerItem(url: videoURL)
            let created = AVPlayer(playerItem: item)
            created.isMuted = isMuted
            created.actionAtItemEnd = .none
            player = created
            activePlayer = created
        }
        activePlayer.isMuted = isMuted
        activePlayer.play()

        loopTask?.cancel()
        if let item = activePlayer.currentItem {
            loopTask = Task { @MainActor in
                for await _ in NotificationCenter.default.notifications(named: .AVPlayerItemDidPlayToEndTime, object: item) {
                    guard !Task.isCancelled else { break }
                    await activePlayer.seek(to: .zero)
                    activePlayer.play()
                }
            }
        }
    }
}
