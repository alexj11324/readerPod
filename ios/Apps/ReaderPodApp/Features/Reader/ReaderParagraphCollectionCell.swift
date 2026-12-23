import Observation
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit

/// Pure UIKit reusable TextKit 2 prose cell (`paragraph`, `blockquote`, `quote`, `list_item`).
///
/// Architectural guarantees:
/// 1. **Zero `UITextView` Allocation / Destruction on Scroll**: Allocates 1 primary
///    `UITextView(usingTextLayoutManager: true)` in `init` and lazily allocates at most 1 bilingual
///    secondary `UITextView(usingTextLayoutManager: true)` on first bilingual display. Both stay
///    mounted across `dequeueReusableCell` cycles for locked 120Hz ProMotion scrolling.
/// 2. **Single Source of Truth TextKit 2 Rendering**: Delegates all font/CJK cascade, attributed
///    string caching (`TextKit2LayoutCache.shared`), 4-color native + yellow tight-backdrop
///    highlights, selection/tap menus (`TextKit2SelectionMenuBuilder`), spoken-word coloring, and
///    `NarrationLineFollow` directly to `TextKit2ParagraphView`'s canonical helpers.
/// 3. **Zero-Blast-Radius Per-Cell Observation**: Observes ONLY this cell's active locator on
///    `LiveTranslationCache.shared.slot(locatorID:targetLanguage:)` (when translated/bilingual) and
///    `AudioPlaybackTickState` (when `isAudioPlayingBlock == true`) via generation-guarded
///    `withObservationTracking`, cancelled cleanly in `prepareForReuse()` / `stopObservations()`.
@MainActor
final class ReaderParagraphCollectionCell: UICollectionViewCell {
    static let reuseIdentifier = "ReaderParagraphCollectionCell"

    struct Actions {
        let onQuickHighlight: (HighlightAnchor, HighlightColor, HighlightPresentationStyle) -> Void
        let onEditNote: (HighlightAnchor?, String?) -> Void
        let onCopyText: () -> Void
        let onAskFolio: (String?) -> Void
        let onRemoveHighlight: () -> Void
        let onChangeHighlightColor: (ReaderAnnotation, HighlightColor) -> Void
        let onChangeHighlightStyle: (ReaderAnnotation, HighlightPresentationStyle) -> Void
        let onRemoveSpecificHighlight: (ReaderAnnotation) -> Void
        let onListenFromHere: () -> Void
        let onOpenLink: (URL) -> Void
        let onMeasuredHeightChanged: (String, CGFloat) -> Void
    }

    struct Configuration {
        let block: ContentBlock
        let languageMode: ReaderLanguageMode
        let targetLanguage: SupportedLanguage
        let articleDetectedLanguage: String
        let contentVersion: Int
        let locatorAliases: [String: String]?
        let appearance: ReaderAppearanceSettings
        let styleContext: ReaderParagraphStyleContext
        let isDarkSurface: Bool
        let isDarkSystemColorScheme: Bool
        let paragraphAnnotations: [ReaderAnnotation]
        let isAudioPlayingBlock: Bool
        let isPlayingAudio: Bool
        let audioTickState: AudioPlaybackTickState?
        let isCenteredAudioPreview: Bool
        let followsSpokenLine: Bool
        let originalSearchMatchRanges: [NSRange]
        let activeOriginalSearchMatchRange: NSRange?
        let translationSearchMatchRanges: [NSRange]
        let activeTranslationSearchMatchRange: NSRange?
        let isCitationFlash: Bool
        let columnWidth: CGFloat
        let actions: Actions
    }

    nonisolated static func isProseBlock(_ blockType: String) -> Bool {
        switch blockType {
        case "heading", "code", "table", "formula", "cover", "divider", "tweet", "video", "image":
            return false
        default:
            return true
        }
    }

    static func paragraphRole(for blockType: String) -> ReaderParagraphRole {
        switch blockType {
        case "blockquote", "quote": return .blockquote
        case "list_item": return .listItem
        case "heading": return .heading
        case "code": return .code
        default: return .prose
        }
    }

    // MARK: - Reusable UIKit Subviews (Never Destroyed on Reuse)

    private let backgroundPillView = UIView()
    private let blockquoteBarView = UIView()
    private let bulletLabel = UILabel()
    private let primaryCoordinator = TextKit2ParagraphView.Coordinator()
    private let primaryTextView: UITextView

    private var secondaryCoordinator: TextKit2ParagraphView.Coordinator?
    private var secondaryTextView: UITextView?
    private var secondaryBarView: UIView?

    private var notePinButton: UIButton?
    private var playFromHereButton: UIButton?

    // Diagnostics / unit-test inspection hooks
    private(set) var primaryTextViewCreationCount: Int = 1
    private(set) var secondaryTextViewCreationCount: Int = 0
    var primaryTextViewForTesting: UITextView { primaryTextView }
    var secondaryTextViewForTesting: UITextView? { secondaryTextView }
    var notePinButtonForTesting: UIButton? { notePinButton }
    var playFromHereButtonForTesting: UIButton? { playFromHereButton }

    private var currentConfig: Configuration?
    var needsDisplayConfiguration: Bool { currentConfig == nil }
    private var currentPrimaryHeight: CGFloat = 0
    private var currentSecondaryHeight: CGFloat = 0
    private var showsSecondaryTrack: Bool = false
    private var lastReportedTotalHeight: CGFloat = 0
    private var lastLayoutWidth: CGFloat = 0

