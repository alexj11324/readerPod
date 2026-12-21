import CryptoKit
import PDFKit
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Async Off-Main PDF Binary Loader (Zero Sync I/O in SwiftUI Body/Init)

private struct PDFDocumentBinaryPayload: Sendable {
    let data: Data
    let digest: SHA256Digest
}

private enum PDFOriginalDocumentLoader {
    nonisolated static func loadDocumentPayload(from url: URL) async -> PDFDocumentBinaryPayload? {
        guard !Task.isCancelled else { return nil }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        let digest = SHA256.hash(data: data)
        return PDFDocumentBinaryPayload(data: data, digest: digest)
    }

    /// O(1) bounded fingerprint (<= 192 sampled bytes + byte count) for synchronous `preloadedPDFData`
    /// so `updateUIView` never hashes multi-megabyte PDFs on `@MainActor`.
    static func fastFingerprint(for data: Data) -> SHA256Digest {
        var hasher = SHA256()
        var count = UInt64(data.count).littleEndian
        withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
        if data.count <= 192 {
            hasher.update(data: data)
        } else {
            let head = data.prefix(64)
            let midStart = max(0, (data.count / 2) - 32)
            let midEnd = min(data.count, midStart + 64)
            let mid = data.subdata(in: midStart..<midEnd)
            let tail = data.suffix(64)
            hasher.update(data: head)
            hasher.update(data: mid)
            hasher.update(data: tail)
        }
        return hasher.finalize()
    }
}

// MARK: - Segmented Reading Mode Selector (Native Apple Picker)

/// Native segmented selector switching between Reflowed reading mode and Original PDF layout.
public struct PDFReadingModePicker: View {
    @Binding public var selection: PDFReadingMode

    public init(selection: Binding<PDFReadingMode>) {
        self._selection = selection
    }

    public var body: some View {
        Picker("PDF Reading Mode", selection: $selection) {
            Text("Reflowed")
                .tag(PDFReadingMode.reflowed)
            Text("Original PDF")
                .tag(PDFReadingMode.originalLayout)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("pdf.readingMode.picker")
        .accessibilityLabel("PDF reading mode")
    }
}

// MARK: - Honest OCR Quality Disclosure Banner

/// Displays an honest, non-alarmist notice whenever on-device Vision OCR encountered
/// low-confidence pages, unreadable scans, or page-budget truncation.
public struct PDFOCRStatusDisclosureView: View {
    public let report: PDFOCRDocumentReport
    public let onOpenOriginalPDF: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public init(
        report: PDFOCRDocumentReport,
        onOpenOriginalPDF: (() -> Void)? = nil
    ) {
        self.report = report
        self.onOpenOriginalPDF = onOpenOriginalPDF
    }

    public var body: some View {
        if let notice = report.userFacingStatusNotice {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: report.hasHonestQualityWarning ? "exclamationmark.triangle" : "text.viewfinder")
                        .font(DesignTokens.Typography.subheadlineSemibold)
                        .foregroundStyle(report.hasHonestQualityWarning ? DesignTokens.Colors.warning : DesignTokens.Colors.textSecondary)
                        .accessibilityHidden(true)

                    Text(notice)
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let onOpenOriginalPDF, report.hasHonestQualityWarning {
                    Button {
                        onOpenOriginalPDF()
                    } label: {
                        Label("Inspect Original PDF", systemImage: "doc.richtext")
                            .font(DesignTokens.Typography.subheadlineMedium)
                            .foregroundStyle(DesignTokens.Colors.accent)
                            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("pdf.ocrStatus.openOriginalButton")
                }
            }
            .padding(DesignTokens.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .fill(DesignTokens.Colors.groupedSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .stroke(
                        DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: colorSchemeContrast),
                        lineWidth: colorSchemeContrast == .increased
                            ? DesignTokens.Border.highContrast
                            : DesignTokens.Border.hairline
                    )
            )
            .accessibilityIdentifier("pdf.ocrStatus.banner")
        }
    }
}

// MARK: - Original-Layout PDF Reader View (`PDFKit.PDFView` — Zero Page Curl)

