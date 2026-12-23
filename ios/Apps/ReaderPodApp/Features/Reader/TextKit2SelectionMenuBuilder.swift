import CoreText
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit

/// Encodes ADR-0047's native-first TextKit 2 highlight presentation rules:
/// 1. Uses Apple iOS 18+ `NSAttributedString.Key.textHighlightStyle` + `.textHighlightColorScheme`
///    for `.blue` (`.blue`), `.green` (`.mint`), and `.pink` (`.pink`).
/// 2. Uses a single minimal tight glyph-metric backdrop (`verticalPad = 1.0pt` fixed — NEVER
///    scaled by `lineSpacing`) ONLY for `.yellow` because Apple's `TextHighlightColorScheme`
///    omits yellow.
/// 3. Strictly separates 3 semantics:
///    - Plain highlight (`style == .highlight`, no note): background ONLY, ZERO `.underlineStyle`.
///    - Explicit underline (`style == .underline`): solid `.underlineStyle: .single` ONLY, ZERO fill.
///    - Note indicator (`hasNote == true`): dotted note indicator (on `.highlight`) + margin pin,
///      while preserving PR #40 `.link` richSpan underlines untouched.
@MainActor
public enum TextKit2HighlightPresentation {
    public enum RenderBackend: Equatable, Sendable {
        case nativeTextKit2(NSAttributedString.TextHighlightColorScheme)
        case minimalTightBackdrop
        case explicitUnderlineOnly
    }

    /// Fixed tight glyph vertical padding for the `.yellow` minimal backdrop so multi-line
    /// highlights match native TextKit 2 metrics and never bloat when user lineSpacing increases.
    public static let tightYellowVerticalPadding: CGFloat = 1.0
    public static let tightYellowHorizontalPadding: CGFloat = 1.5
    public static let tightYellowCornerRadius: CGFloat = 3.0

    public static func renderBackend(
        color: HighlightColor,
        style: HighlightPresentationStyle
    ) -> RenderBackend {
        if style == .underline {
            return .explicitUnderlineOnly
        }
        switch color {
        case .blue:
            return .nativeTextKit2(.blue)
        case .green:
            return .nativeTextKit2(.mint)
        case .pink:
            return .nativeTextKit2(.pink)
        case .yellow:
            return .minimalTightBackdrop
        }
    }

    public static func yellowBackdropFillColor(isDarkSurface: Bool) -> UIColor {
        UIColor.systemYellow.withAlphaComponent(isDarkSurface ? 0.30 : 0.26)
    }

    /// Computes a tight glyph-bound rect for a single `.yellow` TextKit 2 text segment frame
    /// without coupling vertical height to paragraph `lineSpacing`.
    public static func tightYellowBackdropRect(for segmentFrame: CGRect) -> CGRect {
        CGRect(
            x: max(0, segmentFrame.minX - tightYellowHorizontalPadding),
            y: max(0, segmentFrame.minY - tightYellowVerticalPadding),
            width: segmentFrame.width + tightYellowHorizontalPadding * 2,
            height: segmentFrame.height + tightYellowVerticalPadding * 2
        )
    }

    /// Applies TextKit 2 attributes for one resolved highlight while guaranteeing:
    /// - Plain highlights NEVER add `.underlineStyle`.
    /// - Existing `.link` rich-span underlines are never stripped or overwritten.
    public static func applyAttributes(
        to attributed: NSMutableAttributedString,
        range: NSRange,
        color: HighlightColor,
        style: HighlightPresentationStyle,
        hasNote: Bool
    ) {
        let maxLength = attributed.length
        guard maxLength > 0,
              range.location != NSNotFound,
              range.length > 0,
              NSMaxRange(range) <= maxLength else {
            return
        }

        let backend = renderBackend(color: color, style: style)
        switch backend {
        case .nativeTextKit2(let scheme):
            attributed.addAttributes(
                [
                    .textHighlightStyle: NSAttributedString.TextHighlightStyle.default,
                    .textHighlightColorScheme: scheme
                ],
                range: range
            )

        case .minimalTightBackdrop:
            // Rendered via single minimal tight-metrics CAShapeLayer; zero attributed underline.
            break

        case .explicitUnderlineOnly:
            applyNonLinkUnderline(
                to: attributed,
                in: range,
                underlineStyle: .single,
                color: UIColor(color.tintColor).withAlphaComponent(0.92)
            )
        }

        // Distinct non-solid note indicator strictly when a note is attached to a highlight.
        // Explicit `.underline` + note relies on the margin note pin so solid underline remains crisp.
        if hasNote && style == .highlight {
            applyNonLinkUnderline(
                to: attributed,
                in: range,
                underlineStyle: [.single, .patternDot],
                color: UIColor(color.tintColor).withAlphaComponent(0.88)
            )
        }
    }

