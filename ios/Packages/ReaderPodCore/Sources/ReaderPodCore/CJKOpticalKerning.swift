import Foundation

/// A single render-layer `.kern` attribute adjustment in UTF-16 code-unit coordinates.
/// Applied strictly at render time without ever mutating the underlying `String` or UTF-16 offsets.
public struct CJKOpticalKernAdjustment: Equatable, Hashable, Sendable {
    public let utf16Location: Int
    public let utf16Length: Int
    public let kern: Double

    public init(utf16Location: Int, utf16Length: Int = 1, kern: Double) {
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
        self.kern = kern
    }
}

/// Pure, render-layer W3C CLREQ optical kerning and subtle CJK ideograph tracking calculator.
///
/// Architectural guarantee:
/// - Never inserts spaces or mutates characters; all outputs are UTF-16 coordinates for
///   `NSAttributedString.Key.kern` / SwiftUI `AttributedString.kern`, keeping `HighlightAnchorResolver`,
///   search `NSRange`s, and TTS spoken word ranges 100% bit-exact.
public enum CJKOpticalKerning {
    /// Default W3C CLREQ CJK–Latin / CJK–Digit optical breathing ratio (~0.18em, within 0.16em–0.20em).
    public static let defaultBoundaryRatio: Double = 0.18

    /// Computes the optical boundary kern in points (`~0.18em`) for a given font size.
    public static func boundaryKern(forFontSize fontSize: Double, ratio: Double = defaultBoundaryRatio) -> Double {
        let safeSize = max(10.0, fontSize.isFinite ? fontSize : 19.0)
        let safeRatio = min(0.25, max(0.0, ratio.isFinite ? ratio : defaultBoundaryRatio))
        return ((safeSize * safeRatio) * 100.0).rounded() / 100.0
    }

    /// Computes subtle positive ideograph tracking (`+0.30pt`–`+0.40pt` at default 19pt)
    /// for CJK-dominant prose runs ONLY (never Latin runs or code).
    public static func ideographTracking(forFontSize fontSize: Double) -> Double {
        let safeSize = max(10.0, fontSize.isFinite ? fontSize : 19.0)
        let raw = min(0.50, max(0.25, safeSize * 0.018))
        return (raw * 100.0).rounded() / 100.0
    }