/// Optional Original-Layout PDF reading surface backed by Apple's native `PDFKit.PDFView`.
///
/// Architectural guarantees:
/// - Preserves fixed PDF pagination, diagrams, math, and tables via continuous vertical scroll
///   (`usePageViewController(false)` — zero skeuomorphic page curl).
/// - Loads local PDF bytes asynchronously via `.task` (zero synchronous file I/O in `body` / `init`).
/// - Keeps Original-PDF annotations (`PDFOriginalAnnotationRecord`, `pdf_page_v1_*`) strictly
///   isolated from reflowed-article annotations (`blk_v1_*`).
public struct PDFOriginalDocumentView: View {
    public let pdfURL: URL?
    public let preloadedPDFData: Data?
    public let libraryItemID: String
    public let articleID: String
    public let originalAnnotations: [PDFOriginalAnnotationRecord]
    public let ocrReport: PDFOCRDocumentReport?
    public let onCreateOriginalAnnotation: ((PDFOriginalAnnotationRecord) -> Void)?

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var loadedPayload: PDFDocumentBinaryPayload?
    @State private var isLoading = false
    @State private var loadErrorMessage: String?
    @State private var currentPageNumber = 1
    @State private var totalPageCount = 0
    @State private var activeSelection: PDFOriginalSelectionPayload?
    @State private var findRequestNonce: Int = 0

    private let preloadedPayload: PDFDocumentBinaryPayload?

    public init(
        pdfURL: URL? = nil,
        preloadedPDFData: Data? = nil,
        libraryItemID: String,
        articleID: String,
        originalAnnotations: [PDFOriginalAnnotationRecord] = [],
        ocrReport: PDFOCRDocumentReport? = nil,
        onCreateOriginalAnnotation: ((PDFOriginalAnnotationRecord) -> Void)? = nil
    ) {
        self.pdfURL = pdfURL
        self.preloadedPDFData = preloadedPDFData
        self.preloadedPayload = preloadedPDFData.map {
            PDFDocumentBinaryPayload(
                data: $0,
                digest: PDFOriginalDocumentLoader.fastFingerprint(for: $0)
            )
        }
        self.libraryItemID = libraryItemID
        self.articleID = articleID
        self.originalAnnotations = originalAnnotations
        self.ocrReport = ocrReport
        self.onCreateOriginalAnnotation = onCreateOriginalAnnotation
    }

    private var effectivePayload: PDFDocumentBinaryPayload? {
        preloadedPayload ?? loadedPayload
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let ocrReport, ocrReport.hasHonestQualityWarning {
                PDFOCRStatusDisclosureView(report: ocrReport)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .padding(.vertical, DesignTokens.Spacing.sm)
            }

            if let payload = effectivePayload {
                ZStack(alignment: .bottom) {
                    #if canImport(UIKit)
                    PDFKitOriginalCanvasRepresentable(
                        payload: payload,
                        originalAnnotations: originalAnnotations,
                        findRequestNonce: findRequestNonce,
                        onPageMetricsChanged: { current, total in
                            currentPageNumber = current
                            totalPageCount = total
                        },
                        onSelectionChanged: { payload in
                            activeSelection = payload
                        },
                        onNativeHighlightSelection: onCreateOriginalAnnotation.map { handler in
                            { selection in
                                let record = PDFOriginalAnnotationRecord(
                                    libraryItemID: libraryItemID,
                                    articleID: articleID,
                                    pageIndex: selection.pageIndex,
                                    normalizedBounds: selection.normalizedBounds,
                                    quotedText: selection.quotedText,
                                    color: ReaderPodCore.HighlightColor.yellow
                                )
                                handler(record)
                                activeSelection = nil
                            }
                        }
                    )
                    .accessibilityIdentifier("pdf.originalView.canvas")
                    #else
                    ContentUnavailableView(
                        "Original PDF Unavailable",
                        systemImage: "doc.richtext",
                        description: Text("Original PDF layout rendering requires iOS or iPadOS.")
                    )
                    #endif

                    bottomChromeOverlay
                }
            } else if isLoading {
                ProgressView("Loading Original PDF…")
                    .font(DesignTokens.Typography.subheadline)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("pdf.originalView.loading")
            } else {
                ContentUnavailableView(
                    "Original PDF Unavailable",
                    systemImage: "doc.questionmark",
                    description: Text(loadErrorMessage ?? String(localized: "The original PDF binary is not cached on this device."))
                )
                .accessibilityIdentifier("pdf.originalView.unavailable")
            }
        }
        .task(id: pdfURL) {
            guard preloadedPayload == nil, let pdfURL else { return }
            isLoading = true
            loadErrorMessage = nil
            let payload = await PDFOriginalDocumentLoader.loadDocumentPayload(from: pdfURL)
            if !Task.isCancelled {
                loadedPayload = payload
                if payload == nil {
                    loadErrorMessage = String(localized: "Could not open the saved local PDF file.")
                }
                isLoading = false
            }
        }
    }

    private var bottomChromeOverlay: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            if totalPageCount > 0 {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text("Page \(currentPageNumber) of \(totalPageCount)")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .accessibilityIdentifier("pdf.originalView.pageIndicator")

                    if !originalAnnotations.isEmpty {
                        Text("• \(originalAnnotations.count) PDF notes")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .accessibilityIdentifier("pdf.annotationSpace.notice")
                    }

                    #if canImport(UIKit)
                    Button {
                        findRequestNonce += 1
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(DesignTokens.Typography.captionSemibold)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Find in PDF")
                    .accessibilityIdentifier("pdf.originalView.findButton")
                    #endif
                }
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.vertical, DesignTokens.Spacing.xs)
                .background(
                    Capsule()
                        .fill(reduceTransparency ? DesignTokens.Colors.groupedSurface : DesignTokens.Colors.elevatedSurface)
                )
                .overlay(
                    Capsule()
                        .stroke(
                            DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: colorSchemeContrast),
                            lineWidth: DesignTokens.Border.hairline
                        )
                )
            }
        }
        .padding(.bottom, totalPageCount > 1 ? 66 : DesignTokens.Spacing.lg)
        .padding(.horizontal, DesignTokens.Spacing.lg)
    }
}

