import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit

extension ReaderFontFamily {
    /// Returns the exact matching `UIFont` for TextKit 2 & SwiftUI prose rendering,
    /// pairing the selected Latin typeface with an explicit `UIFontDescriptor` cascade list
    /// so CJK glyphs and punctuation render in the user's chosen Chinese font (default: 思源宋体)
    /// rather than falling back to mismatched system PingFang SC.
    public func bodyUIFont(
        size: CGFloat,
        italic: Bool = false,
        chineseFont: ReaderChineseFontFamily = .notoSerifSC,
        cjkOpticalScale: CGFloat = 0.92
    ) -> UIFont {
        let base = resolvedBaseUIFont(size: size, bold: false)
        let styled: UIFont
        if italic, let italicDesc = base.fontDescriptor.withSymbolicTraits(.traitItalic) {
            styled = UIFont(descriptor: italicDesc, size: size)
        } else {
            styled = base
        }
        let cascaded = applyCJKCascade(
            to: styled,
            latinSize: size,
            bold: false,
            chineseFont: chineseFont,
            cjkOpticalScale: cjkOpticalScale
        )
        return UIFontMetrics(forTextStyle: .body).scaledFont(for: cascaded)
    }

    /// Returns a paired bold title/heading `UIFont` cascading Latin -> Chinese script font.
    public func titleUIFont(
        size: CGFloat,
        chineseFont: ReaderChineseFontFamily = .notoSerifSC,
        cjkOpticalScale: CGFloat = 0.94
    ) -> UIFont {
        let base = resolvedBaseUIFont(size: size, bold: true)
        let cascaded = applyCJKCascade(
            to: base,
            latinSize: size,
            bold: true,
            chineseFont: chineseFont,
            cjkOpticalScale: cjkOpticalScale
        )
        return UIFontMetrics(forTextStyle: .title2).scaledFont(for: cascaded)
    }

    private func resolvedBaseUIFont(size: CGFloat, bold: Bool) -> UIFont {
        switch self {
        case .newsreader:
            let name = bold ? "NewsreaderRoman-Bold" : "Newsreader16pt-Regular"
            return UIFont(name: name, size: size)
                ?? UIFont(name: bold ? "Charter-Bold" : "Charter-Roman", size: size)
                ?? UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        case .literata:
            let name = bold ? "Literata-Regular_Bold" : "Literata-Regular"
            return UIFont(name: name, size: size)
                ?? UIFont(name: bold ? "Charter-Bold" : "Charter-Roman", size: size)
                ?? UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        case .sourceSerif4:
            let name = bold ? "SourceSerif4Roman-Bold" : "SourceSerif4Roman-Regular"
            return UIFont(name: name, size: size)
                ?? UIFont(name: bold ? "Charter-Bold" : "Charter-Roman", size: size)
                ?? UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        case .charter:
            return UIFont(name: bold ? "Charter-Bold" : "Charter-Roman", size: size)
                ?? UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        case .newYork:
            let sys = UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
            if let desc = sys.fontDescriptor.withDesign(.serif) {
                return UIFont(descriptor: desc, size: size)
            }
            return sys
        case .inter:
            let name = bold ? "Inter-Regular_Bold" : "Inter-Regular"
            return UIFont(name: name, size: size) ?? UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        case .sfPro:
            return UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        case .avenirNext:
            let name = bold ? "AvenirNext-DemiBold" : "AvenirNext-Regular"
            return UIFont(name: name, size: size) ?? UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        case .atkinson:
            let name = bold ? "AtkinsonHyperlegible-Bold" : "AtkinsonHyperlegible-Regular"
            return UIFont(name: name, size: size) ?? UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        case .mono:
            return UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular)
        case .lxgwWenKai:
            return UIFont(name: "LXGWWenKaiTC-Regular", size: size) ?? UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .notoSerifSC:
            let name = bold ? "NotoSerifSC-Bold" : "NotoSerifSC-Regular"
            return UIFont(name: name, size: size) ?? UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .zhuqueFangsong:
            return UIFont(name: "ZhuqueFangsong-Regular", size: size) ?? UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .pingFang:
            let name = bold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
            return UIFont(name: name, size: size) ?? UIFont.systemFont(ofSize: size)
        case .shipporiMincho:
            return UIFont(name: "ShipporiMincho-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .gowunBatang:
            return UIFont(name: "GowunBatang-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .ebGaramond:
            let name = bold ? "EBGaramond-Bold" : "EBGaramond-Regular"
            return UIFont(name: name, size: size)
                ?? UIFont(name: bold ? "Charter-Bold" : "Charter-Roman", size: size)
                ?? UIFont.systemFont(ofSize: size)
        case .vollkorn:
            let name = bold ? "VollkornRoman-Bold" : "Vollkorn-Regular"
            return UIFont(name: name, size: size)
                ?? UIFont(name: bold ? "Charter-Bold" : "Charter-Roman", size: size)
                ?? UIFont.systemFont(ofSize: size)
        }
    }

    private func applyCJKCascade(
        to baseFont: UIFont,
        latinSize: CGFloat,
        bold: Bool,
        chineseFont: ReaderChineseFontFamily,
        cjkOpticalScale: CGFloat
    ) -> UIFont {
        guard isLatinScript else { return baseFont }
        let cjkSize = max(12, (latinSize * cjkOpticalScale * 2).rounded() / 2)
        let zhName = bold ? chineseFont.boldPostScriptName : chineseFont.regularPostScriptName
        var cascadeDescriptors: [UIFontDescriptor] = [
            UIFontDescriptor(name: zhName, size: cjkSize),
            UIFontDescriptor(name: "ShipporiMincho-Regular", size: cjkSize),
            UIFontDescriptor(name: "GowunBatang-Regular", size: cjkSize)
        ]
        if let existing = baseFont.fontDescriptor.object(forKey: .cascadeList) as? [UIFontDescriptor] {
            cascadeDescriptors.append(contentsOf: existing)
        }
        let descriptor = baseFont.fontDescriptor.addingAttributes([
            .cascadeList: cascadeDescriptors
        ])
        return UIFont(descriptor: descriptor, size: latinSize)
    }
}

extension ReaderAppearanceSettings {
    public func pairedBodyUIFont(size: CGFloat? = nil, italic: Bool = false) -> UIFont {
        let resolvedSize = size ?? CGFloat(fontSize)
        return fontFamily.bodyUIFont(
            size: resolvedSize,
            italic: italic,
            chineseFont: chineseFontFamily,
            cjkOpticalScale: 0.92
        )
    }

