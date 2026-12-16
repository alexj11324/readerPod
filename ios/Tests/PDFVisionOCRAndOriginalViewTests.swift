import Foundation
import os
import PDFKit
import ReaderPodCore
@testable import ReaderPod
import SwiftUI
import UIKit
import XCTest

final class PDFVisionOCRAndOriginalViewTests: XCTestCase {

    // MARK: - Deterministic Thread-Safe Mock OCR Engine (Zero @unchecked Sendable)

    private final class RecordingMockOCREngine: PDFPageOCREngine, Sendable {
        struct State: Sendable {
            var invokedPages: [Int] = []
            var activeCount: Int = 0
            var peakActiveCount: Int = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let delayNanoseconds: UInt64
        private let handler: @Sendable (Int) throws -> PDFOCRRecognitionOutput

        init(
            delayNanoseconds: UInt64 = 0,
            handler: @escaping @Sendable (Int) throws -> PDFOCRRecognitionOutput
        ) {
            self.delayNanoseconds = delayNanoseconds
            self.handler = handler
        }

        var snapshot: State {
            state.withLock { $0 }
        }

        func recognizeText(
            in pdfData: Data,
            pageIndex: Int,
            configuration: PDFOCRConfiguration
        ) async throws -> PDFOCRRecognitionOutput {
            try Task.checkCancellation()
            state.withLock { s in
                s.invokedPages.append(pageIndex)
                s.activeCount += 1
                s.peakActiveCount = max(s.peakActiveCount, s.activeCount)
            }
            defer {
                state.withLock { s in
                    s.activeCount -= 1
                }
            }
            if delayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            }
            try Task.checkCancellation()
            return try handler(pageIndex)
        }
    }

    // MARK: - Programmatic PDF Fixture Generators (Zero External Binary Blobs)

    private enum PDFPageKind {
        case selectableText(String)
        case scannedImageOnly(String)
    }

