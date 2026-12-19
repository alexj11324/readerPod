import CryptoKit
import Foundation

// MARK: - PDF Reading Mode & On-Device OCR Domain Models

/// User-selectable PDF reading presentation mode.
///
/// - `reflowed`: Reflowed canonical Markdown/article blocks (supports Reader typography,
///   bilingual translation, TTS, and Folio).
/// - `originalLayout`: Native Apple `PDFView` continuous vertical presentation preserving
///   original diagrams, math, multi-column tables, and fixed pagination (zero page curl).
public enum PDFReadingMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case reflowed
    case originalLayout = "original_layout"
}

/// Honest provenance classification for each extracted PDF page.
public enum PDFPageTextSource: String, Codable, Equatable, Hashable, Sendable {
    case nativeTextLayer = "native_text_layer"
    case onDeviceVisionOCR = "on_device_vision_ocr"
    case lowConfidenceOCR = "low_confidence_ocr"
    case emptyOrUnreadable = "empty_or_unreadable"
    case skippedOverBudget = "skipped_over_budget"
}

/// Bounded resource, concurrency, and recognition configuration for Apple Vision on-device PDF OCR.
public struct PDFOCRConfiguration: Equatable, Hashable, Sendable {
    public let maxConcurrentPages: Int
    public let maxOCRPagesPerDocument: Int
    public let maxRasterDimensionPixels: Int
    public let targetDPI: Double
    public let minimumNativeCharactersPerPage: Int
    public let lowConfidenceThreshold: Float
    public let recognitionLanguages: [String]

    public init(
        maxConcurrentPages: Int = 2,
        maxOCRPagesPerDocument: Int = 40,
        maxRasterDimensionPixels: Int = 2_400,
        targetDPI: Double = 180.0,
        minimumNativeCharactersPerPage: Int = 12,
        lowConfidenceThreshold: Float = 0.55,
        recognitionLanguages: [String] = ["zh-Hans", "zh-Hant", "en-US"]
    ) {
        self.maxConcurrentPages = min(2, max(1, maxConcurrentPages))
        self.maxOCRPagesPerDocument = max(1, maxOCRPagesPerDocument)
        self.maxRasterDimensionPixels = min(3_200, max(600, maxRasterDimensionPixels))
        self.targetDPI = min(220.0, max(72.0, targetDPI))
        self.minimumNativeCharactersPerPage = max(1, minimumNativeCharactersPerPage)
        self.lowConfidenceThreshold = min(0.95, max(0.1, lowConfidenceThreshold))
        self.recognitionLanguages = recognitionLanguages.isEmpty
            ? ["zh-Hans", "zh-Hant", "en-US"]
            : recognitionLanguages
    }

    public static let `default` = PDFOCRConfiguration()

    /// Computes bounded integer raster dimensions for a PDF page (in 72-DPI points),
    /// clamping the longest edge to `maxRasterDimensionPixels` so large posters/drawings never OOM.
    public func rasterPixelSize(widthPoints: Double, heightPoints: Double) -> (width: Int, height: Int) {
        let safeWidth = max(1.0, widthPoints.isFinite ? widthPoints : 612.0)
        let safeHeight = max(1.0, heightPoints.isFinite ? heightPoints : 792.0)

        let scaleFromDPI = targetDPI / 72.0
        var targetWidth = safeWidth * scaleFromDPI
        var targetHeight = safeHeight * scaleFromDPI

        let longestEdge = max(targetWidth, targetHeight)
        let maxDim = Double(maxRasterDimensionPixels)
        if longestEdge > maxDim {
            let downscale = maxDim / longestEdge
            targetWidth *= downscale
            targetHeight *= downscale
        }

        return (
            width: max(1, Int(targetWidth.rounded())),
            height: max(1, Int(targetHeight.rounded()))
        )
    }
}

/// Extracted text and provenance metadata for a single PDF page.
public struct PDFPageExtractionResult: Equatable, Hashable, Sendable {
    public let pageIndex: Int
    public let source: PDFPageTextSource
    public let text: String
    public let meanConfidence: Float?
    public let diagnosticMessage: String?

    public init(
        pageIndex: Int,
        source: PDFPageTextSource,
        text: String,
        meanConfidence: Float? = nil,
        diagnosticMessage: String? = nil
    ) {
        self.pageIndex = max(0, pageIndex)
        self.source = source
        self.text = text
        self.meanConfidence = meanConfidence
        self.diagnosticMessage = diagnosticMessage
    }
}

/// Document-wide summary of PDF text-layer vs. on-device Vision OCR extraction.
public struct PDFOCRDocumentReport: Equatable, Hashable, Sendable {
    public let totalPages: Int
    public let nativeTextPages: Int
    public let ocrProcessedPages: Int
    public let lowConfidencePages: [Int]
    public let failedPages: [Int]
    public let skippedOverBudgetPages: [Int]
    public let wasCancelled: Bool

