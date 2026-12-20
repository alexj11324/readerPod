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
            var gateReleased: Bool = false
            var gateContinuations: [UUID: CheckedContinuation<Void, any Error>] = [:]
            var targetReachedContinuation: CheckedContinuation<Bool, Never>?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let holdAtGate: Bool
        private let targetActiveCount: Int
        private let handler: @Sendable (Int) throws -> PDFOCRRecognitionOutput

        init(
            holdAtGate: Bool = false,
            targetActiveCount: Int = 1,
            handler: @escaping @Sendable (Int) throws -> PDFOCRRecognitionOutput
        ) {
            self.holdAtGate = holdAtGate
            self.targetActiveCount = max(1, targetActiveCount)
            self.handler = handler
        }

        var snapshot: State {
            state.withLock { $0 }
        }

        func waitUntilTargetActiveCountReached(timeout: Duration = .seconds(5)) async -> Bool {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await withCheckedContinuation { continuation in
                        let alreadyReached = self.state.withLock { s -> Bool in
                            if s.peakActiveCount >= self.targetActiveCount {
                                return true
                            }
                            s.targetReachedContinuation = continuation
                            return false
                        }
                        if alreadyReached {
                            continuation.resume(returning: true)
                        }
                    }
                }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    let pending = self.state.withLock { s -> CheckedContinuation<Bool, Never>? in
                        let waiter = s.targetReachedContinuation
                        s.targetReachedContinuation = nil
                        return waiter
                    }
                    pending?.resume(returning: false)
                    return false
                }
                let reached = await group.next() ?? false
                group.cancelAll()
                return reached
            }
        }

        func releaseGate() {
            let continuations: [CheckedContinuation<Void, any Error>] = state.withLock { s in
                s.gateReleased = true
                let pending = Array(s.gateContinuations.values)
                s.gateContinuations.removeAll()
                return pending
            }
            for continuation in continuations {
                continuation.resume()
            }
        }

        func recognizeText(
            in pdfData: Data,
            pageIndex: Int,
            configuration: PDFOCRConfiguration
        ) async throws -> PDFOCRRecognitionOutput {
            try Task.checkCancellation()
            let observerToNotify: CheckedContinuation<Bool, Never>? = state.withLock { s in
                s.invokedPages.append(pageIndex)
                s.activeCount += 1
                s.peakActiveCount = max(s.peakActiveCount, s.activeCount)
                if s.peakActiveCount >= targetActiveCount, let observer = s.targetReachedContinuation {
                    s.targetReachedContinuation = nil
                    return observer
                }
                return nil
            }
            observerToNotify?.resume(returning: true)
            defer {
                state.withLock { s in
                    s.activeCount -= 1
                }
            }
            if holdAtGate {
                let waiterID = UUID()
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                        enum GateAction {
                            case resume
                            case cancel
                            case suspend
                        }
                        let action: GateAction = state.withLock { s in
                            if Task.isCancelled { return .cancel }
                            if s.gateReleased { return .resume }
                            s.gateContinuations[waiterID] = continuation
                            return .suspend
                        }
                        switch action {
                        case .resume:
                            continuation.resume()
                        case .cancel:
                            continuation.resume(throwing: CancellationError())
                        case .suspend:
                            break
                        }
                    }
                } onCancel: {
                    let pending = state.withLock { s in
                        s.gateContinuations.removeValue(forKey: waiterID)
                    }
                    pending?.resume(throwing: CancellationError())
                }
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
        // Locale-safe structural invariants: OCR prose is preserved, status notice is surfaced,
        // and a page heading for page 2 is emitted without coupling to exact English wording.
        XCTAssertTrue(result.canonicalMarkdown.contains("Scanned OCR text from page two."))
        XCTAssertNotNil(result.report.userFacingStatusNotice)
        XCTAssertTrue(result.blocks.contains { $0.blockType == "heading" && $0.plainText.contains("2") })
    }

    func testBoundedConcurrencyNeverExceedsTwoConcurrentOCRTasksAndHonorsPageBudget() async throws {
        let pages = (0..<6).map { PDFPageKind.scannedImageOnly("SCAN \($0)") }
        let pdfData = makePDFData(pages: pages)

        let mockOCR = RecordingMockOCREngine(holdAtGate: true, targetActiveCount: 2) { pageIndex in
            PDFOCRRecognitionOutput(text: "Recognized content for page \(pageIndex + 1).", meanConfidence: 0.92)
        }

        let config = PDFOCRConfiguration(
            maxConcurrentPages: 2,
            maxOCRPagesPerDocument: 4,
            maxRasterDimensionPixels: 1_800
        )

        let extractTask = Task {
            try await PDFVisionOCRService.extractDocument(
                fromData: pdfData,
                filename: "six-page-scan.pdf",
                configuration: config,
                ocrEngine: mockOCR
            )
        }
        defer { mockOCR.releaseGate() }

        let reachedBound = await mockOCR.waitUntilTargetActiveCountReached()
        XCTAssertTrue(reachedBound, "OCR should run concurrently up to maxConcurrentPages (2)")
        let midFlight = mockOCR.snapshot
        XCTAssertEqual(midFlight.activeCount, 2, "Expected exactly 2 active OCR tasks while gated")
        XCTAssertLessThanOrEqual(midFlight.peakActiveCount, 2, "OCR concurrency MUST remain bounded <= 2")
        XCTAssertEqual(midFlight.invokedPages.count, 2, "A 3rd page must not launch while 2 OCR slots are occupied")

        mockOCR.releaseGate()
        let result = try await extractTask.value

        let stats = mockOCR.snapshot
        XCTAssertEqual(stats.peakActiveCount, 2, "OCR concurrency should reach and never exceed maxConcurrentPages (2)")
        XCTAssertEqual(Set(stats.invokedPages), Set([0, 1, 2, 3]))
        XCTAssertEqual(result.report.ocrProcessedPages, 4)
        XCTAssertEqual(result.report.skippedOverBudgetPages, [4, 5])
        XCTAssertTrue(result.report.hasHonestQualityWarning)
    }

    func testCooperativeCancellationStopsInFlightOCRPromptly() async throws {
        let pages = (0..<4).map { PDFPageKind.scannedImageOnly("CANCEL \($0)") }
        let pdfData = makePDFData(pages: pages)

        let gatedEngine = RecordingMockOCREngine(holdAtGate: true, targetActiveCount: 1) { pageIndex in
            PDFOCRRecognitionOutput(text: "Slow page \(pageIndex)", meanConfidence: 0.9)
        }

        let task = Task {
            try await PDFVisionOCRService.extractDocument(
                fromData: pdfData,
                filename: "cancel-scan.pdf",
                configuration: .default,
                ocrEngine: gatedEngine
            )
        }
        defer { gatedEngine.releaseGate() }

        let started = await gatedEngine.waitUntilTargetActiveCountReached()
        XCTAssertTrue(started, "Expected at least one OCR task to be in flight before cancellation")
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

        let longestEdge = max(cgImage.width, cgImage.height)
        XCTAssertGreaterThan(cgImage.width, cgImage.height, "Landscape blueprint orientation must be preserved")
        XCTAssertLessThanOrEqual(longestEdge, config.maxRasterDimensionPixels)
        XCTAssertGreaterThanOrEqual(longestEdge, config.maxRasterDimensionPixels - 2, "Oversized page should scale right up to the configured raster cap")
        let aspectRatio = Double(cgImage.width) / Double(cgImage.height)
        XCTAssertEqual(aspectRatio, 3_600.0 / 2_400.0, accuracy: 0.01)
    }

    // MARK: - Original-Layout PDF View & Annotation Isolation Tests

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
        let viewport = CGSize(width: 393, height: 852)
        hosting.view.frame = CGRect(origin: .zero, size: viewport)
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()

        XCTAssertEqual(PDFDocument(data: pdfData)?.pageCount, 1)
        XCTAssertEqual(hosting.view.bounds.size, viewport)

        // Verify the honest OCR status banner measures cleanly without horizontal overflow (including AX3).
        let disclosureHosting = UIHostingController(
            rootView: PDFOCRStatusDisclosureView(report: warningReport, onOpenOriginalPDF: {})
                .environment(\.dynamicTypeSize, .accessibility3)
        )
        let bannerSize = disclosureHosting.sizeThatFits(in: CGSize(width: viewport.width, height: UIView.layoutFittingExpandedSize.height))
        XCTAssertTrue(bannerSize.width.isFinite && bannerSize.height.isFinite)
        XCTAssertGreaterThan(bannerSize.width, 0)
        XCTAssertGreaterThan(bannerSize.height, 0)
        XCTAssertLessThanOrEqual(bannerSize.width, viewport.width + 1.0, "PDFOCRStatusDisclosureView must not overflow viewport width at AX3")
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