    /// Applies precomputed per-occurrence find match highlights (strong orange for the single active
    /// occurrence, translucent yellow for inactive occurrences).
    public static func applyFindMatchHighlights(
        to attributed: NSMutableAttributedString,
        matchRanges: [NSRange],
        activeMatchRange: NSRange?
    ) {
        let maxLength = attributed.length
        guard maxLength > 0, !matchRanges.isEmpty else { return }

        let inactiveBG = UIColor.systemYellow.withAlphaComponent(0.65)
        let activeBG = UIColor.systemOrange

        for range in matchRanges {
            guard range.location != NSNotFound,
                  range.length > 0,
                  NSMaxRange(range) <= maxLength else {
                continue
            }
            let isActive = activeMatchRange == range
            attributed.addAttributes(
                [
                    .backgroundColor: isActive ? activeBG : inactiveBG,
                    .foregroundColor: UIColor.black
                ],
                range: range
            )
        }
    }

    private static func applyNonLinkUnderline(
        to attributed: NSMutableAttributedString,
        in range: NSRange,
        underlineStyle: NSUnderlineStyle,
        color: UIColor
    ) {
        var nonLinkSubranges: [NSRange] = []
        attributed.enumerateAttribute(.link, in: range, options: []) { value, subrange, _ in
            if value == nil {
                nonLinkSubranges.append(subrange)
            }
        }
        for subrange in nonLinkSubranges {
            attributed.addAttributes(
                [
                    .underlineStyle: underlineStyle.rawValue,
                    .underlineColor: color
                ],
                range: subrange
            )
        }
    }
}

/// Pure, testable builder for native `UITextView` selection menus (`editMenuForTextIn:suggestedActions:`)
/// and tap-to-edit highlight menus (`UIEditMenuInteraction`).
///
/// Guarantees (ADR-0047 & Issue #47):
/// - Strictly preserves Apple's native `.lookup` (`UIReferenceLibraryViewController` dictionary)
///   and system suggested actions; filters ONLY `.standardEdit` (replaced by a vertical Copy row).
/// - Injects ZERO custom dictionary action and ZERO extra word-selection translation popup.
@MainActor
public enum TextKit2SelectionMenuBuilder {
    public struct SelectionMenuHandlers {
        public var onHighlight: ((HighlightColor, HighlightPresentationStyle) -> Void)?
        public var onNote: (() -> Void)?
        public var onAskFolio: (() -> Void)?
        public var onListenFromHere: (() -> Void)?
        public var onCopy: (() -> Void)?

        public init(
            onHighlight: ((HighlightColor, HighlightPresentationStyle) -> Void)? = nil,
            onNote: (() -> Void)? = nil,
            onAskFolio: (() -> Void)? = nil,
            onListenFromHere: (() -> Void)? = nil,
            onCopy: (() -> Void)? = nil
        ) {
            self.onHighlight = onHighlight
            self.onNote = onNote
            self.onAskFolio = onAskFolio
            self.onListenFromHere = onListenFromHere
            self.onCopy = onCopy
        }
    }

    public struct HighlightTapMenuHandlers {
        public var currentColor: HighlightColor
        public var currentStyle: HighlightPresentationStyle
        public var onNote: (() -> Void)?
        public var onSelectColor: ((HighlightColor) -> Void)?
        public var onToggleStyle: ((HighlightPresentationStyle) -> Void)?
        public var onCopy: (() -> Void)?
        public var onAskFolio: (() -> Void)?
        public var onRemove: (() -> Void)?

        public init(
            currentColor: HighlightColor = .yellow,
            currentStyle: HighlightPresentationStyle = .highlight,
            onNote: (() -> Void)? = nil,
            onSelectColor: ((HighlightColor) -> Void)? = nil,
            onToggleStyle: ((HighlightPresentationStyle) -> Void)? = nil,
            onCopy: (() -> Void)? = nil,
            onAskFolio: (() -> Void)? = nil,
            onRemove: (() -> Void)? = nil
        ) {
            self.currentColor = currentColor
            self.currentStyle = currentStyle
            self.onNote = onNote
            self.onSelectColor = onSelectColor
            self.onToggleStyle = onToggleStyle
            self.onCopy = onCopy
            self.onAskFolio = onAskFolio
            self.onRemove = onRemove
        }
    }

