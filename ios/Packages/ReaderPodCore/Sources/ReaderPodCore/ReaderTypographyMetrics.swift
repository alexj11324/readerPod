import Foundation

/// Semantic role of a rendered Reader text block, driving alignment and vertical rhythm.
public enum ReaderParagraphRole: String, Equatable, Hashable, Sendable {
    case prose
    case blockquote
    case listItem
    case heading
    case caption
    case narrationCaption
    case code
}

/// Paragraph alignment resolved by `ReaderTypographyMetrics`.
public enum ReaderParagraphAlignment: String, Equatable, Hashable, Sendable {
    case natural
    case justified
}

/// Calibrated line metrics shared across TextKit 2 and SwiftUI Reader surfaces.
public struct ReaderLineMetrics: Equatable, Hashable, Sendable {
    public let targetLineHeight: Double
    public let minimumLineHeight: Double
    public let maximumLineHeight: Double
    public let effectiveLineSpacing: Double
    public let estimatedInterLineGap: Double

    public init(
        targetLineHeight: Double,
        minimumLineHeight: Double,
        maximumLineHeight: Double,
        effectiveLineSpacing: Double,
        estimatedInterLineGap: Double
    ) {
        self.targetLineHeight = targetLineHeight
        self.minimumLineHeight = minimumLineHeight
        self.maximumLineHeight = maximumLineHeight
        self.effectiveLineSpacing = effectiveLineSpacing
        self.estimatedInterLineGap = estimatedInterLineGap
    }
}

/// Per-block top/bottom padding added on top of a `LazyVStack`'s base spacing.
public struct ReaderBlockSpacing: Equatable, Hashable, Sendable {
    public let top: Double
    public let bottom: Double

    public static let zero = ReaderBlockSpacing(top: 0, bottom: 0)

    public init(top: Double, bottom: Double) {
        self.top = top
        self.bottom = bottom
    }
}

/// Single source of truth for Reader editorial line metrics, CJK/Latin typography rules,
/// and vertical block rhythm across `ReaderPodApp` and `ReaderPodCoreTests`.
public enum ReaderTypographyMetrics {
    public static let minimumParagraphSpacing: Double = 24.0
    public static let headingExtraTopSpacing: Double = 12.0

    /// Unclamped CJK optical body em-size relative to the Latin point size (0.95x by default).
    /// Balances thin-stroke Chinese serifs (`NotoSerifSC-Regular`) cleanly beside Latin prose
    /// without making square CJK ideographs look undersized or frail.
    public static func opticalCJKBodySize(fontSize: Double, scale: Double = 0.95) -> Double {
        let clampedFont = max(10.0, fontSize.isFinite ? fontSize : 19.0)
        let clampedScale = min(1.0, max(0.75, scale.isFinite ? scale : 0.95))
        return clampedFont * clampedScale
    }

    /// Returns true if an ISO/BCP-47 language code denotes a CJK script (`zh*`, `ja*`, `ko*`).
    public static func isCJKLanguageCode(_ languageCode: String) -> Bool {
        let normalized = languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.hasPrefix("zh") || normalized.hasPrefix("ja") || normalized.hasPrefix("ko")
    }

    /// Returns true when CJK characters form the dominant script of `text` (not merely a stray
    /// quoted CJK term inside an English paragraph).
    public static func isCJKDominant(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        var cjkCount = 0
        var latinAlphaNumCount = 0
        for scalar in text.unicodeScalars {
            if ScriptFontRunDetector.isStrongCJKScalar(scalar) {
                cjkCount += 1
            } else if (0x0041...0x005A).contains(scalar.value)
                || (0x0061...0x007A).contains(scalar.value)
                || (0x0030...0x0039).contains(scalar.value)
                || (0x00C0...0x024F).contains(scalar.value) {
                latinAlphaNumCount += 1
            }
        }
        guard cjkCount > 0 else { return false }
        let total = cjkCount + latinAlphaNumCount
        if cjkCount >= 4 {
            // Visually one CJK ideograph spans ~2 Latin glyphs, so >= 30% scalar share is CJK-dominant.
            return Double(cjkCount) / Double(max(1, total)) >= 0.30
        }
        return cjkCount >= 2 && Double(cjkCount) / Double(max(1, total)) >= 0.50
    }

