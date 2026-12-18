import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit

/// Bounded `@MainActor` UIFont cache keyed by typography parameters + active Dynamic Type category.
/// Eliminates repeated `UIFontDescriptor` + `.cascadeList` + `UIFontMetrics` allocations on scroll.
@MainActor
final class ReaderFontCache {
    static let shared = ReaderFontCache()

    private struct PairedKey: Hashable {
        let family: ReaderFontFamily; let chineseFont: ReaderChineseFontFamily
        let sizeTenths: Int; let italic: Bool; let bold: Bool; let isTitle: Bool
        let opticalScaleThousandths: Int; let contentSizeCategory: String
    }

    private struct ChineseKey: Hashable {
        let chineseFont: ReaderChineseFontFamily; let sizeTenths: Int
        let bold: Bool; let opticalScaleThousandths: Int; let contentSizeCategory: String
    }

    private static let maxEntries = 128
    private var pairedCache: [PairedKey: UIFont] = [:]
    private var chineseCache: [ChineseKey: UIFont] = [:]
    private var cascadeTagByFontID: [ObjectIdentifier: String] = [:]
    private var lastContentSizeCategory: String = ""

    private init() {}

    private static var activeContentSizeCategory: String {
        let traitCategory = UITraitCollection.current.preferredContentSizeCategory
        return traitCategory != .unspecified ? traitCategory.rawValue : UIApplication.shared.preferredContentSizeCategory.rawValue
    }

    private func invalidateIfCategoryChanged(_ category: String) {
        guard lastContentSizeCategory != category else { return }
        pairedCache.removeAll(keepingCapacity: true)
        chineseCache.removeAll(keepingCapacity: true)
        cascadeTagByFontID.removeAll(keepingCapacity: true)
        lastContentSizeCategory = category
    }

    func cascadeKey(for font: UIFont) -> String? { cascadeTagByFontID[ObjectIdentifier(font)] }

    private static func safeRoundedInt(_ value: CGFloat, scale: CGFloat = 1, fallback: Int = 0) -> Int {
        let scaled = value * scale
        guard scaled.isFinite else { return fallback }
        let clamped = min(max(scaled.rounded(), -1_000_000), 1_000_000)
        return Int(clamped)
    }

    func pairedFont(
        family: ReaderFontFamily, chineseFont: ReaderChineseFontFamily, size: CGFloat,
        italic: Bool, bold: Bool, isTitle: Bool, cjkOpticalScale: CGFloat, builder: () -> UIFont
    ) -> UIFont {
        let category = Self.activeContentSizeCategory
        invalidateIfCategoryChanged(category)
        let key = PairedKey(
            family: family, chineseFont: chineseFont, sizeTenths: Self.safeRoundedInt(size, scale: 10),
            italic: italic, bold: bold, isTitle: isTitle,
            opticalScaleThousandths: Self.safeRoundedInt(cjkOpticalScale, scale: 1000), contentSizeCategory: category
        )
        if let cached = pairedCache[key] { return cached }
        if pairedCache.count >= Self.maxEntries {
            pairedCache.removeAll(keepingCapacity: true); cascadeTagByFontID.removeAll(keepingCapacity: true)
        }
        let built = builder()
        pairedCache[key] = built
        if family.isLatinScript { cascadeTagByFontID[ObjectIdentifier(built)] = chineseFont.rawValue }
        return built
    }

    func chineseBodyFont(
        chineseFont: ReaderChineseFontFamily, size: CGFloat, bold: Bool, opticalScale: CGFloat, builder: () -> UIFont
    ) -> UIFont {
        let category = Self.activeContentSizeCategory
        invalidateIfCategoryChanged(category)
        let key = ChineseKey(
            chineseFont: chineseFont, sizeTenths: Self.safeRoundedInt(size, scale: 10),
            bold: bold, opticalScaleThousandths: Self.safeRoundedInt(opticalScale, scale: 1000), contentSizeCategory: category
        )
        if let cached = chineseCache[key] { return cached }
        if chineseCache.count >= Self.maxEntries { chineseCache.removeAll(keepingCapacity: true) }
        let built = builder()
        chineseCache[key] = built
        return built
    }
}