    /// Explicit Chinese `UIFont` scaled for Dynamic Type & optical CJK balance so TextKit 2
    /// renders CJK runs in the exact bundled typeface (`NotoSerifSC-Regular`, `LXGWWenKaiTC-Regular`, etc.).
    public func chineseBodyUIFont(
        size: CGFloat? = nil,
        bold: Bool = false,
        opticalScale: CGFloat = 0.92
    ) -> UIFont {
        let baseSize = size ?? CGFloat(fontSize)
        let cjkSize = max(12.5, (baseSize * opticalScale * 2).rounded() / 2)
        let psName = bold ? chineseFontFamily.boldPostScriptName : chineseFontFamily.regularPostScriptName
        let raw = UIFont(name: psName, size: cjkSize)
            ?? UIFont(name: chineseFontFamily.regularPostScriptName, size: cjkSize)
            ?? UIFont.systemFont(ofSize: cjkSize, weight: bold ? .semibold : .regular)
        return UIFontMetrics(forTextStyle: .body).scaledFont(for: raw)
    }

    /// Optically balanced mixed Latin+Chinese font for bilingual translation blocks
    /// (Latin nouns stay in the chosen Latin font; Chinese prose & punctuation render in `chineseFontFamily`).
    public func pairedTranslationUIFont(size: CGFloat? = nil) -> UIFont {
        let baseSize = size ?? CGFloat(fontSize)
        let latinTranslationSize = max(14, baseSize - 0.5)
        let cjkRatio = opticalChineseBodySize / max(1, latinTranslationSize)
        return fontFamily.bodyUIFont(
            size: latinTranslationSize,
            italic: false,
            chineseFont: chineseFontFamily,
            cjkOpticalScale: min(0.95, max(0.84, cjkRatio))
        )
    }

    public func pairedBodyFont(size: CGFloat? = nil) -> Font {
        Font(pairedBodyUIFont(size: size))
    }

    public func pairedTranslationFont(size: CGFloat? = nil) -> Font {
        Font(pairedTranslationUIFont(size: size))
    }

    public func pairedTitleFont(size: CGFloat) -> Font {
        Font(fontFamily.titleUIFont(size: size, chineseFont: chineseFontFamily))
    }