    public static func buildSelectionMenu(
        defaultColor: HighlightColor,
        suggestedActions: [UIMenuElement],
        handlers: SelectionMenuHandlers
    ) -> UIMenu {
        var customActions: [UIMenuElement] = []

        if let onHighlight = handlers.onHighlight {
            customActions.append(
                UIAction(
                    title: String(localized: "Highlight"),
                    image: UIImage(systemName: "highlighter")
                ) { _ in
                    onHighlight(defaultColor, .highlight)
                }
            )

            let colorActions = HighlightColor.allCases.map { color -> UIAction in
                let swatch = UIImage(systemName: "circle.fill")?
                    .withTintColor(UIColor(color.tintColor), renderingMode: .alwaysOriginal)
                return UIAction(
                    title: color.label,
                    image: swatch,
                    state: color == defaultColor ? .on : .off
                ) { _ in
                    onHighlight(color, .highlight)
                }
            }
            customActions.append(
                UIMenu(
                    title: String(localized: "Highlight Color"),
                    image: UIImage(systemName: "paintpalette"),
                    children: colorActions
                )
            )

            customActions.append(
                UIAction(
                    title: String(localized: "Underline"),
                    image: UIImage(systemName: "underline")
                ) { _ in
                    onHighlight(defaultColor, .underline)
                }
            )
        }

        if let onNote = handlers.onNote {
            customActions.append(
                UIAction(
                    title: String(localized: "Note"),
                    image: UIImage(systemName: "square.and.pencil")
                ) { _ in
                    onNote()
                }
            )
        }

        if let onAsk = handlers.onAskFolio {
            customActions.append(
                UIAction(
                    title: String(localized: "Ask"),
                    image: UIImage(systemName: "bubble.left")
                ) { _ in
                    onAsk()
                }
            )
        }

        if let onListen = handlers.onListenFromHere {
            customActions.append(
                UIAction(
                    title: String(localized: "Play from here"),
                    image: UIImage(systemName: "speaker.wave.2")
                ) { _ in
                    onListen()
                }
            )
        }

        let copyAction = UIAction(
            title: String(localized: "Copy"),
            image: UIImage(systemName: "doc.on.doc")
        ) { _ in
            handlers.onCopy?()
        }

        // Filter ONLY UIKit's `.standardEdit` horizontal strip (replaced by clean vertical Copy).
        // Preserve `.lookup` (Apple native Look Up / UIReferenceLibraryViewController) and all other
        // system suggested actions intact.
        let filteredSuggested = suggestedActions.filter { element in
            guard let menu = element as? UIMenu else { return true }
            return menu.identifier != .standardEdit
        }

        let primarySection = UIMenu(title: "", options: .displayInline, children: customActions)
        let editSection = UIMenu(title: "", options: .displayInline, children: [copyAction])
        return UIMenu(children: [primarySection, editSection] + filteredSuggested)
    }

    public static func buildHighlightTapMenu(handlers: HighlightTapMenuHandlers) -> UIMenu {
        var actions: [UIMenuElement] = []

        if let onNote = handlers.onNote {
            actions.append(
                UIAction(title: String(localized: "Note"), image: UIImage(systemName: "square.and.pencil")) { _ in
                    onNote()
                }
            )
        }

        if let onSelectColor = handlers.onSelectColor {
            let colorActions = HighlightColor.allCases.map { color -> UIAction in
                let swatch = UIImage(systemName: "circle.fill")?
                    .withTintColor(UIColor(color.tintColor), renderingMode: .alwaysOriginal)
                return UIAction(
                    title: color.label,
                    image: swatch,
                    state: handlers.currentColor == color ? .on : .off
                ) { _ in
                    onSelectColor(color)
                }
            }
            actions.append(
                UIMenu(
                    title: String(localized: "Color"),
                    image: UIImage(systemName: "paintpalette"),
                    children: colorActions
                )
            )
        }

        if let onToggleStyle = handlers.onToggleStyle {
            let nextStyle: HighlightPresentationStyle = handlers.currentStyle == .highlight ? .underline : .highlight
            let title = nextStyle == .underline
                ? String(localized: "Switch to Underline")
                : String(localized: "Switch to Highlight")
            let icon = nextStyle == .underline ? "underline" : "highlighter"
            actions.append(
                UIAction(title: title, image: UIImage(systemName: icon)) { _ in
                    onToggleStyle(nextStyle)
                }
            )
        }

        if let onCopy = handlers.onCopy {
            actions.append(
                UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                    onCopy()
                }
            )
        }