// MARK: - Selection Snapshot Payload

public struct PDFOriginalSelectionPayload: Equatable, Hashable, Sendable {
    public let pageIndex: Int
    public let normalizedBounds: NormalizedPDFRect
    public let quotedText: String

    public init(pageIndex: Int, normalizedBounds: NormalizedPDFRect, quotedText: String) {
        self.pageIndex = pageIndex
        self.normalizedBounds = normalizedBounds
        self.quotedText = quotedText
    }
}

// MARK: - Native `PDFKit.PDFView` UIViewRepresentable (Explicit `sizeThatFits`)

#if canImport(UIKit)
@MainActor
private final class ReaderPDFView: PDFView {
    var onHighlightCurrentSelection: (() -> Void)?

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .context,
              let onHighlightCurrentSelection,
              let raw = currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return
        }
        let highlightAction = UIAction(
            title: String(localized: "Highlight"),
            image: UIImage(systemName: "highlighter")
        ) { [weak self] _ in
            onHighlightCurrentSelection()
            self?.clearSelection()
        }
        let highlightMenu = UIMenu(title: "", options: .displayInline, children: [highlightAction])
        builder.insertChild(highlightMenu, atStartOfMenu: .standardEdit)
    }
}

@MainActor
private final class ReaderPDFContainerView: UIView {
    let pdfView = ReaderPDFView()
    let thumbnailView = PDFThumbnailView()
    private var thumbnailHeightConstraint: NSLayoutConstraint?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground

        pdfView.translatesAutoresizingMaskIntoConstraints = false
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displaysPageBreaks = true
        pdfView.isFindInteractionEnabled = true
        pdfView.usePageViewController(false, withViewOptions: nil)
        pdfView.backgroundColor = .systemBackground

        thumbnailView.translatesAutoresizingMaskIntoConstraints = false
        thumbnailView.pdfView = pdfView
        thumbnailView.layoutMode = .horizontal
        thumbnailView.thumbnailSize = CGSize(width: 28, height: 38)
        thumbnailView.backgroundColor = .secondarySystemBackground

        addSubview(pdfView)
        addSubview(thumbnailView)

