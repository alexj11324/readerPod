import Foundation
import ReaderPodCore

/// A confirmed request isn't proof that an entire library synced.
struct ProviderBatchProgress: Sendable {
    let count: Int
    private(set) var confirmed = 0

    init(count: Int) { self.count = count }

    mutating func confirmOne() { confirmed += 1 }

    func stopped(_ error: Error, noun: String) -> String {
        let remainder = max(0, count - confirmed - 1)
        let status: String
        if case .serverError(413, _) = error as? IntegrationsError {
            status = "The next entry was too large and wasn’t sent."
        } else if case .serverError(400, _) = error as? IntegrationsError {
            status = "The next entry has invalid fields and wasn’t sent."
        } else {
            status = "One request is unconfirmed. Check the destination before sending again."
        }
        return "\(noun): \(confirmed) confirmed. \(status) \(remainder) not attempted."
    }
}

extension FileImportSummary {
    var hasOutstandingImport: Bool { hasUnconfirmed || itemsWaitingForSync > 0 }

    var importReport: String {
        var messages: [String] = []
        if totalAdded > 0 {
            var parts: [String] = []
            if itemsAdded > 0 { parts.append("\(itemsAdded) \(itemsAdded == 1 ? "item" : "items")") }
            if highlightsAdded > 0 { parts.append("\(highlightsAdded) \(highlightsAdded == 1 ? "highlight" : "highlights")") }
            if feedsAdded > 0 { parts.append("\(feedsAdded) \(feedsAdded == 1 ? "feed" : "feeds")") }
            messages.append("Saved on this device: " + parts.joined(separator: ", ") + ".")
        }
        if totalAlreadyPresent > 0 { messages.append("Already present: \(totalAlreadyPresent).") }
        if itemsWaitingForSync > 0 { messages.append("Awaiting cloud confirmation: \(itemsWaitingForSync).") }
        if itemsNotSaved > 0 { messages.append("Items not saved: \(itemsNotSaved).") }
        if highlightsNotSaved > 0 { messages.append("Highlights not saved: \(highlightsNotSaved).") }
        if detailsNotSaved > 0 { messages.append("Details not saved: \(detailsNotSaved).") }
        return messages.isEmpty ? "No importable entries were found." : messages.joined(separator: " ")
    }

    var importHeading: String {
        if hasUnconfirmed { return totalAdded > 0 ? "Import Incomplete" : "Couldn’t Complete Import" }
        if itemsWaitingForSync > 0 { return "Saved on This Device" }
        return totalAdded > 0 ? "Import Complete" : "Nothing Added"
    }
}

/// Use only the active, exact library item. Never attach orphaned highlights
/// or use a different save's metadata because it shares the same article.
struct HighlightExport: Equatable, Sendable {
    let readwise: [ReadwiseHighlightPayload]

    @MainActor init(store: ReaderPodAppStore) {
        var readwise: [ReadwiseHighlightPayload] = []
        let groups = Dictionary(grouping: store.annotations, by: \.itemID)
        for item in store.items where store.isVisibleLibraryItem(item) {
            let linked = (groups[item.id] ?? []).filter {
                $0.articleID == item.articleID && $0.contentVersion == item.contentVersion
            }
            let url = ShareHandoff.webURL(item.canonicalURL)?.absoluteString
            let author = item.authors.joined(separator: ", ")
            for highlight in linked {
                let hasNote = !highlight.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let quoted = highlight.quotedText
                guard !quoted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let index = item.blocks.firstIndex { $0.locatorID == highlight.locatorID }
                let position = index.flatMap {
                    ReadwiseHighlightPayload.numericLocationString(from: highlight.locatorID, fallbackIndex: $0)
                }
                readwise.append(.init(
                    text: quoted, title: item.title, author: author, sourceURL: url,
                    note: hasNote ? highlight.noteBody : nil, location: position
                ))
            }
        }
        self.readwise = readwise
    }
}

/// A file choice is authorized in the library in which the picker opened,
/// not whichever account happens to be active when OCR/EPUB parsing ends.
struct LocalImportScope: Sendable {
    let epoch: UUID
    let audience: LibraryScope

    @MainActor init?(_ store: ReaderPodAppStore) {
        guard let scope = store.localLibraryScope, let session = store.relatedSession,
              scope.owner == ReadingProjection.ownerKey(session.scope.ownerID) else { return nil }
        epoch = session.epoch
        audience = scope
    }

    @MainActor func current(_ store: ReaderPodAppStore) -> Bool {
        !Task.isCancelled && store.relatedSession?.epoch == epoch && store.localLibraryScope == audience
    }
}
