import CoreGraphics
import Foundation
import os
import PDFKit
import ReaderPodCore
import Vision

// MARK: - On-Device Vision PDF OCR Engine Protocol & Results

public struct PDFOCRRecognitionOutput: Equatable, Hashable, Sendable {
    public let text: String
    public let meanConfidence: Float?

    public init(text: String, meanConfidence: Float?) {
        self.text = text
        self.meanConfidence = meanConfidence
    }
}

public enum PDFVisionOCRError: Error, LocalizedError, Equatable, Sendable {
    case invalidPDF(String)
    case lockedPDF(String)
    case rasterizationFailed(pageIndex: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidPDF(let name):
            return String(localized: "Could not open \"\(name)\" as a PDF document.")
        case .lockedPDF(let name):
            return String(localized: "\"\(name)\" is password-protected and cannot be imported until unlocked.")
        case .rasterizationFailed(let pageIndex):
            return String(localized: "Could not render PDF page \(pageIndex + 1) for on-device OCR.")
        }
    }
}

public struct PDFExtractedDocumentResult: Equatable, Sendable {
    public let title: String
    public let author: String?
    public let pageCount: Int
    public let pages: [PDFPageExtractionResult]
    public let report: PDFOCRDocumentReport
    public let canonicalMarkdown: String
    public let blocks: [ContentBlock]

    public init(
        title: String,
        author: String?,
        pageCount: Int,
        pages: [PDFPageExtractionResult],
        report: PDFOCRDocumentReport,
        canonicalMarkdown: String,
        blocks: [ContentBlock]
    ) {
        self.title = title
        self.author = author
        self.pageCount = pageCount
        self.pages = pages
        self.report = report
        self.canonicalMarkdown = canonicalMarkdown
        self.blocks = blocks
    }
}

/// Testable abstraction over Apple on-device `Vision` text recognition for a single PDF page.
///
/// All parameters are `Sendable` value types so `PDFDocument` and `CGImage` never cross
/// Swift 6 concurrency isolation domains.
public protocol PDFPageOCREngine: Sendable {
    func recognizeText(
        in pdfData: Data,
        pageIndex: Int,
        configuration: PDFOCRConfiguration
    ) async throws -> PDFOCRRecognitionOutput
}

// MARK: - Apple Native Vision On-Device OCR Engine (Zero Cloud OCR)

public struct AppleVisionPDFOCREngine: PDFPageOCREngine, Sendable {
    public init() {}

    /// Renders a single PDF page into a bounded sRGB `CGImage` inside an explicit `autoreleasepool`,
    /// respecting page rotation and CropBox geometry while clamping longest edge to `maxRasterDimensionPixels`.
    public static func rasterizePage(
        from pdfData: Data,
        pageIndex: Int,
        configuration: PDFOCRConfiguration = .default
    ) throws -> CGImage {
        try Task.checkCancellation()

        let renderedImage: CGImage? = autoreleasepool {
            guard let document = PDFDocument(data: pdfData),
                  pageIndex >= 0,
                  pageIndex < document.pageCount,
                  let page = document.page(at: pageIndex) else {
                return nil
            }

            let cropBox = page.bounds(for: .cropBox)
            let normalizedRotation = ((page.rotation % 360) + 360) % 360
            let rotatedWidth = (normalizedRotation == 90 || normalizedRotation == 270)
                ? cropBox.height
                : cropBox.width
            let rotatedHeight = (normalizedRotation == 90 || normalizedRotation == 270)
                ? cropBox.width
                : cropBox.height

            guard rotatedWidth > 0, rotatedHeight > 0 else { return nil }

            let pixelSize = configuration.rasterPixelSize(
                widthPoints: Double(rotatedWidth),
                heightPoints: Double(rotatedHeight)
            )

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            guard let context = CGContext(
                data: nil,
                width: pixelSize.width,
                height: pixelSize.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return nil
            }

            context.interpolationQuality = .high
            context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            context.fill(CGRect(x: 0, y: 0, width: pixelSize.width, height: pixelSize.height))

            let scaleX = CGFloat(pixelSize.width) / rotatedWidth
            let scaleY = CGFloat(pixelSize.height) / rotatedHeight
            context.scaleBy(x: scaleX, y: scaleY)
            context.concatenate(page.transform(for: .cropBox))
            page.draw(with: .cropBox, to: context)

            return context.makeImage()
        }

        guard let renderedImage else {
            throw PDFVisionOCRError.rasterizationFailed(pageIndex: pageIndex)
        }
        return renderedImage
    }

    public func recognizeText(
        in pdfData: Data,
        pageIndex: Int,
        configuration: PDFOCRConfiguration
    ) async throws -> PDFOCRRecognitionOutput {
        try Task.checkCancellation()
        return try Self.performOnDeviceVisionOCR(
            in: pdfData,
            pageIndex: pageIndex,
            configuration: configuration
        )
    }