        let thumbHeight = thumbnailView.heightAnchor.constraint(equalToConstant: 0)
        thumbnailHeightConstraint = thumbHeight
        NSLayoutConstraint.activate([
            pdfView.topAnchor.constraint(equalTo: topAnchor),
            pdfView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pdfView.bottomAnchor.constraint(equalTo: thumbnailView.topAnchor),
            thumbnailView.leadingAnchor.constraint(equalTo: leadingAnchor),
            thumbnailView.trailingAnchor.constraint(equalTo: trailingAnchor),
            thumbnailView.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor),
            thumbHeight
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    func updateThumbnailBarVisibility(pageCount: Int) {
        let shouldShow = pageCount > 1
        thumbnailView.isHidden = !shouldShow
        thumbnailHeightConstraint?.constant = shouldShow ? 54 : 0
    }
}

private struct PDFKitOriginalCanvasRepresentable: UIViewRepresentable {
    let payload: PDFDocumentBinaryPayload
    let originalAnnotations: [PDFOriginalAnnotationRecord]
    let findRequestNonce: Int
    let onPageMetricsChanged: (Int, Int) -> Void
    let onSelectionChanged: (PDFOriginalSelectionPayload?) -> Void
    let onNativeHighlightSelection: ((PDFOriginalSelectionPayload) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onPageMetricsChanged: onPageMetricsChanged,
            onSelectionChanged: onSelectionChanged,
            onNativeHighlightSelection: onNativeHighlightSelection
        )
    }