    public init(
        totalPages: Int,
        nativeTextPages: Int,
        ocrProcessedPages: Int,
        lowConfidencePages: [Int] = [],
        failedPages: [Int] = [],
        skippedOverBudgetPages: [Int] = [],
        wasCancelled: Bool = false
    ) {
        self.totalPages = max(0, totalPages)
        self.nativeTextPages = max(0, nativeTextPages)
        self.ocrProcessedPages = max(0, ocrProcessedPages)
        self.lowConfidencePages = lowConfidencePages
        self.failedPages = failedPages
        self.skippedOverBudgetPages = skippedOverBudgetPages
        self.wasCancelled = wasCancelled
    }

    /// True whenever OCR experienced low-confidence pages, unreadable pages, over-budget skips,
    /// cancellation, or zero extracted prose — preventing silent OCR corruption.
    public var hasHonestQualityWarning: Bool {
        wasCancelled
            || !lowConfidencePages.isEmpty
            || !failedPages.isEmpty
            || !skippedOverBudgetPages.isEmpty
            || (totalPages > 0 && nativeTextPages == 0 && ocrProcessedPages == 0)
    }

    /// Concise, user-honest status notice for UI presentation when OCR ran or degraded.
    public var userFacingStatusNotice: String? {
        let bundleLocale = Locale(identifier: Bundle.module.preferredLocalizations.first ?? "en")
        if wasCancelled {
            return String(
                localized: "On-device OCR was cancelled before finishing all scanned pages. Switch to Original PDF to view every page intact.",
                bundle: .module,
                locale: bundleLocale,
                comment: "PDF OCR status notice when user cancelled OCR early"
            )
        }
        var segments: [String] = []
        if ocrProcessedPages > 0 {
            segments.append(
                String(
                    localized: "On-device OCR processed \(ocrProcessedPages) scanned pages.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "PDF OCR status notice reporting number of OCR-processed pages"
                )
            )
        }
        if !lowConfidencePages.isEmpty {
            segments.append(
                String(
                    localized: "\(lowConfidencePages.count) pages had low recognition confidence.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "PDF OCR status notice reporting pages with low OCR confidence"
                )
            )
        }
        if !failedPages.isEmpty {
            segments.append(
                String(
                    localized: "\(failedPages.count) scanned pages contained no recognizable text.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "PDF OCR status notice reporting pages with no recognizable text"
                )
            )
        }
        if !skippedOverBudgetPages.isEmpty {
            segments.append(
                String(
                    localized: "\(skippedOverBudgetPages.count) additional scanned pages exceeded the on-device OCR page budget.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "PDF OCR status notice reporting skipped pages over OCR budget"
                )
            )
        }
        if segments.isEmpty {
            if totalPages > 0 && nativeTextPages == 0 && ocrProcessedPages == 0 {
                return String(
                    localized: "No selectable or recognizable text was found in this PDF. Switch to Original PDF to inspect the document.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "PDF OCR status notice when no selectable or recognizable text was found"
                )
            }
            return nil
        }
        if hasHonestQualityWarning {
            segments.append(
                String(
                    localized: "Switch to Original PDF to verify the original layout.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "PDF OCR guidance recommending Original PDF view"
                )
            )
        }
        return segments.joined(separator: " ")
    }
}

// MARK: - Strict Annotation Domain Separation (Original PDF vs. Reflowed Article)

/// Explicitly separates reflowed article annotations (`blk_v1_*` / `epub_v1_*`)
/// from original-layout PDF coordinate annotations (`pdf_page_v1_*`).
public enum DocumentAnnotationSpace: String, Codable, Equatable, Hashable, Sendable {
    case reflowedBlock = "reflowed_block"
    case originalPDFPage = "original_pdf_page"
}

/// Normalized `[0, 1]` PDF page rectangle (origin at bottom-left, matching PDFKit page space).
public struct NormalizedPDFRect: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        let clampedX = min(1.0, max(0.0, x.isFinite ? x : 0.0))
        let clampedY = min(1.0, max(0.0, y.isFinite ? y : 0.0))
        let clampedW = min(1.0 - clampedX, max(0.0, width.isFinite ? width : 0.0))
        let clampedH = min(1.0 - clampedY, max(0.0, height.isFinite ? height : 0.0))
        self.x = clampedX
        self.y = clampedY
        self.width = clampedW
        self.height = clampedH
    }

    public var isEmpty: Bool {
        width <= 0.0 || height <= 0.0
    }
}

