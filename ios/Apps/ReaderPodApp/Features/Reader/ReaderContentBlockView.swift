import AVKit
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
/// Pre-computed paragraph fonts and resolved UIKit colors constructed once per reader render pass
/// above `ForEach(blocks)` so scrolling never re-resolves `UIFontDescriptor` cascades or `UIColor`
/// wrappers per paragraph.
struct ReaderParagraphStyleContext {
    let bodyFont: UIFont
    let italicFont: UIFont
    let cjkBodyFont: UIFont?
    let cjkTranslationFont: UIFont?
    let primaryUIColor: UIColor
    let primaryDimmedUIColor: UIColor
    let translationUIColor: UIColor
    let translationDimmedUIColor: UIColor
    let translationAccentBarUIColor: UIColor
    let secondaryUIColor: UIColor
    let secondaryDimmedUIColor: UIColor

    @MainActor
    init(appearance: ReaderAppearanceSettings, systemColorScheme: ColorScheme) {
        let fontSize = CGFloat(appearance.fontSize)
        self.bodyFont = appearance.pairedBodyUIFont(size: fontSize)
        self.italicFont = appearance.pairedBodyUIFont(size: fontSize, italic: true)
        if appearance.fontFamily.isLatinScript {
            self.cjkBodyFont = appearance.chineseBodyUIFont(size: fontSize, opticalScale: 0.95)
            self.cjkTranslationFont = appearance.chineseBodyUIFont(size: fontSize, opticalScale: 0.95)
        } else {
            self.cjkBodyFont = nil
            self.cjkTranslationFont = nil
        }
        let primary = appearance.theme.primaryTextColor(for: systemColorScheme)
        let translation = appearance.theme.translationTextColor(for: systemColorScheme)
        let secondary = appearance.theme.secondaryTextColor(for: systemColorScheme)
        self.primaryUIColor = UIColor(primary)
        self.primaryDimmedUIColor = UIColor(primary.opacity(0.36))
        self.translationUIColor = UIColor(translation)
        self.translationDimmedUIColor = UIColor(translation.opacity(0.36))
        self.translationAccentBarUIColor = UIColor(secondary.opacity(0.30))
        self.secondaryUIColor = UIColor(secondary)
        self.secondaryDimmedUIColor = UIColor(secondary.opacity(0.36))
    }
}
#else
struct ReaderParagraphStyleContext {
    @MainActor
    init(appearance: ReaderAppearanceSettings, systemColorScheme: ColorScheme) {}
}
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
    var articleDetectedLanguage: String = "en"
    var contentVersion: Int = 1
    var locatorAliases: [String: String]? = nil
    let appearance: ReaderAppearanceSettings
    let annotation: ReaderAnnotation?
    var paragraphAnnotations: [ReaderAnnotation] = []
    let isAudioPlayingBlock: Bool
    let isPlayingAudio: Bool
    let audioTickState: AudioPlaybackTickState?
    let isCenteredAudioPreview: Bool
    var followsSpokenLine = false
    var originalSearchMatchRanges: [NSRange] = []
    var activeOriginalSearchMatchRange: NSRange? = nil
    var translationSearchMatchRanges: [NSRange] = []
    var activeTranslationSearchMatchRange: NSRange? = nil
    let isCitationFlash: Bool
    let onQuickHighlight: (HighlightAnchor, HighlightColor, HighlightPresentationStyle) -> Void
    let onEditNote: (HighlightAnchor?, String?) -> Void
    let onCopyText: () -> Void
    let onAskFolio: (String?) -> Void
    let onRemoveHighlight: () -> Void
    var onChangeHighlightColor: ((ReaderAnnotation, HighlightColor) -> Void)? = nil
    var onChangeHighlightStyle: ((ReaderAnnotation, HighlightPresentationStyle) -> Void)? = nil
    var onRemoveSpecificHighlight: ((ReaderAnnotation) -> Void)? = nil
    let onListenFromHere: () -> Void
    var onOpenFullScreen: ((URL) -> Void)? = nil
    var tableData: MarkdownTableData? = nil
    var codeLanguage: String? = nil
    var articleRefererURL: URL? = nil
    var isDeviceOffline: Bool = false
    var paragraphStyleContext: ReaderParagraphStyleContext? = nil
    var extraTopSpacing: CGFloat = 0
    var extraBottomSpacing: CGFloat = 0

    @Environment(\.colorScheme) private var systemColorScheme

    private var theme: ReaderTheme { appearance.theme }
    private var fontSize: CGFloat { CGFloat(appearance.fontSize) }
    private var primaryAnnotation: ReaderAnnotation? { annotation ?? paragraphAnnotations.first }
    private var isDarkSurface: Bool {
        switch theme {
        case .dark, .carbon, .pureBlack:
            return true
        case .matchSystem:
            return systemColorScheme == .dark
        default:
            return false
        }
    }

    private var hasCurrentSearchMatch: Bool {
        activeOriginalSearchMatchRange != nil || activeTranslationSearchMatchRange != nil
    }

    private var firstNotedAnnotation: ReaderAnnotation? {
        paragraphAnnotations.first { !$0.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var translatedText: String {
        // Keep the visible translation attached to the spoken snapshot until this passage ends.
        if isAudioPlayingBlock, let spoken = audioTickState?.spokenText(on: .translation) { return spoken }
        if block.blockType != "code"
            && block.blockType != "table"
            && block.blockType != "formula"
            && block.blockType != "divider",
           let live = LiveTranslationCache.shared.slot(locatorID: block.locatorID, targetLanguage: targetLanguage).text {
            return live
        }
        return ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
    }

    private var showCenteredAudioPreview: Bool {
        isCenteredAudioPreview && isPlayingAudio
    }

    private var isInlineTextKitBlock: Bool {
        block.blockType == "paragraph"
            || block.blockType == "blockquote"
            || block.blockType == "quote"
            || block.blockType == "list_item"
    }

    private var blockBackgroundColor: Color {
        if isCitationFlash {
            return Color.accentColor.opacity(0.18)
        }
        if hasCurrentSearchMatch {
            return Color.orange.opacity(0.10)
        }
        if isAudioPlayingBlock {
            return isDarkSurface ? Color.white.opacity(0.12) : Color.black.opacity(0.07)
        }
        if showCenteredAudioPreview {
            return Color.primary.opacity(systemColorScheme == .dark ? 0.14 : 0.07)
        }
        if let primaryAnnotation, !isInlineTextKitBlock, primaryAnnotation.presentationStyle == .highlight {
            return primaryAnnotation.color.fillColor
        }
        return Color.clear
    }

    private var backgroundHorizontalOutset: CGFloat {
        showCenteredAudioPreview ? -12 : -6
    }

    private var backgroundVerticalOutset: CGFloat {
        showCenteredAudioPreview ? -10 : -4
    }

    private var blockParagraphRole: ReaderParagraphRole {
        switch block.blockType {
        case "blockquote", "quote": return .blockquote
        case "list_item": return .listItem
        case "heading": return .heading
        case "code": return .code
        default: return .prose
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CGFloat(ReaderTypographyMetrics.bilingualIntraBlockSpacing(fontSize: appearance.fontSize))) {
            primaryBlockBody

            if languageMode == .bilingual
                && block.blockType != "code"
                && block.blockType != "formula"
                && block.blockType != "divider"
                && block.blockType != "cover"
                && block.blockType != "image"
                && block.blockType != "video"
                && block.blockType != "tweet"
                && translatedText != block.plainText {
                let isListBlock = block.blockType == "list_item"
                let listIndentLevel = isListBlock ? min(max(0, (block.level ?? 1) - 1), 4) : 0
                let bilingualLeadingPadding: CGFloat = isListBlock
                    ? DesignTokens.Spacing.lg * CGFloat(listIndentLevel + 1)
                    : 0
                bilingualTranslationTrackView(translatedText: translatedText)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(theme.secondaryTextColor(for: systemColorScheme).opacity(0.30))
                            .frame(width: 2)
                    }
                    .padding(.leading, bilingualLeadingPadding)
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
                        Image(systemName: "speaker.wave.2")
                            .font(.caption.weight(.bold))
                        Text("Play from here")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                }
                .buttonStyle(.plain)
                .offset(y: -26)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
                .accessibilityLabel("Play from here")
            } else if let noted = firstNotedAnnotation {
                Button {
                    onEditNote(noted.highlightAnchor(articleDetectedLanguage: articleDetectedLanguage), noted.quotedText)
                } label: {
                    Image(systemName: "note.text")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(noted.color.tintColor)
                        .frame(minWidth: 44, minHeight: 44, alignment: .topTrailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .offset(x: 14, y: -4)
                .accessibilityLabel("Open note on this passage")
                .accessibilityIdentifier("reader_block_note_pin_\(block.locatorID)")
            }
        }
        .zIndex(showCenteredAudioPreview ? 5 : 0)
        .padding(.top, extraTopSpacing)
        .padding(.bottom, extraBottomSpacing)
    }

    @ViewBuilder
    private func bilingualTranslationTrackView(translatedText: String) -> some View {
        #if canImport(UIKit)
        if isInlineTextKitBlock {
            let isQuote = block.blockType == "blockquote" || block.blockType == "quote"
            let resolvedFont = isQuote
                ? (paragraphStyleContext?.italicFont ?? appearance.pairedBodyUIFont(size: fontSize, italic: true))
                : (paragraphStyleContext?.bodyFont ?? appearance.pairedBodyUIFont(size: fontSize, italic: false))
            makeTextKit2Paragraph(
                text: translatedText,
                font: resolvedFont,
                useSecondaryColor: false,
                useTranslationColor: true,
                richSpans: [],
                track: .translation,
                viewLanguage: targetLanguage.rawValue,
                isBilingualSecondaryTrack: true
            )
        } else {
            Text(bilingualTranslationAttributedString(translatedText))
                .foregroundStyle(theme.translationTextColor(for: systemColorScheme))
                .lineSpacing(appearance.opticalChineseLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        }
        #else
        Text(bilingualTranslationAttributedString(translatedText))
            .foregroundStyle(theme.translationTextColor(for: systemColorScheme))
            .lineSpacing(appearance.opticalChineseLineSpacing)
            .fixedSize(horizontal: false, vertical: true)
        #endif
    }

    private func highlightedAttributedString(
        _ text: String,
        track: HighlightTrack = .original
    ) -> AttributedString {
        var attr = AttributedString(text)
        if isAudioPlayingBlock, let audioTickState, audioTickState.matches(text: text, track: track) {
            let primary = (track == .translation && languageMode == .bilingual)
                ? theme.translationTextColor(for: systemColorScheme)
                : theme.primaryTextColor(for: systemColorScheme)
            let spokenRange = audioTickState.activeSpokenRange
            let wordRange = audioTickState.activeWordRange
                ?? SpokenTextProgress(text: text).wordRange(forSpokenRange: spokenRange)
            SpokenTextHighlighter.apply(
                to: &attr,
                sourceText: text,
                spokenRange: spokenRange,
                activeWordRange: wordRange,
                primaryColor: primary,
                dimmedColor: primary.opacity(0.36),
                activeWordBackgroundColor: Color(uiColor: .systemBlue).opacity(isDarkSurface ? 0.34 : 0.18)
            )
        }
        let matchRanges = track == .translation ? translationSearchMatchRanges : originalSearchMatchRanges
        let activeRange = track == .translation ? activeTranslationSearchMatchRange : activeOriginalSearchMatchRange
        if !matchRanges.isEmpty {
            let inactiveBG = Color.yellow.opacity(0.65)
            let activeBG = Color.orange
            for nsRange in matchRanges {
                guard let swiftRange = Range(nsRange, in: text),
                      let attrRange = Range(swiftRange, in: attr) else { continue }
                let isActive = activeRange == nsRange
                attr[attrRange].backgroundColor = isActive ? activeBG : inactiveBG
                attr[attrRange].foregroundColor = .black
            }
        }
        if let primaryAnnotation,
           primaryAnnotation.resolvedTrack(articleDetectedLanguage: articleDetectedLanguage) == track {
            if primaryAnnotation.presentationStyle == .underline {
                attr.swiftUI.underlineStyle = Text.LineStyle(pattern: .solid, color: primaryAnnotation.color.tintColor)
            } else if !primaryAnnotation.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                attr.swiftUI.underlineStyle = Text.LineStyle(pattern: .dot, color: primaryAnnotation.color.tintColor)
            }
        }
        return attr
    }

    private func bilingualTranslationAttributedString(_ text: String) -> AttributedString {
        var attr = highlightedAttributedString(text, track: .translation)
        appearance.applyPairedTranslationFonts(to: &attr, sourceText: text)
        return attr
    }

    private func headingAttributedString(_ text: String, level: Int, track: HighlightTrack) -> AttributedString {
        var attr = highlightedAttributedString(text, track: track)
        appearance.applyPairedHeadingFonts(to: &attr, sourceText: text, level: level, baseSize: fontSize)
        return attr
    }

    @ViewBuilder
    private var primaryBlockBody: some View {
        // If translation was unavailable at playback start, keep showing the audible original
        // in the single-track reader until this passage finishes, even if the translation arrives.
        let audibleOriginal = isAudioPlayingBlock ? audioTickState?.spokenText(on: .original) : nil
        let displayText = languageMode == .fullTranslation ? (audibleOriginal ?? translatedText) : block.plainText
        let showsTranslation = languageMode == .fullTranslation && audibleOriginal == nil && displayText != block.plainText
        let primaryTrack: HighlightTrack = showsTranslation ? .translation : .original
        let primaryViewLanguage = primaryTrack == .translation ? targetLanguage.rawValue : articleDetectedLanguage
        let effectiveSpans: [RichSpan] = primaryTrack == .original ? (block.richSpans ?? []) : []

        switch block.blockType {
        case "heading":
            Text(headingAttributedString(displayText, level: block.level ?? 2, track: primaryTrack))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .accessibilityAddTraits(.isHeader)

        case "blockquote", "quote":
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.65))
                    .frame(width: 3)
                #if canImport(UIKit)
                makeTextKit2Paragraph(
                    text: displayText,
                    font: paragraphStyleContext?.italicFont ?? appearance.pairedBodyUIFont(size: fontSize, italic: true),
                    useSecondaryColor: true,
                    richSpans: effectiveSpans,
                    track: primaryTrack,
                    viewLanguage: primaryViewLanguage
                )
                #else
                Text(highlightedAttributedString(displayText, track: primaryTrack))
                    .font(appearance.fontFamily.bodyFont(size: fontSize).italic())
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineSpacing(appearance.effectiveSwiftUILineSpacing(for: displayText))
                    .fixedSize(horizontal: false, vertical: true)
                #endif
            }
            .padding(.vertical, 4)

        case "code":
            VStack(alignment: .leading, spacing: 0) {
                if let codeLanguage, !codeLanguage.isEmpty {
                    Text(codeLanguage)
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .padding(.top, DesignTokens.Spacing.sm)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(highlightedAttributedString(block.plainText, track: .original))
                        .font(.footnote.monospaced())
                        .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                        .padding(DesignTokens.Spacing.md)
                }
            }
            .background(
                theme.secondarySurfaceColor(for: systemColorScheme),
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
            )

        case "table":
            ReaderTableBlockView(
                tableData: tableData ?? MarkdownBlockProjector.parseTableData(from: block.plainText),
                fallbackPlainText: block.plainText,
                theme: theme,
                systemColorScheme: systemColorScheme
            )

        case "formula":
            ReaderFormulaBlockView(
                formulaText: block.plainText,
                theme: theme,
                systemColorScheme: systemColorScheme
            )

        case "list_item":
            let indentLevel = max(0, (block.level ?? 1) - 1)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: "•")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .accessibilityHidden(true)
                #if canImport(UIKit)
                makeTextKit2Paragraph(
                    text: displayText,
                    font: paragraphStyleContext?.bodyFont ?? appearance.pairedBodyUIFont(size: fontSize),
                    useSecondaryColor: false,
                    richSpans: effectiveSpans,
                    track: primaryTrack,
                    viewLanguage: primaryViewLanguage
                )
                #else
                Text(highlightedAttributedString(displayText, track: primaryTrack))
                    .font(appearance.fontFamily.bodyFont(size: fontSize))
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .lineSpacing(appearance.effectiveSwiftUILineSpacing(for: displayText))
                    .fixedSize(horizontal: false, vertical: true)
                #endif
            }
            .padding(.leading, CGFloat(min(indentLevel, 4)) * DesignTokens.Spacing.lg)

        case "cover":
            EmptyView()

        case "divider":
            Divider()
                .padding(.vertical, 6)

        case "tweet":
            if let payload = EmbeddedTweetPayload.decode(from: block.mediaRef) {
                EmbeddedTweetCardView(
                    payload: payload,
                    translatedText: (languageMode != .original && translatedText != block.plainText)
                        ? translatedText
                        : nil,
                    showBilingual: languageMode == .bilingual && translatedText != block.plainText,
                    theme: theme,
                    isAudioPlayingBlock: isAudioPlayingBlock,
                    audioTickState: isAudioPlayingBlock ? audioTickState : nil,
                    onOpenFullScreen: onOpenFullScreen
                )
            }

        case "video":
            if let mediaRef = block.mediaRef, let videoURL = URL(string: mediaRef) {
                let resolvedPosterURL: URL? = InlineVideoPlaybackHandoffState.sanitizedPosterURL(
                    from: HeroVideoBlockMetadata.decode(from: block.plainText)?.posterURL
                ) ?? InlineVideoPlaybackHandoffState.sanitizedPosterURL(from: block.plainText)
                InlineVideoBlockView(
                    videoURL: videoURL,
                    posterURL: resolvedPosterURL,
                    refererURL: articleRefererURL,
                    surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme)
                )
            }

        case "image":
            VStack(alignment: .leading, spacing: 6) {
                if let mediaRef = block.mediaRef, let url = URL(string: mediaRef) {
                    NaturalFitRemoteImage(
                        url: url,
                        refererURL: articleRefererURL,
                        isDeviceOffline: isDeviceOffline,
                        cornerRadius: 10,
                        maxHeight: 460,
                        surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme),
                        onOpenFullScreen: onOpenFullScreen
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
            makeTextKit2Paragraph(
                text: displayText,
                font: paragraphStyleContext?.bodyFont ?? appearance.pairedBodyUIFont(size: fontSize),
                useSecondaryColor: false,
                richSpans: effectiveSpans,
                track: primaryTrack,
                viewLanguage: primaryViewLanguage
            )
            #else
            Text(highlightedAttributedString(displayText, track: primaryTrack))
                .font(appearance.fontFamily.bodyFont(size: fontSize))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .lineSpacing(appearance.effectiveSwiftUILineSpacing(for: displayText))
                .fixedSize(horizontal: false, vertical: true)
            #endif
        }
    }

    #if canImport(UIKit)
    @ViewBuilder
    private func makeTextKit2Paragraph(
        text: String,
        font: UIFont,
        useSecondaryColor: Bool,
        useTranslationColor: Bool = false,
        richSpans: [RichSpan] = [],
        track: HighlightTrack,
        viewLanguage: String,
        isBilingualSecondaryTrack: Bool = false
    ) -> some View {
        let hasCJK = ScriptFontRunDetector.containsCJK(text)
        let isTranslationScale = languageMode == .fullTranslation || isBilingualSecondaryTrack
        let effectiveCJKFont: UIFont? = {
            guard appearance.fontFamily.isLatinScript && hasCJK else { return nil }
            if let ctx = paragraphStyleContext {
                return isTranslationScale ? ctx.cjkTranslationFont : ctx.cjkBodyFont
            }
            return appearance.chineseBodyUIFont(size: fontSize, opticalScale: 0.95)
        }()
        let primaryUIColor: UIColor = if let ctx = paragraphStyleContext {
            useTranslationColor ? ctx.translationUIColor : (useSecondaryColor ? ctx.secondaryUIColor : ctx.primaryUIColor)
        } else {
            UIColor(useTranslationColor ? theme.translationTextColor(for: systemColorScheme) : (useSecondaryColor ? theme.secondaryTextColor(for: systemColorScheme) : theme.primaryTextColor(for: systemColorScheme)))
        }
        let dimmedUIColor: UIColor = if let ctx = paragraphStyleContext {
            useTranslationColor ? ctx.translationDimmedUIColor : (useSecondaryColor ? ctx.secondaryDimmedUIColor : ctx.primaryDimmedUIColor)
        } else {
            UIColor((useTranslationColor ? theme.translationTextColor(for: systemColorScheme) : (useSecondaryColor ? theme.secondaryTextColor(for: systemColorScheme) : theme.primaryTextColor(for: systemColorScheme))).opacity(0.36))
        }
        let userLineSpacing = CGFloat(appearance.lineSpacing)
        let trackAnnotations = paragraphAnnotations.isEmpty
            ? []
            : paragraphAnnotations.filter {
                $0.resolvedTrack(articleDetectedLanguage: articleDetectedLanguage) == track
            }
        let matchRanges = track == .translation ? translationSearchMatchRanges : originalSearchMatchRanges
        let activeMatchRange = track == .translation ? activeTranslationSearchMatchRange : activeOriginalSearchMatchRange

        StableParagraphTextKitHost(
            audioTickState: isAudioPlayingBlock ? audioTickState : nil,
            track: track,
            text: text,
            followsSpokenLine: followsSpokenLine
        ) { isNarrationTrack, spokenRange, activeWordRange, resolvedFollowsSpokenLine in
            TextKit2ParagraphView(
                text: text,
                font: font,
                cjkFont: effectiveCJKFont,
                lineSpacing: userLineSpacing,
                primaryColor: primaryUIColor,
                dimmedColor: dimmedUIColor,
                locatorID: block.locatorID,
                track: track,
                viewLanguage: viewLanguage,
                articleDetectedLanguage: articleDetectedLanguage,
                contentVersion: contentVersion,
                locatorAliases: locatorAliases,
                isDarkSurface: isDarkSurface,
                searchMatchRanges: matchRanges,
                activeSearchMatchRange: activeMatchRange,
                isNarrationTrack: isNarrationTrack,
                spokenRange: spokenRange,
                activeWordRange: activeWordRange,
                followsSpokenLine: resolvedFollowsSpokenLine,
                paragraphRole: blockParagraphRole,
                onHighlightSelection: { anchor, color, style in
                    onQuickHighlight(anchor, color, style)
                },
                onNoteSelection: { anchor, selected in
                    onEditNote(anchor, selected.isEmpty ? primaryAnnotation?.quotedText : selected)
                },
                onAskFolioSelection: { selected in
                    onAskFolio(selected.isEmpty ? primaryAnnotation?.quotedText : selected)
                },
                onCopyHighlight: onCopyText,
                onRemoveHighlight: onRemoveHighlight,
                onListenFromHere: onListenFromHere,
                paragraphAnnotations: trackAnnotations,
                richSpans: richSpans,
                onChangeHighlightColor: onChangeHighlightColor,
                onChangeHighlightStyle: onChangeHighlightStyle,
                onRemoveSpecificHighlight: onRemoveSpecificHighlight
            )
        }
    }
    #endif
}

