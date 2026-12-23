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
    private var punctuationCompressedFontIDs: Set<ObjectIdentifier> = []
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
        punctuationCompressedFontIDs.removeAll(keepingCapacity: true)
        lastContentSizeCategory = category
    }

    func cascadeKey(for font: UIFont) -> String? { cascadeTagByFontID[ObjectIdentifier(font)] }
    func isCJKPunctuationCompressed(for font: UIFont) -> Bool { punctuationCompressedFontIDs.contains(ObjectIdentifier(font)) }
    func markCJKPunctuationCompressed(_ font: UIFont, compressed: Bool) {
        let id = ObjectIdentifier(font)
        if compressed { punctuationCompressedFontIDs.insert(id) } else { punctuationCompressedFontIDs.remove(id) }
    }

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
        size: CGFloat, italic: Bool = false,
        chineseFont: ReaderChineseFontFamily = .notoSerifSC, cjkOpticalScale: CGFloat = 0.95
    ) -> UIFont {
        ReaderFontCache.shared.pairedFont(
            family: self, chineseFont: chineseFont, size: size,
            italic: italic, bold: false, isTitle: false, cjkOpticalScale: cjkOpticalScale
        ) {
            let base = resolvedBaseUIFont(size: size, bold: false)
            let styled: UIFont = if italic, let italicDesc = base.fontDescriptor.withSymbolicTraits(.traitItalic) {
                UIFont(descriptor: italicDesc, size: size)
            } else { base }
            let cascaded = applyCJKCascade(to: styled, latinSize: size, bold: false, chineseFont: chineseFont, cjkOpticalScale: cjkOpticalScale)
            let scaled = UIFontMetrics(forTextStyle: .body).scaledFont(for: cascaded)
            if !self.isLatinScript {
                let (featured, compressed) = ReaderCJKTypographySupport.applyOpticalPunctuationCompression(to: scaled)
                ReaderFontCache.shared.markCJKPunctuationCompressed(featured, compressed: compressed)
                return featured
            }
            return scaled
        }
    }

    /// Returns a paired bold title/heading `UIFont` cascading Latin -> Chinese script font.
    @MainActor
    public func titleUIFont(
        size: CGFloat, chineseFont: ReaderChineseFontFamily = .notoSerifSC, cjkOpticalScale: CGFloat = 0.95
    ) -> UIFont {
        ReaderFontCache.shared.pairedFont(
            family: self, chineseFont: chineseFont, size: size,
            italic: false, bold: true, isTitle: true, cjkOpticalScale: cjkOpticalScale
        ) {
            let base = resolvedBaseUIFont(size: size, bold: true)
            let cascaded = applyCJKCascade(to: base, latinSize: size, bold: true, chineseFont: chineseFont, cjkOpticalScale: cjkOpticalScale)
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

    @MainActor
    private func applyCJKCascade(
        to baseFont: UIFont, latinSize: CGFloat, bold: Bool,
        chineseFont: ReaderChineseFontFamily, cjkOpticalScale: CGFloat
    ) -> UIFont {
        guard isLatinScript else { return baseFont }
        let cjkSize = max(12, (latinSize * cjkOpticalScale * 2).rounded() / 2)
        let zhName = bold ? chineseFont.boldPostScriptName : chineseFont.regularPostScriptName
        let zhDescriptor = ReaderCJKTypographySupport.applyOpticalPunctuationDescriptor(
            to: UIFontDescriptor(name: zhName, size: cjkSize), size: cjkSize
        )
        var cascadeDescriptors: [UIFontDescriptor] = [
            zhDescriptor,
            UIFontDescriptor(name: "ShipporiMincho-Regular", size: cjkSize),
            UIFontDescriptor(name: "GowunBatang-Regular", size: cjkSize)
        ]
        if let existing = baseFont.fontDescriptor.object(forKey: .cascadeList) as? [UIFontDescriptor] {
            cascadeDescriptors.append(contentsOf: existing)
        }
        return UIFont(descriptor: baseFont.fontDescriptor.addingAttributes([.cascadeList: cascadeDescriptors]), size: latinSize)
    }
}

extension ReaderAppearanceSettings {
    @MainActor
    public func pairedBodyUIFont(size: CGFloat? = nil, italic: Bool = false) -> UIFont {
        fontFamily.bodyUIFont(size: size ?? CGFloat(fontSize), italic: italic, chineseFont: chineseFontFamily, cjkOpticalScale: 0.95)
    }

    @MainActor
    public func chineseBodyUIFont(size: CGFloat? = nil, bold: Bool = false, opticalScale: CGFloat = 0.95) -> UIFont {
        let baseSize = size ?? CGFloat(fontSize)
        return ReaderFontCache.shared.chineseBodyFont(
            chineseFont: chineseFontFamily, size: baseSize, bold: bold, opticalScale: opticalScale
        ) {
            let cjkSize = max(12.5, (baseSize * opticalScale * 2).rounded() / 2)
            let psName = bold ? chineseFontFamily.boldPostScriptName : chineseFontFamily.regularPostScriptName
            let raw = UIFont(name: psName, size: cjkSize)
                ?? UIFont(name: chineseFontFamily.regularPostScriptName, size: cjkSize)
                ?? UIFont.systemFont(ofSize: cjkSize, weight: bold ? .semibold : .regular)
            let scaled = UIFontMetrics(forTextStyle: .body).scaledFont(for: raw)
            let (featured, compressed) = ReaderCJKTypographySupport.applyOpticalPunctuationCompression(to: scaled)
            ReaderFontCache.shared.markCJKPunctuationCompressed(featured, compressed: compressed)
            return featured
        }
    }

    @MainActor
    public func pairedTranslationUIFont(size: CGFloat? = nil) -> UIFont {
        let latinTranslationSize = max(14, (size ?? CGFloat(fontSize)) - 0.5)
        let cjkRatio = opticalChineseBodySize / max(1, latinTranslationSize)
        return fontFamily.bodyUIFont(
            size: latinTranslationSize, italic: false,
            chineseFont: chineseFontFamily, cjkOpticalScale: min(0.96, max(0.88, cjkRatio))
        )
    }

    @MainActor public func pairedBodyFont(size: CGFloat? = nil) -> Font { Font(pairedBodyUIFont(size: size)) }
    @MainActor public func pairedTranslationFont(size: CGFloat? = nil) -> Font { Font(pairedTranslationUIFont(size: size)) }
    @MainActor public func pairedTitleFont(size: CGFloat) -> Font { Font(fontFamily.titleUIFont(size: size, chineseFont: chineseFontFamily)) }

    @MainActor
    public func pairedHeadingFont(level: Int, baseSize: CGFloat) -> Font {
        let multiplier: CGFloat = switch level { case 1: 1.42; case 2: 1.22; default: 1.10 }
        return pairedTitleFont(size: baseSize * multiplier)
    }
}

struct TextKit2LayoutMetricsKey: Hashable {
    let text: String; let fontName: String; let fontSizeTenths: Int; let cascadePrimaryName: String?
    let cjkFontName: String?; let cjkFontSizeTenths: Int; let lineSpacingTenths: Int
    let targetLineHeightTenths: Int; let minimumLineHeightTenths: Int; let maximumLineHeightTenths: Int
    let alignmentRawValue: Int; let lineBreakStrategyRawValue: UInt; let cjkPunctuationCompression: Bool
    let cjkTrackingHundredths: Int; let cjkOpticalKernHundredths: Int; let richSpans: [RichSpan]

    init(
        text: String, fontName: String, fontSizeTenths: Int, cascadePrimaryName: String?, cjkFontName: String?,
        cjkFontSizeTenths: Int, lineSpacingTenths: Int, targetLineHeightTenths: Int, minimumLineHeightTenths: Int,
        maximumLineHeightTenths: Int, alignmentRawValue: Int, lineBreakStrategyRawValue: UInt,
        cjkPunctuationCompression: Bool, cjkTrackingHundredths: Int = 0, cjkOpticalKernHundredths: Int = 0,
        richSpans: [RichSpan]
    ) {
        self.text = text; self.fontName = fontName; self.fontSizeTenths = fontSizeTenths
        self.cascadePrimaryName = cascadePrimaryName; self.cjkFontName = cjkFontName
        self.cjkFontSizeTenths = cjkFontSizeTenths; self.lineSpacingTenths = lineSpacingTenths
        self.targetLineHeightTenths = targetLineHeightTenths; self.minimumLineHeightTenths = minimumLineHeightTenths
        self.maximumLineHeightTenths = maximumLineHeightTenths; self.alignmentRawValue = alignmentRawValue
        self.lineBreakStrategyRawValue = lineBreakStrategyRawValue; self.cjkPunctuationCompression = cjkPunctuationCompression
        self.cjkTrackingHundredths = cjkTrackingHundredths; self.cjkOpticalKernHundredths = cjkOpticalKernHundredths
        self.richSpans = richSpans
    }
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
    // Even a single display pixel can move a word onto another line. Look up
    // the height for the same container width that TextKit actually measured.
    private struct SizedLayoutKey: Hashable { let metrics: TextKit2LayoutMetricsKey; let width: CGFloat }

    private final class OffscreenTextKit2Measurer {
        let contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        let textContainer: NSTextContainer

        init() {
            let container = NSTextContainer(size: CGSize(width: 350, height: CGFloat.greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            container.widthTracksTextView = false
            container.heightTracksTextView = false
            self.textContainer = container
            layoutManager.textContainer = container
            contentStorage.addTextLayoutManager(layoutManager)
        }
    }

    private let heightCache = NSCache<KeyBox<SizedLayoutKey>, HeightBox>()
    private let attributedCache = NSCache<KeyBox<TextKit2AttributedKey>, NSAttributedString>()
    private lazy var offscreenMeasurer = OffscreenTextKit2Measurer()

    private init() { heightCache.countLimit = 1200; attributedCache.countLimit = 600 }

    func cachedHeight(for metrics: TextKit2LayoutMetricsKey, width: CGFloat) -> CGFloat? {
        guard width.isFinite, width > 0, width <= 16_384 else { return nil }
        return heightCache.object(forKey: KeyBox(SizedLayoutKey(metrics: metrics, width: width)))?.height
    }
    func storeHeight(_ height: CGFloat, for metrics: TextKit2LayoutMetricsKey, width: CGFloat) {
        guard width.isFinite, width > 0, width <= 16_384, height.isFinite, height > 0 else { return }
        heightCache.setObject(HeightBox(height), forKey: KeyBox(SizedLayoutKey(metrics: metrics, width: width)))
    }
    func cachedAttributedString(for key: TextKit2AttributedKey) -> NSAttributedString? { attributedCache.object(forKey: KeyBox(key)) }
    func storeAttributedString(_ attributed: NSAttributedString, for key: TextKit2AttributedKey) { attributedCache.setObject(attributed, forKey: KeyBox(key)) }

    /// Measures `attributedString` at `width` using one reusable offscreen TextKit 2 stack
    /// (`NSTextContentStorage` + `NSTextLayoutManager` + `NSTextContainer`) with the exact same
    /// layout rules and safety margin as live `TextKit2ParagraphView.sizeThatFits`, caching the result.
    func measureHeight(
        attributedString: NSAttributedString,
        width: CGFloat,
        metricsKey: TextKit2LayoutMetricsKey? = nil,
        minLineHeight: CGFloat? = nil
    ) -> CGFloat {
        guard width.isFinite, width > 0, width <= 16_384 else {
            return ceil(max(minLineHeight ?? 1, 1))
        }
        let resolvedKey = metricsKey ?? TextKit2ParagraphView.fallbackMetricsKey(for: attributedString)
        if let cached = cachedHeight(for: resolvedKey, width: width) {
            return cached
        }
        let floorHeight = TextKit2ParagraphView.resolvedLineHeightFloor(
            explicit: minLineHeight,
            attributedString: attributedString
        )
        let measurer = offscreenMeasurer
        measurer.textContainer.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        measurer.contentStorage.attributedString = attributedString
        defer { measurer.contentStorage.attributedString = NSAttributedString() }
        measurer.layoutManager.invalidateLayout(for: measurer.layoutManager.documentRange)
        let height = TextKit2ParagraphView.measureTextLayoutManagerHeight(
            measurer.layoutManager,
            minLineHeightFloor: floorHeight
        )
        storeHeight(height, for: resolvedKey, width: width)
        return height
    }
}

@MainActor
final class TextKit2BackdropLayoutHookView: UIView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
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
/// 5. **Leaf-Only Observation**: Receives value-type `spokenRange` / `activeWordRange` from
///    `SpokenTextKit2ParagraphView` or `StableSpokenText` only when this paragraph is actively spoken.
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
    let isNarrationTrack: Bool
    var spokenRange: NSRange? = nil
    var activeWordRange: NSRange? = nil
    var followsSpokenLine: Bool = false
    var isNarrationCaption: Bool = false
    var paragraphRole: ReaderParagraphRole = .prose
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
        var lastActiveWordRange: NSRange?
        let speechFollow = NarrationLineFollow()
        var spokenWordBackdropLayer: CAShapeLayer?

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
        var backdropLayoutHook: TextKit2BackdropLayoutHookView?
        var boundsObservation: NSKeyValueObservation?
        var needsBackdropRefresh: Bool = false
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
        var onOpenLink: ((URL) -> Void)?
        private var lastOpenedLinkURL: URL?
        private var lastOpenedLinkUptime: TimeInterval = -.infinity

        var hasActiveBackdrops: Bool {
            !lastResolvedHighlights.isEmpty || yellowBackdropLayer != nil
                || lastActiveWordRange != nil || spokenWordBackdropLayer != nil
        }

        func scheduleBackdropRefresh() {
            needsBackdropRefresh = true
            backdropLayoutHook?.setNeedsLayout()
        }

        func flushDeferredBackdropsIfNeeded(on textView: UITextView) {
            guard needsBackdropRefresh, textView.bounds.width > 0 else { return }
            needsBackdropRefresh = false
            let targetWidth = textView.bounds.width
            if textView.textContainer.size.width != targetWidth || textView.textContainer.size.height < 10_000_000 {
                textView.textContainer.size = CGSize(width: targetWidth, height: .greatestFiniteMagnitude)
            }
            if !lastResolvedHighlights.isEmpty || yellowBackdropLayer != nil {
                TextKit2SpokenWordBackdrop.updateYellowHighlights(
                    on: textView,
                    layerSlot: &yellowBackdropLayer,
                    ranges: lastResolvedHighlights.compactMap {
                        $0.backend == .minimalTightBackdrop && $0.range.length > 0 ? $0.range : nil
                    },
                    isDarkSurface: lastIsDarkSurface
                )
            }
            if lastActiveWordRange != nil || spokenWordBackdropLayer != nil {
                TextKit2SpokenWordBackdrop.update(
                    on: textView,
                    layerSlot: &spokenWordBackdropLayer,
                    activeWordRange: lastActiveWordRange,
                    isDarkSurface: lastIsDarkSurface
                )
            }
        }

        func openLink(_ url: URL) {
            let now = ProcessInfo.processInfo.systemUptime
            guard lastOpenedLinkURL != url || now - lastOpenedLinkUptime >= 0.35 else { return }
            lastOpenedLinkURL = url; lastOpenedLinkUptime = now
            if let onOpenLink { onOpenLink(url) } else { UIApplication.shared.open(url) }
        }

        /// Zero-allocation on-demand TextKit 2 hit-test; active `.link` spans take precedence over highlight menus.
        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let textView = recognizer.view as? UITextView, textView.selectedRange.length == 0 else { return }
            let point = recognizer.location(in: textView)
            if let linkURL = hitTestLink(at: point, in: textView) { openLink(linkURL); return }
            if !lastResolvedHighlights.isEmpty, let interaction = editMenuInteraction, let hit = hitTestHighlight(at: point, in: textView) {
                activeTappedAnnotation = hit.annotation; activeTappedQuote = hit.quote; activeTappedHighlight = hit
                interaction.presentEditMenu(with: UIEditMenuConfiguration(identifier: "readerpod.highlightMenu", sourcePoint: point))
                return
            }
            onTap?()
        }

        func hitTestLink(at point: CGPoint, in textView: UITextView) -> URL? {
            guard let attributed = textView.attributedText, attributed.length > 0,
                  let textLayoutManager = textView.textLayoutManager, let contentManager = textLayoutManager.textContentManager else { return nil }
            let containerPoint = CGPoint(x: point.x - textView.textContainerInset.left, y: point.y - textView.textContainerInset.top)
            let docStart = contentManager.documentRange.location
            var matchedURL: URL?
            attributed.enumerateAttribute(.link, in: NSRange(location: 0, length: attributed.length), options: []) { value, range, stop in
                guard range.length > 0, let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:)),
                      let startLoc = contentManager.location(docStart, offsetBy: range.location),
                      let endLoc = contentManager.location(startLoc, offsetBy: range.length),
                      let textRange = NSTextRange(location: startLoc, end: endLoc) else { return }
                textLayoutManager.ensureLayout(for: textRange)
                textLayoutManager.enumerateTextSegments(in: textRange, type: .highlight, options: []) { _, segmentFrame, _, _ in
                    guard segmentFrame.insetBy(dx: -4, dy: -4).contains(containerPoint) else { return true }
                    matchedURL = url
                    return false
                }
                if matchedURL != nil { stop.pointee = true }
            }
            return matchedURL
        }

        private func hitTestHighlight(at point: CGPoint, in textView: UITextView) -> ResolvedHighlight? {
            guard let textLayoutManager = textView.textLayoutManager,
                  let contentManager = textLayoutManager.textContentManager else { return nil }
            let docStart = contentManager.documentRange.location
            var matched: [ResolvedHighlight] = []
            for item in lastResolvedHighlights {
                guard item.range.location != NSNotFound, item.range.length > 0,
                      let startLoc = contentManager.location(docStart, offsetBy: item.range.location),
                      let endLoc = contentManager.location(startLoc, offsetBy: item.range.length),
                      let textRange = NSTextRange(location: startLoc, end: endLoc) else { continue }
                textLayoutManager.ensureLayout(for: textRange)
                var didHit = false
                textLayoutManager.enumerateTextSegments(in: textRange, type: .highlight, options: []) { _, segmentFrame, _, _ in
                    guard segmentFrame.insetBy(dx: -4, dy: -4).contains(point) else { return true }
                    didHit = true; return false
                }
                if didHit { matched.append(item) }
            }
            return matched.min { lhs, rhs in
                if lhs.range.length != rhs.range.length { return lhs.range.length < rhs.range.length }
                return (lhs.annotation?.createdAt ?? .distantPast) > (rhs.annotation?.createdAt ?? .distantPast)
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
                        self?.onCopyHighlight?()
                        if !quote.isEmpty { UIPasteboard.general.string = quote }
                        ClipboardLinkPromptModifier.markInternalCopyHandled()
                    } : nil,
                    onAskFolio: onAskFolioSelection.map { callback in { callback(quote) } },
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

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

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
                        HighlightColorPreference.lastSelected = color; callback(anchor, color, style); textView?.selectedTextRange = nil
                    }
                },
                onNote: onNoteSelection.map { callback in { [weak textView] in callback(anchor, selected); textView?.selectedTextRange = nil } },
                onAskFolio: onAskFolioSelection.map { callback in { [weak textView] in callback(selected); textView?.selectedTextRange = nil } },
                onListenFromHere: onListenFromHere.map { callback in { [weak textView] in callback(); textView?.selectedTextRange = nil } },
                onCopy: { [weak self, weak textView] in
                    self?.onCopyHighlight?()
                    UIPasteboard.general.string = selected
                    ClipboardLinkPromptModifier.markInternalCopyHandled()
                    textView?.selectedTextRange = nil
                }
            )
            return TextKit2SelectionMenuBuilder.buildSelectionMenu(defaultColor: defaultColor, suggestedActions: suggestedActions, handlers: handlers)
        }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = textItem.content { return UIAction { [weak self] _ in self?.openLink(url) } }
            return defaultAction
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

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
        textView.textContainer.widthTracksTextView = false
        textView.adjustsFontForContentSizeCategory = true
        textView.linkTextAttributes = [
            .foregroundColor: UIColor.tintColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.required, for: .vertical)
        let layoutHook = TextKit2BackdropLayoutHookView(frame: .zero)
        layoutHook.isUserInteractionEnabled = false
        layoutHook.isAccessibilityElement = false
        layoutHook.backgroundColor = .clear
        layoutHook.onLayout = { [weak coordinator = context.coordinator, weak textView] in
            guard let coordinator, let textView else { return }
            coordinator.flushDeferredBackdropsIfNeeded(on: textView)
        }
        textView.addSubview(layoutHook)
        context.coordinator.backdropLayoutHook = layoutHook
        context.coordinator.boundsObservation = textView.observe(\.bounds, options: [.old, .new]) { [weak coordinator = context.coordinator] observedTextView, change in
            MainActor.assumeIsolated {
                guard let coordinator, change.oldValue?.size != change.newValue?.size, coordinator.hasActiveBackdrops else { return }
                coordinator.needsBackdropRefresh = true
                coordinator.flushDeferredBackdropsIfNeeded(on: observedTextView)
            }
        }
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
        let openURLAction = context.environment.openURL
        context.coordinator.onOpenLink = { url in openURLAction(url) }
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
        let effectiveSpokenRange: NSRange? = isNarrationTrack ? spokenRange : nil
        let effectiveWordRange: NSRange? = (isNarrationTrack && !isNarrationCaption) ? activeWordRange : nil
        defer {
            context.coordinator.speechFollow.revealSpeechLine(in: textView, range: followsSpokenLine ? effectiveSpokenRange : nil)
        }
        let (metricsKey, paragraphStyle) = Self.buildMetricsKeyAndParagraphStyle(
            text: text, font: font, cjkFont: cjkFont, lineSpacing: lineSpacing,
            paragraphRole: paragraphRole, isNarrationCaption: isNarrationCaption, richSpans: richSpans
        )
        let primaryRGBA = Self.colorKey(primaryColor)
        let dimmedRGBA = Self.colorKey(dimmedColor)
        let annotationKeys: [TextKit2AnnotationKey] = sortedAnnotations.isEmpty ? [] : sortedAnnotations.map {
            TextKit2AnnotationKey(
                id: $0.id, utf16Start: $0.utf16Start, utf16Length: $0.utf16Length, quotedText: $0.quotedText,
                noteBody: $0.noteBody, color: $0.color, presentationStyle: $0.presentationStyle, track: $0.track
            )
        }
        let baseKey = TextKit2BaseKey(
            metrics: metricsKey, primaryColorRGBA: primaryRGBA, dimmedColorRGBA: dimmedRGBA,
            locatorID: locatorID, track: track, viewLanguage: viewLanguage, isDarkSurface: isDarkSurface,
            isAudioPlayingBlock: isNarrationTrack, searchMatchRanges: searchMatchRanges,
            activeSearchMatchRange: activeSearchMatchRange, annotations: annotationKeys
        )

        if context.coordinator.lastBaseKey != baseKey {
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
                    paragraphStyle: paragraphStyle, foregroundColor: isNarrationTrack ? dimmedColor : primaryColor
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
                        applySpokenColors(to: attributed, spokenRange: effectiveSpokenRange, primaryColor: primaryColor, dimmedColor: dimmedColor)
                    }
                    TextKit2HighlightPresentation.applyFindMatchHighlights(
                        to: attributed, matchRanges: searchMatchRanges, activeMatchRange: activeSearchMatchRange
                    )
                    finalAttributed = attributed
                }
            }
            textView.attributedText = finalAttributed
            textView.invalidateIntrinsicContentSize()
            if let savedSelection {
                let maxLength = finalAttributed.length
                let clampedLoc = min(savedSelection.location, maxLength)
                textView.selectedRange = NSRange(location: clampedLoc, length: min(savedSelection.length, max(0, maxLength - clampedLoc)))
            }
            context.coordinator.lastBaseKey = baseKey
            context.coordinator.lastLayoutMetricsKey = metricsKey
            context.coordinator.lastMeasuredBaseKey = nil
            context.coordinator.lastMeasuredWidth = nil
            context.coordinator.lastMeasuredSize = nil
            context.coordinator.lastSpokenRange = effectiveSpokenRange
            context.coordinator.lastActiveWordRange = effectiveWordRange
            context.coordinator.lastResolvedHighlights = resolvedHighlights
            context.coordinator.lastIsDarkSurface = isDarkSurface
            if !resolvedHighlights.isEmpty || context.coordinator.yellowBackdropLayer != nil {
                if textView.bounds.width > 0 {
                    syncContainerWidthToBounds(on: textView)
                    updateMinimalYellowBackdropLayer(on: textView, coordinator: context.coordinator, highlights: resolvedHighlights, isDarkSurface: isDarkSurface)
                } else {
                    context.coordinator.scheduleBackdropRefresh()
                }
            }
            if effectiveWordRange != nil || context.coordinator.spokenWordBackdropLayer != nil {
                if textView.bounds.width > 0 {
                    syncContainerWidthToBounds(on: textView)
                    TextKit2SpokenWordBackdrop.update(on: textView, layerSlot: &context.coordinator.spokenWordBackdropLayer, activeWordRange: effectiveWordRange, isDarkSurface: isDarkSurface)
                } else {
                    context.coordinator.scheduleBackdropRefresh()
                }
            }
            return
        }

        // Fast path: Only the spoken word range changed -> mutate foregroundColor in-place
        // on NSTextStorage without touching font/paragraph metrics (0 layout reflow).
        // Skip while the user has an active text selection so handles are not dismissed.
        let spokenChanged = context.coordinator.lastSpokenRange != effectiveSpokenRange
        let wordChanged = context.coordinator.lastActiveWordRange != effectiveWordRange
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
            if wordChanged || context.coordinator.spokenWordBackdropLayer != nil {
                TextKit2SpokenWordBackdrop.update(
                    on: textView,
                    layerSlot: &context.coordinator.spokenWordBackdropLayer,
                    activeWordRange: effectiveWordRange,
                    isDarkSurface: isDarkSurface
                )
            }
            context.coordinator.lastSpokenRange = effectiveSpokenRange
            context.coordinator.lastActiveWordRange = effectiveWordRange
        } else if !isNarrationTrack && context.coordinator.spokenWordBackdropLayer != nil {
            TextKit2SpokenWordBackdrop.update(
                on: textView,
                layerSlot: &context.coordinator.spokenWordBackdropLayer,
                activeWordRange: nil,
                isDarkSurface: isDarkSurface
            )
            context.coordinator.lastActiveWordRange = nil
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView textView: UITextView,
        context: Context
    ) -> CGSize? {
        measuredSize(proposal, textView: textView, coordinator: context.coordinator)
    }

    func measuredSize(
        _ proposal: ProposedViewSize,
        textView: UITextView,
        coordinator: Coordinator
    ) -> CGSize? {
        let rawWidth = proposal.width ?? 350
        guard rawWidth > 0, !rawWidth.isNaN else { return nil }

        // SwiftUI HStack probes children with `.infinity` width (e.g. list_item / blockquote).
        // Never convert `.infinity` to Int or cache an unbounded probe.
        guard rawWidth.isFinite else {
            let previousContainerSize = textView.textContainer.size
            textView.textContainer.size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            defer {
                textView.textContainer.size = previousContainerSize
                if let textLayoutManager = textView.textLayoutManager {
                    textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
                }
            }
            if let textLayoutManager = textView.textLayoutManager {
                textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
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

        let widthChanged = textView.textContainer.size.width != targetWidth
        let heightConstrained = textView.textContainer.size.height < 10_000_000
        if !widthChanged, !heightConstrained,
           let currentKey = coordinator.lastBaseKey,
           currentKey == coordinator.lastMeasuredBaseKey,
           coordinator.lastMeasuredWidth == targetWidth,
           let cachedSize = coordinator.lastMeasuredSize {
            return cachedSize
        }

        if widthChanged || heightConstrained {
            textView.textContainer.size = CGSize(width: targetWidth, height: .greatestFiniteMagnitude)
        }

        if let metricsKey = coordinator.lastLayoutMetricsKey,
           let cachedHeight = TextKit2LayoutCache.shared.cachedHeight(for: metricsKey, width: targetWidth) {
            if !coordinator.lastResolvedHighlights.isEmpty || coordinator.yellowBackdropLayer != nil
                || coordinator.lastActiveWordRange != nil || coordinator.spokenWordBackdropLayer != nil {
                coordinator.scheduleBackdropRefresh()
            }
            let size = CGSize(width: targetWidth, height: cachedHeight)
            coordinator.lastMeasuredBaseKey = coordinator.lastBaseKey
            coordinator.lastMeasuredWidth = targetWidth
            coordinator.lastMeasuredSize = size
            return size
        }

        let minLineHeightFloor = ceil(max(font.lineHeight, cjkFont?.lineHeight ?? 0))
        let measuredHeight: CGFloat
        if let textLayoutManager = textView.textLayoutManager {
            textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
            measuredHeight = Self.measureTextLayoutManagerHeight(
                textLayoutManager,
                minLineHeightFloor: minLineHeightFloor
            )
        } else {
            let fitted = textView.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
            measuredHeight = max(ceil(fitted.height + 2.0), minLineHeightFloor)
        }
        if !coordinator.lastResolvedHighlights.isEmpty || coordinator.yellowBackdropLayer != nil
            || coordinator.lastActiveWordRange != nil || coordinator.spokenWordBackdropLayer != nil {
            coordinator.scheduleBackdropRefresh()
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

    // MARK: - Pure TextKit 2 Offscreen Pre-Measurement Engine Entrypoints

    func syncContainerWidthToBounds(on textView: UITextView) {
        if textView.textContainer.size.width != textView.bounds.width || textView.textContainer.size.height < 10_000_000 {
            textView.textContainer.size = CGSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)
        }
    }

    func buildBaseMutableAttributedString(
        paragraphStyle: NSParagraphStyle,
        foregroundColor: UIColor
    ) -> NSMutableAttributedString {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: foregroundColor, .paragraphStyle: paragraphStyle]
        )
        if let cjkFont {
            for range in ScriptFontRunDetector.cjkCharacterRanges(in: text) {
                attributed.addAttribute(.font, value: cjkFont, range: NSRange(range, in: text))
            }
        }
        applyCJKOpticalKerning(to: attributed)
        if !richSpans.isEmpty { applyRichSpans(to: attributed, baseFont: font) }
        return attributed
    }

    @MainActor
    static func buildMetricsKeyAndParagraphStyle(
        text: String, font: UIFont, cjkFont: UIFont?, lineSpacing: CGFloat,
        paragraphRole: ReaderParagraphRole, isNarrationCaption: Bool, richSpans: [RichSpan]
    ) -> (TextKit2LayoutMetricsKey, NSMutableParagraphStyle) {
        let effectiveRole: ReaderParagraphRole = isNarrationCaption ? .narrationCaption : paragraphRole
        let lineMetrics = ReaderTypographyMetrics.lineMetrics(
            fontSize: Double(font.pointSize), userLineSpacing: Double(lineSpacing),
            isCJKDominant: ReaderTypographyMetrics.isCJKDominant(text),
            intrinsicLineHeight: Double(max(font.lineHeight, cjkFont?.lineHeight ?? 0))
        )
        let resolvedAlignment: NSTextAlignment = ReaderTypographyMetrics.preferredAlignment(for: text, blockRole: effectiveRole) == .justified
            ? .justified : .natural
        let resolvedLineBreakStrategy: NSParagraphStyle.LineBreakStrategy = [.standard, .pushOut]
        let cjkPunctuationCompressed = cjkFont.map { ReaderFontCache.shared.isCJKPunctuationCompressed(for: $0) }
            ?? ReaderFontCache.shared.isCJKPunctuationCompressed(for: font)
        let cjkOptical = resolvedCJKOpticalParameters(
            text: text, font: font, cjkFont: cjkFont,
            paragraphRole: paragraphRole, isNarrationCaption: isNarrationCaption
        )
        let metricsKey = TextKit2LayoutMetricsKey(
            text: text, fontName: font.fontName, fontSizeTenths: safeMetricInt(font.pointSize, scale: 10),
            cascadePrimaryName: ReaderFontCache.shared.cascadeKey(for: font), cjkFontName: cjkFont?.fontName,
            cjkFontSizeTenths: cjkFont.map { safeMetricInt($0.pointSize, scale: 10) } ?? 0,
            lineSpacingTenths: safeMetricInt(CGFloat(lineMetrics.effectiveLineSpacing), scale: 10),
            targetLineHeightTenths: safeMetricInt(CGFloat(lineMetrics.targetLineHeight), scale: 10),
            minimumLineHeightTenths: safeMetricInt(CGFloat(lineMetrics.minimumLineHeight), scale: 10),
            maximumLineHeightTenths: safeMetricInt(CGFloat(lineMetrics.maximumLineHeight), scale: 10),
            alignmentRawValue: resolvedAlignment.rawValue, lineBreakStrategyRawValue: resolvedLineBreakStrategy.rawValue,
            cjkPunctuationCompression: cjkPunctuationCompressed,
            cjkTrackingHundredths: safeMetricInt(CGFloat(cjkOptical.ideographTracking), scale: 100),
            cjkOpticalKernHundredths: safeMetricInt(CGFloat(cjkOptical.boundaryKern), scale: 100),
            richSpans: richSpans
        )
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = CGFloat(lineMetrics.minimumLineHeight)
        style.maximumLineHeight = CGFloat(lineMetrics.maximumLineHeight)
        style.lineSpacing = CGFloat(lineMetrics.effectiveLineSpacing)
        style.lineBreakMode = .byWordWrapping
        style.lineBreakStrategy = resolvedLineBreakStrategy
        style.alignment = resolvedAlignment
        style.hyphenationFactor = 0.0
        return (metricsKey, style)
    }

    @MainActor
    static func measureHeight(
        attributedString: NSAttributedString,
        width: CGFloat,
        metricsKey: TextKit2LayoutMetricsKey? = nil,
        minLineHeight: CGFloat? = nil
    ) -> CGFloat {
        TextKit2LayoutCache.shared.measureHeight(
            attributedString: attributedString, width: width, metricsKey: metricsKey, minLineHeight: minLineHeight
        )
    }

    @MainActor
    static func measureHeight(
        text: String,
        font: UIFont,
        cjkFont: UIFont? = nil,
        lineSpacing: CGFloat,
        primaryColor: UIColor = .label,
        paragraphRole: ReaderParagraphRole = .prose,
        isNarrationCaption: Bool = false,
        richSpans: [RichSpan] = [],
        width: CGFloat
    ) -> CGFloat {
        let (metricsKey, paragraphStyle) = buildMetricsKeyAndParagraphStyle(
            text: text, font: font, cjkFont: cjkFont, lineSpacing: lineSpacing,
            paragraphRole: paragraphRole, isNarrationCaption: isNarrationCaption, richSpans: richSpans
        )
        if let cached = TextKit2LayoutCache.shared.cachedHeight(for: metricsKey, width: width) { return cached }
        let attributedKey = TextKit2AttributedKey(metrics: metricsKey, primaryColorRGBA: colorKey(primaryColor))
        let attributed: NSAttributedString
        if let cachedAttr = TextKit2LayoutCache.shared.cachedAttributedString(for: attributedKey) {
            attributed = cachedAttr
        } else {
            let helper = TextKit2ParagraphView(
                text: text, font: font, cjkFont: cjkFont, lineSpacing: lineSpacing,
                primaryColor: primaryColor, dimmedColor: primaryColor,
                isNarrationTrack: false, isNarrationCaption: isNarrationCaption,
                paragraphRole: paragraphRole, richSpans: richSpans
            )
            let immutable = NSAttributedString(
                attributedString: helper.buildBaseMutableAttributedString(paragraphStyle: paragraphStyle, foregroundColor: primaryColor)
            )
            TextKit2LayoutCache.shared.storeAttributedString(immutable, for: attributedKey)
            attributed = immutable
        }
        return TextKit2LayoutCache.shared.measureHeight(
            attributedString: attributed, width: width, metricsKey: metricsKey,
            minLineHeight: ceil(max(font.lineHeight, cjkFont?.lineHeight ?? 0))
        )
    }

    /// Pure TextKit 2 height measurement (`usageBoundsForTextContainer` + final layout fragment `typographicBounds` + 2pt safety margin).
    @MainActor
    static func measureTextLayoutManagerHeight(_ textLayoutManager: NSTextLayoutManager, minLineHeightFloor: CGFloat) -> CGFloat {
        textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
        let bounds = textLayoutManager.usageBoundsForTextContainer
        let usageMaxY: CGFloat = bounds.maxY.isFinite ? max(bounds.maxY, bounds.height) : 0
        var lastFragmentMaxY: CGFloat = 0
        textLayoutManager.enumerateTextLayoutFragments(
            from: textLayoutManager.documentRange.endLocation, options: [.reverse, .ensuresLayout]
        ) { fragment in
            let frame = fragment.layoutFragmentFrame
            if frame.maxY.isFinite { lastFragmentMaxY = max(lastFragmentMaxY, frame.maxY) }
            if let lastLine = fragment.textLineFragments.last {
                let lineBottom = frame.minY + lastLine.typographicBounds.maxY
                if lineBottom.isFinite { lastFragmentMaxY = max(lastFragmentMaxY, lineBottom) }
            }
            return lastFragmentMaxY <= 0
        }
        return max(ceil(max(usageMaxY, lastFragmentMaxY) + 2.0), minLineHeightFloor)
    }

    fileprivate static func resolvedLineHeightFloor(explicit: CGFloat?, attributedString: NSAttributedString) -> CGFloat {
        if let explicit, explicit.isFinite, explicit > 0 { return ceil(explicit) }
        var maxLineHeight: CGFloat = 0
        if attributedString.length > 0 {
            attributedString.enumerateAttribute(.font, in: NSRange(location: 0, length: attributedString.length), options: []) { value, _, _ in
                if let runFont = value as? UIFont { maxLineHeight = max(maxLineHeight, runFont.lineHeight) }
            }
        }
        return ceil(max(maxLineHeight, 1))
    }

    fileprivate static func fallbackMetricsKey(for attributed: NSAttributedString) -> TextKit2LayoutMetricsKey {
        makeFallbackMetricsKey(for: attributed)
    }

    static func safeMetricInt(_ value: CGFloat, scale: CGFloat) -> Int {
        let scaled = value * scale
        guard scaled.isFinite else { return 0 }
        let clamped = min(max(scaled.rounded(), -1_000_000), 1_000_000)
        return Int(clamped)
    }

    static func colorKey(_ color: UIColor) -> UInt32 {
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
}
#endif