    private var translationObservationGeneration: UInt64 = 0
    private var audioObservationGeneration: UInt64 = 0

    override init(frame: CGRect) {
        self.primaryTextView = TextKit2ParagraphView.makeConfiguredTextView(
            coordinator: primaryCoordinator,
            isNarrationCaption: false
        )
        super.init(frame: frame)

        backgroundColor = .clear
        contentView.backgroundColor = .clear
        clipsToBounds = false
        contentView.clipsToBounds = false
        isAccessibilityElement = false
        contentView.isAccessibilityElement = false

        backgroundPillView.isUserInteractionEnabled = false
        backgroundPillView.isAccessibilityElement = false
        backgroundPillView.isHidden = true
        backgroundPillView.layer.cornerCurve = .continuous
        contentView.addSubview(backgroundPillView)

        blockquoteBarView.isUserInteractionEnabled = false
        blockquoteBarView.isAccessibilityElement = false
        blockquoteBarView.isHidden = true
        blockquoteBarView.layer.cornerRadius = 2
        blockquoteBarView.layer.cornerCurve = .continuous
        contentView.addSubview(blockquoteBarView)

        bulletLabel.text = "•"
        bulletLabel.font = UIFont.preferredFont(forTextStyle: .body)
        bulletLabel.adjustsFontForContentSizeCategory = true
        bulletLabel.isAccessibilityElement = false
        bulletLabel.isUserInteractionEnabled = false
        bulletLabel.isHidden = true
        contentView.addSubview(bulletLabel)

        contentView.addSubview(primaryTextView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        stopObservations()
        lastReportedTotalHeight = 0
        showsSecondaryTrack = false
        primaryTextView.selectedTextRange = nil
        primaryCoordinator.speechFollow.revealSpeechLine(in: primaryTextView, range: nil)
        primaryCoordinator.yellowBackdropLayer?.removeFromSuperlayer()
        primaryCoordinator.yellowBackdropLayer = nil
        primaryCoordinator.spokenWordBackdropLayer?.removeFromSuperlayer()
        primaryCoordinator.spokenWordBackdropLayer = nil
        secondaryTextView?.selectedTextRange = nil
        secondaryTextView?.isHidden = true
        secondaryBarView?.isHidden = true
        if let secondaryTextView {
            secondaryCoordinator?.speechFollow.revealSpeechLine(in: secondaryTextView, range: nil)
            secondaryCoordinator?.yellowBackdropLayer?.removeFromSuperlayer()
            secondaryCoordinator?.yellowBackdropLayer = nil
            secondaryCoordinator?.spokenWordBackdropLayer?.removeFromSuperlayer()
            secondaryCoordinator?.spokenWordBackdropLayer = nil
        }
        backgroundPillView.isHidden = true
        blockquoteBarView.isHidden = true
        bulletLabel.isHidden = true
        notePinButton?.isHidden = true
        playFromHereButton?.isHidden = true
        layer.zPosition = 0
    }

    func stopObservations() {
        currentConfig = nil
        translationObservationGeneration &+= 1
        audioObservationGeneration &+= 1
    }

    /// Prose heights are deterministically exact from `TextKit2LayoutCache`; skip UIKit AutoLayout.
    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        layoutAttributes
    }

