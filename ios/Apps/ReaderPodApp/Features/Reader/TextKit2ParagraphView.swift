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
    let noteUnderlineColor: UIColor?
    let isAudioPlayingBlock: Bool
    let audioTickState: AudioPlaybackTickState?

    final class Coordinator {
        var lastBaseSignature: Int = 0
        var lastSpokenRange: NSRange?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UITextView {
        // Explicit TextKit 2 opt-in — never touch `.layoutManager` to prevent TextKit 1 fallback.
        let textView = UITextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isScrollEnabled = false
        textView.isSelectable = true
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.adjustsFontForContentSizeCategory = true
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.required, for: .vertical)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        let spokenRange: NSRange? = isAudioPlayingBlock ? audioTickState?.activeSpokenRange : nil

        var hasher = Hasher()
        hasher.combine(text)
        hasher.combine(font.fontName)
        hasher.combine(font.pointSize)
        hasher.combine(lineSpacing)
        hasher.combine(primaryColor)
        hasher.combine(searchQuery)
        hasher.combine(noteUnderlineColor)
        hasher.combine(isAudioPlayingBlock)
        let baseSignature = hasher.finalize()

        if context.coordinator.lastBaseSignature != baseSignature {
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = lineSpacing
            paragraphStyle.lineBreakMode = .byWordWrapping

            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: isAudioPlayingBlock ? dimmedColor : primaryColor,
                .paragraphStyle: paragraphStyle
            ]
            if let noteUnderlineColor {
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attributes[.underlineColor] = noteUnderlineColor
            }

            let attributed = NSMutableAttributedString(string: text, attributes: attributes)
            applySearchHighlights(to: attributed, query: searchQuery)
            if isAudioPlayingBlock {
                applySpokenColors(
                    to: attributed,
                    spokenRange: spokenRange,
                    primaryColor: primaryColor,
                    dimmedColor: dimmedColor
                )
            }
            textView.attributedText = attributed
            context.coordinator.lastBaseSignature = baseSignature
            context.coordinator.lastSpokenRange = spokenRange
            return
        }

        // Fast path: Only the spoken word range changed -> mutate foregroundColor in-place
        // on NSTextStorage without touching font/paragraph metrics (0 layout reflow).
        if isAudioPlayingBlock && context.coordinator.lastSpokenRange != spokenRange {
            let storage = textView.textStorage
            storage.beginEditing()
            applySpokenColors(
                to: storage,
                spokenRange: spokenRange,
                primaryColor: primaryColor,
                dimmedColor: dimmedColor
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
            let bounds = textLayoutManager.usageBoundsForTextContainer
            let height = max(ceil(bounds.height), ceil(font.lineHeight))
            return CGSize(width: targetWidth, height: height)
        }
        let fitted = textView.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
        return CGSize(width: targetWidth, height: ceil(fitted.height))
    }

    private func applySearchHighlights(to attributed: NSMutableAttributedString, query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let text = attributed.string
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: trimmed, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            attributed.addAttributes(
                [
                    .backgroundColor: UIColor(red: 0.96, green: 0.82, blue: 0.24, alpha: 1.0),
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
