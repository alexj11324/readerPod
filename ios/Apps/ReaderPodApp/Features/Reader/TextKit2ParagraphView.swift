import SwiftUI
#if canImport(UIKit)
import UIKit

extension ReaderFontFamily {
    /// Returns the exact matching `UIFont` for TextKit 2 prose rendering, scaled for Dynamic Type.
    public func bodyUIFont(size: CGFloat, italic: Bool = false) -> UIFont {
        let base: UIFont
        switch self {
        case .newsreader:
            base = UIFont(name: "Newsreader16pt-Regular", size: size) ?? UIFont(name: "Charter-Roman", size: size) ?? UIFont.systemFont(ofSize: size)
        case .literata:
            base = UIFont(name: "Literata-Regular", size: size) ?? UIFont(name: "Charter-Roman", size: size) ?? UIFont.systemFont(ofSize: size)
        case .sourceSerif4:
            base = UIFont(name: "SourceSerif4Roman-Regular", size: size) ?? UIFont(name: "Charter-Roman", size: size) ?? UIFont.systemFont(ofSize: size)
        case .charter:
            base = UIFont(name: "Charter-Roman", size: size) ?? UIFont.systemFont(ofSize: size)
        case .newYork:
            let sys = UIFont.systemFont(ofSize: size, weight: .regular)
            if let desc = sys.fontDescriptor.withDesign(.serif) {
                base = UIFont(descriptor: desc, size: size)
            } else {
                base = sys
            }
        case .inter:
            base = UIFont(name: "Inter-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .sfPro:
            base = UIFont.systemFont(ofSize: size, weight: .regular)
        case .avenirNext:
            base = UIFont(name: "AvenirNext-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .atkinson:
            base = UIFont(name: "AtkinsonHyperlegible-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .mono:
            base = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        case .lxgwWenKai:
            base = UIFont(name: "LXGWWenKaiTC-Regular", size: size) ?? UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .notoSerifSC:
            base = UIFont(name: "NotoSerifSC-Regular", size: size) ?? UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .zhuqueFangsong:
            base = UIFont(name: "ZhuqueFangsong-Regular", size: size) ?? UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .pingFang:
            base = UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .shipporiMincho:
            base = UIFont(name: "ShipporiMincho-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .gowunBatang:
            base = UIFont(name: "GowunBatang-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        case .ebGaramond:
            base = UIFont(name: "EBGaramond-Regular", size: size) ?? UIFont(name: "Charter-Roman", size: size) ?? UIFont.systemFont(ofSize: size)
        case .vollkorn:
            base = UIFont(name: "Vollkorn-Regular", size: size) ?? UIFont(name: "Charter-Roman", size: size) ?? UIFont.systemFont(ofSize: size)
        }

        let styled: UIFont
        if italic, let italicDesc = base.fontDescriptor.withSymbolicTraits(.traitItalic) {
            styled = UIFont(descriptor: italicDesc, size: size)
        } else {
            styled = base
        }
        return UIFontMetrics(forTextStyle: .body).scaledFont(for: styled)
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
/// 4. **Leaf-Only Observation**: Subscribes to `audioTickState?.activeSpokenRange` only when
///    this paragraph is actively being spoken.
struct TextKit2ParagraphView: UIViewRepresentable {
    let text: String
    let font: UIFont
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
    var onAskCoReaderSelection: ((String) -> Void)? = nil
    var onCopyHighlight: (() -> Void)? = nil
    var onRemoveHighlight: (() -> Void)? = nil
    var onListenFromHere: (() -> Void)? = nil
    var onTap: (() -> Void)? = nil

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
        var lastBaseSignature: Int = 0
        var lastSpokenRange: NSRange?
        var lastHighlightRange: NSRange?
        var lastHighlightColor: UIColor?
        var lastLineSpacing: CGFloat = 0
        var lastHighlightedQuote: String?
        var highlightLayer: CAShapeLayer?
        var editMenuInteraction: UIEditMenuInteraction?
        var onHighlightSelection: ((String, HighlightColor) -> Void)?
        var onNoteSelection: ((String) -> Void)?
        var onAskCoReaderSelection: ((String) -> Void)?
        var onCopyHighlight: (() -> Void)?
        var onRemoveHighlight: (() -> Void)?
        var onListenFromHere: (() -> Void)?
        var onTap: (() -> Void)?

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let textView = recognizer.view as? UITextView,
                  textView.selectedRange.length == 0 else {
                return
            }
            if lastHighlightRange != nil, let interaction = editMenuInteraction {
                let point = recognizer.location(in: textView)
                let hitHighlight = highlightLayer?.path?.contains(point) ?? true
                if hitHighlight {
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
                let quote = lastHighlightedQuote ?? ""
                var actions: [UIMenuElement] = []
                if let onNote = onNoteSelection {
                    actions.append(UIAction(title: "Note", image: UIImage(systemName: "square.and.pencil")) { _ in
                        onNote(quote)
                    })
                }
                if let onCopy = onCopyHighlight {
                    actions.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in
                        onCopy()
                    })
                }
                if let onAsk = onAskCoReaderSelection {
                    actions.append(UIAction(title: "Co-Reader", image: UIImage(systemName: "sparkles")) { _ in
                        onAsk(quote)
                    })
                }
                if let onRemove = onRemoveHighlight {
                    actions.append(
                        UIAction(title: "Remove", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                            onRemove()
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
                let quickHighlight = UIAction(
                    title: "Highlight",
                    image: UIImage(systemName: "highlighter")
                ) { [weak textView] _ in
                    onHighlight(selected, .yellow)
                    textView?.selectedTextRange = nil
                }
                customActions.append(quickHighlight)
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
            if let onAsk = onAskCoReaderSelection {
                customActions.append(
                    UIAction(
                        title: "Co-Reader",
                        image: UIImage(systemName: "sparkles")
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
            return UIMenu(children: customActions + suggestedActions)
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
        context.coordinator.onAskCoReaderSelection = onAskCoReaderSelection
        context.coordinator.onCopyHighlight = onCopyHighlight
        context.coordinator.onRemoveHighlight = onRemoveHighlight
        context.coordinator.onListenFromHere = onListenFromHere
        context.coordinator.onTap = onTap
        context.coordinator.lastHighlightedQuote = highlightedQuote

        let spokenRange: NSRange? = isAudioPlayingBlock ? audioTickState?.activeSpokenRange : nil

        var hasher = Hasher()
        hasher.combine(text)
        hasher.combine(font.fontName)
        hasher.combine(font.pointSize)
        hasher.combine(lineSpacing)
        hasher.combine(primaryColor)
        hasher.combine(dimmedColor)
        hasher.combine(searchQuery)
        hasher.combine(isCurrentSearchMatch)
        hasher.combine(noteUnderlineColor)
        hasher.combine(highlightedQuote)
        hasher.combine(highlightFillColor)
        hasher.combine(isAudioPlayingBlock)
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
            let highlightRange = applyInlineHighlight(to: attributed)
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
            context.coordinator.lastHighlightRange = highlightRange
            context.coordinator.lastHighlightColor = highlightFillColor
            context.coordinator.lastLineSpacing = lineSpacing
            updateSeamlessHighlightLayer(
                on: textView,
                coordinator: context.coordinator,
                range: highlightRange,
                fillColor: highlightFillColor,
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
            updateSeamlessHighlightLayer(
                on: textView,
                coordinator: context.coordinator,
                range: context.coordinator.lastHighlightRange,
                fillColor: context.coordinator.lastHighlightColor,
                lineSpacing: context.coordinator.lastLineSpacing
            )
            let bounds = textLayoutManager.usageBoundsForTextContainer
            let height = max(ceil(bounds.height), ceil(font.lineHeight))
            return CGSize(width: targetWidth, height: height)
        }
        let fitted = textView.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
        return CGSize(width: targetWidth, height: ceil(fitted.height))
    }

    /// Readwise-style highlight: seamless zero-gap fill drawn via TextKit 2 segment geometry + crisp underline.
    private func applyInlineHighlight(to attributed: NSMutableAttributedString) -> NSRange? {
        let fullText = attributed.string
        let totalRange = NSRange(location: 0, length: attributed.length)
        guard totalRange.length > 0 else { return nil }

        let targetRange: NSRange
        if let quote = highlightedQuote?.trimmingCharacters(in: .whitespacesAndNewlines),
           !quote.isEmpty,
           let swiftRange = fullText.range(of: quote, options: [.caseInsensitive]) {
            targetRange = NSRange(swiftRange, in: fullText)
        } else if highlightFillColor != nil || noteUnderlineColor != nil {
            targetRange = totalRange
        } else {
            return nil
        }

        if highlightFillColor != nil || noteUnderlineColor != nil {
            let underlineTint = noteUnderlineColor ?? UIColor(red: 0.84, green: 0.64, blue: 0.08, alpha: 0.85)
            attributed.addAttributes(
                [
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .underlineColor: underlineTint
                ],
                range: targetRange
            )
        }
        return highlightFillColor != nil ? targetRange : nil
    }

    private func updateSeamlessHighlightLayer(
        on textView: UITextView,
        coordinator: Coordinator,
        range: NSRange?,
        fillColor: UIColor?,
        lineSpacing: CGFloat
    ) {
        guard let range,
              range.length > 0,
              let fillColor,
              let textLayoutManager = textView.textLayoutManager,
              let contentManager = textLayoutManager.textContentManager else {
            coordinator.highlightLayer?.path = nil
            return
        }

        let docStart = contentManager.documentRange.location
        guard let startLoc = contentManager.location(docStart, offsetBy: range.location),
              let endLoc = contentManager.location(startLoc, offsetBy: range.length),
              let textRange = NSTextRange(location: startLoc, end: endLoc) else {
            coordinator.highlightLayer?.path = nil
            return
        }

        textLayoutManager.ensureLayout(for: textRange)
        let path = UIBezierPath()
        let verticalPad = ceil(lineSpacing * 0.5) + 1.0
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

        let layer: CAShapeLayer
        if let existing = coordinator.highlightLayer {
            layer = existing
        } else {
            let created = CAShapeLayer()
            created.name = "readerpod.seamlessHighlight"
            created.zPosition = -1
            textView.layer.insertSublayer(created, at: 0)
            coordinator.highlightLayer = created
            layer = created
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.fillColor = fillColor.cgColor
        layer.path = path.cgPath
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
}
#endif
