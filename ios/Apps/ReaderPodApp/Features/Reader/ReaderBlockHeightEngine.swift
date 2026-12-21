import Foundation
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Fast, deterministic `@MainActor` pre-measurement & height-reservation engine for `ArticleReaderView`.
///
/// Eliminates the #1 SwiftUI `LazyVStack` reopen-scroll bug ("Exit -> Reopen -> First Swipe Jumps"):
/// when reopening an article mid-way (`savedLocator` at `savedIdx`), `LazyVStack` normally leaves
/// `blocks[0 ..< savedIdx]` unrealized with coarse estimates. By pre-measuring the above-viewport
/// prefix synchronously through a single reusable offscreen TextKit 2 stack (sharing
/// `TextKit2LayoutCache.shared`) + `ImageAspectRatioCache`, every block row reserves its exact
/// deterministic height on Frame 0 and warms `TextKit2LayoutCache` in O(1) for subsequent layout.
@MainActor
final class ReaderBlockHeightEngine {
    static let shared = ReaderBlockHeightEngine()

    struct SnapshotKey: Hashable {
        let articleID: String
        let widthTenths: Int
        let appearanceLayoutKey: String
        let languageModeRaw: String
        let targetLanguageRaw: String
        let contentSizeCategory: String
    }

    private struct CachedSnapshot {
        var heightsByLocatorID: [String: CGFloat]
        var lastAccessedAt: TimeInterval
    }

    private static let maxCachedSnapshots = 32
    private var snapshots: [SnapshotKey: CachedSnapshot] = [:]

    #if canImport(UIKit)
    private let contentStorage: NSTextContentStorage
    private let layoutManager: NSTextLayoutManager
    private let textContainer: NSTextContainer
    #endif

    init() {
        #if canImport(UIKit)
        let storage = NSTextContentStorage()
        let manager = NSTextLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 350, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        manager.textContainer = container
        storage.addTextLayoutManager(manager)
        self.contentStorage = storage
        self.layoutManager = manager
        self.textContainer = container
        #endif
    }

    static func activeContentSizeCategory() -> String {
        #if canImport(UIKit)
        let traitCategory = UITraitCollection.current.preferredContentSizeCategory
        return traitCategory != .unspecified
            ? traitCategory.rawValue
            : UIApplication.shared.preferredContentSizeCategory.rawValue
        #else
        return "default"
        #endif
    }

    static func columnWidth(
        forContainerWidth containerWidth: CGFloat,
        marginWidth: ReaderMarginWidth
    ) -> CGFloat {
        guard containerWidth.isFinite, containerWidth > 0 else {
            return defaultColumnWidth(marginWidth: marginWidth)
        }
        return max(200, min(740, containerWidth) - (marginWidth.horizontalPadding * 2))
    }

    static func defaultColumnWidth(marginWidth: ReaderMarginWidth) -> CGFloat {
        #if canImport(UIKit)
        let activeWidth: CGFloat = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .screen.bounds.width
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?
                .screen.bounds.width
            ?? 393
        return max(200, min(740, activeWidth) - (marginWidth.horizontalPadding * 2))
        #else
        return max(200, 393 - (marginWidth.horizontalPadding * 2))
        #endif
    }

    static func makeSnapshotKey(
        articleID: String,
        contentWidth: CGFloat,
        appearance: ReaderAppearanceSettings,
        languageMode: ReaderLanguageMode,
        targetLanguage: SupportedLanguage
    ) -> SnapshotKey {
        let layoutKey = "\(appearance.fontFamily.rawValue)-\(appearance.chineseFontFamily.rawValue)-\(appearance.fontSize)-\(appearance.lineSpacing)-\(appearance.marginWidth.rawValue)"
        let safeWidth = contentWidth.isFinite ? max(1, contentWidth) : 350
        return SnapshotKey(
            articleID: articleID,
            widthTenths: Int((safeWidth * 10).rounded()),
            appearanceLayoutKey: layoutKey,
            languageModeRaw: languageMode.rawValue,
            targetLanguageRaw: targetLanguage.rawValue,
            contentSizeCategory: activeContentSizeCategory()
        )
    }

    func reservedHeights(for key: SnapshotKey) -> [String: CGFloat] {
        snapshots[key]?.heightsByLocatorID ?? [:]
    }

    func reservedHeight(for locatorID: String, key: SnapshotKey) -> CGFloat? {
        snapshots[key]?.heightsByLocatorID[locatorID]
    }