#if canImport(UIKit)
/// Single-identity leaf wrapper around `TextKit2ParagraphView` that preserves the underlying
/// `UITextView` instance across `isAudioPlayingBlock` (`false <-> true`) transitions while
/// subscribing to `AudioPlaybackTickState` ONLY when `audioTickState` is non-nil.
private struct StableParagraphTextKitHost: View {
    let audioTickState: AudioPlaybackTickState?
    let track: HighlightTrack
    let text: String
    let followsSpokenLine: Bool
    let content: (
        _ isNarrationTrack: Bool,
        _ spokenRange: NSRange?,
        _ activeWordRange: NSRange?,
        _ followsSpokenLine: Bool
    ) -> TextKit2ParagraphView

    var body: some View {
        let isNarrationTrack = audioTickState?.matches(text: text, track: track) ?? false
        let spokenRange: NSRange? = isNarrationTrack ? audioTickState?.activeSpokenRange : nil
        let activeWordRange: NSRange? = {
            guard isNarrationTrack else { return nil }
            if let word = audioTickState?.activeWordRange, word.length > 0 {
                return word
            }
            guard let spokenRange, spokenRange.length > 0 else { return nil }
            return SpokenTextProgress(text: text).wordRange(forSpokenRange: spokenRange)
        }()
        content(
            isNarrationTrack,
            spokenRange,
            activeWordRange,
            audioTickState != nil ? followsSpokenLine : false
        )
    }
}
#endif

