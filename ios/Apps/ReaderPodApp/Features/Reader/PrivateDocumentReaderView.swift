import ReaderPodCore
import SwiftUI

extension ArticleReaderView {
    @ViewBuilder
    public var body: some View {
        let current = liveItem
        OrdinaryReaderSessionGate(isAdmitted: store.admitsOrdinaryReaderItem(item.id)) {
            if current.savedVia == .fileImport || current.sourceType == .pdf || current.sourceType == .epub {
                PrivateDocumentReaderView(item: current, store: store) { readerBody }
            } else {
                readerBody
            }
        }
    }
}

struct OrdinaryReaderSessionGate<Content: View>: View {
    let isAdmitted: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if isAdmitted {
            content()
        } else {
            ContentUnavailableView("Article Unavailable", systemImage: "lock.doc")
        }
    }
}

private struct PrivateDocumentReaderView<Content: View>: View {
    let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore
    @ViewBuilder let readerContent: () -> Content

    @State private var loadFailed = false
    @State private var showOriginal = false
    @State private var originalLease: LiveServicesManager.ProductReadLease?

    private var file: LibraryFileDocument? {
        LibraryFileDocument(canonicalURL: item.canonicalURL, sourceType: item.sourceType,
                            savedVia: item.savedVia, access: item.accessState)
    }

    private var currentLease: LiveServicesManager.ProductReadLease? {
        guard file != nil, store.canReadPrivateDocument(item) else { return nil }
        return LiveServicesManager.productReadLease
    }

    private var requestID: String {
        guard let currentLease else { return "" }
        return "\(item.id):\(item.articleID):\(currentLease.generation):\(currentLease.session)"
    }

    private func showOriginalPDF() {
        guard file?.format == .pdf, let currentLease else { return }
        originalLease = currentLease
        showOriginal = true
    }

    var body: some View {
        Group {
            if currentLease == nil || file == nil {
                ContentUnavailableView("Document Unavailable", systemImage: "lock.doc")
            } else if item.blocks.isEmpty {
                if file?.format == .pdf && (item.importStatus == "fallback" || loadFailed) {
                    ContentUnavailableView {
                        Label(item.title, systemImage: "doc")
                    } description: {
                        Text("Read the PDF in its original layout.")
                    } actions: {
                        Button("Open Original PDF", systemImage: "doc.viewfinder", action: showOriginalPDF)
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("reader.openOriginalPDF")
                    }
                } else if item.importStatus == "fallback" || loadFailed {
                    ContentUnavailableView(
                        item.importStatus == "fallback" ? "No readable text is available" : "Couldn’t open this document",
                        systemImage: "book.closed"
                    )
                } else {
                    ProgressView("Opening document")
                }
            } else {
                readerContent()
                    .toolbar {
                        if file?.format == .pdf {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button(action: showOriginalPDF) { Image(systemName: "doc.viewfinder") }
                                    .accessibilityLabel("Original PDF")
                                    .accessibilityIdentifier("reader.originalPDF")
                            }
                        }
                    }
            }
        }
        .task(id: requestID) {
            guard currentLease != nil, item.importStatus != "fallback", item.blocks.isEmpty else { return }
            loadFailed = false
            do {
                try await store.loadPrivateDocumentBody(for: item)
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, currentLease != nil { loadFailed = true }
            }
        }
        .onChange(of: requestID) { _, _ in
            showOriginal = false
            originalLease = nil
            loadFailed = false
        }
        .sheet(isPresented: $showOriginal) {
            if let file, let originalLease, currentLease == originalLease {
                PrivateOriginalPDFSheet(document: file, lease: originalLease, itemID: item.id, articleID: item.articleID)
            }
        }
    }
}

/// Original bytes are never written to an unscoped file cache.
private struct PrivateOriginalPDFSheet: View {
    let document: LibraryFileDocument
    let lease: LiveServicesManager.ProductReadLease
    let itemID: String
    let articleID: String

    @Environment(\.dismiss) private var dismiss
    @State private var bytes: Data?
    @State private var unavailable = false

    var body: some View {
        NavigationStack {
            Group {
                if let bytes, LiveServicesManager.hasProductAdmission(lease) {
                    PDFOriginalDocumentView(preloadedPDFData: bytes, libraryItemID: itemID, articleID: articleID)
                } else if unavailable {
                    ContentUnavailableView("Original PDF Unavailable", systemImage: "doc")
                } else {
                    ProgressView("Opening original PDF")
                }
            }
            .navigationTitle("Original PDF")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task {
            do {
                let current = try await LiveServicesManager.requireProductAdmission()
                guard current == lease else { throw CancellationError() }
                let data = try await PrivateFileTransfer.original(document, lease: lease)
                guard !Task.isCancelled, LiveServicesManager.hasProductAdmission(lease) else { return }
                bytes = data
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { unavailable = true }
            }
        }
        .onDisappear { bytes = nil }
    }
}