    private static func performOnDeviceVisionOCR(
        in pdfData: Data,
        pageIndex: Int,
        configuration: PDFOCRConfiguration
    ) throws -> PDFOCRRecognitionOutput {
        try Task.checkCancellation()
        let cgImage = try rasterizePage(
            from: pdfData,
            pageIndex: pageIndex,
            configuration: configuration
        )
        try Task.checkCancellation()

        return try autoreleasepool {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true
            request.recognitionLanguages = configuration.recognitionLanguages

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])

            let observations = request.results ?? []
            guard !observations.isEmpty else {
                return PDFOCRRecognitionOutput(text: "", meanConfidence: nil)
            }

            // Sort observations in natural reading order: top-to-bottom (Vision origin is bottom-left),
            // then left-to-right for observations on the same horizontal band.
            let sorted = observations.sorted { lhs, rhs in
                let yDelta = abs(lhs.boundingBox.midY - rhs.boundingBox.midY)
                if yDelta > 0.015 {
                    return lhs.boundingBox.midY > rhs.boundingBox.midY
                }
                return lhs.boundingBox.minX < rhs.boundingBox.minX
            }

            var lines: [String] = []
            var confidenceSum: Float = 0
            var confidenceCount = 0

            for observation in sorted {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let cleaned = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                lines.append(cleaned)
                confidenceSum += candidate.confidence
                confidenceCount += 1
            }

            let meanConfidence: Float? = confidenceCount > 0
                ? confidenceSum / Float(confidenceCount)
                : nil

            return PDFOCRRecognitionOutput(
                text: lines.joined(separator: "\n"),
                meanConfidence: meanConfidence
            )
        }
    }
}

// MARK: - Selective Hybrid PDFKit + On-Device Vision OCR Service