private struct ReaderTableBlockView: View {
    let tableData: MarkdownTableData?
    let fallbackPlainText: String
    let theme: ReaderTheme
    let systemColorScheme: ColorScheme

    @Environment(\.colorSchemeContrast) private var contrast

    private func columnAlignment(at index: Int, alignments: [String]) -> HorizontalAlignment {
        guard index < alignments.count else { return .leading }
        switch alignments[index] {
        case "center": return .center
        case "right": return .trailing
        default: return .leading
        }
    }

    private func textAlignment(at index: Int, alignments: [String]) -> TextAlignment {
        guard index < alignments.count else { return .leading }
        switch alignments[index] {
        case "center": return .center
        case "right": return .trailing
        default: return .leading
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        let borderWidth = contrast == .increased ? DesignTokens.Border.highContrast : DesignTokens.Border.hairline
        let borderColor = DesignTokens.Colors.hairlineBorder(for: systemColorScheme, contrast: contrast)

        ScrollView(.horizontal, showsIndicators: true) {
            if let tableData, !tableData.headers.isEmpty {
                let colCount = max(
                    tableData.headers.count,
                    tableData.rows.map(\.count).max() ?? 0
                )
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(0..<colCount, id: \.self) { colIdx in
                            let headerText = colIdx < tableData.headers.count ? tableData.headers[colIdx] : ""
                            Text(headerText)
                                .font(DesignTokens.Typography.footnote.weight(.semibold))
                                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                                .multilineTextAlignment(textAlignment(at: colIdx, alignments: tableData.alignments))
                                .frame(
                                    minWidth: 88,
                                    maxWidth: 260,
                                    alignment: Alignment(
                                        horizontal: columnAlignment(at: colIdx, alignments: tableData.alignments),
                                        vertical: .top
                                    )
                                )
                                .padding(.horizontal, DesignTokens.Spacing.md)
                                .padding(.vertical, DesignTokens.Spacing.sm)
                        }
                    }
                    .background(Color.primary.opacity(0.05))

                    Divider()
                        .gridCellUnsizedAxes(.horizontal)

                    ForEach(Array(tableData.rows.enumerated()), id: \.offset) { rowIndex, row in
                        GridRow {
                            ForEach(0..<colCount, id: \.self) { colIdx in
                                let cellText = colIdx < row.count ? row[colIdx] : ""
                                Text(cellText)
                                    .font(DesignTokens.Typography.footnote)
                                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                                    .multilineTextAlignment(textAlignment(at: colIdx, alignments: tableData.alignments))
                                    .frame(
                                        minWidth: 88,
                                        maxWidth: 260,
                                        alignment: Alignment(
                                            horizontal: columnAlignment(at: colIdx, alignments: tableData.alignments),
                                            vertical: .top
                                        )
                                    )
                                    .padding(.horizontal, DesignTokens.Spacing.md)
                                    .padding(.vertical, DesignTokens.Spacing.sm)
                            }
                        }
                        .background(rowIndex.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.025))

                        if rowIndex + 1 < tableData.rows.count {
                            Divider()
                                .gridCellUnsizedAxes(.horizontal)
                        }
                    }
                }
            } else {
                Text(fallbackPlainText)
                    .font(.footnote.monospaced())
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .padding(DesignTokens.Spacing.md)
            }
        }
        .background(theme.secondarySurfaceColor(for: systemColorScheme), in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(borderColor, lineWidth: borderWidth))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Data table")
    }
}