extension ReaderFontFamily {
    /// Returns the exact matching `UIFont` for TextKit 2 & SwiftUI prose rendering,
    /// pairing the selected Latin typeface with an explicit `UIFontDescriptor` cascade list
    /// so CJK glyphs and punctuation render in the user's chosen Chinese font (default: 思源宋体)
    /// rather than falling back to mismatched system PingFang SC.
    @MainActor
    public func bodyUIFont(
        size: CGFloat,
        italic: Bool = false,
        chineseFont: ReaderChineseFontFamily = .notoSerifSC,
        cjkOpticalScale: CGFloat = 0.92
    ) -> UIFont {
        ReaderFontCache.shared.pairedFont(
            family: self,
            chineseFont: chineseFont,
            size: size,
            italic: italic,
            bold: false,
            isTitle: false,
            cjkOpticalScale: cjkOpticalScale
        ) {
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
    }

    /// Returns a paired bold title/heading `UIFont` cascading Latin -> Chinese script font.
    @MainActor
    public func titleUIFont(
        size: CGFloat,
        chineseFont: ReaderChineseFontFamily = .notoSerifSC,
        cjkOpticalScale: CGFloat = 0.94
    ) -> UIFont {
        ReaderFontCache.shared.pairedFont(
            family: self,
            chineseFont: chineseFont,
            size: size,
            italic: false,
            bold: true,
            isTitle: true,
            cjkOpticalScale: cjkOpticalScale
        ) {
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
    }

    private func resolvedBaseUIFont(size: CGFloat, bold: Bool) -> UIFont {
        let weight: UIFont.Weight = bold ? .bold : .regular
        let charterFallback = { UIFont(name: bold ? "Charter-Bold" : "Charter-Roman", size: size) ?? UIFont.systemFont(ofSize: size, weight: weight) }
        switch self {
        case .newsreader: return UIFont(name: bold ? "NewsreaderRoman-Bold" : "Newsreader16pt-Regular", size: size) ?? charterFallback()
        case .literata: return UIFont(name: bold ? "Literata-Regular_Bold" : "Literata-Regular", size: size) ?? charterFallback()
        case .sourceSerif4: return UIFont(name: bold ? "SourceSerif4Roman-Bold" : "SourceSerif4Roman-Regular", size: size) ?? charterFallback()
        case .charter: return charterFallback()
        case .newYork:
            let sys = UIFont.systemFont(ofSize: size, weight: weight)
            return sys.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: size) } ?? sys
        case .inter: return UIFont(name: bold ? "Inter-Regular_Bold" : "Inter-Regular", size: size) ?? UIFont.systemFont(ofSize: size, weight: weight)
        case .sfPro: return UIFont.systemFont(ofSize: size, weight: weight)
        case .avenirNext: return UIFont(name: bold ? "AvenirNext-DemiBold" : "AvenirNext-Regular", size: size) ?? UIFont.systemFont(ofSize: size, weight: weight)
        case .atkinson: return UIFont(name: bold ? "AtkinsonHyperlegible-Bold" : "AtkinsonHyperlegible-Regular", size: size) ?? UIFont.systemFont(ofSize: size, weight: weight)
        case .mono: return UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        case .lxgwWenKai: return UIFont(name: "LXGWWenKaiTC-Regular", size: size) ?? UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .notoSerifSC: return UIFont(name: bold ? "NotoSerifSC-Bold" : "NotoSerifSC-Regular", size: size) ?? UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .zhuqueFangsong: return UIFont(name: "ZhuqueFangsong-Regular", size: size) ?? UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .pingFang: return UIFont(name: bold ? "PingFangSC-Semibold" : "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .shipporiMincho: return UIFont(name: "ShipporiMincho-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .gowunBatang: return UIFont(name: "GowunBatang-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .ebGaramond: return UIFont(name: bold ? "EBGaramond-Bold" : "EBGaramond-Regular", size: size) ?? UIFont(name: bold ? "Charter-Bold" : "Charter-Roman", size: size) ?? UIFont.systemFont(ofSize: size)
        case .vollkorn: return UIFont(name: bold ? "VollkornRoman-Bold" : "Vollkorn-Regular", size: size) ?? UIFont(name: bold ? "Charter-Bold" : "Charter-Roman", size: size) ?? UIFont.systemFont(ofSize: size)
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
    @MainActor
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
    @MainActor
    public func chineseBodyUIFont(
        size: CGFloat? = nil,
        bold: Bool = false,
        opticalScale: CGFloat = 0.92
    ) -> UIFont {
        let baseSize = size ?? CGFloat(fontSize)
        return ReaderFontCache.shared.chineseBodyFont(
            chineseFont: chineseFontFamily,
            size: baseSize,
            bold: bold,
            opticalScale: opticalScale
        ) {
            let cjkSize = max(12.5, (baseSize * opticalScale * 2).rounded() / 2)
            let psName = bold ? chineseFontFamily.boldPostScriptName : chineseFontFamily.regularPostScriptName
            let raw = UIFont(name: psName, size: cjkSize)
                ?? UIFont(name: chineseFontFamily.regularPostScriptName, size: cjkSize)
                ?? UIFont.systemFont(ofSize: cjkSize, weight: bold ? .semibold : .regular)
            return UIFontMetrics(forTextStyle: .body).scaledFont(for: raw)
        }
    }

    /// Optically balanced mixed Latin+Chinese font for bilingual translation blocks
    /// (Latin nouns stay in the chosen Latin font; Chinese prose & punctuation render in `chineseFontFamily`).
    @MainActor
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

    @MainActor
    public func pairedBodyFont(size: CGFloat? = nil) -> Font {
        Font(pairedBodyUIFont(size: size))
    }

    @MainActor
    public func pairedTranslationFont(size: CGFloat? = nil) -> Font {
        Font(pairedTranslationUIFont(size: size))
    }

    @MainActor
    public func pairedTitleFont(size: CGFloat) -> Font {
        Font(fontFamily.titleUIFont(size: size, chineseFont: chineseFontFamily))
    }

    @MainActor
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

struct TextKit2LayoutMetricsKey: Hashable {
    let text: String; let fontName: String; let fontSizeTenths: Int; let cascadePrimaryName: String?
    let cjkFontName: String?; let cjkFontSizeTenths: Int; let lineSpacingTenths: Int; let richSpans: [RichSpan]
}

struct TextKit2AttributedKey: Hashable { let metrics: TextKit2LayoutMetricsKey; let primaryColorRGBA: UInt32 }

struct TextKit2AnnotationKey: Hashable {
    let id: String; let utf16Start: Int?; let utf16Length: Int?; let quotedText: String
    let noteBody: String; let color: HighlightColor; let presentationStyle: HighlightPresentationStyle; let track: HighlightTrack
}

struct TextKit2BaseKey: Hashable {
    let metrics: TextKit2LayoutMetricsKey; let primaryColorRGBA: UInt32; let dimmedColorRGBA: UInt32
    let locatorID: String; let track: HighlightTrack; let viewLanguage: String; let isDarkSurface: Bool
    let isAudioPlayingBlock: Bool; let searchMatchRanges: [NSRange]; let activeSearchMatchRange: NSRange?
    let annotations: [TextKit2AnnotationKey]
}

/// Bounded `@MainActor` `NSCache` for TextKit 2 measured heights and clean immutable `NSAttributedString`s.
/// Uses exact structural `Hashable`/`Equatable` key boxes (zero hash-collision risk, auto-purges under memory pressure).
@MainActor
final class TextKit2LayoutCache {
    static let shared = TextKit2LayoutCache()

    private final class KeyBox<Key: Hashable>: NSObject {
        let value: Key
        private let cachedHash: Int
        init(_ value: Key) { self.value = value; self.cachedHash = value.hashValue }
        override var hash: Int { cachedHash }
        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? KeyBox<Key> else { return false }
            return cachedHash == other.cachedHash && value == other.value
        }
    }

    private final class HeightBox: NSObject { let height: CGFloat; init(_ height: CGFloat) { self.height = height } }
    private struct SizedLayoutKey: Hashable { let metrics: TextKit2LayoutMetricsKey; let widthHalfPoints: Int }

    private let heightCache = NSCache<KeyBox<SizedLayoutKey>, HeightBox>()
    private let attributedCache = NSCache<KeyBox<TextKit2AttributedKey>, NSAttributedString>()

    private init() { heightCache.countLimit = 400; attributedCache.countLimit = 250 }

    func cachedHeight(for metrics: TextKit2LayoutMetricsKey, width: CGFloat) -> CGFloat? {
        guard width.isFinite, width > 0, width <= 16_384 else { return nil }
        return heightCache.object(forKey: KeyBox(SizedLayoutKey(metrics: metrics, widthHalfPoints: Int((width * 2).rounded()))))?.height
    }
    func storeHeight(_ height: CGFloat, for metrics: TextKit2LayoutMetricsKey, width: CGFloat) {
        guard width.isFinite, width > 0, width <= 16_384, height.isFinite, height > 0 else { return }
        heightCache.setObject(HeightBox(height), forKey: KeyBox(SizedLayoutKey(metrics: metrics, widthHalfPoints: Int((width * 2).rounded()))))
    }
    func cachedAttributedString(for key: TextKit2AttributedKey) -> NSAttributedString? { attributedCache.object(forKey: KeyBox(key)) }
    func storeAttributedString(_ attributed: NSAttributedString, for key: TextKit2AttributedKey) { attributedCache.setObject(attributed, forKey: KeyBox(key)) }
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
    var followsSpokenLine: Bool = false
    var isNarrationCaption: Bool = false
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
        var lastBaseKey: TextKit2BaseKey?
        var lastLayoutMetricsKey: TextKit2LayoutMetricsKey?
        var lastMeasuredBaseKey: TextKit2BaseKey?
        var lastMeasuredWidth: CGFloat?
        var lastMeasuredSize: CGSize?
        var lastSpokenRange: NSRange?
        let speechFollow = NarrationLineFollow()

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
        textView.isSelectable = !isNarrationCaption
        textView.isUserInteractionEnabled = !isNarrationCaption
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
        if !isNarrationCaption {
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
        }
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
        context.coordinator.lastLocatorID = locatorID
        context.coordinator.lastTrack = track
        context.coordinator.lastViewLanguage = viewLanguage
        context.coordinator.lastArticleDetectedLanguage = articleDetectedLanguage
        context.coordinator.lastContentVersion = contentVersion
        context.coordinator.lastSearchMatchRanges = searchMatchRanges
        context.coordinator.lastActiveSearchMatchRange = activeSearchMatchRange

        let sortedAnnotations = paragraphAnnotations.count > 1
            ? paragraphAnnotations.sorted { $0.createdAt < $1.createdAt }
            : paragraphAnnotations
        let isNarrationTrack = isAudioPlayingBlock && audioTickState?.matches(text: text, track: track) == true
        let spokenRange: NSRange? = isNarrationTrack ? audioTickState?.activeSpokenRange : nil
        defer {
            context.coordinator.speechFollow.revealSpeechLine(in: textView, range: followsSpokenLine ? spokenRange : nil)
        }
        let metricsKey = TextKit2LayoutMetricsKey(
            text: text,
            fontName: font.fontName,
            fontSizeTenths: Self.safeMetricInt(font.pointSize, scale: 10),
            cascadePrimaryName: ReaderFontCache.shared.cascadeKey(for: font),
            cjkFontName: cjkFont?.fontName,
            cjkFontSizeTenths: cjkFont.map { Self.safeMetricInt($0.pointSize, scale: 10) } ?? 0,
            lineSpacingTenths: Self.safeMetricInt(lineSpacing, scale: 10),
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

        if context.coordinator.lastBaseKey != baseKey {
            let savedSelection: NSRange? = (textView.text == text && textView.selectedRange.location != NSNotFound)
                ? textView.selectedRange
                : nil
            let isCleanCacheable = !isNarrationTrack && searchMatchRanges.isEmpty && sortedAnnotations.isEmpty
            let attributedKey = TextKit2AttributedKey(metrics: metricsKey, primaryColorRGBA: primaryRGBA)
            let resolvedHighlights: [ResolvedHighlight]
            let finalAttributed: NSAttributedString

            if isCleanCacheable, let cached = TextKit2LayoutCache.shared.cachedAttributedString(for: attributedKey) {
                resolvedHighlights = []
                finalAttributed = cached
            } else {
                let paragraphStyle = NSMutableParagraphStyle()
                paragraphStyle.lineSpacing = lineSpacing
                paragraphStyle.lineBreakMode = .byWordWrapping

                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: isNarrationTrack ? dimmedColor : primaryColor,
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
                    finalAttributed = attributed
                }
            }
            textView.attributedText = finalAttributed
            if let savedSelection {
                let maxLength = finalAttributed.length
                let clampedLoc = min(savedSelection.location, maxLength)
                let clampedLen = min(savedSelection.length, max(0, maxLength - clampedLoc))
                textView.selectedRange = NSRange(location: clampedLoc, length: clampedLen)
            }
            context.coordinator.lastBaseKey = baseKey
            context.coordinator.lastLayoutMetricsKey = metricsKey
            context.coordinator.lastMeasuredBaseKey = nil
            context.coordinator.lastMeasuredWidth = nil
            context.coordinator.lastMeasuredSize = nil
            context.coordinator.lastSpokenRange = spokenRange
            context.coordinator.lastResolvedHighlights = resolvedHighlights
            context.coordinator.lastIsDarkSurface = isDarkSurface
            if !resolvedHighlights.isEmpty || context.coordinator.yellowBackdropLayer != nil {
                updateMinimalYellowBackdropLayer(
                    on: textView,
                    coordinator: context.coordinator,
                    highlights: resolvedHighlights,
                    isDarkSurface: isDarkSurface
                )
            }
            return
        }

        // Fast path: Only the spoken word range changed -> mutate foregroundColor in-place
        // on NSTextStorage without touching font/paragraph metrics (0 layout reflow).
        // Skip while the user has an active text selection so handles are not dismissed.
        if isNarrationTrack && context.coordinator.lastSpokenRange != spokenRange && textView.selectedRange.length == 0 {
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
        let rawWidth = proposal.width ?? 350
        guard rawWidth > 0, !rawWidth.isNaN else { return nil }

        // SwiftUI HStack probes children with `.infinity` width (e.g. list_item / blockquote).
        // Never convert `.infinity` to Int or cache an unbounded probe.
        guard rawWidth.isFinite else {
            let previousContainerSize = textView.textContainer.size
            textView.textContainer.size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            defer { textView.textContainer.size = previousContainerSize }
            if let textLayoutManager = textView.textLayoutManager {
                textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
                let bounds = textLayoutManager.usageBoundsForTextContainer
                let finiteWidth = bounds.width.isFinite ? max(ceil(bounds.width), 1) : 350
                let finiteHeight = bounds.height.isFinite ? max(ceil(bounds.height), ceil(font.lineHeight)) : ceil(font.lineHeight)
                return CGSize(width: finiteWidth, height: finiteHeight)
            }
            let fitted = textView.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
            let finiteWidth = fitted.width.isFinite ? max(ceil(fitted.width), 1) : 350
            let finiteHeight = fitted.height.isFinite ? max(ceil(fitted.height), ceil(font.lineHeight)) : ceil(font.lineHeight)
            return CGSize(width: finiteWidth, height: finiteHeight)
        }
        let targetWidth = rawWidth

        let coordinator = context.coordinator
        if let currentKey = coordinator.lastBaseKey,
           currentKey == coordinator.lastMeasuredBaseKey,
           let lastWidth = coordinator.lastMeasuredWidth,
           abs(lastWidth - targetWidth) < 0.5,
           abs(textView.textContainer.size.width - targetWidth) < 0.5,
           let cachedSize = coordinator.lastMeasuredSize {
            return cachedSize
        }

        if abs(textView.textContainer.size.width - targetWidth) > 0.5 {
            textView.textContainer.size = CGSize(width: targetWidth, height: .greatestFiniteMagnitude)
        }

        if let metricsKey = coordinator.lastLayoutMetricsKey,
           let cachedHeight = TextKit2LayoutCache.shared.cachedHeight(for: metricsKey, width: targetWidth) {
            if !coordinator.lastResolvedHighlights.isEmpty || coordinator.yellowBackdropLayer != nil {
                updateMinimalYellowBackdropLayer(
                    on: textView,
                    coordinator: coordinator,
                    highlights: coordinator.lastResolvedHighlights,
                    isDarkSurface: coordinator.lastIsDarkSurface
                )
            }
            let size = CGSize(width: targetWidth, height: cachedHeight)
            coordinator.lastMeasuredBaseKey = coordinator.lastBaseKey
            coordinator.lastMeasuredWidth = targetWidth
            coordinator.lastMeasuredSize = size
            return size
        }

        let measuredHeight: CGFloat
        if let textLayoutManager = textView.textLayoutManager {
            textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
            if !coordinator.lastResolvedHighlights.isEmpty || coordinator.yellowBackdropLayer != nil {
                updateMinimalYellowBackdropLayer(
                    on: textView,
                    coordinator: coordinator,
                    highlights: coordinator.lastResolvedHighlights,
                    isDarkSurface: coordinator.lastIsDarkSurface
                )
            }
            let bounds = textLayoutManager.usageBoundsForTextContainer
            measuredHeight = max(ceil(bounds.height), ceil(font.lineHeight))
        } else {
            let fitted = textView.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
            measuredHeight = ceil(fitted.height)
        }

        let size = CGSize(width: targetWidth, height: measuredHeight)
        if let metricsKey = coordinator.lastLayoutMetricsKey {
            TextKit2LayoutCache.shared.storeHeight(measuredHeight, for: metricsKey, width: targetWidth)
        }
        coordinator.lastMeasuredBaseKey = coordinator.lastBaseKey
        coordinator.lastMeasuredWidth = targetWidth
        coordinator.lastMeasuredSize = size
        return size
    }

    private static func safeMetricInt(_ value: CGFloat, scale: CGFloat) -> Int {
        let scaled = value * scale
        guard scaled.isFinite else { return 0 }
        let clamped = min(max(scaled.rounded(), -1_000_000), 1_000_000)
        return Int(clamped)
    }

    private static func colorKey(_ color: UIColor) -> UInt32 {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if !color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            color.resolvedColor(with: UITraitCollection.current).getRed(&r, green: &g, blue: &b, alpha: &a)
        }
        let rb = UInt32(max(0, min(255, safeMetricInt(r, scale: 255))))
        let gb = UInt32(max(0, min(255, safeMetricInt(g, scale: 255))))
        let bb = UInt32(max(0, min(255, safeMetricInt(b, scale: 255))))
        let ab = UInt32(max(0, min(255, safeMetricInt(a, scale: 255))))
        return (rb << 24) | (gb << 16) | (bb << 8) | ab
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
            coordinator.yellowBackdropLayer?.removeFromSuperlayer()
            coordinator.yellowBackdropLayer = nil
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
