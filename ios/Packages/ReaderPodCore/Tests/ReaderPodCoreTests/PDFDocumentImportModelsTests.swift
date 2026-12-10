import Foundation
import ReaderPodCore
import Testing

struct PDFDocumentImportModelsTests {

    @Test("Selective native text-layer detection avoids OCR on English and CJK text pages while flagging scanned pages")
    func detectsNativeTextLayerAccurately() {
        let config = PDFOCRConfiguration.default

        #expect(PDFTextLayerPolicy.hasUsableNativeTextLayer("This page has selectable English prose.", configuration: config) == true)
        #expect(PDFTextLayerPolicy.hasUsableNativeTextLayer("深度阅读系统设计", configuration: config) == true)

        // Empty, whitespace-only, or lone page-number artifacts require OCR
        #expect(PDFTextLayerPolicy.hasUsableNativeTextLayer(nil, configuration: config) == false)
        #expect(PDFTextLayerPolicy.hasUsableNativeTextLayer("", configuration: config) == false)
        #expect(PDFTextLayerPolicy.hasUsableNativeTextLayer("   \n\t  ", configuration: config) == false)
        #expect(PDFTextLayerPolicy.hasUsableNativeTextLayer("42", configuration: config) == false)
    }

    @Test("Raster pixel dimensions clamp huge PDF pages to maxRasterDimensionPixels while preserving aspect ratio")
    func boundsRasterDimensionsSafely() {
        let config = PDFOCRConfiguration(
            maxConcurrentPages: 4, // must clamp to 2
            maxOCRPagesPerDocument: 40,
            maxRasterDimensionPixels: 2_400,
            targetDPI: 180.0
        )
        #expect(config.maxConcurrentPages == 2)

        // US Letter (612 x 792 pt) at 180 DPI (2.5x) -> 1530 x 1980 px (under 2400 cap)
        let letter = config.rasterPixelSize(widthPoints: 612, heightPoints: 792)
        #expect(letter.width == 1_530)
        #expect(letter.height == 1_980)

        // Giant architectural sheet (6000 x 3000 pt) -> clamped to 2400 x 1200 px
        let blueprint = config.rasterPixelSize(widthPoints: 6_000, heightPoints: 3_000)
        #expect(blueprint.width == 2_400)
        #expect(blueprint.height == 1_200)

        // Degenerate zero / NaN inputs never crash or divide by zero
        let invalid = config.rasterPixelSize(widthPoints: .nan, heightPoints: 0)
        #expect(invalid.width >= 1)
        #expect(invalid.height >= 1)
    }