private struct ReaderFormulaBlockView: View {
    let formulaText: String
    let theme: ReaderTheme
    let systemColorScheme: ColorScheme

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        let borderWidth = contrast == .increased ? DesignTokens.Border.highContrast : DesignTokens.Border.hairline
        let borderColor = DesignTokens.Colors.hairlineBorder(for: systemColorScheme, contrast: contrast)

        ScrollView(.horizontal, showsIndicators: false) {
            Text(formulaText)
                .font(.callout.monospaced())
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)
        }
        .frame(maxWidth: .infinity)
        .background(theme.secondarySurfaceColor(for: systemColorScheme), in: shape)
        .overlay(shape.strokeBorder(borderColor, lineWidth: borderWidth))
        .accessibilityLabel("Mathematical formula: \(formulaText)")
    }
}

enum ReaderAnnotationMatcher {
    static func matchingAnnotation(
        in blockAnnotations: [ReaderAnnotation],
        anchor: HighlightAnchor? = nil,
        selectedQuote: String?
    ) -> ReaderAnnotation? {
        if let anchor, let start = anchor.utf16Start, let length = anchor.utf16Length, length > 0 {
            if let exact = blockAnnotations.first(where: {
                $0.track == anchor.track
                    && $0.utf16Start == start
                    && $0.utf16Length == length
            }) {
                return exact
            }
            return nil
        }
        guard let trimmed = selectedQuote?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return blockAnnotations.first
        }
        return blockAnnotations.first {
            $0.utf16Start == nil
                && $0.quotedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }
}