    /// Returns true if a scalar is a CJK ideograph, Kana, Bopomofo, or Hangul syllable.
    /// Explicitly EXCLUDES CJK punctuation and fullwidth forms (`0x3000...0x303F`, `0xFF00...0xFFEF`, etc.),
    /// which already carry built-in half/full-em sidebearings and must never be double-spaced.
    public static func isCJKIdeographScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x2FDF, // CJK Radicals Supplement & Kangxi Radicals
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x3100...0x312F, // Bopomofo
             0x31A0...0x31BF, // Bopomofo Extended
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xAC00...0xD7AF, // Hangul Syllables
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0x20000...0x2FA1F, // CJK Extensions B–F & Compatibility Supplement
             0x30000...0x323AF: // CJK Extensions G–I
            return true
        default:
            return false
        }
    }

    /// Returns true if a scalar is an ASCII/Latin letter or ASCII digit (never whitespace or punctuation).
    public static func isLatinOrDigitScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0030...0x0039, // 0-9
             0x0041...0x005A, // A-Z
             0x0061...0x007A: // a-z
            return true
        case 0x00C0...0x024F: // Latin-1 Supplement & Extended-A/B letters (exclude × 0x00D7, ÷ 0x00F7)
            return scalar.value != 0x00D7 && scalar.value != 0x00F7
        default:
            return false
        }
    }

    private enum ScriptClass {
        case cjkIdeograph
        case latinOrDigit
        case other
    }

    private static func classify(_ character: Character) -> ScriptClass {
        guard let firstScalar = character.unicodeScalars.first else { return .other }
        if isCJKIdeographScalar(firstScalar) { return .cjkIdeograph }
        if isLatinOrDigitScalar(firstScalar) { return .latinOrDigit }
        return .other
    }

    private static func containsCJKIdeograph(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value >= 0x2E80 && isCJKIdeographScalar($0) }
    }

    /// Returns exact `(utf16Location, utf16Length, kern)` adjustments strictly at transitions
    /// between CJK ideographs and Latin letters/digits.
    /// Existing whitespace and punctuation produce 0 adjustments (never double-spaces).
    public static func boundaryAdjustments(
        in text: String,
        fontSize: Double,
        ratio: Double = defaultBoundaryRatio
    ) -> [CJKOpticalKernAdjustment] {
        guard !text.isEmpty, containsCJKIdeograph(text) else { return [] }
        let kern = boundaryKern(forFontSize: fontSize, ratio: ratio)
        guard kern > 0 else { return [] }

        var adjustments: [CJKOpticalKernAdjustment] = []
        var prevClass: ScriptClass = .other
        var prevUTF16Start = 0
        var prevUTF16Len = 0
        var cursorUTF16 = 0

        for char in text {
            let charUTF16Len = char.utf16.count
            let currentClass = classify(char)
            if (prevClass == .cjkIdeograph && currentClass == .latinOrDigit)
                || (prevClass == .latinOrDigit && currentClass == .cjkIdeograph) {
                adjustments.append(
                    CJKOpticalKernAdjustment(
                        utf16Location: prevUTF16Start,
                        utf16Length: prevUTF16Len,
                        kern: kern
                    )
                )
            }
            prevClass = currentClass
            prevUTF16Start = cursorUTF16
            prevUTF16Len = charUTF16Len
            cursorUTF16 += charUTF16Len
        }
        return adjustments
    }

    /// Single-pass coalesced `.kern` adjustments combining CJK–Latin/Digit boundary kerning
    /// and optional subtle CJK ideograph-to-ideograph tracking (for CJK-dominant prose only).
    /// Contiguous ideograph runs sharing the same tracking value are merged into a single UTF-16 span.
    public static func proseAdjustments(
        in text: String,
        fontSize: Double,
        includeIdeographTracking: Bool,
        boundaryRatio: Double = defaultBoundaryRatio
    ) -> [CJKOpticalKernAdjustment] {
        guard !text.isEmpty, containsCJKIdeograph(text) else { return [] }
        let boundary = boundaryKern(forFontSize: fontSize, ratio: boundaryRatio)
        let tracking = includeIdeographTracking ? ideographTracking(forFontSize: fontSize) : 0.0
        guard boundary > 0 || tracking > 0 else { return [] }

        var adjustments: [CJKOpticalKernAdjustment] = []
        var prevClass: ScriptClass = .other
        var prevUTF16Start = 0
        var prevUTF16Len = 0
        var cursorUTF16 = 0

        for char in text {
            let charUTF16Len = char.utf16.count
            let currentClass = classify(char)

            var appliedKern = 0.0
            if boundary > 0
                && ((prevClass == .cjkIdeograph && currentClass == .latinOrDigit)
                    || (prevClass == .latinOrDigit && currentClass == .cjkIdeograph)) {
                appliedKern = boundary
            } else if tracking > 0 && prevClass == .cjkIdeograph && currentClass == .cjkIdeograph {
                appliedKern = tracking
            }

            if appliedKern > 0 {
                if let last = adjustments.last,
                   last.kern == appliedKern,
                   last.utf16Location + last.utf16Length == prevUTF16Start {
                    adjustments[adjustments.count - 1] = CJKOpticalKernAdjustment(
                        utf16Location: last.utf16Location,
                        utf16Length: last.utf16Length + prevUTF16Len,
                        kern: appliedKern
                    )
                } else {
                    adjustments.append(
                        CJKOpticalKernAdjustment(
                            utf16Location: prevUTF16Start,
                            utf16Length: prevUTF16Len,
                            kern: appliedKern
                        )
                    )
                }
            }

            prevClass = currentClass
            prevUTF16Start = cursorUTF16
            prevUTF16Len = charUTF16Len
            cursorUTF16 += charUTF16Len
        }
        return adjustments
    }
}