        if let onAsk = handlers.onAskFolio {
            actions.append(
                UIAction(title: String(localized: "Ask"), image: UIImage(systemName: "bubble.left")) { _ in
                    onAsk()
                }
            )
        }

        if let onRemove = handlers.onRemove {
            actions.append(
                UIAction(
                    title: String(localized: "Remove"),
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { _ in
                    onRemove()
                }
            )
        }

        return UIMenu(children: actions)
    }

    /// Checks whether a built `UIMenu` preserves Apple's native `.lookup` menu identifier.
    public static func containsNativeLookupMenu(in menu: UIMenu) -> Bool {
        if menu.identifier == .lookup {
            return true
        }
        return menu.children.contains { child in
            guard let submenu = child as? UIMenu else { return false }
            return containsNativeLookupMenu(in: submenu)
        }
    }

    /// Verifies native Apple dictionary availability via `UIReferenceLibraryViewController`
    /// (zero custom dictionary service).
    public static func hasNativeDictionaryDefinition(for term: String) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: trimmed)
    }
}

/// Signal-driven CoreText / OpenType CJK optical punctuation squeezing (`chws` contextual half-width
/// first when supported by the typeface, falling back to `kTextSpacingType` `palt`/`halt` via
/// `CTFontCopyFeatures`). Fails safely to the original font when a typeface lacks the table.
@MainActor
enum ReaderCJKTypographySupport {
    enum PunctuationMode: Equatable {
        case none
        case contextualHalfWidth
        case altProportional
        case altHalfWidth
    }

    private static var modeCache: [String: PunctuationMode] = [:]

    static func applyOpticalPunctuationCompression(to font: UIFont) -> (font: UIFont, compressed: Bool) {
        let mode = resolvedPunctuationMode(for: font)
        guard mode != .none else { return (font, false) }
        let featureSettings = makeFeatureSettings(for: mode)
        let existing = (font.fontDescriptor.object(forKey: .featureSettings) as? [[UIFontDescriptor.FeatureKey: Any]]) ?? []
        let descriptor = font.fontDescriptor.addingAttributes([
            .featureSettings: existing + featureSettings
        ])
        let featured = UIFont(descriptor: descriptor, size: font.pointSize)
        guard featured.lineHeight.isFinite, featured.lineHeight > 0 else {
            return (font, false)
        }
        return (featured, true)
    }

    static func applyOpticalPunctuationDescriptor(to descriptor: UIFontDescriptor, size: CGFloat) -> UIFontDescriptor {
        let candidate = UIFont(descriptor: descriptor, size: size)
        let (featured, compressed) = applyOpticalPunctuationCompression(to: candidate)
        return compressed ? featured.fontDescriptor : descriptor
    }

    static func resolvedPunctuationMode(for font: UIFont) -> PunctuationMode {
        let key = font.fontName
        if let cached = modeCache[key] {
            return cached
        }
        let detected = detectPunctuationMode(for: font)
        if modeCache.count >= 64 {
            modeCache.removeAll(keepingCapacity: true)
        }
        modeCache[key] = detected
        return detected
    }