    @Test("Honest OCR quality reporting surfaces low confidence, over-budget skips, and cancellation without silent corruption")
    func surfacesHonestOCRStatusNotices() {
        let config = PDFOCRConfiguration.default

        let nativePage = PDFPageExtractionResult(
            pageIndex: 0,
            source: .nativeTextLayer,
            text: "Clean selectable text from page one."
        )
        let cleanOCR = PDFTextLayerPolicy.classifyOCRPage(
            pageIndex: 1,
            recognizedText: "Clean scanned paragraph from page two.",
            meanConfidence: 0.91,
            configuration: config
        )
        #expect(cleanOCR.source == .onDeviceVisionOCR)

        let lowConfOCR = PDFTextLayerPolicy.classifyOCRPage(
            pageIndex: 2,
            recognizedText: "Blurry scan text",
            meanConfidence: 0.34,
            configuration: config
        )
        #expect(lowConfOCR.source == .lowConfidenceOCR)

        let emptyOCR = PDFTextLayerPolicy.classifyOCRPage(
            pageIndex: 3,
            recognizedText: "   ",
            meanConfidence: 0.0,
            configuration: config
        )
        #expect(emptyOCR.source == .emptyOrUnreadable)

        let skippedPage = PDFPageExtractionResult(
            pageIndex: 4,
            source: .skippedOverBudget,
            text: ""
        )

        let report = PDFTextLayerPolicy.buildReport(
            totalPages: 5,
            pages: [nativePage, cleanOCR, lowConfOCR, emptyOCR, skippedPage],
            wasCancelled: false
        )
        #expect(report.nativeTextPages == 1)
        #expect(report.ocrProcessedPages == 2)
        #expect(report.lowConfidencePages == [2])
        #expect(report.failedPages == [3])
        #expect(report.skippedOverBudgetPages == [4])
        #expect(report.hasHonestQualityWarning == true)

        let notice = report.userFacingStatusNotice ?? ""
        #expect(notice.contains("On-device OCR processed 2 scanned pages"))
        #expect(notice.contains("low recognition confidence"))
        #expect(notice.contains("Original PDF"))

        let assembled = PDFTextLayerPolicy.buildCanonicalMarkdownAndBlocks(
            filename: "hybrid-report.pdf",
            pages: [nativePage, cleanOCR, lowConfOCR, emptyOCR, skippedPage],
            report: report
        )
        #expect(assembled.blocks.first?.blockType == "blockquote")
        #expect(assembled.markdown.contains("## Page 3 (OCR — Low Confidence)"))
        #expect(assembled.markdown.contains("Clean selectable text from page one."))

        // Pure native text PDF has zero quality warning or noise banner
        let pureNativeReport = PDFTextLayerPolicy.buildReport(totalPages: 1, pages: [nativePage], wasCancelled: false)
        #expect(pureNativeReport.hasHonestQualityWarning == false)
        #expect(pureNativeReport.userFacingStatusNotice == nil)

        // Cancelled OCR explicitly communicates cancellation
        let cancelledReport = PDFTextLayerPolicy.buildReport(totalPages: 5, pages: [nativePage], wasCancelled: true)
        #expect(cancelledReport.hasHonestQualityWarning == true)
        #expect(cancelledReport.userFacingStatusNotice?.contains("cancelled") == true)
    }

    @Test("Original PDF annotations remain strictly separated from reflowed article blk_v1 and epub_v1 locators")
    func enforcesStrictAnnotationDomainSeparation() {
        let clamped = NormalizedPDFRect(x: -0.2, y: 0.4, width: 1.5, height: 0.25)
        #expect(clamped.x == 0.0)
        #expect(clamped.y == 0.4)
        #expect(clamped.width == 1.0)
        #expect(clamped.height == 0.25)
        #expect(clamped.isEmpty == false)

        let record = PDFOriginalAnnotationRecord(
            libraryItemID: "item-1",
            articleID: "art-1",
            pageIndex: 3,
            normalizedBounds: NormalizedPDFRect(x: 0.12, y: 0.55, width: 0.42, height: 0.08),
            quotedText: "Transformer attention complexity",
            noteBody: "Compare against figure 2",
            color: .blue
        )

        #expect(record.annotationSpace == .originalPDFPage)
        #expect(record.pdfLocatorID.hasPrefix("pdf_page_v1_p0003_"))

        // Deterministic locator generation across repeated calls
        let repeated = PDFAnnotationDomainPolicy.makePDFPageLocatorID(
            pageIndex: 3,
            normalizedBounds: record.normalizedBounds,
            quotedText: "  Transformer   attention complexity "
        )
        #expect(repeated == record.pdfLocatorID)

        let reflowBlockLocator = LocatorBuilder.blockLocator(position: 0, plainText: "Transformer attention complexity")
        let epubBlockLocator = EPUBLocatorBridge.makeEPUBLocatorID(spineIndex: 0, blockPosition: 0, plainText: "Transformer attention complexity")

        let partitioned = PDFAnnotationDomainPolicy.partitionLocatorIDs([
            reflowBlockLocator,
            record.pdfLocatorID,
            epubBlockLocator
        ])
        #expect(partitioned.reflowed == [reflowBlockLocator, epubBlockLocator])
        #expect(partitioned.originalPDF == [record.pdfLocatorID])
    }
}