    // MARK: - Overhanging Overlay Hit-Testing ("Play from here" & Margin Note Pin)

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) {
            return true
        }
        if let button = playFromHereButton, !button.isHidden {
            let converted = convert(point, to: button)
            if button.point(inside: converted, with: event) {
                return true
            }
        }
        if let button = notePinButton, !button.isHidden {
            let converted = convert(point, to: button)
            if button.point(inside: converted, with: event) {
                return true
            }
        }
        return false
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
        if let button = playFromHereButton, !button.isHidden {
            let converted = convert(point, to: button)
            if button.point(inside: converted, with: event) {
                return button.hitTest(converted, with: event) ?? button
            }
        }
        if let button = notePinButton, !button.isHidden {
            let converted = convert(point, to: button)
            if button.point(inside: converted, with: event) {
                return button.hitTest(converted, with: event) ?? button
            }
        }
        return super.hitTest(point, with: event)
    }

    // MARK: - Configuration & Rendering

    func configure(with config: Configuration, notifyHeightChangeIfNeeded: Bool = false) {
        let previousLocatorID = currentConfig?.block.locatorID
        let previousLangMode = currentConfig?.languageMode
        let previousTargetLang = currentConfig?.targetLanguage
        let previousAudioActive = currentConfig?.isAudioPlayingBlock ?? false
        let previousTickIdentity = currentConfig?.audioTickState.map(ObjectIdentifier.init)
        let nextTickIdentity = config.audioTickState.map(ObjectIdentifier.init)

        currentConfig = config
        applyContent(config: config, notifyHeightChangeIfNeeded: notifyHeightChangeIfNeeded)

        let translationSubChanged = previousLocatorID != config.block.locatorID
            || previousLangMode != config.languageMode
            || previousTargetLang != config.targetLanguage
        if translationSubChanged {
            if config.languageMode != .original {
                startObservingTranslationSlot()
            } else {
                translationObservationGeneration &+= 1
            }
        }

        let audioSubChanged = previousLocatorID != config.block.locatorID
            || previousAudioActive != config.isAudioPlayingBlock
            || previousTickIdentity != nextTickIdentity
        if audioSubChanged {
            if config.isAudioPlayingBlock, config.audioTickState != nil {
                startObservingAudioTickState()
            } else {
                audioObservationGeneration &+= 1
            }
        }
    }

    private func resolvedTranslatedText(for config: Configuration) -> String {
        if config.isAudioPlayingBlock, let spoken = config.audioTickState?.spokenText(on: .translation) {
            return spoken
        }
        if let live = LiveTranslationCache.shared.slot(
            locatorID: config.block.locatorID,
            targetLanguage: config.targetLanguage
        ).text {
            return live
        }
        return ArticleTranslationHelper.translatedText(
            for: config.block,
            targetLanguage: config.targetLanguage
        )
    }

    private func applyContent(config: Configuration, notifyHeightChangeIfNeeded: Bool) {
        let block = config.block
        let effectiveWidth = bounds.width > 0 ? bounds.width : max(1, config.columnWidth)
        let translatedText = config.languageMode == .original ? block.plainText : resolvedTranslatedText(for: config)

        let audibleOriginal = config.isAudioPlayingBlock ? config.audioTickState?.spokenText(on: .original) : nil
        let primaryText = config.languageMode == .fullTranslation ? (audibleOriginal ?? translatedText) : block.plainText
        let showsTranslationAsPrimary = config.languageMode == .fullTranslation
            && audibleOriginal == nil
            && primaryText != block.plainText
        let primaryTrack: HighlightTrack = showsTranslationAsPrimary ? .translation : .original
        let primaryViewLanguage = primaryTrack == .translation
            ? config.targetLanguage.rawValue
            : config.articleDetectedLanguage
        let primarySpans: [RichSpan] = primaryTrack == .original ? (block.richSpans ?? []) : []

        let hasBilingual = config.languageMode == .bilingual && translatedText != block.plainText
        showsSecondaryTrack = hasBilingual

        let isQuote = block.blockType == "blockquote" || block.blockType == "quote"
        let isList = block.blockType == "list_item"
        let indentLevel = isList ? min(max(0, (block.level ?? 1) - 1), 4) : 0
        let leadingIndent = CGFloat(indentLevel) * DesignTokens.Spacing.lg

        let primaryFont = isQuote ? config.styleContext.italicFont : config.styleContext.bodyFont
        let primaryColor = isQuote ? config.styleContext.secondaryUIColor : config.styleContext.primaryUIColor
        let primaryDimmed = isQuote ? config.styleContext.secondaryDimmedUIColor : config.styleContext.primaryDimmedUIColor
        let primaryCJKFont = Self.resolveCJKFont(
            for: primaryText,
            appearance: config.appearance,
            styleContext: config.styleContext,
            isTranslationScale: config.languageMode == .fullTranslation
        )
        let role = Self.paragraphRole(for: block.blockType)

        let primaryTrackAnnotations = config.paragraphAnnotations.isEmpty
            ? []
            : config.paragraphAnnotations.filter {
                $0.resolvedTrack(articleDetectedLanguage: config.articleDetectedLanguage) == primaryTrack
            }
        let primaryMatches = primaryTrack == .translation
            ? config.translationSearchMatchRanges
            : config.originalSearchMatchRanges
        let primaryActiveMatch = primaryTrack == .translation
            ? config.activeTranslationSearchMatchRange
            : config.activeOriginalSearchMatchRange
        let primaryNarration = Self.resolveNarrationState(
            tickState: config.isAudioPlayingBlock ? config.audioTickState : nil,
            track: primaryTrack,
            text: primaryText,
            followsSpokenLine: config.followsSpokenLine
        )
        let primaryAnnotationFallbackQuote = config.paragraphAnnotations.first?.quotedText

        let primaryAdapter = TextKit2ParagraphView(
            text: primaryText,
            font: primaryFont,
            cjkFont: primaryCJKFont,
            lineSpacing: CGFloat(config.appearance.lineSpacing),
            primaryColor: primaryColor,
            dimmedColor: primaryDimmed,
            locatorID: block.locatorID,
            track: primaryTrack,
            viewLanguage: primaryViewLanguage,
            articleDetectedLanguage: config.articleDetectedLanguage,
            contentVersion: config.contentVersion,
            locatorAliases: config.locatorAliases,
            isDarkSurface: config.isDarkSurface,
            searchMatchRanges: primaryMatches,
            activeSearchMatchRange: primaryActiveMatch,
            isNarrationTrack: primaryNarration.isNarrationTrack,
            spokenRange: primaryNarration.spokenRange,
            activeWordRange: primaryNarration.activeWordRange,
            followsSpokenLine: primaryNarration.followsSpokenLine,
            paragraphRole: role,
            onHighlightSelection: { anchor, color, style in
                config.actions.onQuickHighlight(anchor, color, style)
            },
            onNoteSelection: { anchor, selected in
                config.actions.onEditNote(anchor, selected.isEmpty ? primaryAnnotationFallbackQuote : selected)
            },
            onAskFolioSelection: { selected in
                config.actions.onAskFolio(selected.isEmpty ? primaryAnnotationFallbackQuote : selected)
            },
            onCopyHighlight: config.actions.onCopyText,
            onRemoveHighlight: config.actions.onRemoveHighlight,
            onListenFromHere: config.actions.onListenFromHere,
            paragraphAnnotations: primaryTrackAnnotations,
            richSpans: primarySpans,
            onChangeHighlightColor: config.actions.onChangeHighlightColor,
            onChangeHighlightStyle: config.actions.onChangeHighlightStyle,
            onRemoveSpecificHighlight: config.actions.onRemoveSpecificHighlight
        )
        primaryAdapter.applyToTextView(
            primaryTextView,
            coordinator: primaryCoordinator,
            onOpenLink: config.actions.onOpenLink
        )

        let primaryWidth: CGFloat = if isQuote {
            max(1, effectiveWidth - 15)
        } else if isList {
            max(1, effectiveWidth - leadingIndent - 16)
        } else {
            effectiveWidth
        }

        currentPrimaryHeight = TextKit2ParagraphView.measureHeight(
            text: primaryText,
            font: primaryFont,
            cjkFont: primaryCJKFont,
            lineSpacing: CGFloat(config.appearance.lineSpacing),
            primaryColor: primaryColor,
            paragraphRole: role,
            richSpans: primarySpans,
            width: primaryWidth
        )

        if hasBilingual {
            let (secView, secCoord, secBar) = ensureSecondaryTrackViews()
            secView.isHidden = false
            secBar.isHidden = false
            secBar.backgroundColor = config.styleContext.translationAccentBarUIColor

            let secondaryCJKFont = Self.resolveCJKFont(
                for: translatedText,
                appearance: config.appearance,
                styleContext: config.styleContext,
                isTranslationScale: true
            )
            let secondaryTrackAnnotations = config.paragraphAnnotations.isEmpty
                ? []
                : config.paragraphAnnotations.filter {
                    $0.resolvedTrack(articleDetectedLanguage: config.articleDetectedLanguage) == .translation
                }
            let secondaryNarration = Self.resolveNarrationState(
                tickState: config.isAudioPlayingBlock ? config.audioTickState : nil,
                track: .translation,
                text: translatedText,
                followsSpokenLine: config.followsSpokenLine
            )
            let secondaryAdapter = TextKit2ParagraphView(
                text: translatedText,
                font: primaryFont,
                cjkFont: secondaryCJKFont,
                lineSpacing: CGFloat(config.appearance.lineSpacing),
                primaryColor: config.styleContext.translationUIColor,
                dimmedColor: config.styleContext.translationDimmedUIColor,
                locatorID: block.locatorID,
                track: .translation,
                viewLanguage: config.targetLanguage.rawValue,
                articleDetectedLanguage: config.articleDetectedLanguage,
                contentVersion: config.contentVersion,
                locatorAliases: config.locatorAliases,
                isDarkSurface: config.isDarkSurface,
                searchMatchRanges: config.translationSearchMatchRanges,
                activeSearchMatchRange: config.activeTranslationSearchMatchRange,
                isNarrationTrack: secondaryNarration.isNarrationTrack,
                spokenRange: secondaryNarration.spokenRange,
                activeWordRange: secondaryNarration.activeWordRange,
                followsSpokenLine: secondaryNarration.followsSpokenLine,
                paragraphRole: role,
                onHighlightSelection: { anchor, color, style in
                    config.actions.onQuickHighlight(anchor, color, style)
                },
                onNoteSelection: { anchor, selected in
                    config.actions.onEditNote(anchor, selected.isEmpty ? primaryAnnotationFallbackQuote : selected)
                },
                onAskFolioSelection: { selected in
                    config.actions.onAskFolio(selected.isEmpty ? primaryAnnotationFallbackQuote : selected)
                },
                onCopyHighlight: config.actions.onCopyText,
                onRemoveHighlight: config.actions.onRemoveHighlight,
                onListenFromHere: config.actions.onListenFromHere,
                paragraphAnnotations: secondaryTrackAnnotations,
                richSpans: [],
                onChangeHighlightColor: config.actions.onChangeHighlightColor,
                onChangeHighlightStyle: config.actions.onChangeHighlightStyle,
                onRemoveSpecificHighlight: config.actions.onRemoveSpecificHighlight
            )
            secondaryAdapter.applyToTextView(
                secView,
                coordinator: secCoord,
                onOpenLink: config.actions.onOpenLink
            )

            let bilingualLeading: CGFloat = isList ? DesignTokens.Spacing.lg * CGFloat(indentLevel + 1) : 0
            let secondaryWidth = max(1, effectiveWidth - bilingualLeading - 10)
            currentSecondaryHeight = TextKit2ParagraphView.measureHeight(
                text: translatedText,
                font: primaryFont,
                cjkFont: secondaryCJKFont,
                lineSpacing: CGFloat(config.appearance.lineSpacing),
                primaryColor: config.styleContext.translationUIColor,
                paragraphRole: role,
                richSpans: [],
                width: secondaryWidth
            )
        } else {
            secondaryTextView?.isHidden = true
            secondaryBarView?.isHidden = true
            currentSecondaryHeight = 0
        }

        // Decorations (blockquote bar, list bullet, background pill, note pin, Play from here)
        blockquoteBarView.isHidden = !isQuote
        if isQuote {
            blockquoteBarView.backgroundColor = UIColor(Color.accentColor.opacity(0.65))
        }

        bulletLabel.isHidden = !isList
        if isList {
            bulletLabel.textColor = config.styleContext.secondaryUIColor
            let descriptor = UIFont.preferredFont(forTextStyle: .body).fontDescriptor.withSymbolicTraits(.traitBold)
            bulletLabel.font = descriptor.map { UIFont(descriptor: $0, size: 0) } ?? UIFont.preferredFont(forTextStyle: .body)
        }

        updateDecorationsAndOverlays(config: config)
        layoutSubframes(width: effectiveWidth, config: config)

        let totalHeight = computedTotalHeight(config: config)
        if notifyHeightChangeIfNeeded, abs(totalHeight - lastReportedTotalHeight) >= 0.5 {
            lastReportedTotalHeight = totalHeight
            config.actions.onMeasuredHeightChanged(block.locatorID, totalHeight)
        } else {
            lastReportedTotalHeight = totalHeight
        }
    }

    private func computedTotalHeight(config: Configuration) -> CGFloat {
        let isQuote = config.block.blockType == "blockquote" || config.block.blockType == "quote"
        var total = currentPrimaryHeight + (isQuote ? 8 : 0)
        if showsSecondaryTrack {
            let intraSpacing = CGFloat(
                ReaderTypographyMetrics.bilingualIntraBlockSpacing(fontSize: config.appearance.fontSize)
            )
            total += intraSpacing + currentSecondaryHeight
        }
        return total
    }

    private func updateDecorationsAndOverlays(config: Configuration) {
        let showCenteredAudioPreview = config.isCenteredAudioPreview && config.isPlayingAudio
        let hasCurrentSearchMatch = config.activeOriginalSearchMatchRange != nil
            || config.activeTranslationSearchMatchRange != nil

        let bgColor: UIColor?
        if config.isCitationFlash {
            bgColor = UIColor(Color.accentColor.opacity(0.18))
        } else if hasCurrentSearchMatch {
            bgColor = UIColor.systemOrange.withAlphaComponent(0.10)
        } else if config.isAudioPlayingBlock {
            bgColor = config.isDarkSurface
                ? UIColor.white.withAlphaComponent(0.12)
                : UIColor.black.withAlphaComponent(0.07)
        } else if showCenteredAudioPreview {
            bgColor = UIColor.label.withAlphaComponent(config.isDarkSystemColorScheme ? 0.14 : 0.07)
        } else {
            bgColor = nil
        }

        if let bgColor {
            backgroundPillView.isHidden = false
            backgroundPillView.backgroundColor = bgColor
            backgroundPillView.layer.cornerRadius = showCenteredAudioPreview ? 12 : 6
        } else {
            backgroundPillView.isHidden = true
        }

        layer.zPosition = showCenteredAudioPreview ? 5 : 0

        if showCenteredAudioPreview {
            let playButton = ensurePlayFromHereButton()
            playButton.isHidden = false
            notePinButton?.isHidden = true
        } else if let noted = config.paragraphAnnotations.first(where: {
            !$0.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            playFromHereButton?.isHidden = true
            let pin = ensureNotePinButton()
            pin.isHidden = false
            pin.tintColor = UIColor(noted.color.tintColor)
            pin.accessibilityIdentifier = "reader_block_note_pin_\(config.block.locatorID)"
        } else {
            playFromHereButton?.isHidden = true
            notePinButton?.isHidden = true
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let config = currentConfig else { return }
        let width = bounds.width
        guard width.isFinite, width > 0 else { return }
        if abs(width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = width
            applyContent(config: config, notifyHeightChangeIfNeeded: false)
        } else {
            layoutSubframes(width: width, config: config)
        }
    }

    private func layoutSubframes(width: CGFloat, config: Configuration) {
        let block = config.block
        let isQuote = block.blockType == "blockquote" || block.blockType == "quote"
        let isList = block.blockType == "list_item"
        let indentLevel = isList ? min(max(0, (block.level ?? 1) - 1), 4) : 0
        let leadingIndent = CGFloat(indentLevel) * DesignTokens.Spacing.lg

        let primaryFrame: CGRect
        if isQuote {
            blockquoteBarView.frame = CGRect(x: 0, y: 4, width: 3, height: currentPrimaryHeight)
            primaryFrame = CGRect(x: 15, y: 4, width: max(1, width - 15), height: currentPrimaryHeight)
        } else if isList {
            let bulletSize = bulletLabel.sizeThatFits(CGSize(width: 16, height: 40))
            let primaryFont = config.styleContext.bodyFont
            let baselineOffset = max(0, primaryFont.ascender - bulletLabel.font.ascender)
            bulletLabel.frame = CGRect(
                x: leadingIndent,
                y: baselineOffset,
                width: min(12, ceil(bulletSize.width)),
                height: ceil(bulletSize.height)
            )
            primaryFrame = CGRect(
                x: leadingIndent + 16,
                y: 0,
                width: max(1, width - leadingIndent - 16),
                height: currentPrimaryHeight
            )
        } else {
            primaryFrame = CGRect(x: 0, y: 0, width: width, height: currentPrimaryHeight)
        }

        primaryTextView.frame = primaryFrame
        if primaryTextView.textContainer.size.width != primaryFrame.width
            || primaryTextView.textContainer.size.height < 10_000_000 {
            primaryTextView.textContainer.size = CGSize(
                width: primaryFrame.width,
                height: .greatestFiniteMagnitude
            )
        }
        primaryCoordinator.flushDeferredBackdropsIfNeeded(on: primaryTextView)

        if showsSecondaryTrack, let secView = secondaryTextView, let secBar = secondaryBarView {
            let intraSpacing = CGFloat(
                ReaderTypographyMetrics.bilingualIntraBlockSpacing(fontSize: config.appearance.fontSize)
            )
            let primaryBottom = isQuote ? (currentPrimaryHeight + 8) : currentPrimaryHeight
            let secondaryY = primaryBottom + intraSpacing
            let bilingualLeading: CGFloat = isList ? DesignTokens.Spacing.lg * CGFloat(indentLevel + 1) : 0
            let secondaryFrame = CGRect(
                x: bilingualLeading + 10,
                y: secondaryY,
                width: max(1, width - bilingualLeading - 10),
                height: currentSecondaryHeight
            )
            secBar.frame = CGRect(
                x: bilingualLeading,
                y: secondaryY,
                width: 2,
                height: currentSecondaryHeight
            )
            secView.frame = secondaryFrame
            if secView.textContainer.size.width != secondaryFrame.width
                || secView.textContainer.size.height < 10_000_000 {
                secView.textContainer.size = CGSize(
                    width: secondaryFrame.width,
                    height: .greatestFiniteMagnitude
                )
            }
            secondaryCoordinator?.flushDeferredBackdropsIfNeeded(on: secView)
        }

        let totalHeight = bounds.height > 0 ? bounds.height : computedTotalHeight(config: config)
        let showCenteredAudioPreview = config.isCenteredAudioPreview && config.isPlayingAudio
        if !backgroundPillView.isHidden {
            let hOutset: CGFloat = showCenteredAudioPreview ? 12 : 6
            let vOutset: CGFloat = showCenteredAudioPreview ? 10 : 4
            backgroundPillView.frame = CGRect(
                x: -hOutset,
                y: -vOutset,
                width: width + (hOutset * 2),
                height: totalHeight + (vOutset * 2)
            )
        }

        if let playButton = playFromHereButton, !playButton.isHidden {
            let fitting = playButton.sizeThatFits(CGSize(width: width, height: 44))
            let buttonWidth = ceil(max(fitting.width, 120))
            let buttonHeight = max(44, ceil(fitting.height))
            playButton.frame = CGRect(
                x: width - buttonWidth,
                y: -26,
                width: buttonWidth,
                height: buttonHeight
            )
            playButton.layer.cornerRadius = buttonHeight * 0.5
        }

        if let pin = notePinButton, !pin.isHidden {
            pin.frame = CGRect(
                x: width - 44 + 14,
                y: -4,
                width: 44,
                height: 44
            )
        }
    }

    // MARK: - Lazily Allocated Reusable Controls

    private func ensureSecondaryTrackViews() -> (UITextView, TextKit2ParagraphView.Coordinator, UIView) {
        if let tv = secondaryTextView, let coord = secondaryCoordinator, let bar = secondaryBarView {
            return (tv, coord, bar)
        }
        let coord = TextKit2ParagraphView.Coordinator()
        let tv = TextKit2ParagraphView.makeConfiguredTextView(
            coordinator: coord,
            isNarrationCaption: false
        )
        let bar = UIView()
        bar.isUserInteractionEnabled = false
        bar.isAccessibilityElement = false
        bar.layer.cornerRadius = 1.5
        bar.layer.cornerCurve = .continuous
        contentView.addSubview(bar)
        contentView.addSubview(tv)
        secondaryCoordinator = coord
        secondaryTextView = tv
        secondaryBarView = bar
        secondaryTextViewCreationCount += 1
        return (tv, coord, bar)
    }

    private func ensureNotePinButton() -> UIButton {
        if let existing = notePinButton {
            return existing
        }
        let button = UIButton(type: .system)
        let config = UIImage.SymbolConfiguration(textStyle: .caption2)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        button.setImage(UIImage(systemName: "note.text", withConfiguration: config), for: .normal)
        button.contentHorizontalAlignment = .trailing
        button.contentVerticalAlignment = .top
        button.accessibilityLabel = String(localized: "Open note on this passage")
        button.addTarget(self, action: #selector(handleNotePinTap), for: .touchUpInside)
        contentView.addSubview(button)
        notePinButton = button
        return button
    }

    private func ensurePlayFromHereButton() -> UIButton {
        if let existing = playFromHereButton {
            return existing
        }
        var buttonConfig = UIButton.Configuration.plain()
        buttonConfig.title = String(localized: "Play from here")
        buttonConfig.image = UIImage(
            systemName: "speaker.wave.2",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption1)
                .applying(UIImage.SymbolConfiguration(weight: .bold))
        )
        buttonConfig.imagePadding = 7
        buttonConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
        buttonConfig.baseForegroundColor = .label
        buttonConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .subheadline)
                .fontDescriptor
                .withSymbolicTraits(.traitBold)
                .map { UIFont(descriptor: $0, size: 0) }
                ?? UIFont.preferredFont(forTextStyle: .subheadline)
            return outgoing
        }
        let button = UIButton(configuration: buttonConfig)
        button.backgroundColor = .secondarySystemGroupedBackground
        button.layer.borderColor = UIColor.label.withAlphaComponent(0.14).cgColor
        button.layer.borderWidth = 0.5
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.12
        button.layer.shadowRadius = 8
        button.layer.shadowOffset = CGSize(width: 0, height: 3)
        button.accessibilityLabel = String(localized: "Play from here")
        button.addTarget(self, action: #selector(handlePlayFromHereTap), for: .touchUpInside)
        contentView.addSubview(button)
        playFromHereButton = button
        return button
    }

    @objc private func handleNotePinTap() {
        guard let config = currentConfig,
              let noted = config.paragraphAnnotations.first(where: {
                  !$0.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else {
            return
        }
        config.actions.onEditNote(
            noted.highlightAnchor(articleDetectedLanguage: config.articleDetectedLanguage),
            noted.quotedText
        )
    }

    @objc private func handlePlayFromHereTap() {
        currentConfig?.actions.onListenFromHere()
    }

    // MARK: - Leaf-Only Per-Locator Observation (Zero ArticleReaderView.body Invalidation)

    private func startObservingTranslationSlot() {
        translationObservationGeneration &+= 1
        let generation = translationObservationGeneration
        guard let config = currentConfig, config.languageMode != .original else { return }
        let slot = LiveTranslationCache.shared.slot(
            locatorID: config.block.locatorID,
            targetLanguage: config.targetLanguage
        )
        withObservationTracking {
            _ = slot.text
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.translationObservationGeneration == generation else { return }
                self.handleTranslationSlotChanged()
            }
        }
    }

    private func handleTranslationSlotChanged() {
        guard let config = currentConfig, config.languageMode != .original else { return }
        applyContent(config: config, notifyHeightChangeIfNeeded: true)
        startObservingTranslationSlot()
    }

    private func startObservingAudioTickState() {
        audioObservationGeneration &+= 1
        let generation = audioObservationGeneration
        guard let config = currentConfig,
              config.isAudioPlayingBlock,
              let tickState = config.audioTickState else {
            return
        }
        withObservationTracking {
            _ = tickState.activeSpokenRange
            _ = tickState.activeWordRange
            _ = tickState.spokenText
            _ = tickState.spokenTrack
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.audioObservationGeneration == generation else { return }
                self.handleAudioTickChanged()
            }
        }
    }

    private func handleAudioTickChanged() {
        guard let config = currentConfig,
              config.isAudioPlayingBlock,
              config.audioTickState != nil else {
            return
        }
        applyContent(config: config, notifyHeightChangeIfNeeded: false)
        startObservingAudioTickState()
    }

    // MARK: - Pure Shared Helpers (Matched 1:1 with ReaderBlockHeightEngine)

    private static func resolveCJKFont(
        for text: String,
        appearance: ReaderAppearanceSettings,
        styleContext: ReaderParagraphStyleContext,
        isTranslationScale: Bool
    ) -> UIFont? {
        guard appearance.fontFamily.isLatinScript && ScriptFontRunDetector.containsCJK(text) else {
            return nil
        }
        return isTranslationScale ? styleContext.cjkTranslationFont : styleContext.cjkBodyFont
    }

    private static func resolveNarrationState(
        tickState: AudioPlaybackTickState?,
        track: HighlightTrack,
        text: String,
        followsSpokenLine: Bool
    ) -> (isNarrationTrack: Bool, spokenRange: NSRange?, activeWordRange: NSRange?, followsSpokenLine: Bool) {
        guard let tickState else {
            return (false, nil, nil, false)
        }
        let isNarrationTrack = tickState.matches(text: text, track: track)
        let spokenRange = isNarrationTrack ? tickState.activeSpokenRange : nil
        let activeWordRange: NSRange? = {
            guard isNarrationTrack else { return nil }
            if let word = tickState.activeWordRange, word.length > 0 {
                return word
            }
            guard let spokenRange, spokenRange.length > 0 else { return nil }
            return SpokenTextProgress(text: text).wordRange(forSpokenRange: spokenRange)
        }()
        return (isNarrationTrack, spokenRange, activeWordRange, followsSpokenLine)
    }

    /// Computes the exact content height of a prose block (without `extraTopSpacing`/`extraBottomSpacing`),
    /// sharing `TextKit2ParagraphView.measureHeight` and `TextKit2LayoutCache.shared`.
    static func measureExactProseHeight(
        block: ContentBlock,
        translatedText: String,
        contentWidth: CGFloat,
        appearance: ReaderAppearanceSettings,
        languageMode: ReaderLanguageMode,
        styleContext: ReaderParagraphStyleContext
    ) -> CGFloat {
        guard contentWidth.isFinite, contentWidth > 0 else { return 44 }
        let displayText = languageMode == .fullTranslation ? translatedText : block.plainText
        let showsTranslationAsPrimary = languageMode == .fullTranslation && displayText != block.plainText
        let primarySpans: [RichSpan] = showsTranslationAsPrimary ? [] : (block.richSpans ?? [])
        let hasBilingualTrack = languageMode == .bilingual && translatedText != block.plainText
        let role = paragraphRole(for: block.blockType)
        let lineSpacing = CGFloat(appearance.lineSpacing)
        let intraBilingualSpacing = CGFloat(
            ReaderTypographyMetrics.bilingualIntraBlockSpacing(fontSize: appearance.fontSize)
        )

        let isQuote = block.blockType == "blockquote" || block.blockType == "quote"
        let isList = block.blockType == "list_item"
        let indentLevel = isList ? min(max(0, (block.level ?? 1) - 1), 4) : 0
        let leadingIndent = CGFloat(indentLevel) * DesignTokens.Spacing.lg

        let primaryFont = isQuote ? styleContext.italicFont : styleContext.bodyFont
        let primaryColor = isQuote ? styleContext.secondaryUIColor : styleContext.primaryUIColor
        let primaryWidth: CGFloat = if isQuote {
            max(1, contentWidth - 15)
        } else if isList {
            max(1, contentWidth - leadingIndent - 16)
        } else {
            contentWidth
        }

        let primaryCJKFont = resolveCJKFont(
            for: displayText,
            appearance: appearance,
            styleContext: styleContext,
            isTranslationScale: showsTranslationAsPrimary
        )
        let primaryHeight = TextKit2ParagraphView.measureHeight(
            text: displayText,
            font: primaryFont,
            cjkFont: primaryCJKFont,
            lineSpacing: lineSpacing,
            primaryColor: primaryColor,
            paragraphRole: role,
            richSpans: primarySpans,
            width: primaryWidth
        )
        var total = primaryHeight + (isQuote ? 8 : 0)

        if hasBilingualTrack {
            let bilingualLeading: CGFloat = isList ? DesignTokens.Spacing.lg * CGFloat(indentLevel + 1) : 0
            let secondaryWidth = max(1, contentWidth - bilingualLeading - 10)
            let secondaryCJKFont = resolveCJKFont(
                for: translatedText,
                appearance: appearance,
                styleContext: styleContext,
                isTranslationScale: true
            )
            let secondaryHeight = TextKit2ParagraphView.measureHeight(
                text: translatedText,
                font: primaryFont,
                cjkFont: secondaryCJKFont,
                lineSpacing: lineSpacing,
                primaryColor: styleContext.translationUIColor,
                paragraphRole: role,
                richSpans: [],
                width: secondaryWidth
            )
            total += intraBilingualSpacing + secondaryHeight
        }
        return total
    }

    /// Fast O(1) typography estimator for far-below-viewport prose items prior to `prefetchItemsAt`.
    static func fastEstimatedProseHeight(
        block: ContentBlock,
        translatedText: String?,
        contentWidth: CGFloat,
        appearance: ReaderAppearanceSettings,
        languageMode: ReaderLanguageMode
    ) -> CGFloat {
        let fontSize = CGFloat(appearance.fontSize)
        let lineHeight = fontSize * 1.48 + CGFloat(appearance.lineSpacing)
        let safeWidth = max(160, contentWidth)
        let isQuote = block.blockType == "blockquote" || block.blockType == "quote"

        func estimateLines(for text: String) -> CGFloat {
            guard !text.isEmpty else { return 1 }
            let isCJK = ReaderTypographyMetrics.isCJKDominant(text)
            let avgGlyphWidth = isCJK ? (fontSize * 0.96) : (fontSize * 0.50)
            let charsPerLine = max(12, safeWidth / max(6, avgGlyphWidth))
            return max(1, ceil(CGFloat(text.count) / charsPerLine))
        }

        let primaryText = (languageMode == .fullTranslation ? translatedText : nil) ?? block.plainText
        var total = estimateLines(for: primaryText) * lineHeight + (isQuote ? 8 : 0)
        if languageMode == .bilingual, let translatedText, translatedText != block.plainText {
            let intraSpacing = CGFloat(
                ReaderTypographyMetrics.bilingualIntraBlockSpacing(fontSize: appearance.fontSize)
            )
            total += intraSpacing + estimateLines(for: translatedText) * lineHeight
        }
        return ceil(max(lineHeight, total))
    }
}