    func clearAll() {
        snapshots.removeAll()
    }

    #if canImport(UIKit)
    /// Measures an `NSAttributedString` using pure TextKit 2 (`NSTextLayoutManager` +
    /// `usageBoundsForTextContainer` + last fragment `typographicBounds` + 2pt safety margin)
    /// without ever touching legacy TextKit 1 `NSLayoutManager` or CoreText `CTFramesetter`.
    func measureAttributedString(_ attributed: NSAttributedString, width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0, width <= 16_384, attributed.length > 0 else { return 0 }
        textContainer.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        contentStorage.attributedString = attributed
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)

        var measuredHeight = layoutManager.usageBoundsForTextContainer.height
        layoutManager.enumerateTextLayoutFragments(
            from: docRange.endLocation,
            options: [.reverse, .ensuresLayout]
        ) { fragment in
            let frameMaxY = fragment.layoutFragmentFrame.origin.y
                + max(fragment.layoutFragmentFrame.height, fragment.renderingSurfaceBounds.maxY)
            if frameMaxY.isFinite {
                measuredHeight = max(measuredHeight, frameMaxY)
            }
            return false
        }
        guard measuredHeight.isFinite, measuredHeight > 0 else { return 0 }
        return ceil(measuredHeight + 2.0)
    }
    #endif

    /// Pre-measures `blocks[0 ..< min(blocks.count, prefixEndExclusive)]`, populates both the
    /// engine's per-article height cache and `TextKit2LayoutCache.shared`, and returns the
    /// deterministic `locatorID -> reservedHeight` map.
    @discardableResult
    func premeasurePrefix(
        articleID: String,
        blocks: [ContentBlock],
        prefixEndExclusive: Int,
        contentWidth: CGFloat,
        appearance: ReaderAppearanceSettings,
        languageMode: ReaderLanguageMode,
        targetLanguage: SupportedLanguage,
        systemColorScheme: ColorScheme,
        spacingByID: [String: ReaderBlockSpacing],
        translatedTextProvider: ((ContentBlock) -> String)? = nil,
        imageHeightProvider: ((URL, CGFloat, CGFloat) -> CGFloat?)? = nil
    ) -> [String: CGFloat] {
        guard !blocks.isEmpty, contentWidth.isFinite, contentWidth > 0 else { return [:] }
        let key = Self.makeSnapshotKey(
            articleID: articleID,
            contentWidth: contentWidth,
            appearance: appearance,
            languageMode: languageMode,
            targetLanguage: targetLanguage
        )
        let now = ProcessInfo.processInfo.systemUptime
        var existing = snapshots[key]?.heightsByLocatorID ?? [:]
        let limit = min(blocks.count, max(0, prefixEndExclusive))
        guard limit > 0 else {
            return existing
        }

        #if canImport(UIKit)
        let styleContext = ReaderParagraphStyleContext(appearance: appearance, systemColorScheme: systemColorScheme)
        let intraBilingualSpacing = CGFloat(
            ReaderTypographyMetrics.bilingualIntraBlockSpacing(fontSize: appearance.fontSize)
        )
        let fontSize = CGFloat(appearance.fontSize)
        let userLineSpacing = CGFloat(appearance.lineSpacing)

        for idx in 0..<limit {
            let block = blocks[idx]
            let spacing = spacingByID[block.locatorID] ?? .zero
            let extraVertical = CGFloat(spacing.top + spacing.bottom)
            let resolvedTranslation: String = {
                if let translatedTextProvider {
                    return translatedTextProvider(block)
                }
                if let live = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage) {
                    return live
                }
                return ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
            }()

            if let measured = measureSingleBlock(
                block: block,
                translatedText: resolvedTranslation,
                contentWidth: contentWidth,
                appearance: appearance,
                languageMode: languageMode,
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                intraBilingualSpacing: intraBilingualSpacing,
                styleContext: styleContext,
                imageHeightProvider: imageHeightProvider
            ), measured > 0 {
                existing[block.locatorID] = measured + extraVertical
            }
        }
        #endif

        snapshots[key] = CachedSnapshot(heightsByLocatorID: existing, lastAccessedAt: now)
        pruneIfNeeded()
        return existing
    }

    #if canImport(UIKit)
    private func measureSingleBlock(
        block: ContentBlock,
        translatedText: String,
        contentWidth: CGFloat,
        appearance: ReaderAppearanceSettings,
        languageMode: ReaderLanguageMode,
        fontSize: CGFloat,
        userLineSpacing: CGFloat,
        intraBilingualSpacing: CGFloat,
        styleContext: ReaderParagraphStyleContext,
        imageHeightProvider: ((URL, CGFloat, CGFloat) -> CGFloat?)?
    ) -> CGFloat? {
        let displayText = languageMode == .fullTranslation ? translatedText : block.plainText
        let showsTranslationAsPrimary = languageMode == .fullTranslation && displayText != block.plainText
        let primarySpans: [RichSpan] = showsTranslationAsPrimary ? [] : (block.richSpans ?? [])
        let hasBilingualTrack = languageMode == .bilingual
            && block.blockType != "code"
            && block.blockType != "formula"
            && block.blockType != "divider"
            && block.blockType != "cover"
            && block.blockType != "image"
            && block.blockType != "video"
            && block.blockType != "tweet"
            && translatedText != block.plainText

        switch block.blockType {
        case "cover":
            return 0
        case "divider":
            return 13
        case "video":
            return 220
        case "image":
            guard let mediaRef = block.mediaRef,
                  let url = URL(string: mediaRef),
                  let imageHeight = imageHeightProvider?(url, contentWidth, 460),
                  imageHeight > 0 else {
                return nil
            }
            let captionExtra: CGFloat = displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 22
            return imageHeight + captionExtra

        case "blockquote", "quote":
            let primaryWidth = max(1, contentWidth - 15)
            let primaryHeight = measureProseTrack(
                text: displayText,
                width: primaryWidth,
                font: styleContext.italicFont,
                isTranslationScale: showsTranslationAsPrimary,
                role: .blockquote,
                richSpans: primarySpans,
                appearance: appearance,
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                styleContext: styleContext
            )
            var total = primaryHeight + 8
            if hasBilingualTrack {
                let secondaryWidth = max(1, contentWidth - 10)
                let secondaryHeight = measureProseTrack(
                    text: translatedText,
                    width: secondaryWidth,
                    font: styleContext.italicFont,
                    isTranslationScale: true,
                    role: .blockquote,
                    richSpans: [],
                    appearance: appearance,
                    fontSize: fontSize,
                    userLineSpacing: userLineSpacing,
                    styleContext: styleContext
                )
                total += intraBilingualSpacing + secondaryHeight
            }
            return total

        case "list_item":
            let indentLevel = min(max(0, (block.level ?? 1) - 1), 4)
            let leadingIndent = CGFloat(indentLevel) * DesignTokens.Spacing.lg
            let primaryWidth = max(1, contentWidth - leadingIndent - 16)
            let primaryHeight = measureProseTrack(
                text: displayText,
                width: primaryWidth,
                font: styleContext.bodyFont,
                isTranslationScale: showsTranslationAsPrimary,
                role: .listItem,
                richSpans: primarySpans,
                appearance: appearance,
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                styleContext: styleContext
            )
            var total = primaryHeight
            if hasBilingualTrack {
                let bilingualLeading = DesignTokens.Spacing.lg * CGFloat(indentLevel + 1)
                let secondaryWidth = max(1, contentWidth - bilingualLeading - 10)
                let secondaryHeight = measureProseTrack(
                    text: translatedText,
                    width: secondaryWidth,
                    font: styleContext.bodyFont,
                    isTranslationScale: true,
                    role: .listItem,
                    richSpans: [],
                    appearance: appearance,
                    fontSize: fontSize,
                    userLineSpacing: userLineSpacing,
                    styleContext: styleContext
                )
                total += intraBilingualSpacing + secondaryHeight
            }
            return total

        case "paragraph":
            let primaryHeight = measureProseTrack(
                text: displayText,
                width: contentWidth,
                font: styleContext.bodyFont,
                isTranslationScale: showsTranslationAsPrimary,
                role: .prose,
                richSpans: primarySpans,
                appearance: appearance,
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                styleContext: styleContext
            )
            var total = primaryHeight
            if hasBilingualTrack {
                let secondaryWidth = max(1, contentWidth - 10)
                let secondaryHeight = measureProseTrack(
                    text: translatedText,
                    width: secondaryWidth,
                    font: styleContext.bodyFont,
                    isTranslationScale: true,
                    role: .prose,
                    richSpans: [],
                    appearance: appearance,
                    fontSize: fontSize,
                    userLineSpacing: userLineSpacing,
                    styleContext: styleContext
                )
                total += intraBilingualSpacing + secondaryHeight
            }
            return total

        case "heading", "code", "table", "formula", "tweet":
            // Complex / SwiftUI-native blocks: avoid over-reserving height that could create whitespace.
            return nil

        default:
            let primaryHeight = measureProseTrack(
                text: displayText,
                width: contentWidth,
                font: styleContext.bodyFont,
                isTranslationScale: showsTranslationAsPrimary,
                role: .prose,
                richSpans: primarySpans,
                appearance: appearance,
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                styleContext: styleContext
            )
            var total = primaryHeight
            if hasBilingualTrack {
                let secondaryWidth = max(1, contentWidth - 10)
                let secondaryHeight = measureProseTrack(
                    text: translatedText,
                    width: secondaryWidth,
                    font: styleContext.bodyFont,
                    isTranslationScale: true,
                    role: .prose,
                    richSpans: [],
                    appearance: appearance,
                    fontSize: fontSize,
                    userLineSpacing: userLineSpacing,
                    styleContext: styleContext
                )
                total += intraBilingualSpacing + secondaryHeight
            }
            return total
        }
    }

    private func measureProseTrack(
        text: String,
        width: CGFloat,
        font: UIFont,
        isTranslationScale: Bool,
        role: ReaderParagraphRole,
        richSpans: [RichSpan],
        appearance: ReaderAppearanceSettings,
        fontSize: CGFloat,
        userLineSpacing: CGFloat,
        styleContext: ReaderParagraphStyleContext
    ) -> CGFloat {
        guard !text.isEmpty, width.isFinite, width > 0 else { return 0 }
        let hasCJK = ScriptFontRunDetector.containsCJK(text)
        let cjkFont: UIFont? = {
            guard appearance.fontFamily.isLatinScript && hasCJK else { return nil }
            return isTranslationScale ? styleContext.cjkTranslationFont : styleContext.cjkBodyFont
        }()
        let isCJKDominant = ReaderTypographyMetrics.isCJKDominant(text)
        let intrinsicLineHeight = Double(max(font.lineHeight, cjkFont?.lineHeight ?? 0))
        let lineMetrics = ReaderTypographyMetrics.lineMetrics(
            fontSize: Double(font.pointSize),
            userLineSpacing: Double(userLineSpacing),
            isCJKDominant: isCJKDominant,
            intrinsicLineHeight: intrinsicLineHeight
        )
        let preferredAlignment = ReaderTypographyMetrics.preferredAlignment(for: text, blockRole: role)
        let resolvedAlignment: NSTextAlignment = preferredAlignment == .justified ? .justified : .natural
        let resolvedLineBreakStrategy: NSParagraphStyle.LineBreakStrategy = [.standard, .pushOut]
        let cjkPunctuationCompressed = cjkFont.map { ReaderFontCache.shared.isCJKPunctuationCompressed(for: $0) }
            ?? ReaderFontCache.shared.isCJKPunctuationCompressed(for: font)

        let metricsKey = TextKit2LayoutMetricsKey(
            text: text,
            fontName: font.fontName,
            fontSizeTenths: Self.safeMetricInt(font.pointSize, scale: 10),
            cascadePrimaryName: ReaderFontCache.shared.cascadeKey(for: font),
            cjkFontName: cjkFont?.fontName,
            cjkFontSizeTenths: cjkFont.map { Self.safeMetricInt($0.pointSize, scale: 10) } ?? 0,
            lineSpacingTenths: Self.safeMetricInt(CGFloat(lineMetrics.effectiveLineSpacing), scale: 10),
            targetLineHeightTenths: Self.safeMetricInt(CGFloat(lineMetrics.targetLineHeight), scale: 10),
            minimumLineHeightTenths: Self.safeMetricInt(CGFloat(lineMetrics.minimumLineHeight), scale: 10),
            maximumLineHeightTenths: Self.safeMetricInt(CGFloat(lineMetrics.maximumLineHeight), scale: 10),
            alignmentRawValue: resolvedAlignment.rawValue,
            lineBreakStrategyRawValue: resolvedLineBreakStrategy.rawValue,
            cjkPunctuationCompression: cjkPunctuationCompressed,
            richSpans: richSpans
        )

        if let cached = TextKit2LayoutCache.shared.cachedHeight(for: metricsKey, width: width) {
            return cached
        }

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.minimumLineHeight = CGFloat(lineMetrics.minimumLineHeight)
        paragraphStyle.maximumLineHeight = CGFloat(lineMetrics.maximumLineHeight)
        paragraphStyle.lineSpacing = CGFloat(lineMetrics.effectiveLineSpacing)
        paragraphStyle.lineBreakMode = .byWordWrapping
        paragraphStyle.lineBreakStrategy = resolvedLineBreakStrategy
        paragraphStyle.alignment = resolvedAlignment
        paragraphStyle.hyphenationFactor = 0.0

        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: styleContext.primaryUIColor,
                .paragraphStyle: paragraphStyle
            ]
        )
        if let cjkFont {
            for range in ScriptFontRunDetector.cjkCharacterRanges(in: text) {
                attributed.addAttribute(.font, value: cjkFont, range: NSRange(range, in: text))
            }
        }
        if !richSpans.isEmpty {
            Self.applySpanFontTraits(to: attributed, baseFont: font, richSpans: richSpans)
        }

        let measured = measureAttributedString(attributed, width: width)
        if measured > 0 {
            TextKit2LayoutCache.shared.storeHeight(measured, for: metricsKey, width: width)
        }
        return measured
    }

    private static func applySpanFontTraits(
        to attributed: NSMutableAttributedString,
        baseFont: UIFont,
        richSpans: [RichSpan]
    ) {
        let totalLength = attributed.length
        guard totalLength > 0 else { return }
        for span in richSpans {
            let start = max(0, min(span.start, totalLength))
            let end = max(start, min(span.end, totalLength))
            guard end > start else { continue }
            let range = NSRange(location: start, length: end - start)
            switch span.kind {
            case .bold:
                if let desc = baseFont.fontDescriptor.withSymbolicTraits(
                    baseFont.fontDescriptor.symbolicTraits.union(.traitBold)
                ) {
                    attributed.addAttribute(.font, value: UIFont(descriptor: desc, size: baseFont.pointSize), range: range)
                }
            case .italic:
                if let desc = baseFont.fontDescriptor.withSymbolicTraits(
                    baseFont.fontDescriptor.symbolicTraits.union(.traitItalic)
                ) {
                    attributed.addAttribute(.font, value: UIFont(descriptor: desc, size: baseFont.pointSize), range: range)
                }
            case .code:
                let mono = UIFont.monospacedSystemFont(ofSize: max(12, baseFont.pointSize * 0.9), weight: .regular)
                attributed.addAttribute(.font, value: mono, range: range)
            case .link, .strikethrough:
                break
            }
        }
    }

    private static func safeMetricInt(_ value: CGFloat, scale: CGFloat) -> Int {
        let scaled = value * scale
        guard scaled.isFinite else { return 0 }
        let clamped = min(max(scaled.rounded(), -1_000_000), 1_000_000)
        return Int(clamped)
    }
    #endif

    private func pruneIfNeeded() {
        guard snapshots.count > Self.maxCachedSnapshots else { return }
        let kept = snapshots.sorted { $0.value.lastAccessedAt > $1.value.lastAccessedAt }
            .prefix(Self.maxCachedSnapshots)
        snapshots = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
}

struct ReaderViewportScrollSnapshot: Equatable {
    let isNearEnd: Bool
    let overscroll: CGFloat
    let isScrolledPastTop: Bool
    let viewportHeight: CGFloat
    let containerWidth: CGFloat
}

/// Non-observable reference holder for iOS 18 `ScrollPosition` and viewport container width so
/// SwiftUI's `.scrollPosition(...)` binding updates silently during 120Hz scrolling without
/// triggering `ArticleReaderView.body` invalidations, while still enabling exact Frame-0 restore.
@MainActor
final class ReaderScrollPositionBox {
    var position: ScrollPosition
    var containerWidth: CGFloat

    init(initialLocatorID: String? = nil, containerWidth: CGFloat = 0) {
        if let initialLocatorID, !initialLocatorID.isEmpty {
            self.position = ScrollPosition(id: initialLocatorID, anchor: .center)
        } else {
            self.position = ScrollPosition(idType: String.self)
        }
        self.containerWidth = containerWidth
    }

    func reset(initialLocatorID: String? = nil) {
        if let initialLocatorID, !initialLocatorID.isEmpty {
            self.position = ScrollPosition(id: initialLocatorID, anchor: .center)
        } else {
            self.position = ScrollPosition(idType: String.self)
        }
    }
}