    func makeUIView(context: Context) -> ReaderPDFContainerView {
        let container = ReaderPDFContainerView()
        let pdfView = container.pdfView
        pdfView.onHighlightCurrentSelection = { [weak coordinator = context.coordinator, weak pdfView] in
            guard let coordinator, let pdfView else { return }
            coordinator.commitCurrentSelectionHighlight(in: pdfView)
        }

        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.handlePageChanged(_:)),
            name: .PDFViewPageChanged,
            object: pdfView
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.handleSelectionChanged(_:)),
            name: .PDFViewSelectionChanged,
            object: pdfView
        )

        context.coordinator.loadDocumentIfNeeded(payload: payload, into: container)
        context.coordinator.syncOriginalAnnotations(originalAnnotations, onto: pdfView)
        return container
    }

    func updateUIView(_ uiView: ReaderPDFContainerView, context: Context) {
        context.coordinator.onPageMetricsChanged = onPageMetricsChanged
        context.coordinator.onSelectionChanged = onSelectionChanged
        context.coordinator.onNativeHighlightSelection = onNativeHighlightSelection
        context.coordinator.loadDocumentIfNeeded(payload: payload, into: uiView)
        context.coordinator.syncOriginalAnnotations(originalAnnotations, onto: uiView.pdfView)
        context.coordinator.handleFindRequestIfNeeded(nonce: findRequestNonce, in: uiView.pdfView)
    }

    static func dismantleUIView(_ uiView: ReaderPDFContainerView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        uiView.pdfView.onHighlightCurrentSelection = nil
        uiView.pdfView.document = nil
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: ReaderPDFContainerView,
        context: Context
    ) -> CGSize? {
        let fallback = CGSize(width: 390, height: 640)
        let proposed = proposal.replacingUnspecifiedDimensions(by: fallback)
        return CGSize(
            width: max(1, proposed.width),
            height: max(1, proposed.height)
        )
    }

    @MainActor
    final class Coordinator: NSObject {
        var onPageMetricsChanged: (Int, Int) -> Void
        var onSelectionChanged: (PDFOriginalSelectionPayload?) -> Void
        var onNativeHighlightSelection: ((PDFOriginalSelectionPayload) -> Void)?

        private var loadedDataDigest: SHA256Digest?
        private var appliedAnnotationSignature: [PDFOriginalAnnotationRecord] = []
        private var managedPDFAnnotations: [(pageIndex: Int, annotation: PDFAnnotation)] = []
        private var lastFindNonce: Int = 0

        init(
            onPageMetricsChanged: @escaping (Int, Int) -> Void,
            onSelectionChanged: @escaping (PDFOriginalSelectionPayload?) -> Void,
            onNativeHighlightSelection: ((PDFOriginalSelectionPayload) -> Void)?
        ) {
            self.onPageMetricsChanged = onPageMetricsChanged
            self.onSelectionChanged = onSelectionChanged
            self.onNativeHighlightSelection = onNativeHighlightSelection
        }

        func handleFindRequestIfNeeded(nonce: Int, in pdfView: PDFView) {
            guard nonce != lastFindNonce else { return }
            lastFindNonce = nonce
            if pdfView.isFindInteractionEnabled {
                pdfView.findInteraction.presentFindNavigator(showingReplace: false)
            }
        }

        func commitCurrentSelectionHighlight(in pdfView: PDFView) {
            guard let selectionPayload = extractSelectionPayload(from: pdfView) else { return }
            onNativeHighlightSelection?(selectionPayload)
        }

        func loadDocumentIfNeeded(payload: PDFDocumentBinaryPayload, into container: ReaderPDFContainerView) {
            let pdfView = container.pdfView
            guard loadedDataDigest != payload.digest || pdfView.document == nil else { return }
            loadedDataDigest = payload.digest
            appliedAnnotationSignature = []
            managedPDFAnnotations.removeAll()

            let document = PDFDocument(data: payload.data)
            pdfView.document = document
            let pageCount = document?.pageCount ?? 0
            container.updateThumbnailBarVisibility(pageCount: pageCount)
            let currentPage = pageCount > 0 ? 1 : 0
            Task { @MainActor [weak self] in
                self?.onPageMetricsChanged(currentPage, pageCount)
            }
        }

        func syncOriginalAnnotations(
            _ records: [PDFOriginalAnnotationRecord],
            onto pdfView: PDFView
        ) {
            guard appliedAnnotationSignature != records,
                  let document = pdfView.document else {
                return
            }
            appliedAnnotationSignature = records

            for existing in managedPDFAnnotations {
                if let page = document.page(at: existing.pageIndex) {
                    page.removeAnnotation(existing.annotation)
                }
            }
            managedPDFAnnotations.removeAll()

            for record in records {
                guard !record.normalizedBounds.isEmpty,
                      let page = document.page(at: record.pageIndex) else {
                    continue
                }
                let cropBox = page.bounds(for: .cropBox)
                guard cropBox.width > 0, cropBox.height > 0 else { continue }

                let bounds = CGRect(
                    x: cropBox.minX + CGFloat(record.normalizedBounds.x) * cropBox.width,
                    y: cropBox.minY + CGFloat(record.normalizedBounds.y) * cropBox.height,
                    width: CGFloat(record.normalizedBounds.width) * cropBox.width,
                    height: CGFloat(record.normalizedBounds.height) * cropBox.height
                )

                let annotation = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
                annotation.color = Self.uiColor(for: record.color)
                annotation.contents = record.noteBody.isEmpty ? nil : record.noteBody
                page.addAnnotation(annotation)
                managedPDFAnnotations.append((pageIndex: record.pageIndex, annotation: annotation))
            }
        }

        @objc func handlePageChanged(_ notification: Notification) {
            guard let pdfView = notification.object as? PDFView,
                  let document = pdfView.document else {
                return
            }
            let total = document.pageCount
            let current: Int
            if let page = pdfView.currentPage {
                current = document.index(for: page) + 1
            } else {
                current = total > 0 ? 1 : 0
            }
            onPageMetricsChanged(current, total)
        }

        @objc func handleSelectionChanged(_ notification: Notification) {
            guard let pdfView = notification.object as? PDFView else {
                onSelectionChanged(nil)
                return
            }
            onSelectionChanged(extractSelectionPayload(from: pdfView))
        }

        private func extractSelectionPayload(from pdfView: PDFView) -> PDFOriginalSelectionPayload? {
            guard let selection = pdfView.currentSelection,
                  let rawText = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawText.isEmpty,
                  let page = selection.pages.first,
                  let document = pdfView.document else {
                return nil
            }

            let cropBox = page.bounds(for: .cropBox)
            guard cropBox.width > 0, cropBox.height > 0 else {
                return nil
            }

            let selBounds = selection.bounds(for: page)
            let normalized = NormalizedPDFRect(
                x: Double((selBounds.minX - cropBox.minX) / cropBox.width),
                y: Double((selBounds.minY - cropBox.minY) / cropBox.height),
                width: Double(selBounds.width / cropBox.width),
                height: Double(selBounds.height / cropBox.height)
            )
            guard !normalized.isEmpty else {
                return nil
            }

            return PDFOriginalSelectionPayload(
                pageIndex: document.index(for: page),
                normalizedBounds: normalized,
                quotedText: rawText
            )
        }

        private static func uiColor(for color: ReaderPodCore.HighlightColor) -> UIColor {
            switch color {
            case .yellow: return UIColor.systemYellow.withAlphaComponent(0.32)
            case .blue: return UIColor.systemBlue.withAlphaComponent(0.28)
            case .green: return UIColor.systemGreen.withAlphaComponent(0.28)
            case .pink: return UIColor.systemPink.withAlphaComponent(0.28)
            case .purple: return UIColor.systemPurple.withAlphaComponent(0.28)
            }
        }
    }
}
#endif