/// First-class original-PDF annotation anchored strictly by page index + normalized page coordinates,
/// kept completely separate from reflowed article `blk_v1_*` highlights.
public struct PDFOriginalAnnotationRecord: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let libraryItemID: String
    public let articleID: String
    public let pageIndex: Int
    public let normalizedBounds: NormalizedPDFRect
    public let quotedText: String
    public var noteBody: String
    public var color: HighlightColor
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        libraryItemID: String,
        articleID: String,
        pageIndex: Int,
        normalizedBounds: NormalizedPDFRect,
        quotedText: String,
        noteBody: String = "",
        color: HighlightColor = .yellow,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.libraryItemID = libraryItemID
        self.articleID = articleID
        self.pageIndex = max(0, pageIndex)
        self.normalizedBounds = normalizedBounds
        self.quotedText = quotedText
        self.noteBody = noteBody
        self.color = color
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var pdfLocatorID: String {
        PDFAnnotationDomainPolicy.makePDFPageLocatorID(
            pageIndex: pageIndex,
            normalizedBounds: normalizedBounds,
            quotedText: quotedText
        )
    }

    public var annotationSpace: DocumentAnnotationSpace {
        .originalPDFPage
    }
}

/// Deterministic namespace policy guaranteeing original-PDF annotations and reflowed-article
/// annotations are never conflated or cross-rendered.
public enum PDFAnnotationDomainPolicy: Sendable {
    public static let pdfPageLocatorPrefix = "pdf_page_v1_"

    public static func annotationSpace(forLocatorID locatorID: String) -> DocumentAnnotationSpace {
        if locatorID.hasPrefix(pdfPageLocatorPrefix) {
            return .originalPDFPage
        }
        return .reflowedBlock
    }

    public static func makePDFPageLocatorID(
        pageIndex: Int,
        normalizedBounds: NormalizedPDFRect,
        quotedText: String
    ) -> String {
        let clampedPage = max(0, pageIndex)
        let normalizedQuote = quotedText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let rectKey = String(
            format: "%.4f,%.4f,%.4f,%.4f|%@",
            normalizedBounds.x,
            normalizedBounds.y,
            normalizedBounds.width,
            normalizedBounds.height,
            normalizedQuote
        )
        let digest = SHA256.hash(data: Data(rectKey.utf8))
        let prefix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return String(format: "pdf_page_v1_p%04d_%@", clampedPage, prefix)
    }

    public static func partitionLocatorIDs(
        _ locatorIDs: [String]
    ) -> (reflowed: [String], originalPDF: [String]) {
        var reflowed: [String] = []
        var originalPDF: [String] = []
        for locator in locatorIDs {
            switch annotationSpace(forLocatorID: locator) {
            case .reflowedBlock:
                reflowed.append(locator)
            case .originalPDFPage:
                originalPDF.append(locator)
            }
        }
        return (reflowed, originalPDF)
    }
}

// MARK: - Selective Hybrid Text-Layer & OCR Policy