    private static func detectPunctuationMode(for font: UIFont) -> PunctuationMode {
        let probeSize: CGFloat = 17.0
        let probeSample = "”。"
        let baseCT = CTFontCreateWithFontDescriptor(font.fontDescriptor as CTFontDescriptor, probeSize, nil)
        let plainLine = CTLineCreateWithAttributedString(
            NSAttributedString(string: probeSample, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): baseCT])
        )
        let plainWidth = CTLineGetTypographicBounds(plainLine, nil, nil, nil)

        // 1. Prefer W3C CLREQ contextual half-width spacing (`chws`): compresses adjacent pairs
        //    (`”“`, `”（`, `”。《`, `），`) without cramping standalone commas or full stops.
        let chwsSettings: [[CFString: Any]] = [
            [kCTFontOpenTypeFeatureTag: "chws", kCTFontOpenTypeFeatureValue: 1]
        ]
        let chwsDesc = CTFontDescriptorCreateCopyWithAttributes(
            font.fontDescriptor as CTFontDescriptor,
            [kCTFontFeatureSettingsAttribute: chwsSettings] as CFDictionary
        )
        let chwsCT = CTFontCreateWithFontDescriptor(chwsDesc, probeSize, nil)
        let chwsLine = CTLineCreateWithAttributedString(
            NSAttributedString(string: probeSample, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): chwsCT])
        )
        let chwsWidth = CTLineGetTypographicBounds(chwsLine, nil, nil, nil)
        if plainWidth.isFinite, chwsWidth.isFinite, chwsWidth > 0, chwsWidth < plainWidth - 0.5 {
            return .contextualHalfWidth
        }

        // 2. Fall back to font-advertised `kTextSpacingType` selectors (`palt` then `halt`).
        if let features = CTFontCopyFeatures(baseCT) as? [[String: Any]] {
            for feature in features {
                guard let typeID = feature[kCTFontFeatureTypeIdentifierKey as String] as? Int,
                      typeID == Int(kTextSpacingType),
                      let selectors = feature[kCTFontFeatureTypeSelectorsKey as String] as? [[String: Any]] else {
                    continue
                }
                let selectorIDs = Set(selectors.compactMap { $0[kCTFontFeatureSelectorIdentifierKey as String] as? Int })
                if selectorIDs.contains(Int(kAltProportionalTextSelector)) {
                    return .altProportional
                }
                if selectorIDs.contains(Int(kAltHalfWidthTextSelector)) {
                    return .altHalfWidth
                }
            }
        }
        return .none
    }

    private static func makeFeatureSettings(for mode: PunctuationMode) -> [[UIFontDescriptor.FeatureKey: Any]] {
        switch mode {
        case .none:
            return []
        case .contextualHalfWidth:
            return [[
                UIFontDescriptor.FeatureKey(rawValue: kCTFontOpenTypeFeatureTag as String): "chws",
                UIFontDescriptor.FeatureKey(rawValue: kCTFontOpenTypeFeatureValue as String): 1
            ]]
        case .altProportional:
            return [[
                .type: kTextSpacingType,
                .selector: kAltProportionalTextSelector
            ]]
        case .altHalfWidth:
            return [[
                .type: kTextSpacingType,
                .selector: kAltHalfWidthTextSelector
            ]]
        }
    }
}