enum ReaderActiveSheet: Identifiable {
    case folio(selectedBlock: ContentBlock?, selectedQuote: String?, initialPrompt: String?)
    case audioPlayer, notebook, similar, editTags, appearance, relatedNotes
    case annotationEditor(block: ContentBlock, anchor: HighlightAnchor?, selectedQuote: String?)
    case safari(URL)

    var id: String {
        switch self {
        case .folio(let b, let q, let p): return "folio-\(b?.locatorID ?? "article")-\(q ?? "")-\(p ?? "")"
        case .audioPlayer: return "audioPlayer"
        case .notebook: return "notebook"
        case .similar: return "similar"
        case .editTags: return "editTags"
        case .appearance: return "appearance"
        case .relatedNotes: return "relatedNotes"
        case .annotationEditor(let b, let anchor, _):
            let offsetKey = anchor?.utf16Start.map(String.init) ?? "block"
            return "annotationEditor-\(b.locatorID)-\(offsetKey)"
        case .safari(let url): return "safari-\(url.absoluteString)"
        }
    }
}

struct ReaderToastState: Equatable {
    let icon: String
    let message: String
    let undoActionTitle: String?
    let undoKind: UndoKind?
    enum UndoKind: Equatable {
        case restoreState
        case restoreAnnotation(ReaderAnnotation)
        case removeSavedItem(String)
    }
}