/// Pure policy deciding which PDF pages already carry a usable native text layer vs. require
/// on-device Vision OCR, classifying OCR confidence honestly, and assembling canonical Markdown.
public enum PDFTextLayerPolicy: Sendable {
    /// Returns `true` when `rawPageText` contains enough real non-whitespace characters
    /// to avoid running Vision OCR on that page.
    public static func hasUsableNativeTextLayer(
        _ rawPageText: String?,
        configuration: PDFOCRConfiguration = .default
    ) -> Bool {
        guard let rawPageText else { return false }
        var nonWhitespaceCount = 0
        var cjkCharacterCount = 0
        for scalar in rawPageText.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            }
            nonWhitespaceCount += 1
            if isCJKUnifiedScalar(scalar) {
                cjkCharacterCount += 1
            }
            if nonWhitespaceCount >= configuration.minimumNativeCharactersPerPage {
                return true
            }
        }
        // Short CJK headings/poems carry far higher semantic density per character than Latin text.
        return cjkCharacterCount >= max(4, configuration.minimumNativeCharactersPerPage / 3)
    }

    /// Classifies Vision OCR output for a single page honestly, flagging low confidence or empty text.
    public static func classifyOCRPage(
        pageIndex: Int,
        recognizedText: String,
        meanConfidence: Float?,
        configuration: PDFOCRConfiguration = .default
    ) -> PDFPageExtractionResult {
        let trimmed = recognizedText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty else {
            return PDFPageExtractionResult(
                pageIndex: pageIndex,
                source: .emptyOrUnreadable,
                text: "",
                meanConfidence: meanConfidence,
                diagnosticMessage: "No recognizable text detected on page \(pageIndex + 1)."
            )
        }

        if let meanConfidence, meanConfidence < configuration.lowConfidenceThreshold {
            return PDFPageExtractionResult(
                pageIndex: pageIndex,
                source: .lowConfidenceOCR,
                text: trimmed,
                meanConfidence: meanConfidence,
                diagnosticMessage: "Low on-device OCR confidence (\(Int((meanConfidence * 100).rounded()))%) on page \(pageIndex + 1)."
            )
        }

        return PDFPageExtractionResult(
            pageIndex: pageIndex,
            source: .onDeviceVisionOCR,
            text: trimmed,
            meanConfidence: meanConfidence,
            diagnosticMessage: nil
        )
    }

    public static func buildReport(
        totalPages: Int,
        pages: [PDFPageExtractionResult],
        wasCancelled: Bool = false
    ) -> PDFOCRDocumentReport {
        var nativeCount = 0
        var ocrCount = 0
        var lowConfidence: [Int] = []
        var failed: [Int] = []
        var skipped: [Int] = []

        for page in pages.sorted(by: { $0.pageIndex < $1.pageIndex }) {
            switch page.source {
            case .nativeTextLayer:
                nativeCount += 1
            case .onDeviceVisionOCR:
                ocrCount += 1
            case .lowConfidenceOCR:
                ocrCount += 1
                lowConfidence.append(page.pageIndex)
            case .emptyOrUnreadable:
                failed.append(page.pageIndex)
            case .skippedOverBudget:
                skipped.append(page.pageIndex)
            }
        }

        return PDFOCRDocumentReport(
            totalPages: totalPages,
            nativeTextPages: nativeCount,
            ocrProcessedPages: ocrCount,
            lowConfidencePages: lowConfidence,
            failedPages: failed,
            skippedOverBudgetPages: skipped,
            wasCancelled: wasCancelled
        )
    }

    /// Assembles extracted PDF pages into canonical `markdown_v1` and projects deterministic
    /// `ContentBlock`s via `MarkdownBlockProjector` (`swift-markdown`) — zero parallel Markdown parsing,
    /// and zero silent OCR corruption (emits explicit status notice block when quality degraded).
    public static func buildCanonicalMarkdownAndBlocks(
        filename: String,
        pages: [PDFPageExtractionResult],
        report: PDFOCRDocumentReport
    ) -> (markdown: String, blocks: [ContentBlock]) {
        let sortedPages = pages.sorted(by: { $0.pageIndex < $1.pageIndex })
        var markdownSections: [String] = []
        var hasExtractedText = false

        if let notice = report.userFacingStatusNotice, report.hasHonestQualityWarning {
            markdownSections.append("> \(notice)")
        }

        for page in sortedPages {
            let trimmed = page.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            hasExtractedText = true

            if report.totalPages > 1 {
                let pageNumber = page.pageIndex + 1
                let pageHeading: String
                switch page.source {
                case .lowConfidenceOCR:
                    pageHeading = String(localized: "Page \(pageNumber) (OCR — Low Confidence)", bundle: .module, comment: "Markdown section heading for a low-confidence OCR PDF page")
                case .onDeviceVisionOCR:
                    pageHeading = String(localized: "Page \(pageNumber) (OCR)", bundle: .module, comment: "Markdown section heading for an OCR PDF page")
                default:
                    pageHeading = String(localized: "Page \(pageNumber)", bundle: .module, comment: "Markdown section heading for a PDF page")
                }
                markdownSections.append("## \(pageHeading)")
            }

            let paragraphs = splitCleanParagraphs(trimmed)
            for paragraph in paragraphs {
                markdownSections.append(paragraph)
            }
        }

        if !hasExtractedText && markdownSections.isEmpty {
            let bundleLocale = Locale(identifier: Bundle.module.preferredLocalizations.first ?? "en")
            let notice = String(
                localized: "Imported PDF \"\(filename)\" (\(report.totalPages) pages). No selectable or recognizable text was detected.",
                bundle: .module,
                locale: bundleLocale,
                comment: "Fallback notice when an imported PDF contains no recognizable text"
            )
            markdownSections.append(notice)
        }

        let canonicalMarkdown = markdownSections.joined(separator: "\n\n")
        let projectedBlocks = MarkdownBlockProjector.project(markdown: canonicalMarkdown).blocks
        return (canonicalMarkdown, projectedBlocks)
    }

    private static func splitCleanParagraphs(_ raw: String) -> [String] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let chunks = normalized.components(separatedBy: "\n\n")
        var result: [String] = []
        for chunk in chunks {
            let collapsed = chunk
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !collapsed.isEmpty {
                result.append(collapsed)
            }
        }
        return result
    }

    private static func isCJKUnifiedScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF,
             0x3400...0x4DBF,
             0xF900...0xFAFF,
             0x3040...0x30FF,
             0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }
}
