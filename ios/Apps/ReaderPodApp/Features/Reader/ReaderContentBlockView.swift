import AVKit
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if DEBUG && targetEnvironment(simulator)
private struct SignedReaderCopySizeWitness: ViewModifier {
    @Environment(\.dynamicTypeSize) private var size

    func body(content: Content) -> some View {
        if ProcessInfo.processInfo.arguments.contains("--reader-signed-copy-size-witness"),
           ReaderPodLoopbackSession.active != nil {
            content.accessibilityValue(Text(verbatim: size == .large ? "Reader size: large" :
                size == .accessibility5 ? "Reader size: accessibility5" : "Reader size: unexpected"))
        } else {
            content
        }
    }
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
    var textScope: ReaderTextScope = .current(articleID: "", contentVersion: 0)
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
    var originalSearchMatchRanges: [NSRange] = []
    var activeOriginalSearchMatchRange: NSRange? = nil
    var translationSearchMatchRanges: [NSRange] = []
    var activeTranslationSearchMatchRange: NSRange? = nil
    let isCitationFlash: Bool
    var allowsPassageEdits: Bool = true
    let onQuickHighlight: (HighlightAnchor, HighlightColor, HighlightPresentationStyle) -> Void
    let onEditNote: (HighlightAnchor?, String?) -> Void
    let onCopyText: () -> Void
    var onCopyCode: (() -> Void)? = nil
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
    var originalArticleURL: URL? = nil
    var isDeviceOffline: Bool = false

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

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

    private var richTranslation: ReaderStructuredTranslation.Rendered? {
        guard languageMode != .original else { return nil }
        return LiveTranslationCache.shared.structuredText(for: block, targetLanguage: targetLanguage, scope: textScope)
    }

    private func translatedSpans(for text: String) -> [RichSpan] {
        if let rendered = richTranslation, rendered.text.utf8.elementsEqual(text.utf8) { return rendered.spans }
        return ReaderInlineLinks.translated(from: block.plainText, to: text, spans: block.richSpans)
    }