/// Plain non-observed reference holder for 120Hz scroll geometry and deferred progress state so
/// scrolling never triggers full-view SwiftUI invalidation storms or mid-scroll GRDB writes.
final class ReaderScrollMetrics {
    var viewportHeight: CGFloat = 0
    var scrollOffsetY: CGFloat = 0
    var blockFrames: [String: ReaderBlockVerticalFrame] = [:]
    var visibleLocatorIDs: Set<String> = []
    var hasReportedVisibility: Bool = false
    var isDraggingScroll: Bool = false
    var isScrolling: Bool = false
    var isNearArticleEnd: Bool = false
    var centeredLocatorID: String?
    var activeLocatorID: String?
    var firstVisibleLocatorID: String?
    var pendingProgressBlock: ContentBlock?
    var lastPersistedProgressRatio: Double = -1
    var anchorCoordinator = ReaderScrollAnchorCoordinator()
    var anchorSettleTask: Task<Void, Never>?

    func resetForNewArticle() {
        anchorSettleTask?.cancel()
        anchorSettleTask = nil
        anchorCoordinator.resetForNewArticle()
        blockFrames.removeAll()
        visibleLocatorIDs.removeAll()
        hasReportedVisibility = false
        scrollOffsetY = 0
        isDraggingScroll = false
        isScrolling = false
        isNearArticleEnd = false
        centeredLocatorID = nil
        activeLocatorID = nil
        firstVisibleLocatorID = nil
        pendingProgressBlock = nil
        lastPersistedProgressRatio = -1
    }