// MARK: - Canonical Shared TextKit 2 Factory

extension TextKit2ParagraphView {
    /// Creates a pure TextKit 2 `UITextView(usingTextLayoutManager: true)` identically configured
    /// to `TextKit2ParagraphView.makeUIView` so UIKit cells and SwiftUI representables share one
    /// canonical configuration and never fall back to TextKit 1.
    @MainActor
    static func makeConfiguredTextView(
        coordinator: Coordinator,
        isNarrationCaption: Bool
    ) -> UITextView {
        let textView = UITextView(usingTextLayoutManager: true)
        textView.delegate = coordinator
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
        layoutHook.onLayout = { [weak coordinator, weak textView] in
            guard let coordinator, let textView else { return }
            coordinator.flushDeferredBackdropsIfNeeded(on: textView)
        }
        textView.addSubview(layoutHook)
        coordinator.backdropLayoutHook = layoutHook

        coordinator.boundsObservation = textView.observe(\.bounds, options: [.old, .new]) { [weak coordinator] observedTextView, change in
            MainActor.assumeIsolated {
                guard let coordinator, change.oldValue?.size != change.newValue?.size, coordinator.hasActiveBackdrops else {
                    return
                }
                coordinator.needsBackdropRefresh = true
                coordinator.flushDeferredBackdropsIfNeeded(on: observedTextView)
            }
        }

        if !isNarrationCaption {
            let editInteraction = UIEditMenuInteraction(delegate: coordinator)
            textView.addInteraction(editInteraction)
            coordinator.editMenuInteraction = editInteraction
            let tapGesture = UITapGestureRecognizer(
                target: coordinator,
                action: #selector(Coordinator.handleTap(_:))
            )
            tapGesture.cancelsTouchesInView = false
            tapGesture.delegate = coordinator
            textView.addGestureRecognizer(tapGesture)
        }
        return textView
    }
}
#endif