/// Hybrid PDF text extraction service powered strictly by Apple `PDFKit` and on-device `Vision`.
///
/// Guarantees:
/// 1. Pages with a usable selectable text layer use `PDFPage.string` verbatim — Vision OCR is NEVER invoked.
/// 2. Only scanned / image-only pages invoke on-device `VNRecognizeTextRequest` (ZERO cloud OCR).
/// 3. Strict bounded concurrency (`maxConcurrentPages <= 2`), bounded raster resolution (`<= 2400px`),
///    explicit `autoreleasepool` reclamation, and cooperative `Task.checkCancellation()`.
/// 4. Honest confidence & budget signaling (`PDFOCRDocumentReport`) — never silent OCR corruption.
public enum PDFVisionOCRService: Sendable {
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "PDFVisionOCRService")

    public static func extractDocument(
        fromURL url: URL,
        configuration: PDFOCRConfiguration = .default,
        ocrEngine: any PDFPageOCREngine = AppleVisionPDFOCREngine()
    ) async throws -> PDFExtractedDocumentResult {
        try Task.checkCancellation()
        let filename = url.lastPathComponent
        let rawData: Data
        do {
            rawData = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            logger.error("Failed reading PDF file bytes: \(error.localizedDescription, privacy: .public)")
            throw PDFVisionOCRError.invalidPDF(filename)
        }
        return try await extractDocument(
            fromData: rawData,
            filename: filename,
            configuration: configuration,
            ocrEngine: ocrEngine
        )
    }

    public static func extractDocument(
        fromData pdfData: Data,
        filename: String,
        configuration: PDFOCRConfiguration = .default,
        ocrEngine: any PDFPageOCREngine = AppleVisionPDFOCREngine()
    ) async throws -> PDFExtractedDocumentResult {
        try Task.checkCancellation()

        // Step 1: Synchronously inspect metadata and native text layers on a single local PDFDocument.
        let inspection = try inspectNativeTextLayers(
            pdfData: pdfData,
            filename: filename,
            configuration: configuration
        )

        var resultsByPage: [Int: PDFPageExtractionResult] = [:]
        resultsByPage.reserveCapacity(inspection.pageCount)

        for nativePage in inspection.nativePages {
            resultsByPage[nativePage.pageIndex] = nativePage
        }

        // Apply explicit per-document OCR page budget so huge scanned PDFs cannot starve battery/RAM.
        let pagesToOCR = Array(inspection.scannedPageIndices.prefix(configuration.maxOCRPagesPerDocument))
        let overBudgetPages = Array(inspection.scannedPageIndices.dropFirst(configuration.maxOCRPagesPerDocument))
        for skippedIndex in overBudgetPages {
            resultsByPage[skippedIndex] = PDFPageExtractionResult(
                pageIndex: skippedIndex,
                source: .skippedOverBudget,
                text: "",
                meanConfidence: nil,
                diagnosticMessage: String(localized: "Page \(skippedIndex + 1) exceeded the on-device OCR limit (\(configuration.maxOCRPagesPerDocument) scanned pages).")
            )
        }

        // Step 2: Run bounded sliding-window concurrent on-device Vision OCR ONLY on scanned pages.
        if !pagesToOCR.isEmpty {
            let maxConcurrency = configuration.maxConcurrentPages
            try await withThrowingTaskGroup(of: PDFPageExtractionResult.self) { group in
                var nextOffset = 0

                while nextOffset < min(maxConcurrency, pagesToOCR.count) {
                    let pageIndex = pagesToOCR[nextOffset]
                    nextOffset += 1
                    enqueueOCRPage(
                        pageIndex: pageIndex,
                        pdfData: pdfData,
                        configuration: configuration,
                        ocrEngine: ocrEngine,
                        into: &group
                    )
                }

                while let finished = try await group.next() {
                    try Task.checkCancellation()
                    resultsByPage[finished.pageIndex] = finished
                    if nextOffset < pagesToOCR.count {
                        let pageIndex = pagesToOCR[nextOffset]
                        nextOffset += 1
                        enqueueOCRPage(
                            pageIndex: pageIndex,
                            pdfData: pdfData,
                            configuration: configuration,
                            ocrEngine: ocrEngine,
                            into: &group
                        )
                    }
                }
            }
        }

        try Task.checkCancellation()

        let orderedPages: [PDFPageExtractionResult] = (0..<inspection.pageCount).map { idx in
            resultsByPage[idx] ?? PDFPageExtractionResult(
                pageIndex: idx,
                source: .emptyOrUnreadable,
                text: ""
            )
        }

        let report = PDFTextLayerPolicy.buildReport(
            totalPages: inspection.pageCount,
            pages: orderedPages,
            wasCancelled: false
        )
        let assembled = PDFTextLayerPolicy.buildCanonicalMarkdownAndBlocks(
            filename: filename,
            pages: orderedPages,
            report: report
        )

        return PDFExtractedDocumentResult(
            title: inspection.title,
            author: inspection.author,
            pageCount: inspection.pageCount,
            pages: orderedPages,
            report: report,
            canonicalMarkdown: assembled.markdown,
            blocks: assembled.blocks
        )
    }

    private static func enqueueOCRPage(
        pageIndex: Int,
        pdfData: Data,
        configuration: PDFOCRConfiguration,
        ocrEngine: any PDFPageOCREngine,
        into group: inout ThrowingTaskGroup<PDFPageExtractionResult, any Error>
    ) {
        group.addTask {
            try Task.checkCancellation()
            do {
                let recognition = try await ocrEngine.recognizeText(
                    in: pdfData,
                    pageIndex: pageIndex,
                    configuration: configuration
                )
                try Task.checkCancellation()
                return PDFTextLayerPolicy.classifyOCRPage(
                    pageIndex: pageIndex,
                    recognizedText: recognition.text,
                    meanConfidence: recognition.meanConfidence,
                    configuration: configuration
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return PDFPageExtractionResult(
                    pageIndex: pageIndex,
                    source: .emptyOrUnreadable,
                    text: "",
                    meanConfidence: nil,
                    diagnosticMessage: String(localized: "On-device OCR could not read page \(pageIndex + 1): \(error.localizedDescription)")
                )
            }
        }
    }

    // MARK: - Local Single-Document Native Text Layer Inspection

    private struct NativeInspection: Sendable {
        let title: String
        let author: String?
        let pageCount: Int
        let nativePages: [PDFPageExtractionResult]
        let scannedPageIndices: [Int]
    }

    private static func inspectNativeTextLayers(
        pdfData: Data,
        filename: String,
        configuration: PDFOCRConfiguration
    ) throws -> NativeInspection {
        guard !pdfData.isEmpty, let document = PDFDocument(data: pdfData) else {
            throw PDFVisionOCRError.invalidPDF(filename)
        }
        guard !document.isLocked else {
            throw PDFVisionOCRError.lockedPDF(filename)
        }

        let attrs = document.documentAttributes
        let metaTitle = (attrs?[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let metaAuthor = (attrs?[PDFDocumentAttribute.authorAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let fallbackTitle = URL(fileURLWithPath: filename)
            .deletingPathExtension()
            .lastPathComponent
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let title = (metaTitle?.isEmpty == false ? (metaTitle ?? fallbackTitle) : fallbackTitle)
        let author = (metaAuthor?.isEmpty == false ? metaAuthor : nil)

        var nativePages: [PDFPageExtractionResult] = []
        var scannedPageIndices: [Int] = []
        let pageCount = document.pageCount

        for pageIndex in 0..<pageCount {
            let rawText = document.page(at: pageIndex)?.string?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if PDFTextLayerPolicy.hasUsableNativeTextLayer(rawText, configuration: configuration),
               let usableText = rawText {
                nativePages.append(
                    PDFPageExtractionResult(
                        pageIndex: pageIndex,
                        source: .nativeTextLayer,
                        text: usableText,
                        meanConfidence: nil,
                        diagnosticMessage: nil
                    )
                )
            } else {
                scannedPageIndices.append(pageIndex)
            }
        }

        return NativeInspection(
            title: title.isEmpty ? filename : title,
            author: author,
            pageCount: pageCount,
            nativePages: nativePages,
            scannedPageIndices: scannedPageIndices
        )
    }
}
