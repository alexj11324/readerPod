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
    @Environment(\.openURL) private var openURL

    struct ResolvedHighlight: Equatable {
        let annotation: ReaderAnnotation?
        let quote: String
        let range: NSRange
        let color: HighlightColor
        let style: HighlightPresentationStyle
        let hasNote: Bool
        let backend: TextKit2HighlightPresentation.RenderBackend
    }

    let text: String
    let font: UIFont
    var cjkFont: UIFont? = nil
    let lineSpacing: CGFloat
    let primaryColor: UIColor
    let dimmedColor: UIColor
    var locatorID: String = ""
    var track: HighlightTrack = .original
    var viewLanguage: String = "en"
    var articleDetectedLanguage: String = "en"
    var contentVersion: Int = 1
    var locatorAliases: [String: String]? = nil
    var isDarkSurface: Bool = false
    var searchMatchRanges: [NSRange] = []
    var activeSearchMatchRange: NSRange? = nil
    let isAudioPlayingBlock: Bool
    let audioTickState: AudioPlaybackTickState?
    var onHighlightSelection: ((HighlightAnchor, HighlightColor, HighlightPresentationStyle) -> Void)? = nil
    var onNoteSelection: ((HighlightAnchor?, String) -> Void)? = nil
    var onAskFolioSelection: ((String) -> Void)? = nil
    var onCopyHighlight: (() -> Void)? = nil
    var onRemoveHighlight: (() -> Void)? = nil
    var onListenFromHere: (() -> Void)? = nil
    var onTap: (() -> Void)? = nil
    var paragraphAnnotations: [ReaderAnnotation] = []
    var richSpans: [RichSpan] = []
    var onChangeHighlightColor: ((ReaderAnnotation, HighlightColor) -> Void)? = nil
    var onChangeHighlightStyle: ((ReaderAnnotation, HighlightPresentationStyle) -> Void)? = nil
    var onRemoveSpecificHighlight: ((ReaderAnnotation) -> Void)? = nil

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
        var openURL: OpenURLAction?
        var lastBaseSignature: Int = 0
        var lastSpokenRange: NSRange?
        var lastResolvedHighlights: [ResolvedHighlight] = []
        var lastIsDarkSurface: Bool = false
        var lastSearchMatchRanges: [NSRange] = []
        var lastActiveSearchMatchRange: NSRange?
        var lastLocatorID: String = ""
        var lastTrack: HighlightTrack = .original
        var lastViewLanguage: String = "en"
        var lastArticleDetectedLanguage: String = "en"
        var lastContentVersion: Int = 1
        /// Single reusable minimal backdrop layer used ONLY when `.yellow` highlights exist
        /// (Apple's iOS 18 `TextHighlightColorScheme` omits yellow; `.blue`/`.green`/`.pink`
        /// render 100% natively with zero `CAShapeLayer`s).
        var yellowBackdropLayer: CAShapeLayer?
        var activeTappedAnnotation: ReaderAnnotation?
        var activeTappedQuote: String?
        var activeTappedHighlight: ResolvedHighlight?
        var editMenuInteraction: UIEditMenuInteraction?
        var onHighlightSelection: ((HighlightAnchor, HighlightColor, HighlightPresentationStyle) -> Void)?
        var onNoteSelection: ((HighlightAnchor?, String) -> Void)?
        var onAskFolioSelection: ((String) -> Void)?
        var onCopyHighlight: (() -> Void)?
        var onRemoveHighlight: (() -> Void)?
        var onChangeHighlightColor: ((ReaderAnnotation, HighlightColor) -> Void)?
        var onChangeHighlightStyle: ((ReaderAnnotation, HighlightPresentationStyle) -> Void)?
        var onRemoveSpecificHighlight: ((ReaderAnnotation) -> Void)?
        var onListenFromHere: (() -> Void)?
        var onTap: (() -> Void)?

        /// Zero-allocation on-demand TextKit 2 hit-test (no persistent `CGPath` arrays during scroll).
        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let textView = recognizer.view as? UITextView,
                  textView.selectedRange.length == 0 else {
                return
            }
            if !lastResolvedHighlights.isEmpty,
               let interaction = editMenuInteraction {
                let point = recognizer.location(in: textView)
                if let hit = hitTestHighlight(at: point, in: textView) {
                    activeTappedAnnotation = hit.annotation
                    activeTappedQuote = hit.quote
                    activeTappedHighlight = hit
                    let config = UIEditMenuConfiguration(identifier: "readerpod.highlightMenu", sourcePoint: point)
                    interaction.presentEditMenu(with: config)
                    return
                }
            }
            onTap?()
        }

        private func hitTestHighlight(at point: CGPoint, in textView: UITextView) -> ResolvedHighlight? {
            guard let textLayoutManager = textView.textLayoutManager,
                  let contentManager = textLayoutManager.textContentManager else {
                return nil
            }
            let docStart = contentManager.documentRange.location
            let hitPadding: CGFloat = 4.0
            var matched: [ResolvedHighlight] = []

            for item in lastResolvedHighlights {
                guard item.range.location != NSNotFound,
                      item.range.length > 0,
                      let startLoc = contentManager.location(docStart, offsetBy: item.range.location),
                      let endLoc = contentManager.location(startLoc, offsetBy: item.range.length),
                      let textRange = NSTextRange(location: startLoc, end: endLoc) else {
                    continue
                }
                textLayoutManager.ensureLayout(for: textRange)
                var didHit = false
                textLayoutManager.enumerateTextSegments(in: textRange, type: .highlight, options: []) { _, segmentFrame, _, _ in
                    if segmentFrame.insetBy(dx: -hitPadding, dy: -hitPadding).contains(point) {
                        didHit = true
                        return false
                    }
                    return true
                }
                if didHit {
                    matched.append(item)
                }
            }

            // For overlapping highlights, pick the narrowest range (or most recently created on tie).
            return matched.min { lhs, rhs in
                if lhs.range.length != rhs.range.length {
                    return lhs.range.length < rhs.range.length
                }
                let lhsDate = lhs.annotation?.createdAt ?? .distantPast
                let rhsDate = rhs.annotation?.createdAt ?? .distantPast
                return lhsDate > rhsDate
            }
        }

        nonisolated func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            menuFor configuration: UIEditMenuConfiguration,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            MainActor.assumeIsolated {
                let tappedAnnotation = activeTappedAnnotation
                let tappedHighlight = activeTappedHighlight
                let quote = activeTappedQuote ?? tappedAnnotation?.quotedText ?? ""
                let currentColor = tappedAnnotation?.color ?? tappedHighlight?.color ?? .yellow
                let currentStyle = tappedAnnotation?.presentationStyle ?? tappedHighlight?.style ?? .highlight

                let handlers = TextKit2SelectionMenuBuilder.HighlightTapMenuHandlers(
                    currentColor: currentColor,
                    currentStyle: currentStyle,
                    onNote: onNoteSelection.map { callback in
                        { [weak self] in
                            let detected = self?.lastArticleDetectedLanguage ?? "en"
                            callback(tappedAnnotation?.highlightAnchor(articleDetectedLanguage: detected), quote)
                        }
                    },
                    onSelectColor: (onChangeHighlightColor != nil || onHighlightSelection != nil) ? { [weak self] color in
                        guard let self else { return }
                        HighlightColorPreference.lastSelected = color
                        if let tappedAnnotation, let onChange = self.onChangeHighlightColor {
                            onChange(tappedAnnotation, color)
                        } else if let tappedHighlight, let onHighlight = self.onHighlightSelection {
                            let anchor = HighlightAnchor(
                                locatorID: self.lastLocatorID,
                                utf16Start: tappedHighlight.range.location,
                                utf16Length: tappedHighlight.range.length,
                                quotedText: quote,
                                track: self.lastTrack,
                                viewLanguage: self.lastViewLanguage,
                                contentVersion: self.lastContentVersion
                            )
                            onHighlight(anchor, color, currentStyle)
                        }
                    } : nil,
                    onToggleStyle: (tappedAnnotation != nil && onChangeHighlightStyle != nil) ? { [weak self] nextStyle in
                        guard let self, let tappedAnnotation else { return }
                        self.onChangeHighlightStyle?(tappedAnnotation, nextStyle)
                    } : nil,
                    onCopy: (onCopyHighlight != nil || !quote.isEmpty) ? { [weak self] in
                        if !quote.isEmpty {
                            UIPasteboard.general.string = quote
                            ClipboardLinkPromptModifier.markInternalCopyHandled()
                        } else {
                            self?.onCopyHighlight?()
                        }
                    } : nil,
                    onAskFolio: onAskFolioSelection.map { callback in
                        { callback(quote) }
                    },
                    onRemove: (onRemoveSpecificHighlight != nil || onRemoveHighlight != nil) ? { [weak self] in
                        guard let self else { return }
                        if let tappedAnnotation, let onRemoveSpecific = self.onRemoveSpecificHighlight {
                            onRemoveSpecific(tappedAnnotation)
                        } else if let tappedAnnotation, let store = ReaderPodAppStore.current {
                            store.deleteAnnotation(id: tappedAnnotation.id)
                        } else {
                            self.onRemoveHighlight?()
                        }
                    } : nil
                )
                return TextKit2SelectionMenuBuilder.buildHighlightTapMenu(handlers: handlers)
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        func textView(
            _ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction
        ) -> UIAction? {
            guard case let .link(url) = textItem.content else { return defaultAction }
            guard ReaderInlineLinks.target(url.absoluteString) == url else { return nil }
            let range = textItem.range
            let locator = lastLocatorID
            let version = lastContentVersion
            let track = lastTrack
            return UIAction(title: defaultAction.title, image: defaultAction.image) { [weak self, weak textView] _ in
                guard let self, let textView,
                      lastLocatorID == locator, lastContentVersion == version, lastTrack == track,
                      let attributes = textView.attributedText, range.location < attributes.length,
                      range.length <= attributes.length - range.location,
                      attributes.attribute(.link, at: range.location, effectiveRange: nil) as? URL == url
                else { return }
                openURL?(url)
            }
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0,
                  let fullText = textView.text,
                  let anchor = HighlightAnchorResolver.makeAnchor(
                      locatorID: lastLocatorID,
                      in: fullText,
                      selectedUTF16Range: UTF16TextRange(nsRange: range),
                      track: lastTrack,
                      viewLanguage: lastViewLanguage,
                      contentVersion: lastContentVersion
                  ) else {
                return UIMenu(children: suggestedActions)
            }
            let selected = anchor.quotedText
            let defaultColor = HighlightColorPreference.lastSelected

            let handlers = TextKit2SelectionMenuBuilder.SelectionMenuHandlers(
                onHighlight: onHighlightSelection.map { callback in
                    { [weak textView] color, style in
                        HighlightColorPreference.lastSelected = color
                        callback(anchor, color, style)
                        textView?.selectedTextRange = nil
                    }
                },
                onNote: onNoteSelection.map { callback in
                    { [weak textView] in
                        callback(anchor, selected)
                        textView?.selectedTextRange = nil
                    }
                },
                onAskFolio: onAskFolioSelection.map { callback in
                    { [weak textView] in
                        callback(selected)
                        textView?.selectedTextRange = nil
                    }
                },
                onListenFromHere: onListenFromHere.map { callback in
                    { [weak textView] in
                        callback()
                        textView?.selectedTextRange = nil
                    }
                },
                onCopy: { [weak textView] in
                    UIPasteboard.general.string = selected
                    ClipboardLinkPromptModifier.markInternalCopyHandled()
                    textView?.selectedTextRange = nil
                }
            )
            return TextKit2SelectionMenuBuilder.buildSelectionMenu(
                defaultColor: defaultColor,
                suggestedActions: suggestedActions,
                handlers: handlers
            )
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
        context.coordinator.onChangeHighlightStyle = onChangeHighlightStyle
        context.coordinator.onRemoveSpecificHighlight = onRemoveSpecificHighlight
        context.coordinator.onListenFromHere = onListenFromHere
        context.coordinator.onTap = onTap
        context.coordinator.openURL = openURL
        context.coordinator.lastLocatorID = locatorID
        context.coordinator.lastTrack = track
        context.coordinator.lastViewLanguage = viewLanguage
        context.coordinator.lastArticleDetectedLanguage = articleDetectedLanguage
        context.coordinator.lastContentVersion = contentVersion
        context.coordinator.lastSearchMatchRanges = searchMatchRanges
        context.coordinator.lastActiveSearchMatchRange = activeSearchMatchRange

        let sortedAnnotations = paragraphAnnotations.sorted { $0.createdAt < $1.createdAt }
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
        hasher.combine(locatorID)
        hasher.combine(track)
        hasher.combine(viewLanguage)
        hasher.combine(isDarkSurface)
        hasher.combine(isAudioPlayingBlock)
        for range in searchMatchRanges {
            hasher.combine(range.location)
            hasher.combine(range.length)
        }
        hasher.combine(activeSearchMatchRange?.location)
        hasher.combine(activeSearchMatchRange?.length)
        for span in richSpans {
            hasher.combine(span.start)
            hasher.combine(span.end)
            hasher.combine(span.kind)
            hasher.combine(span.href)
        }
        for ann in sortedAnnotations {
            hasher.combine(ann.id)
            hasher.combine(ann.utf16Start)
            hasher.combine(ann.utf16Length)
            hasher.combine(ann.quotedText)
            hasher.combine(ann.noteBody)
            hasher.combine(ann.color.rawValue)
            hasher.combine(ann.presentationStyle.rawValue)
            hasher.combine(ann.track.rawValue)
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
            let resolvedHighlights = resolveHighlights(in: attributed.string, annotations: sortedAnnotations)
            applyNativeHighlights(to: attributed, highlights: resolvedHighlights)
            if isAudioPlayingBlock {
                applySpokenColors(
                    to: attributed,
                    spokenRange: spokenRange,
                    primaryColor: primaryColor,
                    dimmedColor: dimmedColor
                )
            }
            TextKit2HighlightPresentation.applyFindMatchHighlights(
                to: attributed,
                matchRanges: searchMatchRanges,
                activeMatchRange: activeSearchMatchRange
            )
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
            context.coordinator.lastIsDarkSurface = isDarkSurface
            updateMinimalYellowBackdropLayer(
                on: textView,
                coordinator: context.coordinator,
                highlights: resolvedHighlights,
                isDarkSurface: isDarkSurface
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
            TextKit2HighlightPresentation.applyFindMatchHighlights(
                to: storage,
                matchRanges: searchMatchRanges,
                activeMatchRange: activeSearchMatchRange
            )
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
            updateMinimalYellowBackdropLayer(
                on: textView,
                coordinator: context.coordinator,
                highlights: context.coordinator.lastResolvedHighlights,
                isDarkSurface: context.coordinator.lastIsDarkSurface
            )
            let bounds = textLayoutManager.usageBoundsForTextContainer
            let height = max(ceil(bounds.height), ceil(font.lineHeight))
            return CGSize(width: targetWidth, height: height)
        }
        let fitted = textView.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
        return CGSize(width: targetWidth, height: ceil(fitted.height))
    }

    /// Deterministically resolves each annotation against this paragraph's text and track via
    /// `HighlightAnchorResolver`. Unresolved anchors are skipped cleanly (NEVER expanded to
    /// the whole paragraph and NEVER blindly bound to the first duplicate occurrence).
    private func resolveHighlights(
        in fullText: String,
        annotations: [ReaderAnnotation]
    ) -> [ResolvedHighlight] {
        guard !fullText.isEmpty, !annotations.isEmpty else { return [] }
        let effectiveLocatorID = locatorID.isEmpty ? (annotations.first?.locatorID ?? "") : locatorID

        var results: [ResolvedHighlight] = []
        results.reserveCapacity(annotations.count)

        for ann in annotations {
            let anchor = ann.highlightAnchor(articleDetectedLanguage: articleDetectedLanguage)
            let resolution = HighlightAnchorResolver.resolve(
                anchor: anchor,
                in: fullText,
                targetLocatorID: effectiveLocatorID,
                targetTrack: track,
                targetLanguage: track == .translation ? viewLanguage : nil,
                locatorAliases: locatorAliases
            )
            guard resolution.isResolved, let utf16Range = resolution.utf16Range else {
                continue
            }
            let hasNote = !ann.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let backend = TextKit2HighlightPresentation.renderBackend(
                color: ann.color,
                style: ann.presentationStyle
            )
            results.append(
                ResolvedHighlight(
                    annotation: ann,
                    quote: ann.quotedText,
                    range: utf16Range.nsRange,
                    color: ann.color,
                    style: ann.presentationStyle,
                    hasNote: hasNote,
                    backend: backend
                )
            )
        }
        return results
    }

    private func applyNativeHighlights(
        to attributed: NSMutableAttributedString,
        highlights: [ResolvedHighlight]
    ) {
        for item in highlights {
            TextKit2HighlightPresentation.applyAttributes(
                to: attributed,
                range: item.range,
                color: item.color,
                style: item.style,
                hasNote: item.hasNote
            )
        }
    }

    /// Maintains a single tight glyph-bound `CAShapeLayer` ONLY for `.yellow` highlights
    /// (ADR-0047 minimal justified exception). Native `.blue`/`.green`/`.pink` highlights
    /// and explicit `.underline` annotations allocate zero `CAShapeLayer`s.
    private func updateMinimalYellowBackdropLayer(
        on textView: UITextView,
        coordinator: Coordinator,
        highlights: [ResolvedHighlight],
        isDarkSurface: Bool
    ) {
        let yellowHighlights = highlights.filter { $0.backend == .minimalTightBackdrop && $0.range.length > 0 }
        guard !yellowHighlights.isEmpty,
              let textLayoutManager = textView.textLayoutManager,
              let contentManager = textLayoutManager.textContentManager else {
            coordinator.yellowBackdropLayer?.path = nil
            return
        }

        let layer: CAShapeLayer
        if let existing = coordinator.yellowBackdropLayer {
            layer = existing
        } else {
            let created = CAShapeLayer()
            created.name = "readerpod.yellowHighlightBackdrop"
            created.zPosition = -1
            textView.layer.insertSublayer(created, at: 0)
            coordinator.yellowBackdropLayer = created
            layer = created
        }

        let docStart = contentManager.documentRange.location
        let path = UIBezierPath()

        for item in yellowHighlights {
            guard let startLoc = contentManager.location(docStart, offsetBy: item.range.location),
                  let endLoc = contentManager.location(startLoc, offsetBy: item.range.length),
                  let textRange = NSTextRange(location: startLoc, end: endLoc) else {
                continue
            }
            textLayoutManager.ensureLayout(for: textRange)
            textLayoutManager.enumerateTextSegments(in: textRange, type: .highlight, options: []) { _, segmentFrame, _, _ in
                guard segmentFrame.width > 0.5, segmentFrame.height > 0.5 else { return true }
                let tightRect = TextKit2HighlightPresentation.tightYellowBackdropRect(for: segmentFrame)
                path.append(
                    UIBezierPath(
                        roundedRect: tightRect,
                        cornerRadius: TextKit2HighlightPresentation.tightYellowCornerRadius
                    )
                )
                return true
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.fillColor = TextKit2HighlightPresentation.yellowBackdropFillColor(isDarkSurface: isDarkSurface).cgColor
        layer.path = path.cgPath
        CATransaction.commit()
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

        let verified = ReaderInlineLinks.verified(in: attributed.string, spans: richSpans)
        for span in richSpans.filter({ $0.kind != "link" }) + verified {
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
                if let url = ReaderInlineLinks.target(span.href) {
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