    /// Resolves Apple Books / WeRead editorial paragraph alignment:
    /// - Multi-sentence / multi-line CJK-dominant prose paragraphs use `.justified`.
    /// - Headings, captions, narration captions, code, short lines, short blockquotes,
    ///   verse with short hard line breaks, and Latin-dominant prose stay `.natural`.
    public static func preferredAlignment(
        for text: String,
        blockRole: ReaderParagraphRole = .prose
    ) -> ReaderParagraphAlignment {
        switch blockRole {
        case .heading, .caption, .narrationCaption, .code:
            return .natural
        case .prose, .blockquote, .listItem:
            break
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isCJKDominant(trimmed) else {
            return .natural
        }
        if looksLikeShortLineVerse(trimmed) {
            return .natural
        }

        let charCount = trimmed.count
        switch blockRole {
        case .prose:
            if charCount >= 36 {
                return .justified
            }
            if charCount >= 24 && cjkSentenceTerminatorCount(in: trimmed) >= 2 {
                return .justified
            }
            return .natural
        case .blockquote:
            return charCount >= 48 ? .justified : .natural
        case .listItem:
            return charCount >= 42 ? .justified : .natural
        case .heading, .caption, .narrationCaption, .code:
            return .natural
        }
    }

    /// Computes calibrated editorial line metrics without blindly stacking extra spacing
    /// on top of tall CJK fonts (such as `NotoSerifSC`'s ~1.44x intrinsic line height).
    ///
    /// At default (`fontSize = 19, userLineSpacing = 8`):
    /// - CJK: `targetLineHeight ≈ 30.69pt` (~1.70x of 18.05pt optical CJK em, visual gap ~12.6pt)
    /// - Latin: `targetLineHeight ≈ 29.64pt` (~1.56x of 19pt Latin em, visual gap ~11.6pt)
    /// Scales smoothly and strictly monotonically across `fontSize ∈ 14...28` and `userLineSpacing ∈ 2...16`.
    public static func lineMetrics(
        fontSize: Double,
        userLineSpacing: Double,
        isCJKDominant: Bool,
        intrinsicLineHeight: Double
    ) -> ReaderLineMetrics {
        let fs = max(10.0, fontSize.isFinite ? fontSize : 19.0)
        let ls = max(0.0, userLineSpacing.isFinite ? userLineSpacing : 8.0)
        let intrinsic = max(0.0, intrinsicLineHeight.isFinite ? intrinsicLineHeight : 0.0)
        let cjkEm = opticalCJKBodySize(fontSize: fs)

        let idealTarget: Double
        let baseFloor: Double
        let fallbackLineBox: Double
        let visualInkHeight: Double

        if isCJKDominant {
            let ratio = 1.70 + (ls - 8.0) * 0.032
            idealTarget = cjkEm * ratio
            baseFloor = cjkEm * 1.38
            fallbackLineBox = cjkEm * 1.44
            visualInkHeight = cjkEm
        } else {
            let ratio = 1.56 + (ls - 8.0) * 0.032
            idealTarget = fs * ratio
            baseFloor = fs * 1.24
            fallbackLineBox = fs * 1.25
            visualInkHeight = fs * 0.95
        }

        // Preserve strict monotonicity in `userLineSpacing` even for exceptionally tall fonts
        // (e.g., Literata ~1.49x or AX3 Dynamic Type) without ever crushing tall glyphs.
        let minExtraSpacing = ls * 0.25
        let targetLineHeight = intrinsic > 0
            ? max(idealTarget, intrinsic + minExtraSpacing)
            : idealTarget

        // Lock uniform line box to the taller script's natural glyph box so mixed Latin+CJK lines
        // have zero vertical jitter while keeping highlight/spoken-word segments tight (never bloated by lineSpacing).
        let naturalLineBox = intrinsic > 0 ? max(intrinsic, baseFloor) : fallbackLineBox
        let minimumLineHeight = min(targetLineHeight, naturalLineBox)
        let effectiveLineSpacing = max(0.0, targetLineHeight - minimumLineHeight)
        let maximumLineHeight = ceil(max(targetLineHeight, minimumLineHeight) * 1.18)
        let estimatedInterLineGap = max(0.0, targetLineHeight - visualInkHeight)

        return ReaderLineMetrics(
            targetLineHeight: targetLineHeight,
            minimumLineHeight: minimumLineHeight,
            maximumLineHeight: maximumLineHeight,
            effectiveLineSpacing: effectiveLineSpacing,
            estimatedInterLineGap: estimatedInterLineGap
        )
    }

    /// Inter-paragraph vertical spacing.
    ///
    /// Hard invariants:
    /// - ALWAYS `>= max(24.0, fontSize * 1.25, estimatedInterLineGap * 1.85)`
    /// - Strictly monotonic in both `fontSize` and `userLineSpacing` across `14...28` x `2...16`
    /// - Default (`19pt / 8pt`): `~28.4pt` (CJK) / `~27.8pt` (Latin), unmistakably distinct from wrapped lines.
    public static func paragraphSpacing(
        fontSize: Double,
        userLineSpacing: Double,
        isCJKDominant: Bool,
        intrinsicLineHeight: Double = 0
    ) -> Double {
        let fs = max(10.0, fontSize.isFinite ? fontSize : 19.0)
        let ls = max(0.0, userLineSpacing.isFinite ? userLineSpacing : 8.0)
        let metrics = lineMetrics(
            fontSize: fs,
            userLineSpacing: ls,
            isCJKDominant: isCJKDominant,
            intrinsicLineHeight: intrinsicLineHeight
        )
        let floorBase = max(minimumParagraphSpacing, fs * 1.25)
            + max(0.0, fs - 14.0) * 0.22
            + max(0.0, ls - 2.0) * 0.45
            + (isCJKDominant ? 0.6 : 0.0)
        let gapBound = metrics.estimatedInterLineGap * 1.85
        return max(floorBase, gapBound)
    }

    /// Cohesive tighter spacing between consecutive `list_item` blocks (`10...12pt`).
    public static func listItemSpacing(fontSize: Double) -> Double {
        let fs = max(10.0, fontSize.isFinite ? fontSize : 19.0)
        let scaled = 10.0 + max(0.0, (fs - 14.0) / 14.0) * 2.0
        return min(12.0, max(10.0, scaled))
    }

    /// Tight intra-block gap between original and translation tracks inside a single bilingual block (`8...10pt`).
    public static func bilingualIntraBlockSpacing(fontSize: Double) -> Double {
        let fs = max(10.0, fontSize.isFinite ? fontSize : 19.0)
        let scaled = 8.0 + max(0.0, (fs - 14.0) / 14.0) * 2.0
        return min(10.0, max(8.0, scaled))
    }

    /// Tighter binding below a heading so it clearly belongs to the section that follows it.
    public static func headingAfterSpacing(
        fontSize: Double,
        userLineSpacing: Double,
        isCJKDominant: Bool
    ) -> Double {
        let paraGap = paragraphSpacing(
            fontSize: fontSize,
            userLineSpacing: userLineSpacing,
            isCJKDominant: isCJKDominant
        )
        return min(paraGap * 0.55, max(12.0, paraGap * 0.46))
    }

    /// Total semantic vertical spacing between `blockType` and `nextBlockType`.
    public static func spacingAfter(
        blockType: String,
        nextBlockType: String?,
        fontSize: Double,
        userLineSpacing: Double,
        isCJKDominant: Bool,
        isBilingual: Bool = false
    ) -> Double {
        guard let nextBlockType, blockType != "cover" else { return 0 }

        let paraGap = paragraphSpacing(
            fontSize: fontSize,
            userLineSpacing: userLineSpacing,
            isCJKDominant: isCJKDominant
        )

        if blockType == "heading" {
            return headingAfterSpacing(
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                isCJKDominant: isCJKDominant
            )
        }

        if nextBlockType == "heading" {
            return paraGap + headingExtraTopSpacing
        }

        if blockType == "list_item" && nextBlockType == "list_item" {
            return isBilingual ? paraGap : listItemSpacing(fontSize: fontSize)
        }

        if blockType == "divider" || nextBlockType == "divider" {
            return isBilingual ? paraGap : max(18.0, paraGap * 0.78)
        }

        return isBilingual ? (paraGap + 4.0) : paraGap
    }

    /// Precomputes per-block top/bottom extra padding on top of a `LazyVStack`'s `stackBaseSpacing`
    /// so every visible block pair achieves exact `spacingAfter` rhythm while keeping `ForEach(blocks)`
    /// identity stable and keeping highlight backgrounds tight around block content.
    public static func blockSpacingMap(
        blocks: [(locatorID: String, blockType: String)],
        fontSize: Double,
        userLineSpacing: Double,
        isCJKDominant: Bool,
        isBilingual: Bool,
        stackBaseSpacing: Double
    ) -> [String: ReaderBlockSpacing] {
        let visible = blocks.filter { $0.blockType != "cover" }
        guard !visible.isEmpty else { return [:] }

        var result: [String: ReaderBlockSpacing] = Dictionary(minimumCapacity: visible.count)
        let baseStack = max(0.0, stackBaseSpacing.isFinite ? stackBaseSpacing : 0.0)

        for idx in visible.indices {
            let current = visible[idx]
            let prevType: String? = idx > 0 ? visible[idx - 1].blockType : nil
            let nextType: String? = (idx + 1) < visible.count ? visible[idx + 1].blockType : nil

            let extraTop: Double = (current.blockType == "heading" && prevType != nil && prevType != "heading")
                ? headingExtraTopSpacing
                : 0.0

            let extraBottom: Double
            if let nextType {
                let desiredGap = spacingAfter(
                    blockType: current.blockType,
                    nextBlockType: nextType,
                    fontSize: fontSize,
                    userLineSpacing: userLineSpacing,
                    isCJKDominant: isCJKDominant,
                    isBilingual: isBilingual
                )
                let nextOwnsHeadingTop = (nextType == "heading" && current.blockType != "heading")
                    ? headingExtraTopSpacing
                    : 0.0
                extraBottom = max(0.0, desiredGap - baseStack - nextOwnsHeadingTop)
            } else {
                extraBottom = 0.0
            }

            result[current.locatorID] = ReaderBlockSpacing(top: extraTop, bottom: extraBottom)
        }

        return result
    }

    private static func cjkSentenceTerminatorCount(in text: String) -> Int {
        var count = 0
        for ch in text {
            if ch == "。" || ch == "！" || ch == "？" || ch == "!" || ch == "?" {
                count += 1
            }
        }
        return count
    }

    private static func looksLikeShortLineVerse(_ text: String) -> Bool {
        guard text.contains("\n") else { return false }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count >= 2 else { return false }
        let averageLength = Double(lines.reduce(0) { $0 + $1.count }) / Double(lines.count)
        return averageLength < 22.0
    }
}