    public func pairedHeadingFont(level: Int, baseSize: CGFloat) -> Font {
        let multiplier: CGFloat
        switch level {
        case 1: multiplier = 1.42
        case 2: multiplier = 1.22
        default: multiplier = 1.10
        }
        return pairedTitleFont(size: baseSize * multiplier)
    }
}

/// Pure TextKit 2 (`UITextView(usingTextLayoutManager: true)`) prose paragraph renderer.
///
/// Architectural guarantees:
/// 1. **Zero TextKit 1 Fallback**: Never accesses `.layoutManager` or legacy glyph APIs;
///    measures layout strictly through `NSTextLayoutManager.ensureLayout(for:)` and
///    `usageBoundsForTextContainer`.
/// 2. **Physical Zero Reflow**: Word-by-word TTS highlighting updates only `.foregroundColor`
///    in `textStorage` without altering font metrics, line spacing, or geometry.
/// 3. **Native iOS Text Selection**: Enables real iOS prose selection (Copy, Look Up, Translate)
///    inside `ScrollView` without conflicting with vertical scrolling (`isScrollEnabled = false`).
/// 4. **Multi-Highlight & 4-Color Palette**: Renders multiple independently colored highlights
///    (`Yellow`, `Blue`, `Green`, `Pink`) within the same paragraph via per-range TextKit 2 geometry.
/// 5. **Leaf-Only Observation**: Subscribes to `audioTickState?.activeSpokenRange` only when
///    this paragraph is actively being spoken.
struct TextKit2ParagraphView: UIViewRepresentable {
    struct ResolvedHighlight: Equatable {
        let annotation: ReaderAnnotation?
        let quote: String
        let range: NSRange
        let color: HighlightColor
        let fillColor: UIColor?
        let underlineColor: UIColor?
    }

    let text: String
    let font: UIFont
    var cjkFont: UIFont? = nil
    let lineSpacing: CGFloat
    let primaryColor: UIColor
    let dimmedColor: UIColor
    let searchQuery: String
    var isCurrentSearchMatch: Bool = false
    let noteUnderlineColor: UIColor?
    var highlightedQuote: String? = nil
    var highlightFillColor: UIColor? = nil
    let isAudioPlayingBlock: Bool
    let audioTickState: AudioPlaybackTickState?
    var onHighlightSelection: ((String, HighlightColor) -> Void)? = nil
    var onNoteSelection: ((String) -> Void)? = nil
    var onAskFolioSelection: ((String) -> Void)? = nil
    var onCopyHighlight: (() -> Void)? = nil
    var onRemoveHighlight: (() -> Void)? = nil
    var onListenFromHere: (() -> Void)? = nil
    var onTap: (() -> Void)? = nil
    var paragraphAnnotations: [ReaderAnnotation] = []
    var richSpans: [RichSpan] = []
    var onChangeHighlightColor: ((ReaderAnnotation, HighlightColor) -> Void)? = nil
    var onRemoveSpecificHighlight: ((ReaderAnnotation) -> Void)? = nil

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
        struct HighlightHitRegion {
            let annotation: ReaderAnnotation?
            let quote: String
            let path: CGPath
        }

        var lastBaseSignature: Int = 0
        var lastSpokenRange: NSRange?
        var lastResolvedHighlights: [ResolvedHighlight] = []
        var lastLineSpacing: CGFloat = 0
        var lastHighlightedQuote: String?
        var highlightLayers: [CAShapeLayer] = []
        var highlightHitRegions: [HighlightHitRegion] = []
        var activeTappedAnnotation: ReaderAnnotation?
        var activeTappedQuote: String?
        var editMenuInteraction: UIEditMenuInteraction?
        var onHighlightSelection: ((String, HighlightColor) -> Void)?
        var onNoteSelection: ((String) -> Void)?
        var onAskFolioSelection: ((String) -> Void)?
        var onCopyHighlight: (() -> Void)?
        var onRemoveHighlight: (() -> Void)?
        var onChangeHighlightColor: ((ReaderAnnotation, HighlightColor) -> Void)?
        var onRemoveSpecificHighlight: ((ReaderAnnotation) -> Void)?
        var onListenFromHere: (() -> Void)?
        var onTap: (() -> Void)?

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let textView = recognizer.view as? UITextView,
                  textView.selectedRange.length == 0 else {
                return
            }
            if !highlightHitRegions.isEmpty, let interaction = editMenuInteraction {
                let point = recognizer.location(in: textView)
                if let hit = highlightHitRegions.reversed().first(where: { $0.path.contains(point) }) {
                    activeTappedAnnotation = hit.annotation
                    activeTappedQuote = hit.quote
                    let config = UIEditMenuConfiguration(identifier: "readerpod.highlightMenu", sourcePoint: point)
                    interaction.presentEditMenu(with: config)
                    return
                }
            }
            onTap?()
        }