    private var translatedText: String {
        if let live = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage, scope: textScope) {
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
            return Color.accentColor.opacity(0.10)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            primaryBlockBody

            if languageMode == .bilingual
                && block.blockType != "code"
                && block.blockType != "table"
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
                            .fill(Color.accentColor.opacity(0.45))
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
                        Image(systemName: "play.fill")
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
            } else if allowsPassageEdits, let noted = firstNotedAnnotation {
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
        .overlay(alignment: .leading) {
            if isAudioPlayingBlock {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor)
                    .frame(width: 3)
                    .offset(x: -8)
            }
        }
    }

    @ViewBuilder
    private func bilingualTranslationTrackView(translatedText: String) -> some View {
        #if canImport(UIKit)
        if isInlineTextKitBlock {
            makeTextKit2Paragraph(
                text: translatedText,
                font: appearance.pairedBodyUIFont(
                    size: fontSize,
                    italic: block.blockType == "blockquote" || block.blockType == "quote"
                ),
                textColor: theme.secondaryTextColor(for: systemColorScheme),
                richSpans: translatedSpans(for: translatedText),
                track: .translation,
                viewLanguage: targetLanguage.rawValue,
                isBilingualSecondaryTrack: true
            )
        } else {
            Text(bilingualTranslationAttributedString(translatedText))
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                .lineSpacing(appearance.opticalChineseLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        }
        #else
        Text(bilingualTranslationAttributedString(translatedText))
            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
            .lineSpacing(appearance.opticalChineseLineSpacing)
            .fixedSize(horizontal: false, vertical: true)
        #endif
    }

    private func highlightedAttributedString(
        _ text: String,
        track: HighlightTrack = .original
    ) -> AttributedString {
        var attr = ReaderInlineAttributedText.make(
            text, source: text, spans: track == .translation ? translatedSpans(for: text) : block.richSpans, translated: false
        )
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
        let isFullTranslated = languageMode == .fullTranslation && translatedText != block.plainText
        let displayText = languageMode == .fullTranslation
            ? translatedText
            : block.plainText
        let primaryTrack: HighlightTrack = isFullTranslated ? .translation : .original
        let primaryViewLanguage = primaryTrack == .translation ? targetLanguage.rawValue : articleDetectedLanguage
        let effectiveSpans: [RichSpan] = isFullTranslated
            ? translatedSpans(for: displayText)
            : block.richSpans ?? []

        switch block.blockType {
        case "heading":
            Text(headingAttributedString(displayText, level: block.level ?? 2, track: primaryTrack))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)

        case "blockquote", "quote":
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.65))
                    .frame(width: 3)
                #if canImport(UIKit)
                makeTextKit2Paragraph(
                    text: displayText,
                    font: appearance.pairedBodyUIFont(size: fontSize, italic: true),
                    textColor: theme.secondaryTextColor(for: systemColorScheme),
                    richSpans: effectiveSpans,
                    track: primaryTrack,
                    viewLanguage: primaryViewLanguage
                )
                #else
                Text(highlightedAttributedString(displayText, track: primaryTrack))
                    .font(appearance.fontFamily.bodyFont(size: fontSize).italic())
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineSpacing(CGFloat(appearance.lineSpacing))
                    .fixedSize(horizontal: false, vertical: true)
                #endif
            }
            .padding(.vertical, 4)

        case "code":
            VStack(alignment: .leading, spacing: 0) {
                if let onCopyCode {
                    let layout = dynamicTypeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                        : AnyLayout(HStackLayout(alignment: .center, spacing: DesignTokens.Spacing.sm))
                    layout {
                        if let codeLanguage, !codeLanguage.isEmpty {
                            Text(codeLanguage)
                                .font(DesignTokens.Typography.captionSemibold)
                                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        }
                        let copyButton = Button(action: onCopyCode) {
                            Label("Copy code", systemImage: "doc.on.doc")
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .accessibilityIdentifier("reader.code.copy")
                        #if DEBUG && targetEnvironment(simulator)
                        copyButton.modifier(SignedReaderCopySizeWitness())
                        #else
                        copyButton
                        #endif
                    }
                    .padding(.horizontal, DesignTokens.Spacing.md)
                } else if let codeLanguage, !codeLanguage.isEmpty {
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
                tableData: block.tableData ?? tableData ?? MarkdownBlockProjector.parseTableData(from: block.plainText),
                translation: richTranslation?.table,
                mode: languageMode,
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
                Text("•")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .accessibilityHidden(true)
                #if canImport(UIKit)
                makeTextKit2Paragraph(
                    text: displayText,
                    font: appearance.pairedBodyUIFont(size: fontSize),
                    textColor: theme.primaryTextColor(for: systemColorScheme),
                    richSpans: effectiveSpans,
                    track: primaryTrack,
                    viewLanguage: primaryViewLanguage
                )
                #else
                Text(highlightedAttributedString(displayText, track: primaryTrack))
                    .font(appearance.fontFamily.bodyFont(size: fontSize))
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .lineSpacing(CGFloat(appearance.lineSpacing))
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
                    onOpenFullScreen: onOpenFullScreen
                )
            }

        case "video":
            if let mediaRef = block.mediaRef, let videoURL = URL(string: mediaRef) {
                let resolvedPosterURL: URL? = HeroVideoBlockMetadata.decode(from: block.plainText)?
                    .posterURL
                    .flatMap(URL.init(string:))
                    ?? URL(string: block.plainText.trimmingCharacters(in: .whitespacesAndNewlines))
                InlineVideoBlockView(
                    videoURL: videoURL,
                    posterURL: resolvedPosterURL,
                    surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme)
                )
            }

        case "image":
            VStack(alignment: .leading, spacing: 6) {
                if let mediaRef = block.mediaRef, let url = URL(string: mediaRef) {
                    NaturalFitRemoteImage(
                        url: url,
                        refererURL: articleRefererURL,
                        originalArticleURL: originalArticleURL,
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
                font: appearance.pairedBodyUIFont(size: fontSize),
                textColor: theme.primaryTextColor(for: systemColorScheme),
                richSpans: effectiveSpans,
                track: primaryTrack,
                viewLanguage: primaryViewLanguage
            )
            #else
            Text(highlightedAttributedString(displayText, track: primaryTrack))
                .font(appearance.fontFamily.bodyFont(size: fontSize))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .lineSpacing(CGFloat(appearance.lineSpacing))
                .fixedSize(horizontal: false, vertical: true)
            #endif
        }
    }

    #if canImport(UIKit)
    private func makeTextKit2Paragraph(
        text: String,
        font: UIFont,
        textColor: Color,
        richSpans: [RichSpan] = [],
        track: HighlightTrack,
        viewLanguage: String,
        isBilingualSecondaryTrack: Bool = false
    ) -> TextKit2ParagraphView {
        let hasCJK = ScriptFontRunDetector.containsCJK(text)
        let effectiveCJKFont: UIFont? = (appearance.fontFamily.isLatinScript && hasCJK)
            ? appearance.chineseBodyUIFont(
                size: fontSize,
                opticalScale: (languageMode == .fullTranslation || isBilingualSecondaryTrack) ? 0.90 : 0.92
            )
            : nil
        let effectiveLineSpacing = hasCJK
            ? appearance.opticalChineseLineSpacing
            : CGFloat(appearance.lineSpacing)
        let trackAnnotations = paragraphAnnotations.filter {
            $0.resolvedTrack(articleDetectedLanguage: articleDetectedLanguage) == track
        }
        let matchRanges = track == .translation ? translationSearchMatchRanges : originalSearchMatchRanges
        let activeMatchRange = track == .translation ? activeTranslationSearchMatchRange : activeOriginalSearchMatchRange

        return TextKit2ParagraphView(
            text: text,
            font: font,
            cjkFont: effectiveCJKFont,
            lineSpacing: effectiveLineSpacing,
            primaryColor: UIColor(textColor),
            dimmedColor: UIColor(textColor.opacity(0.36)),
            locatorID: block.locatorID,
            track: track,
            viewLanguage: viewLanguage,
            articleDetectedLanguage: articleDetectedLanguage,
            contentVersion: contentVersion,
            locatorAliases: locatorAliases,
            isDarkSurface: isDarkSurface,
            searchMatchRanges: matchRanges,
            activeSearchMatchRange: activeMatchRange,
            isAudioPlayingBlock: isAudioPlayingBlock && !isBilingualSecondaryTrack,
            audioTickState: isBilingualSecondaryTrack ? nil : audioTickState,
            onHighlightSelection: allowsPassageEdits ? { anchor, color, style in
                onQuickHighlight(anchor, color, style)
            } : nil,
            onNoteSelection: allowsPassageEdits ? { anchor, selected in
                onEditNote(anchor, selected.isEmpty ? primaryAnnotation?.quotedText : selected)
            } : nil,
            onAskFolioSelection: { selected in
                onAskFolio(selected.isEmpty ? primaryAnnotation?.quotedText : selected)
            },
            onCopyHighlight: onCopyText,
            onRemoveHighlight: allowsPassageEdits ? onRemoveHighlight : nil,
            onListenFromHere: onListenFromHere,
            paragraphAnnotations: trackAnnotations,
            richSpans: richSpans,
            onChangeHighlightColor: allowsPassageEdits ? onChangeHighlightColor : nil,
            onChangeHighlightStyle: allowsPassageEdits ? onChangeHighlightStyle : nil,
            onRemoveSpecificHighlight: allowsPassageEdits ? onRemoveSpecificHighlight : nil
        )
    }
    #endif
}