    func currentReadingAnchorLocatorID(now: TimeInterval) -> String? {
        ReaderScrollAnchorCoordinator.resolveReadingAnchor(
            centeredLocatorID: centeredLocatorID,
            activeLocatorID: activeLocatorID,
            firstVisibleLocatorID: firstVisibleLocatorID,
            lockedAnchorLocatorID: anchorCoordinator.lockedAnchorLocatorID,
            isLockActive: anchorCoordinator.isLocked(now: now)
        )
    }

    func computeCenteredLocatorID() -> String? {
        guard viewportHeight > 0, !blockFrames.isEmpty else { return nil }
        let targetY = Double(viewportHeight) * 0.45
        let inViewport = blockFrames.filter { $0.value.midY > 0 && $0.value.midY < Double(viewportHeight) }
        let candidates = inViewport.isEmpty ? blockFrames : inViewport
        return candidates.min(by: { abs($0.value.midY - targetY) < abs($1.value.midY - targetY) })?.key
    }

    @MainActor
    func translationAnchorIndex(
        blocks: [ContentBlock],
        fallbackLocatorID: String?
    ) -> Int {
        let descriptors = blocks.map { block in
            TranslationViewportBlockDescriptor(
                locatorID: block.locatorID,
                isTranslatable: LiveTranslationCache.isTranslatableBlock(block),
                isTranslated: false
            )
        }
        return TranslationViewportPlanner.firstVisibleAnchorIndex(
            blocks: descriptors,
            frames: blockFrames,
            viewportHeight: Double(viewportHeight),
            isScrolledPastTop: scrollOffsetY >= 48,
            fallbackLocatorID: fallbackLocatorID
        )
    }

    @MainActor
    func hasVisibleUntranslatedProse(
        blocks: [ContentBlock],
        targetLanguage: SupportedLanguage,
        fallbackLocatorID: String?,
        cache: LiveTranslationCache = .shared
    ) -> Bool {
        let descriptors = blocks.map { block in
            TranslationViewportBlockDescriptor(
                locatorID: block.locatorID,
                isTranslatable: LiveTranslationCache.isTranslatableBlock(block),
                isTranslated: false
            )
        }
        let anchorIdx = TranslationViewportPlanner.firstVisibleAnchorIndex(
            blocks: descriptors,
            frames: blockFrames,
            viewportHeight: Double(viewportHeight),
            isScrolledPastTop: scrollOffsetY >= 48,
            fallbackLocatorID: fallbackLocatorID
        )
        let visibleIndices = TranslationViewportPlanner.visibleTranslatableIndices(
            blocks: descriptors,
            frames: blockFrames,
            viewportHeight: Double(viewportHeight),
            anchorIndex: anchorIdx
        )
        return visibleIndices.contains { idx in
            let block = blocks[idx]
            let isTranslated = cache.committedTranslatedText(for: block, targetLanguage: targetLanguage) != nil
                || ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage) != block.plainText
            return !isTranslated
        }
    }
}