        nonisolated func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            menuFor configuration: UIEditMenuConfiguration,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            MainActor.assumeIsolated {
                let tappedAnnotation = activeTappedAnnotation
                let quote = activeTappedQuote ?? tappedAnnotation?.quotedText ?? lastHighlightedQuote ?? ""
                var actions: [UIMenuElement] = []

                if let onNote = onNoteSelection {
                    actions.append(UIAction(title: "Note", image: UIImage(systemName: "square.and.pencil")) { _ in
                        onNote(quote)
                    })
                }

                if onChangeHighlightColor != nil || onHighlightSelection != nil {
                    let colorActions = HighlightColor.allCases.map { color -> UIAction in
                        let swatch = UIImage(systemName: "circle.fill")?
                            .withTintColor(UIColor(color.tintColor), renderingMode: .alwaysOriginal)
                        let isSelected = tappedAnnotation?.color == color
                        return UIAction(
                            title: color.label,
                            image: swatch,
                            state: isSelected ? .on : .off
                        ) { _ in
                            HighlightColorPreference.lastSelected = color
                            if let tappedAnnotation, let onChange = self.onChangeHighlightColor {
                                onChange(tappedAnnotation, color)
                            } else if let onHighlight = self.onHighlightSelection, !quote.isEmpty {
                                onHighlight(quote, color)
                            }
                        }
                    }
                    actions.append(
                        UIMenu(
                            title: "Color",
                            image: UIImage(systemName: "paintpalette"),
                            children: colorActions
                        )
                    )
                }

                if onCopyHighlight != nil || !quote.isEmpty {
                    actions.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in
                        if !quote.isEmpty {
                            UIPasteboard.general.string = quote
                            ClipboardLinkPromptModifier.markInternalCopyHandled()
                        } else {
                            self.onCopyHighlight?()
                        }
                    })
                }

                if let onAsk = onAskFolioSelection {
                    actions.append(UIAction(title: "Ask", image: UIImage(systemName: "bubble.left")) { _ in
                        onAsk(quote)
                    })
                }

                if onRemoveSpecificHighlight != nil || onRemoveHighlight != nil {
                    actions.append(
                        UIAction(title: "Remove", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                            if let tappedAnnotation, let onRemoveSpecific = self.onRemoveSpecificHighlight {
                                onRemoveSpecific(tappedAnnotation)
                            } else if let tappedAnnotation, let store = ReaderPodAppStore.current {
                                store.deleteAnnotation(id: tappedAnnotation.id)
                            } else {
                                self.onRemoveHighlight?()
                            }
                        }
                    )
                }

                return UIMenu(children: actions)
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0,
                  let text = textView.text,
                  let swiftRange = Range(range, in: text) else {
                return UIMenu(children: suggestedActions)
            }
            let selected = String(text[swiftRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else {
                return UIMenu(children: suggestedActions)
            }

            var customActions: [UIMenuElement] = []
            if let onHighlight = onHighlightSelection {
                let defaultColor = HighlightColorPreference.lastSelected
                let quickHighlight = UIAction(
                    title: "Highlight",
                    image: UIImage(systemName: "highlighter")
                ) { [weak textView] _ in
                    onHighlight(selected, defaultColor)
                    textView?.selectedTextRange = nil
                }
                customActions.append(quickHighlight)

                let colorActions = HighlightColor.allCases.map { color -> UIAction in
                    let swatch = UIImage(systemName: "circle.fill")?
                        .withTintColor(UIColor(color.tintColor), renderingMode: .alwaysOriginal)
                    return UIAction(
                        title: color.label,
                        image: swatch,
                        state: color == defaultColor ? .on : .off
                    ) { [weak textView] _ in
                        HighlightColorPreference.lastSelected = color
                        onHighlight(selected, color)
                        textView?.selectedTextRange = nil
                    }
                }
                customActions.append(
                    UIMenu(
                        title: "Highlight Color",
                        image: UIImage(systemName: "paintpalette"),
                        children: colorActions
                    )
                )
            }
            if let onNote = onNoteSelection {
                customActions.append(
                    UIAction(
                        title: "Note",
                        image: UIImage(systemName: "square.and.pencil")
                    ) { [weak textView] _ in
                        onNote(selected)
                        textView?.selectedTextRange = nil
                    }
                )
            }
            if let onAsk = onAskFolioSelection {
                customActions.append(
                    UIAction(
                        title: "Ask",
                        image: UIImage(systemName: "bubble.left")
                    ) { [weak textView] _ in
                        onAsk(selected)
                        textView?.selectedTextRange = nil
                    }
                )
            }
            if let onListen = onListenFromHere {
                customActions.append(
                    UIAction(
                        title: "Play from here",
                        image: UIImage(systemName: "play.fill")
                    ) { [weak textView] _ in
                        onListen()
                        textView?.selectedTextRange = nil
                    }
                )
            }

            // Replace UIKit's 1-item `.standardEdit` horizontal strip (which renders as a weirdly centered
            // tall "Copy" block in read-only UITextViews on iOS 26) with a clean vertical Copy row.
            let copyAction = UIAction(
                title: "Copy",
                image: UIImage(systemName: "doc.on.doc")
            ) { [weak textView] _ in
                UIPasteboard.general.string = selected
                ClipboardLinkPromptModifier.markInternalCopyHandled()
                textView?.selectedTextRange = nil
            }
            let filteredSuggested = suggestedActions.filter { element in
                guard let menu = element as? UIMenu else { return true }
                return menu.identifier != .standardEdit
            }
            let primarySection = UIMenu(title: "", options: .displayInline, children: customActions)
            let editSection = UIMenu(title: "", options: .displayInline, children: [copyAction])
            return UIMenu(children: [primarySection, editSection] + filteredSuggested)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UITextView {
        // Explicit TextKit 2 opt-in — never touch `.layoutManager` to prevent TextKit 1 fallback.
        let textView = UITextView(usingTextLayoutManager: true)
        textView.delegate = context.coordinator
        textView.isEditable = false
        textView.isScrollEnabled = false
        textView.isSelectable = true
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.adjustsFontForContentSizeCategory = true
        textView.linkTextAttributes = [
            .foregroundColor: UIColor.tintColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.required, for: .vertical)
        let editInteraction = UIEditMenuInteraction(delegate: context.coordinator)
        textView.addInteraction(editInteraction)
        context.coordinator.editMenuInteraction = editInteraction
        let tapGesture = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tapGesture.cancelsTouchesInView = false
        tapGesture.delegate = context.coordinator
        textView.addGestureRecognizer(tapGesture)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.onHighlightSelection = onHighlightSelection
        context.coordinator.onNoteSelection = onNoteSelection
        context.coordinator.onAskFolioSelection = onAskFolioSelection
        context.coordinator.onCopyHighlight = onCopyHighlight
        context.coordinator.onRemoveHighlight = onRemoveHighlight
        context.coordinator.onChangeHighlightColor = onChangeHighlightColor
        context.coordinator.onRemoveSpecificHighlight = onRemoveSpecificHighlight
        context.coordinator.onListenFromHere = onListenFromHere
        context.coordinator.onTap = onTap
        context.coordinator.lastHighlightedQuote = highlightedQuote

        let effectiveAnnotations = resolvedAnnotationsForParagraph()
        let spokenRange: NSRange? = isAudioPlayingBlock ? audioTickState?.activeSpokenRange : nil

        var hasher = Hasher()
        hasher.combine(text)
        hasher.combine(font.fontName)
        hasher.combine(font.pointSize)
        hasher.combine(cjkFont?.fontName)
        hasher.combine(cjkFont?.pointSize)
        hasher.combine(lineSpacing)
        hasher.combine(primaryColor)
        hasher.combine(dimmedColor)
        hasher.combine(searchQuery)
        hasher.combine(isCurrentSearchMatch)
        hasher.combine(noteUnderlineColor)
        hasher.combine(highlightedQuote)
        hasher.combine(highlightFillColor)
        hasher.combine(isAudioPlayingBlock)
        for span in richSpans {
            hasher.combine(span.start)
            hasher.combine(span.end)
            hasher.combine(span.kind)
            hasher.combine(span.href)
        }
        for ann in effectiveAnnotations {
            hasher.combine(ann.id)
            hasher.combine(ann.quotedText)
            hasher.combine(ann.noteBody)
            hasher.combine(ann.color.rawValue)
        }
        let baseSignature = hasher.finalize()

        if context.coordinator.lastBaseSignature != baseSignature {
            let savedSelection: NSRange? = (textView.text == text && textView.selectedRange.location != NSNotFound)
                ? textView.selectedRange
                : nil

            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = lineSpacing
            paragraphStyle.lineBreakMode = .byWordWrapping

            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: isAudioPlayingBlock ? dimmedColor : primaryColor,
                .paragraphStyle: paragraphStyle
            ]

            let attributed = NSMutableAttributedString(string: text, attributes: attributes)
            if let cjkFont {
                for range in ScriptFontRunDetector.cjkCharacterRanges(in: text) {
                    attributed.addAttribute(.font, value: cjkFont, range: NSRange(range, in: text))
                }
            }
            if !richSpans.isEmpty {
                applyRichSpans(to: attributed, baseFont: font)
            }
            let resolvedHighlights = resolveHighlights(in: attributed.string, annotations: effectiveAnnotations)
            applyInlineHighlights(to: attributed, highlights: resolvedHighlights)
            if isAudioPlayingBlock {
                applySpokenColors(
                    to: attributed,
                    spokenRange: spokenRange,
                    primaryColor: primaryColor,
                    dimmedColor: dimmedColor
                )
            }
            applySearchHighlights(to: attributed, query: searchQuery)
            textView.attributedText = attributed
            if let savedSelection {
                let maxLength = attributed.length
                let clampedLoc = min(savedSelection.location, maxLength)
                let clampedLen = min(savedSelection.length, max(0, maxLength - clampedLoc))
                textView.selectedRange = NSRange(location: clampedLoc, length: clampedLen)
            }
            context.coordinator.lastBaseSignature = baseSignature
            context.coordinator.lastSpokenRange = spokenRange
            context.coordinator.lastResolvedHighlights = resolvedHighlights
            context.coordinator.lastLineSpacing = lineSpacing
            updateSeamlessHighlightLayers(
                on: textView,
                coordinator: context.coordinator,
                highlights: resolvedHighlights,
                lineSpacing: lineSpacing
            )
            return
        }

        // Fast path: Only the spoken word range changed -> mutate foregroundColor in-place
        // on NSTextStorage without touching font/paragraph metrics (0 layout reflow).
        // Skip while the user has an active text selection so handles are not dismissed.
        if isAudioPlayingBlock && context.coordinator.lastSpokenRange != spokenRange && textView.selectedRange.length == 0 {
            let storage = textView.textStorage
            storage.beginEditing()
            applySpokenColors(
                to: storage,
                spokenRange: spokenRange,
                primaryColor: primaryColor,
                dimmedColor: dimmedColor
            )
            applySearchHighlights(to: storage, query: searchQuery)
            storage.endEditing()
            context.coordinator.lastSpokenRange = spokenRange
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView textView: UITextView,
        context: Context
    ) -> CGSize? {
        let targetWidth = proposal.width ?? 350
        guard targetWidth > 0 else { return nil }

        textView.textContainer.size = CGSize(width: targetWidth, height: .greatestFiniteMagnitude)
        if let textLayoutManager = textView.textLayoutManager {
            textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
            updateSeamlessHighlightLayers(
                on: textView,
                coordinator: context.coordinator,
                highlights: context.coordinator.lastResolvedHighlights,
                lineSpacing: context.coordinator.lastLineSpacing
            )
            let bounds = textLayoutManager.usageBoundsForTextContainer
            let height = max(ceil(bounds.height), ceil(font.lineHeight))
            return CGSize(width: targetWidth, height: height)
        }
        let fitted = textView.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
        return CGSize(width: targetWidth, height: ceil(fitted.height))
    }

    /// Resolves all annotations belonging to this paragraph: prefers explicitly passed `paragraphAnnotations`,
    /// and when callers pass only the legacy single `highlightedQuote`, falls back to matching sibling
    /// annotations on the same `(itemID, locatorID)` in `ReaderPodAppStore.current` so multi-highlight
    /// paragraphs and 4-color palettes render accurately even before callers adopt `paragraphAnnotations`.
    @MainActor
    private func resolvedAnnotationsForParagraph() -> [ReaderAnnotation] {
        if !paragraphAnnotations.isEmpty {
            return paragraphAnnotations.sorted { $0.createdAt < $1.createdAt }
        }
        guard let quote = highlightedQuote?.trimmingCharacters(in: .whitespacesAndNewlines),
              !quote.isEmpty,
              let store = ReaderPodAppStore.current else {
            return []
        }
        guard let seed = store.annotations.first(where: {
            $0.quotedText.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(quote) == .orderedSame
        }) else {
            return []
        }
        return store.annotations
            .filter { $0.itemID == seed.itemID && $0.locatorID == seed.locatorID }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// Computes all highlighted text ranges and their respective 4-color tints for this paragraph.
    private func resolveHighlights(
        in fullText: String,
        annotations: [ReaderAnnotation]
    ) -> [ResolvedHighlight] {
        let totalRange = NSRange(location: 0, length: fullText.utf16.count)
        guard totalRange.length > 0 else { return [] }

        if !annotations.isEmpty {
            var results: [ResolvedHighlight] = []
            for ann in annotations {
                let trimmedQuote = ann.quotedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let range: NSRange
                if !trimmedQuote.isEmpty,
                   let swiftRange = fullText.range(of: trimmedQuote, options: [.caseInsensitive]) {
                    range = NSRange(swiftRange, in: fullText)
                } else if annotations.count == 1 {
                    range = totalRange
                } else {
                    continue
                }
                let fill = UIColor(ann.color.fillColor)
                let underlineAlpha: CGFloat = ann.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.72 : 0.95
                let underline = UIColor(ann.color.tintColor).withAlphaComponent(underlineAlpha)
                results.append(
                    ResolvedHighlight(
                        annotation: ann,
                        quote: trimmedQuote.isEmpty ? fullText : trimmedQuote,
                        range: range,
                        color: ann.color,
                        fillColor: fill,
                        underlineColor: underline
                    )
                )
            }
            return results
        }

        // Backward-compatible single-highlight path when no `ReaderAnnotation` models were resolved.
        let targetRange: NSRange
        let resolvedQuote: String
        if let quote = highlightedQuote?.trimmingCharacters(in: .whitespacesAndNewlines),
           !quote.isEmpty,
           let swiftRange = fullText.range(of: quote, options: [.caseInsensitive]) {
            targetRange = NSRange(swiftRange, in: fullText)
            resolvedQuote = quote
        } else if highlightFillColor != nil || noteUnderlineColor != nil {
            targetRange = totalRange
            resolvedQuote = highlightedQuote ?? fullText
        } else {
            return []
        }

        let underline = noteUnderlineColor ?? (
            highlightFillColor != nil
                ? UIColor(HighlightColor.yellow.tintColor).withAlphaComponent(0.85)
                : nil
        )
        return [
            ResolvedHighlight(
                annotation: nil,
                quote: resolvedQuote,
                range: targetRange,
                color: .yellow,
                fillColor: highlightFillColor,
                underlineColor: underline
            )
        ]
    }

    /// Readwise-style crisp underline for each highlighted quote or note in this paragraph.
    private func applyInlineHighlights(
        to attributed: NSMutableAttributedString,
        highlights: [ResolvedHighlight]
    ) {
        let maxLength = attributed.length
        guard maxLength > 0 else { return }
        for item in highlights {
            guard item.range.location != NSNotFound,
                  item.range.length > 0,
                  NSMaxRange(item.range) <= maxLength,
                  let underlineTint = item.underlineColor else {
                continue
            }
            attributed.addAttributes(
                [
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .underlineColor: underlineTint
                ],
                range: item.range
            )
        }
    }

    private func updateSeamlessHighlightLayers(
        on textView: UITextView,
        coordinator: Coordinator,
        highlights: [ResolvedHighlight],
        lineSpacing: CGFloat
    ) {
        coordinator.highlightHitRegions.removeAll(keepingCapacity: true)

        guard let textLayoutManager = textView.textLayoutManager,
              let contentManager = textLayoutManager.textContentManager else {
            for layer in coordinator.highlightLayers {
                layer.path = nil
            }
            return
        }

        let filledHighlights = highlights.filter { $0.range.length > 0 && $0.fillColor != nil }
        guard !filledHighlights.isEmpty else {
            for layer in coordinator.highlightLayers {
                layer.path = nil
            }
            return
        }

        let docStart = contentManager.documentRange.location
        let verticalPad = ceil(lineSpacing * 0.5) + 1.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        while coordinator.highlightLayers.count < filledHighlights.count {
            let created = CAShapeLayer()
            created.name = "readerpod.seamlessHighlight.\(coordinator.highlightLayers.count)"
            created.zPosition = -1
            textView.layer.insertSublayer(created, at: 0)
            coordinator.highlightLayers.append(created)
        }

        for (index, item) in filledHighlights.enumerated() {
            let layer = coordinator.highlightLayers[index]
            guard let fillColor = item.fillColor,
                  let startLoc = contentManager.location(docStart, offsetBy: item.range.location),
                  let endLoc = contentManager.location(startLoc, offsetBy: item.range.length),
                  let textRange = NSTextRange(location: startLoc, end: endLoc) else {
                layer.path = nil
                continue
            }

            textLayoutManager.ensureLayout(for: textRange)
            let path = UIBezierPath()
            textLayoutManager.enumerateTextSegments(in: textRange, type: .highlight, options: []) { _, segmentFrame, _, _ in
                guard segmentFrame.width > 0.5, segmentFrame.height > 0.5 else { return true }
                let expanded = CGRect(
                    x: max(0, segmentFrame.minX - 2),
                    y: max(0, segmentFrame.minY - verticalPad),
                    width: segmentFrame.width + 4,
                    height: segmentFrame.height + verticalPad * 2
                )
                path.append(UIBezierPath(roundedRect: expanded, cornerRadius: 3))
                return true
            }

            let cgPath = path.cgPath
            layer.fillColor = fillColor.cgColor
            layer.path = cgPath
            coordinator.highlightHitRegions.append(
                Coordinator.HighlightHitRegion(
                    annotation: item.annotation,
                    quote: item.quote,
                    path: cgPath
                )
            )
        }

        if coordinator.highlightLayers.count > filledHighlights.count {
            for index in filledHighlights.count..<coordinator.highlightLayers.count {
                coordinator.highlightLayers[index].path = nil
            }
        }

        CATransaction.commit()
    }

    private func applySearchHighlights(to attributed: NSMutableAttributedString, query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let highlightBG = isCurrentSearchMatch
            ? UIColor(red: 1.0, green: 0.62, blue: 0.14, alpha: 1.0)
            : UIColor(red: 0.96, green: 0.82, blue: 0.24, alpha: 1.0)
        let text = attributed.string
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: trimmed, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            attributed.addAttributes(
                [
                    .backgroundColor: highlightBG,
                    .foregroundColor: UIColor.black
                ],
                range: NSRange(range, in: text)
            )
            searchStart = range.upperBound
        }
    }

    private func applySpokenColors(
        to attributed: NSMutableAttributedString,
        spokenRange: NSRange?,
        primaryColor: UIColor,
        dimmedColor: UIColor
    ) {
        let totalLength = attributed.length
        guard totalLength > 0 else { return }
        let fullRange = NSRange(location: 0, length: totalLength)

        guard let spokenRange, spokenRange.location != NSNotFound, spokenRange.length > 0 else {
            attributed.addAttribute(.foregroundColor, value: primaryColor, range: fullRange)
            return
        }

        let spokenEnd = min(NSMaxRange(spokenRange), totalLength)
        if spokenEnd > 0 {
            attributed.addAttribute(
                .foregroundColor,
                value: primaryColor,
                range: NSRange(location: 0, length: spokenEnd)
            )
        }
        if spokenEnd < totalLength {
            attributed.addAttribute(
                .foregroundColor,
                value: dimmedColor,
                range: NSRange(location: spokenEnd, length: totalLength - spokenEnd)
            )
        }
    }

    private func applyRichSpans(to attributed: NSMutableAttributedString, baseFont: UIFont) {
        let maxLength = attributed.length
        guard maxLength > 0, !richSpans.isEmpty else { return }

        for span in richSpans {
            let start = max(0, min(span.start, maxLength))
            let end = max(start, min(span.end, maxLength))
            let length = end - start
            guard length > 0 else { continue }
            let range = NSRange(location: start, length: length)

            switch span.kind {
            case "bold":
                var runs: [(NSRange, UIFont)] = []
                attributed.enumerateAttribute(.font, in: range, options: []) { value, subrange, _ in
                    runs.append((subrange, (value as? UIFont) ?? baseFont))
                }
                for (subrange, currentFont) in runs {
                    if let styled = fontWithAddedTrait(currentFont, trait: .traitBold) {
                        attributed.addAttribute(.font, value: styled, range: subrange)
                    } else {
                        attributed.addAttribute(.strokeWidth, value: -2.0, range: subrange)
                    }
                }

            case "italic":
                var runs: [(NSRange, UIFont)] = []
                attributed.enumerateAttribute(.font, in: range, options: []) { value, subrange, _ in
                    runs.append((subrange, (value as? UIFont) ?? baseFont))
                }
                for (subrange, currentFont) in runs {
                    if let styled = fontWithAddedTrait(currentFont, trait: .traitItalic) {
                        attributed.addAttribute(.font, value: styled, range: subrange)
                    } else {
                        attributed.addAttribute(.obliqueness, value: 0.16, range: subrange)
                    }
                }

            case "code", "inline_code":
                let monoSize = max(12, baseFont.pointSize * 0.88)
                let monoFont = UIFont.monospacedSystemFont(ofSize: monoSize, weight: .regular)
                attributed.addAttributes(
                    [
                        .font: monoFont,
                        .backgroundColor: UIColor.secondarySystemFill
                    ],
                    range: range
                )

            case "strike":
                attributed.addAttribute(
                    .strikethroughStyle,
                    value: NSUnderlineStyle.single.rawValue,
                    range: range
                )

            case "link":
                if let safeHref = MarkdownBlockProjector.sanitizedLinkURL(span.href),
                   let url = URL(string: safeHref) {
                    attributed.addAttributes(
                        [
                            .link: url,
                            .underlineStyle: NSUnderlineStyle.single.rawValue
                        ],
                        range: range
                    )
                }

            default:
                break
            }
        }
    }

    private func fontWithAddedTrait(
        _ existingFont: UIFont,
        trait: UIFontDescriptor.SymbolicTraits
    ) -> UIFont? {
        let descriptor = existingFont.fontDescriptor
        let combined = descriptor.symbolicTraits.union(trait)
        guard let styled = descriptor.withSymbolicTraits(combined) else {
            return nil
        }
        if let cascade = descriptor.object(forKey: .cascadeList) as? [UIFontDescriptor],
           !cascade.isEmpty {
            let cascaded = styled.addingAttributes([.cascadeList: cascade])
            return UIFont(descriptor: cascaded, size: existingFont.pointSize)
        }
        return UIFont(descriptor: styled, size: existingFont.pointSize)
    }
}
#endif