private struct ReaderTableBlockView: View {
    // Grid must propose the same width when measuring and drawing wrapped
    // SwiftUI text. Flexible frame bounds inside a horizontal ScrollView let
    // the ideal pass measure one line, clipping later rows after layout.
    @ScaledMetric(relativeTo: .footnote) private var readableColumnWidth: CGFloat = 132

    private var columnWidth: CGFloat { min(max(readableColumnWidth, 100), 248) }
    let tableData: MarkdownTableData?
    let translation: MarkdownTableData?
    let mode: ReaderLanguageMode
    let fallbackPlainText: String
    let theme: ReaderTheme
    let systemColorScheme: ColorScheme

    @Environment(\.colorSchemeContrast) private var contrast

    private func formatted(_ text: String, _ spans: [RichSpan]) -> AttributedString {
        var rendered = ReaderInlineAttributedText.make(text, source: text, spans: spans, translated: false)
        let styles = spans.filter { $0.kind != "link" }
        let boundaries = Set(styles.flatMap { [$0.start, $0.end] }).sorted()
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            guard start >= 0, start < end, end <= text.utf16.count,
                  let range = Range(NSRange(location: start, length: end - start), in: rendered) else { continue }
            var intent: InlinePresentationIntent = []
            for span in styles where span.start <= start && span.end >= end {
                switch span.kind {
                case "bold": intent.insert(.stronglyEmphasized)
                case "italic": intent.insert(.emphasized)
                case "strike": intent.insert(.strikethrough)
                case "code": intent.insert(.code)
                default: break
                }
            }
            if !intent.isEmpty { rendered[range].inlinePresentationIntent = intent }
        }
        return rendered
    }

    private func cell(_ text: String, in source: MarkdownTableData, row: Int, column: Int) -> some View {
        let other: String? = {
            guard mode != .original, let translation, translation.headers.count == source.headers.count,
                  translation.rows.count == source.rows.count else { return nil }
            let cells = row == 0 ? translation.headers : translation.rows[row - 1]
            return cells.indices.contains(column) ? cells[column] : nil
        }()
        let alignment = columnAlignment(at: column, alignments: source.alignments)
        return VStack(alignment: alignment, spacing: DesignTokens.Spacing.xs) {
            if mode != .fullTranslation || other == nil {
                Text(formatted(text, source.spans(row: row, column: column)))
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let other, let translation, mode == .fullTranslation || !other.utf8.elementsEqual(text.utf8) {
                Text(formatted(other, translation.spans(row: row, column: column)))
                    .foregroundStyle(mode == .bilingual
                        ? theme.secondaryTextColor(for: systemColorScheme)
                        : theme.primaryTextColor(for: systemColorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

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
                            cell(headerText, in: tableData, row: 0, column: colIdx)
                                .accessibilityAddTraits(.isHeader)
                                .font(DesignTokens.Typography.footnote.weight(.semibold))
                                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                                .multilineTextAlignment(textAlignment(at: colIdx, alignments: tableData.alignments))
                                .frame(
                                    width: columnWidth,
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
                                cell(cellText, in: tableData, row: rowIndex + 1, column: colIdx)
                                    .font(DesignTokens.Typography.footnote)
                                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                                    .multilineTextAlignment(textAlignment(at: colIdx, alignments: tableData.alignments))
                                    .frame(
                                        width: columnWidth,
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
                .fixedSize(horizontal: false, vertical: true)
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
        .accessibilityIdentifier("reader.table")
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
    case audioPlayer, notebook, similar, editTags, appearance, articleIssue
    case annotationEditor(block: ContentBlock, anchor: HighlightAnchor?, selectedQuote: String?)
    case originalPDF(ReaderPodAppStore.OriginalPDFSelection)
    case safari(URL)

    var id: String {
        switch self {
        case .folio(let b, let q, let p): return "folio-\(b?.locatorID ?? "article")-\(q ?? "")-\(p ?? "")"
        case .audioPlayer: return "audioPlayer"
        case .notebook: return "notebook"
        case .similar: return "similar"
        case .editTags: return "editTags"
        case .appearance: return "appearance"
        case .articleIssue: return "articleIssue"
        case .annotationEditor(let b, let anchor, _):
            let offsetKey = anchor?.utf16Start.map(String.init) ?? "block"
            return "annotationEditor-\(b.locatorID)-\(offsetKey)"
        case .originalPDF(let selection): return "originalPDF-\(selection.edition.itemID)"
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

/// Plain non-observed reference holder for 120Hz scroll geometry so scrolling never triggers
/// full-view SwiftUI invalidation storms (only anchor locator ID changes invalidate).
final class ReaderScrollMetrics {
    var viewportHeight: CGFloat = 0
    var scrollOffsetY: CGFloat = 0
    var blockFrames: [String: ReaderBlockVerticalFrame] = [:]

    func centeredLocatorID() -> String? {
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
        scope: ReaderTextScope,
        targetLanguage: SupportedLanguage,
        fallbackLocatorID: String?
    ) -> Bool {
        let descriptors = LiveTranslationCache.shared.viewportDescriptors(
            for: blocks,
            targetLanguage: targetLanguage, scope: scope
        )
        let anchorIdx = TranslationViewportPlanner.firstVisibleAnchorIndex(
            blocks: descriptors,
            frames: blockFrames,
            viewportHeight: Double(viewportHeight),
            isScrolledPastTop: scrollOffsetY >= 48,
            fallbackLocatorID: fallbackLocatorID
        )
        return TranslationViewportPlanner.hasVisibleUntranslatedProse(
            blocks: descriptors,
            frames: blockFrames,
            viewportHeight: Double(viewportHeight),
            anchorIndex: anchorIdx
        )
    }
}

struct ReaderTranslationUnavailableBanner: View {
    let articleID: String
    let textScope: ReaderTextScope
    let displayBlocks: [ContentBlock]
    let targetLanguage: SupportedLanguage
    let isOfflineMode: Bool
    let theme: ReaderTheme
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        let isTranslating = LiveTranslationCache.shared.isTranslating(articleID: articleID, targetLanguage: targetLanguage)
        let hasCachedTranslations = displayBlocks.contains { block in
            LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage, scope: textScope) != nil
                || ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage) != block.plainText
        }
        let unconfirmed = LiveTranslationCache.shared.hasUnconfirmedTranslation(scope: textScope, target: targetLanguage)
        let failed = LiveTranslationCache.shared.hasFailed(articleID: articleID, targetLanguage: targetLanguage)
        let isUnavailable = !isTranslating && (unconfirmed || failed || (!hasCachedTranslations && isOfflineMode))
        if isUnavailable {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                Text(unconfirmed
                     ? "Some translations couldn’t be confirmed. Original text is shown."
                     : hasCachedTranslations ? "Some sections are still in the original language." : "Translation unavailable")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                Spacer()
                if !unconfirmed && !isOfflineMode {
                    Button(action: onRetry) {
                        Text("Retry")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBlue))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .background(theme.secondarySurfaceColor(for: systemColorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
            .readerPodGlassCapsule()
        }
        .buttonStyle(.plain)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityLabel("Jump to playing paragraph")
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
                    .frame(height: height)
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