extension TextKit2ParagraphView {
    /// Deterministically resolves each annotation against this paragraph's text and track via
    /// `HighlightAnchorResolver`. Unresolved anchors are skipped cleanly (NEVER expanded to
    /// the whole paragraph and NEVER blindly bound to the first duplicate occurrence).
    func resolveHighlights(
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

    func applyNativeHighlights(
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
    func updateMinimalYellowBackdropLayer(
        on textView: UITextView,
        coordinator: Coordinator,
        highlights: [ResolvedHighlight],
        isDarkSurface: Bool
    ) {
        TextKit2SpokenWordBackdrop.updateYellowHighlights(
            on: textView,
            layerSlot: &coordinator.yellowBackdropLayer,
            ranges: highlights.compactMap { $0.backend == .minimalTightBackdrop && $0.range.length > 0 ? $0.range : nil },
            isDarkSurface: isDarkSurface
        )
    }

    func applySpokenColors(
        to attributed: NSMutableAttributedString,
        spokenRange: NSRange?,
        primaryColor: UIColor,
        dimmedColor: UIColor
    ) {
        TextKit2SpokenWordBackdrop.applySpokenColors(
            to: attributed,
            spokenRange: spokenRange,
            primaryColor: primaryColor,
            dimmedColor: dimmedColor
        )
    }

    func applyRichSpans(to attributed: NSMutableAttributedString, baseFont: UIFont) {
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
                attributed.removeAttribute(.kern, range: range)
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
        var extraAttributes: [UIFontDescriptor.AttributeName: Any] = [:]
        if let cascade = descriptor.object(forKey: .cascadeList) as? [UIFontDescriptor],
           !cascade.isEmpty {
            extraAttributes[.cascadeList] = cascade
        }
        if let features = descriptor.object(forKey: .featureSettings) {
            extraAttributes[.featureSettings] = features
        }
        let finalDescriptor = extraAttributes.isEmpty ? styled : styled.addingAttributes(extraAttributes)
        return UIFont(descriptor: finalDescriptor, size: existingFont.pointSize)
    }

    /// Applies this `TextKit2ParagraphView` value configuration directly onto a reusable `UITextView`,
    /// sharing `TextKit2LayoutCache.shared`, native highlights, yellow tight-backdrop highlights,
    /// in-place 10Hz spoken-word coloring, and `NarrationLineFollow`.
    @MainActor
    func applyToTextView(
        _ textView: UITextView,
        coordinator: Coordinator,
        onOpenLink: @escaping (URL) -> Void
    ) {
        coordinator.onHighlightSelection = onHighlightSelection
        coordinator.onNoteSelection = onNoteSelection
        coordinator.onAskFolioSelection = onAskFolioSelection
        coordinator.onCopyHighlight = onCopyHighlight
        coordinator.onRemoveHighlight = onRemoveHighlight
        coordinator.onChangeHighlightColor = onChangeHighlightColor
        coordinator.onChangeHighlightStyle = onChangeHighlightStyle
        coordinator.onRemoveSpecificHighlight = onRemoveSpecificHighlight
        coordinator.onListenFromHere = onListenFromHere
        coordinator.onTap = onTap
        coordinator.onOpenLink = onOpenLink
        coordinator.lastLocatorID = locatorID
        coordinator.lastTrack = track
        coordinator.lastViewLanguage = viewLanguage
        coordinator.lastArticleDetectedLanguage = articleDetectedLanguage
        coordinator.lastContentVersion = contentVersion
        coordinator.lastSearchMatchRanges = searchMatchRanges
        coordinator.lastActiveSearchMatchRange = activeSearchMatchRange

        let sortedAnnotations = paragraphAnnotations.count > 1
            ? paragraphAnnotations.sorted { $0.createdAt < $1.createdAt }
            : paragraphAnnotations
        let effectiveSpokenRange: NSRange? = isNarrationTrack ? spokenRange : nil
        let effectiveWordRange: NSRange? = (isNarrationTrack && !isNarrationCaption) ? activeWordRange : nil
        defer {
            coordinator.speechFollow.revealSpeechLine(
                in: textView,
                range: followsSpokenLine ? effectiveSpokenRange : nil
            )
        }

        let (metricsKey, paragraphStyle) = Self.buildMetricsKeyAndParagraphStyle(
            text: text,
            font: font,
            cjkFont: cjkFont,
            lineSpacing: lineSpacing,
            paragraphRole: paragraphRole,
            isNarrationCaption: isNarrationCaption,
            richSpans: richSpans
        )
        let primaryRGBA = Self.colorKey(primaryColor)
        let dimmedRGBA = Self.colorKey(dimmedColor)
        let annotationKeys: [TextKit2AnnotationKey] = sortedAnnotations.isEmpty ? [] : sortedAnnotations.map {
            TextKit2AnnotationKey(
                id: $0.id,
                utf16Start: $0.utf16Start,
                utf16Length: $0.utf16Length,
                quotedText: $0.quotedText,
                noteBody: $0.noteBody,
                color: $0.color,
                presentationStyle: $0.presentationStyle,
                track: $0.track
            )
        }
        let baseKey = TextKit2BaseKey(
            metrics: metricsKey,
            primaryColorRGBA: primaryRGBA,
            dimmedColorRGBA: dimmedRGBA,
            locatorID: locatorID,
            track: track,
            viewLanguage: viewLanguage,
            isDarkSurface: isDarkSurface,
            isAudioPlayingBlock: isNarrationTrack,
            searchMatchRanges: searchMatchRanges,
            activeSearchMatchRange: activeSearchMatchRange,
            annotations: annotationKeys
        )

        if coordinator.lastBaseKey != baseKey {
            let savedSelection: NSRange? = (textView.text == text && textView.selectedRange.location != NSNotFound)
                ? textView.selectedRange : nil
            let isCleanCacheable = !isNarrationTrack && searchMatchRanges.isEmpty && sortedAnnotations.isEmpty
            let attributedKey = TextKit2AttributedKey(metrics: metricsKey, primaryColorRGBA: primaryRGBA)
            let resolvedHighlights: [ResolvedHighlight]
            let finalAttributed: NSAttributedString

            if isCleanCacheable, let cached = TextKit2LayoutCache.shared.cachedAttributedString(for: attributedKey) {
                resolvedHighlights = []
                finalAttributed = cached
            } else {
                let attributed = buildBaseMutableAttributedString(
                    paragraphStyle: paragraphStyle,
                    foregroundColor: isNarrationTrack ? dimmedColor : primaryColor
                )
                if isCleanCacheable {
                    resolvedHighlights = []
                    let immutable = NSAttributedString(attributedString: attributed)
                    TextKit2LayoutCache.shared.storeAttributedString(immutable, for: attributedKey)
                    finalAttributed = immutable
                } else {
                    resolvedHighlights = resolveHighlights(in: attributed.string, annotations: sortedAnnotations)
                    applyNativeHighlights(to: attributed, highlights: resolvedHighlights)
                    if isNarrationTrack {
                        applySpokenColors(
                            to: attributed,
                            spokenRange: effectiveSpokenRange,
                            primaryColor: primaryColor,
                            dimmedColor: dimmedColor
                        )
                    }
                    TextKit2HighlightPresentation.applyFindMatchHighlights(
                        to: attributed,
                        matchRanges: searchMatchRanges,
                        activeMatchRange: activeSearchMatchRange
                    )
                    finalAttributed = attributed
                }
            }
            textView.attributedText = finalAttributed
            if let savedSelection {
                let maxLength = finalAttributed.length
                let clampedLoc = min(savedSelection.location, maxLength)
                textView.selectedRange = NSRange(
                    location: clampedLoc,
                    length: min(savedSelection.length, max(0, maxLength - clampedLoc))
                )
            }
            coordinator.lastBaseKey = baseKey
            coordinator.lastLayoutMetricsKey = metricsKey
            coordinator.lastMeasuredBaseKey = nil
            coordinator.lastMeasuredWidth = nil
            coordinator.lastMeasuredSize = nil
            coordinator.lastSpokenRange = effectiveSpokenRange
            coordinator.lastActiveWordRange = effectiveWordRange
            coordinator.lastResolvedHighlights = resolvedHighlights
            coordinator.lastIsDarkSurface = isDarkSurface
            if !resolvedHighlights.isEmpty || coordinator.yellowBackdropLayer != nil {
                if textView.bounds.width > 0 {
                    syncContainerWidthToBounds(on: textView)
                    updateMinimalYellowBackdropLayer(
                        on: textView,
                        coordinator: coordinator,
                        highlights: resolvedHighlights,
                        isDarkSurface: isDarkSurface
                    )
                } else {
                    coordinator.scheduleBackdropRefresh()
                }
            }
            if effectiveWordRange != nil || coordinator.spokenWordBackdropLayer != nil {
                if textView.bounds.width > 0 {
                    syncContainerWidthToBounds(on: textView)
                    TextKit2SpokenWordBackdrop.update(
                        on: textView,
                        layerSlot: &coordinator.spokenWordBackdropLayer,
                        activeWordRange: effectiveWordRange,
                        isDarkSurface: isDarkSurface
                    )
                } else {
                    coordinator.scheduleBackdropRefresh()
                }
            }
            return
        }

        // Fast path: in-place spoken-word foregroundColor update (zero layout reflow).
        let spokenChanged = coordinator.lastSpokenRange != effectiveSpokenRange
        let wordChanged = coordinator.lastActiveWordRange != effectiveWordRange
        if isNarrationTrack && (spokenChanged || wordChanged) && textView.selectedRange.length == 0 {
            if spokenChanged {
                let storage = textView.textStorage
                storage.beginEditing()
                applySpokenColors(
                    to: storage,
                    spokenRange: effectiveSpokenRange,
                    primaryColor: primaryColor,
                    dimmedColor: dimmedColor
                )
                TextKit2HighlightPresentation.applyFindMatchHighlights(
                    to: storage,
                    matchRanges: searchMatchRanges,
                    activeMatchRange: activeSearchMatchRange
                )
                storage.endEditing()
            }
            if wordChanged || coordinator.spokenWordBackdropLayer != nil {
                TextKit2SpokenWordBackdrop.update(
                    on: textView,
                    layerSlot: &coordinator.spokenWordBackdropLayer,
                    activeWordRange: effectiveWordRange,
                    isDarkSurface: isDarkSurface
                )
            }
            coordinator.lastSpokenRange = effectiveSpokenRange
            coordinator.lastActiveWordRange = effectiveWordRange
        } else if !isNarrationTrack && coordinator.spokenWordBackdropLayer != nil {
            TextKit2SpokenWordBackdrop.update(
                on: textView,
                layerSlot: &coordinator.spokenWordBackdropLayer,
                activeWordRange: nil,
                isDarkSurface: isDarkSurface
            )
            coordinator.lastActiveWordRange = nil
        }
    }

    static func resolvedCJKOpticalParameters(
        text: String,
        font: UIFont,
        cjkFont: UIFont?,
        paragraphRole: ReaderParagraphRole,
        isNarrationCaption: Bool
    ) -> (emSize: Double, boundaryKern: Double, ideographTracking: Double) {
        let effectiveRole: ReaderParagraphRole = isNarrationCaption ? .narrationCaption : paragraphRole
        guard effectiveRole != .code,
              text.unicodeScalars.contains(where: CJKOpticalKerning.isCJKIdeographScalar) else {
            return (0, 0, 0)
        }
        let emSize = Double(cjkFont?.pointSize ?? font.pointSize)
        let boundary = CJKOpticalKerning.boundaryKern(forFontSize: emSize)
        let allowsTracking: Bool = switch effectiveRole {
        case .prose, .blockquote, .listItem:
            ReaderTypographyMetrics.isCJKDominant(text)
        case .heading, .caption, .narrationCaption, .code:
            false
        }
        let tracking = allowsTracking ? CJKOpticalKerning.ideographTracking(forFontSize: emSize) : 0.0
        return (emSize, boundary, tracking)
    }

    func applyCJKOpticalKerning(to attributed: NSMutableAttributedString) {
        let cjkOptical = Self.resolvedCJKOpticalParameters(
            text: text, font: font, cjkFont: cjkFont,
            paragraphRole: paragraphRole, isNarrationCaption: isNarrationCaption
        )
        guard cjkOptical.boundaryKern > 0 || cjkOptical.ideographTracking > 0 else { return }
        let adjustments = CJKOpticalKerning.proseAdjustments(
            in: text,
            fontSize: cjkOptical.emSize,
            includeIdeographTracking: cjkOptical.ideographTracking > 0
        )
        for adjustment in adjustments {
            let range = NSRange(location: adjustment.utf16Location, length: adjustment.utf16Length)
            if range.location >= 0 && range.location + range.length <= attributed.length {
                attributed.addAttribute(.kern, value: CGFloat(adjustment.kern), range: range)
            }
        }
    }

    @MainActor
    static func makeFallbackMetricsKey(for attributed: NSAttributedString) -> TextKit2LayoutMetricsKey {
        let primaryFont = (attributed.length > 0 ? attributed.attribute(.font, at: 0, effectiveRange: nil) as? UIFont : nil)
            ?? UIFont.systemFont(ofSize: 17)
        let style = (attributed.length > 0 ? attributed.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle : nil)
        var secondaryFont: UIFont?
        var minPositiveKern: CGFloat = 0
        var maxPositiveKern: CGFloat = 0
        if attributed.length > 0 {
            let fullRange = NSRange(location: 0, length: attributed.length)
            attributed.enumerateAttribute(.font, in: fullRange, options: []) { value, _, stop in
                if let candidate = value as? UIFont, candidate.fontName != primaryFont.fontName { secondaryFont = candidate; stop.pointee = true }
            }
            attributed.enumerateAttribute(.kern, in: fullRange, options: []) { value, _, _ in
                let k: CGFloat
                if let cg = value as? CGFloat {
                    k = cg
                } else if let dbl = value as? Double {
                    k = CGFloat(dbl)
                } else {
                    return
                }
                guard k.isFinite, k > 0 else { return }
                if minPositiveKern == 0 || k < minPositiveKern { minPositiveKern = k }
                if k > maxPositiveKern { maxPositiveKern = k }
            }
        }
        return TextKit2LayoutMetricsKey(
            text: attributed.string, fontName: primaryFont.fontName, fontSizeTenths: safeMetricInt(primaryFont.pointSize, scale: 10),
            cascadePrimaryName: ReaderFontCache.shared.cascadeKey(for: primaryFont), cjkFontName: secondaryFont?.fontName,
            cjkFontSizeTenths: secondaryFont.map { safeMetricInt($0.pointSize, scale: 10) } ?? 0,
            lineSpacingTenths: safeMetricInt(style?.lineSpacing ?? 0, scale: 10),
            targetLineHeightTenths: safeMetricInt(style?.minimumLineHeight ?? 0, scale: 10),
            minimumLineHeightTenths: safeMetricInt(style?.minimumLineHeight ?? 0, scale: 10),
            maximumLineHeightTenths: safeMetricInt(style?.maximumLineHeight ?? 0, scale: 10),
            alignmentRawValue: (style?.alignment ?? .natural).rawValue,
            lineBreakStrategyRawValue: (style?.lineBreakStrategy ?? []).rawValue,
            cjkPunctuationCompression: ReaderFontCache.shared.isCJKPunctuationCompressed(for: primaryFont),
            cjkTrackingHundredths: safeMetricInt(minPositiveKern, scale: 100),
            cjkOpticalKernHundredths: safeMetricInt(maxPositiveKern, scale: 100),
            richSpans: []
        )
    }
}
#endif
