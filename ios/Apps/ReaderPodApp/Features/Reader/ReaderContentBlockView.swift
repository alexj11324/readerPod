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
    var paragraphAnnotations: [ReaderAnnotation] = []
    let isAudioPlayingBlock: Bool
    let isPlayingAudio: Bool
    let audioTickState: AudioPlaybackTickState?
    let isCenteredAudioPreview: Bool
    let searchQuery: String
    let isCurrentSearchMatch: Bool
    let isCitationFlash: Bool
    let onQuickHighlight: (HighlightColor, String?) -> Void
    let onEditNote: (String?) -> Void
    let onCopyText: () -> Void
    let onAskFolio: (String?) -> Void
    let onRemoveHighlight: () -> Void
    var onChangeHighlightColor: ((ReaderAnnotation, HighlightColor) -> Void)? = nil
    var onRemoveSpecificHighlight: ((ReaderAnnotation) -> Void)? = nil
    let onListenFromHere: () -> Void
    var onOpenFullScreen: ((URL) -> Void)? = nil
    var tableData: MarkdownTableData? = nil
    var codeLanguage: String? = nil
    var articleRefererURL: URL? = nil
    var isDeviceOffline: Bool = false

    @Environment(\.colorScheme) private var systemColorScheme

    private var theme: ReaderTheme { appearance.theme }
    private var fontSize: CGFloat { CGFloat(appearance.fontSize) }
    private var primaryAnnotation: ReaderAnnotation? { annotation ?? paragraphAnnotations.first }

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
        block.blockType == "paragraph"
            || block.blockType == "blockquote"
            || block.blockType == "quote"
            || block.blockType == "list_item"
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
        if let primaryAnnotation, !isInlineTextKitBlock {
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
                Text(bilingualTranslationAttributedString(translatedText))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineSpacing(appearance.opticalChineseLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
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
        if let primaryAnnotation, !primaryAnnotation.noteBody.isEmpty {
            attr.underlineStyle = .single
            #if canImport(UIKit)
            attr.underlineColor = UIColor(primaryAnnotation.color.tintColor)
            #endif
        }
        return attr
    }

    private func bilingualTranslationAttributedString(_ text: String) -> AttributedString {
        var attr = highlightedAttributedString(text)
        appearance.applyPairedTranslationFonts(to: &attr, sourceText: text)
        return attr
    }

    private func headingAttributedString(_ text: String, level: Int) -> AttributedString {
        var attr = highlightedAttributedString(text)
        appearance.applyPairedHeadingFonts(to: &attr, sourceText: text, level: level, baseSize: fontSize)
        return attr
    }

    @ViewBuilder
    private var primaryBlockBody: some View {
        let displayText = languageMode == .fullTranslation
            ? translatedText
            : block.plainText
        let effectiveSpans: [RichSpan] = languageMode != .fullTranslation ? (block.richSpans ?? []) : []

        switch block.blockType {
        case "heading":
            Text(headingAttributedString(displayText, level: block.level ?? 2))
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
                    richSpans: effectiveSpans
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
            VStack(alignment: .leading, spacing: 0) {
                if let codeLanguage, !codeLanguage.isEmpty {
                    Text(codeLanguage)
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .padding(.top, DesignTokens.Spacing.sm)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(highlightedAttributedString(block.plainText))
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
                Text("•")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .accessibilityHidden(true)
                #if canImport(UIKit)
                makeTextKit2Paragraph(
                    text: displayText,
                    font: appearance.pairedBodyUIFont(size: fontSize),
                    textColor: theme.primaryTextColor(for: systemColorScheme),
                    richSpans: effectiveSpans
                )
                #else
                Text(highlightedAttributedString(displayText))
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
                richSpans: effectiveSpans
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

    #if canImport(UIKit)
    private func makeTextKit2Paragraph(
        text: String,
        font: UIFont,
        textColor: Color,
        richSpans: [RichSpan] = []
    ) -> TextKit2ParagraphView {
        let resolvedNoteColor: UIColor? = {
            guard let primaryAnnotation, !primaryAnnotation.noteBody.isEmpty else { return nil }
            return UIColor(primaryAnnotation.color.tintColor)
        }()
        let hasCJK = ScriptFontRunDetector.containsCJK(text)
        let effectiveCJKFont: UIFont? = (appearance.fontFamily.isLatinScript && hasCJK)
            ? appearance.chineseBodyUIFont(size: fontSize, opticalScale: languageMode == .fullTranslation ? 0.90 : 0.92)
            : nil
        let effectiveLineSpacing = hasCJK
            ? appearance.opticalChineseLineSpacing
            : CGFloat(appearance.lineSpacing)
        return TextKit2ParagraphView(
            text: text,
            font: font,
            cjkFont: effectiveCJKFont,
            lineSpacing: effectiveLineSpacing,
            primaryColor: UIColor(textColor),
            dimmedColor: UIColor(textColor.opacity(0.36)),
            searchQuery: searchQuery,
            isCurrentSearchMatch: isCurrentSearchMatch,
            noteUnderlineColor: resolvedNoteColor,
            highlightedQuote: primaryAnnotation?.quotedText,
            highlightFillColor: primaryAnnotation.map { UIColor($0.color.fillColor) },
            isAudioPlayingBlock: isAudioPlayingBlock,
            audioTickState: audioTickState,
            onHighlightSelection: { selected, color in onQuickHighlight(color, selected) },
            onNoteSelection: { selected in onEditNote(selected.isEmpty ? primaryAnnotation?.quotedText : selected) },
            onAskFolioSelection: { selected in onAskFolio(selected.isEmpty ? primaryAnnotation?.quotedText : selected) },
            onCopyHighlight: onCopyText,
            onRemoveHighlight: onRemoveHighlight,
            onListenFromHere: onListenFromHere,
            paragraphAnnotations: paragraphAnnotations,
            richSpans: richSpans,
            onChangeHighlightColor: onChangeHighlightColor,
            onRemoveSpecificHighlight: onRemoveSpecificHighlight
        )
    }
    #endif
}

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
        selectedQuote: String?
    ) -> ReaderAnnotation? {
        guard let trimmed = selectedQuote?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return blockAnnotations.first
        }
        return blockAnnotations.first {
            $0.quotedText.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }
}

enum ReaderActiveSheet: Identifiable {
    case folio(selectedBlock: ContentBlock?, selectedQuote: String?, initialPrompt: String?)
    case audioPlayer, notebook, similar, editTags, appearance
    case annotationEditor(block: ContentBlock, selectedQuote: String?)
    case safari(URL)

    var id: String {
        switch self {
        case .folio(let b, let q, let p): return "folio-\(b?.locatorID ?? "article")-\(q ?? "")-\(p ?? "")"
        case .audioPlayer: return "audioPlayer"
        case .notebook: return "notebook"
        case .similar: return "similar"
        case .editTags: return "editTags"
        case .appearance: return "appearance"
        case .annotationEditor(let b, _): return "annotationEditor-\(b.locatorID)"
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
        targetLanguage: SupportedLanguage,
        fallbackLocatorID: String?
    ) -> Bool {
        let descriptors = LiveTranslationCache.shared.viewportDescriptors(
            for: blocks,
            targetLanguage: targetLanguage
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
    let displayBlocks: [ContentBlock]
    let targetLanguage: SupportedLanguage
    let isOfflineMode: Bool
    let theme: ReaderTheme
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        let isTranslating = LiveTranslationCache.shared.isTranslating(articleID: articleID, targetLanguage: targetLanguage)
        let hasCachedTranslations = displayBlocks.contains { block in
            LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage) != nil
                || ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage) != block.plainText
        }
        let isUnavailable = !isTranslating && !hasCachedTranslations
            && (LiveTranslationCache.shared.hasFailed(articleID: articleID, targetLanguage: targetLanguage) || isOfflineMode)
        if isUnavailable {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                Text("Translation unavailable")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                Spacer()
                Button(action: onRetry) {
                    Text("Retry")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBlue))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isOfflineMode)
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