struct ReaderUnavailableFallbackView: View {
    let theme: ReaderTheme
    let onOpenInSafari: () -> Void
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        ContentUnavailableView {
            Label("Reader View Unavailable", systemImage: "safari")
        } description: {
            Text("You can read the original page directly in Safari.")
        } actions: {
            HStack(spacing: 10) {
                Button(action: onOpenInSafari) {
                    Text("Open in Safari")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 18)
                        .frame(minHeight: 44)
                        .background(Color.primary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Button(action: onRetry) {
                    Text("Retry")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 44)
                        .background(theme.secondarySurfaceColor(for: systemColorScheme), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 24)
    }
}

/// Isolated `@Observable` state for the floating "Jump to Playing" pill and centered audio preview.
/// Updated ONLY on boolean/direction transitions so 120Hz scrolling in `ArticleReaderView` never
/// triggers full-view invalidations.
@MainActor
@Observable
final class ReaderAudioFollowOverlayState {
    var isScrolledAway: Bool = false
    var shouldShowJumpToPlaying: Bool = false
    var isActiveAudioAboveViewport: Bool = true

    func apply(_ snapshot: ReaderAudioViewportState) {
        if isScrolledAway != snapshot.isScrolledAway {
            isScrolledAway = snapshot.isScrolledAway
        }
        if shouldShowJumpToPlaying != snapshot.shouldShowJumpToPlaying {
            shouldShowJumpToPlaying = snapshot.shouldShowJumpToPlaying
        }
        if isActiveAudioAboveViewport != snapshot.isActiveBlockAboveViewport {
            isActiveAudioAboveViewport = snapshot.isActiveBlockAboveViewport
        }
    }

    func reset() {
        apply(.hidden)
    }
}

struct ReaderJumpToPlayingOverlay: View {
    let state: ReaderAudioFollowOverlayState
    let activeAudioLocatorID: String?
    let onJump: (String) -> Void

    var body: some View {
        if state.shouldShowJumpToPlaying, let activeID = activeAudioLocatorID {
            ReaderJumpToPlayingButton(isAboveViewportCenter: state.isActiveAudioAboveViewport) {
                onJump(activeID)
            }
        }
    }
}

struct ReaderJumpToPlayingButton: View {
    let isAboveViewportCenter: Bool
    let onJump: () -> Void

    var body: some View {
        Button(action: onJump) {
            HStack(spacing: 6) {
                Image(systemName: isAboveViewportCenter ? "arrow.up" : "arrow.down")
                    .font(.caption.weight(.bold))
                Text("Jump to Playing")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.readerPodGlassCapsule)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityLabel("Jump to playing paragraph")
        .accessibilityIdentifier("reader.audio.jumpToPlaying")
    }
}

/// Inline video block renderer (e.g. X Article embedded AmplifyVideo MP4s).
/// Layers `AVPlayerLayer` ABOVE the poster + theme-matched surface and reveals video only once
/// `AVPlayerLayer.isReadyForDisplay == true`, eliminating white flashes on scroll and autoplay.
struct InlineVideoBlockView: View {
    let videoURL: URL
    let posterURL: URL?
    var refererURL: URL? = nil
    let surfaceColor: Color
    var height: CGFloat = 220

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var queuePlayer: AVQueuePlayer?
    @State private var playerLooper: AVPlayerLooper?
    @State private var handoffState: InlineVideoPlaybackHandoffState
    @State private var isMuted: Bool = true

    init(videoURL: URL, posterURL: URL?, refererURL: URL? = nil, surfaceColor: Color, height: CGFloat = 220) {
        self.videoURL = videoURL; self.posterURL = posterURL; self.refererURL = refererURL
        self.surfaceColor = surfaceColor; self.height = height
        self._handoffState = State(initialValue: InlineVideoPlaybackHandoffState(activeVideoURL: videoURL))
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(surfaceColor).frame(height: height)
                if let posterURL {
                    FixedAspectImage(
                        url: posterURL,
                        refererURL: refererURL ?? ImageRefererPolicy.originReferer(forArticleURL: videoURL),
                        height: height, cornerRadius: 12, contentMode: .fill,
                        placeholder: { ZStack { surfaceColor; DelayedInlineImageProgress() } },
                        failure: { surfaceColor }
                    )
                }
                if let queuePlayer, handoffState.activeVideoURL == videoURL {
                    #if canImport(UIKit)
                    NativePlayerLayerView(player: queuePlayer, videoGravity: .resizeAspectFill) { isReady in
                        if handoffState.isLayerReadyForDisplay != isReady { handoffState.updateLayerReadyForDisplay(isReady, for: videoURL) }
                    }
                    .frame(height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .opacity(handoffState.showsVideoLayer ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: handoffState.showsVideoLayer)
                    #else
                    VideoPlayer(player: queuePlayer).frame(height: height)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    #endif
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onTapGesture { queuePlayer?.pause(); pauseReaderAudioIfPlaying(); handoffState.isShowingFullScreen = true }

            Button {
                isMuted.toggle()
                queuePlayer?.isMuted = isMuted
                if !isMuted { pauseReaderAudioIfPlaying() }
            } label: {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.black.opacity(0.62), in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(4)
            .accessibilityLabel(isMuted ? "Unmute video" : "Mute video")
        }
        .fullScreenCover(isPresented: $handoffState.isShowingFullScreen, onDismiss: {
            if handoffState.isVisible { pauseReaderAudioIfPlaying(); queuePlayer?.play() }
        }) { DirectVideoPlayerSheet(videoURL: videoURL, canonicalURL: refererURL) }
        .onAppear { handoffState.isVisible = true }
        .onDisappear { handoffState.isVisible = false; queuePlayer?.pause() }
        .onChange(of: videoURL) { _, newURL in if handoffState.prepareForVideoURL(newURL) { tearDownPlayer() } }
        .task(id: videoURL) {
            if handoffState.prepareForVideoURL(videoURL) { tearDownPlayer() }
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, handoffState.shouldAutoPlay else { return }
            await Self.waitForScrollIdleRunLoop()
            guard !Task.isCancelled, handoffState.shouldAutoPlay else { return }
            startAutoPlayIfNeeded()
        }
    }

    private func pauseReaderAudioIfPlaying() {
        if let audioPlayer = ReaderPodAppStore.current?.audioPlayer, audioPlayer.isPlaying { audioPlayer.pause() }
    }

    private static func waitForScrollIdleRunLoop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let mainLoop = CFRunLoopGetMain()
            CFRunLoopPerformBlock(mainLoop, CFRunLoopMode.defaultMode.rawValue) { continuation.resume() }
            CFRunLoopWakeUp(mainLoop)
        }
    }

    private func tearDownPlayer() {
        queuePlayer?.pause(); playerLooper?.disableLooping(); playerLooper = nil
        queuePlayer?.removeAllItems(); queuePlayer = nil; handoffState.markPlayerTornDown()
    }

    private func startAutoPlayIfNeeded() {
        pauseReaderAudioIfPlaying()
        if let existing = queuePlayer, handoffState.activeVideoURL == videoURL {
            existing.isMuted = isMuted
            existing.play()
            return
        }
        tearDownPlayer()
        let templateItem = AVPlayerItem(url: videoURL)
        let player = AVQueuePlayer()
        player.isMuted = isMuted
        let looper = AVPlayerLooper(player: player, templateItem: templateItem)
        queuePlayer = player
        playerLooper = looper
        handoffState.markPlayerAttached(for: videoURL, initiallyReady: false)
        player.play()
    }
}