    private func makePDFData(
        pages: [PDFPageKind],
        pageBounds: CGRect = CGRect(x: 0, y: 0, width: 612, height: 792)
    ) -> Data {
        let renderer = UIGraphicsPDFRenderer(bounds: pageBounds)
        return renderer.pdfData { ctx in
            for kind in pages {
                ctx.beginPage()
                switch kind {
                case .selectableText(let text):
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 16),
                        .foregroundColor: UIColor.black
                    ]
                    text.draw(
                        in: pageBounds.insetBy(dx: 48, dy: 64),
                        withAttributes: attributes
                    )

                case .scannedImageOnly(let labelText):
                    // Render text into a raster UIImage first so the resulting PDF page has NO text layer.
                    let imageFormat = UIGraphicsImageRendererFormat()
                    imageFormat.scale = 1.0
                    let rasterRenderer = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 200), format: imageFormat)
                    let rasterImage = rasterRenderer.image { imgCtx in
                        UIColor.white.setFill()
                        imgCtx.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
                        let attrs: [NSAttributedString.Key: Any] = [
                            .font: UIFont.boldSystemFont(ofSize: 28),
                            .foregroundColor: UIColor.black
                        ]
                        labelText.draw(
                            in: CGRect(x: 20, y: 60, width: 360, height: 100),
                            withAttributes: attrs
                        )
                    }
                    rasterImage.draw(in: CGRect(x: 72, y: 120, width: 400, height: 200))
                }
            }
        }
    }

    // MARK: - Selective Hybrid PDFKit + On-Device Vision Tests

    func testPureSelectableTextPDFNeverInvokesOCR() async throws {
        let pdfData = makePDFData(pages: [
            .selectableText("Selectable English paragraph explaining ReaderPod's architecture in clear detail."),
            .selectableText("这是一段可选择的中文文本，用于验证原生文本层不会被重复 OCR 识别。")
        ])

        let mockOCR = RecordingMockOCREngine { _ in
            PDFOCRRecognitionOutput(text: "SHOULD_NOT_RUN", meanConfidence: 1.0)
        }

        let result = try await PDFVisionOCRService.extractDocument(
            fromData: pdfData,
            filename: "native-bilingual.pdf",
            configuration: .default,
            ocrEngine: mockOCR
        )

        XCTAssertEqual(mockOCR.snapshot.invokedPages, [])
        XCTAssertEqual(result.report.nativeTextPages, 2)
        XCTAssertEqual(result.report.ocrProcessedPages, 0)
        XCTAssertFalse(result.report.hasHonestQualityWarning)
        XCTAssertNil(result.report.userFacingStatusNotice)
        XCTAssertTrue(result.canonicalMarkdown.contains("ReaderPod's architecture"))
        XCTAssertTrue(result.canonicalMarkdown.contains("可选择的中文文本"))
    }

    func testHybridPDFOnlyOCRsScannedPagesAndFlagsLowConfidenceHonestly() async throws {
        let pdfData = makePDFData(pages: [
            .selectableText("Page one contains native selectable English text with full clarity."),
            .scannedImageOnly("SCANNED PAGE TWO"),
            .selectableText("第三页同样包含原生可选中文段落，应当直接由 PDFKit 读取。")
        ])

        let mockOCR = RecordingMockOCREngine { pageIndex in
            XCTAssertEqual(pageIndex, 1)
            return PDFOCRRecognitionOutput(text: "Scanned OCR text from page two.", meanConfidence: 0.41)
        }

        let result = try await PDFVisionOCRService.extractDocument(
            fromData: pdfData,
            filename: "hybrid-memo.pdf",
            configuration: .default,
            ocrEngine: mockOCR
        )

        XCTAssertEqual(mockOCR.snapshot.invokedPages, [1])
        XCTAssertEqual(result.report.nativeTextPages, 2)
        XCTAssertEqual(result.report.ocrProcessedPages, 1)
        XCTAssertEqual(result.report.lowConfidencePages, [1])
        XCTAssertTrue(result.report.hasHonestQualityWarning)
        XCTAssertEqual(result.pages[0].source, .nativeTextLayer)
        XCTAssertEqual(result.pages[1].source, .lowConfidenceOCR)
        XCTAssertEqual(result.pages[2].source, .nativeTextLayer)
        XCTAssertTrue(result.canonicalMarkdown.contains("Page 2 (OCR — Low Confidence)"))
    }

    func testBoundedConcurrencyNeverExceedsTwoConcurrentOCRTasksAndHonorsPageBudget() async throws {
        let pages = (0..<6).map { PDFPageKind.scannedImageOnly("SCAN \($0)") }
        let pdfData = makePDFData(pages: pages)

        let mockOCR = RecordingMockOCREngine(delayNanoseconds: 30_000_000) { pageIndex in
            PDFOCRRecognitionOutput(text: "Recognized content for page \(pageIndex + 1).", meanConfidence: 0.92)
        }

        let config = PDFOCRConfiguration(
            maxConcurrentPages: 2,
            maxOCRPagesPerDocument: 4,
            maxRasterDimensionPixels: 1_800
        )

        let result = try await PDFVisionOCRService.extractDocument(
            fromData: pdfData,
            filename: "six-page-scan.pdf",
            configuration: config,
            ocrEngine: mockOCR
        )

        let stats = mockOCR.snapshot
        XCTAssertLessThanOrEqual(stats.peakActiveCount, 2, "OCR concurrency MUST remain bounded <= 2")
        XCTAssertEqual(Set(stats.invokedPages), Set([0, 1, 2, 3]))
        XCTAssertEqual(result.report.ocrProcessedPages, 4)
        XCTAssertEqual(result.report.skippedOverBudgetPages, [4, 5])
        XCTAssertTrue(result.report.hasHonestQualityWarning)
    }

    func testCooperativeCancellationStopsInFlightOCRPromptly() async throws {
        let pages = (0..<4).map { PDFPageKind.scannedImageOnly("CANCEL \($0)") }
        let pdfData = makePDFData(pages: pages)

        let slowEngine = RecordingMockOCREngine(delayNanoseconds: 500_000_000) { pageIndex in
            PDFOCRRecognitionOutput(text: "Slow page \(pageIndex)", meanConfidence: 0.9)
        }

        let task = Task {
            try await PDFVisionOCRService.extractDocument(
                fromData: pdfData,
                filename: "cancel-scan.pdf",
                configuration: .default,
                ocrEngine: slowEngine
            )
        }

        try await Task.sleep(nanoseconds: 40_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError when OCR task is cancelled")
        } catch is CancellationError {
            // Expected cooperative cancellation path
        }
    }

    func testRasterizationCapsOversizedBlueprintPageToConfiguredPixelCeiling() throws {
        let oversizedPDF = makePDFData(
            pages: [.scannedImageOnly("LARGE SHEET")],
            pageBounds: CGRect(x: 0, y: 0, width: 3_600, height: 2_400)
        )
        let config = PDFOCRConfiguration(maxRasterDimensionPixels: 1_800, targetDPI: 180.0)
        let cgImage = try AppleVisionPDFOCREngine.rasterizePage(
            from: oversizedPDF,
            pageIndex: 0,
            configuration: config
        )

        XCTAssertLessThanOrEqual(max(cgImage.width, cgImage.height), 1_800)
        XCTAssertEqual(cgImage.width, 1_800)
        XCTAssertEqual(cgImage.height, 1_200)
    }

    // MARK: - Original-Layout PDF View & Annotation Isolation Tests

    @MainActor
    func testOwnerScopedFilesPDFReopensWithItsPrivateFormatAndOriginal() async throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let data = makePDFData(pages: [
            .selectableText("The PDF retains selectable text and an original owned only by the importing account.")
        ])
        let url = temp.appendingPathComponent("scope-test.pdf")
        try data.write(to: url)
        let entries = try await FileImportService.importFileAsync(at: url)
        let entry = try XCTUnwrap(entries.first)

        let db = try ReaderPodDatabase.inMemory()
        var subject: String? = "fixture-pdf-owner-" + temp.lastPathComponent
        let app = ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { subject }
        )
        app.isAuthenticated = true
        let owner = try XCTUnwrap(app.localLibraryScope?.owner)
        try db.setShareRecipient(owner)
        let root = try XCTUnwrap(LocalDocumentParser.storedOriginalDirectory())
        let original = try LocalDocumentOriginal.url(for: entry.sourceURL, owner: owner, root: root)
        defer { try? LocalDocumentOriginal.erase(owner: owner, root: root) }

        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let summary = app.importParsedEntries(entries)
        XCTAssertEqual(summary.itemsAdded, 1)
        XCTAssertEqual(try Data(contentsOf: original), data)
        XCTAssertNotNil(PDFDocument(url: original))
        let other = try XCTUnwrap(ReadingProjection.ownerKey("fixture-other-pdf-owner"))
        let otherPath = try LocalDocumentOriginal.url(for: entry.sourceURL, owner: other, root: root)
        defer { try? LocalDocumentOriginal.erase(owner: other, root: root) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: otherPath.path))

        let record = try XCTUnwrap(db.scopedLibrary(.account(owner)).rows.first)
        XCTAssertEqual(record.canonicalURL, entry.sourceURL)
        XCTAssertEqual(record.sourceType, SourceType.pdf.rawValue)
        XCTAssertEqual(record.accessState, AccessState.authorizedFull.rawValue)
        XCTAssertEqual(record.savedVia, SavedVia.fileImport.rawValue)
        app.reloadFromDatabase()
        XCTAssertEqual(app.items.first?.sourceType, .pdf)
        XCTAssertEqual(app.items.first?.accessState, .authorizedFull)
        XCTAssertTrue(EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: "local.pdf", sourceType: .pdf))

        // Use the same selection and resolution called by the Reader's real menu and sheet.
        let item = try XCTUnwrap(app.items.first)
        let selection = try XCTUnwrap(app.originalPDFSelection(item))
        XCTAssertEqual(app.originalPDFURL(selection), original)
        XCTAssertNil(ArticleReaderView.publisherWebsiteURL(item.canonicalURL))
        let articleURL = "https://example.invalid/article"
        XCTAssertEqual(ArticleReaderView.publisherWebsiteURL(articleURL)?.absoluteString, articleURL)

        app.resetDiscoverSession()
        XCTAssertNil(app.originalPDFURL(selection), "An old sheet cannot reopen after a session reset.")
        let newSelection = try XCTUnwrap(app.originalPDFSelection(item))
        XCTAssertEqual(app.originalPDFURL(newSelection), original)

        subject = "fixture-other-pdf-owner"
        try db.setShareRecipient(other)
        app.reloadFromDatabase()
        XCTAssertNil(app.originalPDFSelection(item))
        XCTAssertNil(app.originalPDFURL(newSelection))

        let sameBytes = try await FileImportService.importFileAsync(at: url)
        XCTAssertEqual(app.importParsedEntries(sameBytes).itemsAdded, 1)
        let otherItem = try XCTUnwrap(app.items.first)
        let otherSelection = try XCTUnwrap(app.originalPDFSelection(otherItem))
        XCTAssertEqual(app.originalPDFURL(otherSelection), otherPath)
        XCTAssertNil(app.originalPDFURL(newSelection))
        XCTAssertEqual(try Data(contentsOf: otherPath), data)

        app.isAuthenticated = false
        subject = nil
        XCTAssertNil(app.originalPDFSelection(item))
        XCTAssertNil(app.originalPDFURL(newSelection))
        XCTAssertNil(app.originalPDFURL(otherSelection))
        XCTAssertEqual(try Data(contentsOf: original), data, "Access denial must not modify the owner's bytes.")
    }

    @MainActor
    func testOriginalDocumentViewHostsCleanlyAndKeepsPDFAnnotationsIsolated() {
        let pdfData = makePDFData(pages: [
            .selectableText("Original PDF page text for layout preservation and isolated PDF annotation testing.")
        ])

        let pdfAnnotation = PDFOriginalAnnotationRecord(
            libraryItemID: "pdf-item-1",
            articleID: "pdf-art-1",
            pageIndex: 0,
            normalizedBounds: NormalizedPDFRect(x: 0.1, y: 0.7, width: 0.5, height: 0.06),
            quotedText: "Original PDF page text",
            noteBody: "Keep separate from reflow blocks",
            color: ReaderPodCore.HighlightColor.yellow
        )

        let warningReport = PDFOCRDocumentReport(
            totalPages: 1,
            nativeTextPages: 0,
            ocrProcessedPages: 1,
            lowConfidencePages: [0]
        )

        let view = PDFOriginalDocumentView(
            preloadedPDFData: pdfData,
            libraryItemID: "pdf-item-1",
            articleID: "pdf-art-1",
            originalAnnotations: [pdfAnnotation],
            ocrReport: warningReport
        )

        let hosting = UIHostingController(rootView: view)
        hosting.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()

        XCTAssertGreaterThan(hosting.view.bounds.width, 0)
        XCTAssertGreaterThan(hosting.view.bounds.height, 0)
        XCTAssertEqual(
            PDFAnnotationDomainPolicy.annotationSpace(forLocatorID: pdfAnnotation.pdfLocatorID),
            .originalPDFPage
        )
        XCTAssertEqual(
            PDFAnnotationDomainPolicy.annotationSpace(forLocatorID: LocatorBuilder.blockLocator(position: 0, plainText: "Original PDF page text")),
            .reflowedBlock
        )
    }
}
